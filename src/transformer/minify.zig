//! ZNTC AST Constant Folding & Dead Branch Elimination
//!
//! transformer 완료 후 ast를 in-place 수정. bundler/emitter가 항상 호출(#1552).
//! `--define`으로 주입된 상수 비교/리터럴 분기 정리가 `--minify` 없이도 동작해야
//! rolldown/esbuild와 같은 DCE 효과가 난다.
//!
//! 하는 일:
//!   - 이항/단항 상수 폴딩: 1+2→3, "a"+"b"→"ab", !true→false, typeof "x"→"string"
//!   - 엄격 비교: 1===1→true, "a"==="b"→false
//!   - 논리 단락: true && x → x, false || x → x, null ?? x → x
//!   - if / while / ?: dead branch 제거
//!   - sequence/comma 정리
//!
//! 하지 않는 것: 식별자 mangling, 주석 제거 (별도 --minify / codegen peephole 영역).
//!
//! 참고:
//!   - oxc peephole/fold_constants.rs
//!   - esbuild js_ast_helpers.go (ShouldFoldBinaryOperatorWhenMinifying)

const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Ast = ast_mod.Ast;
const VariableDeclarationKind = ast_mod.VariableDeclarationKind;
const Span = @import("../lexer/token.zig").Span;
const Kind = @import("../lexer/token.zig").Kind;
const symbol_mod = @import("../semantic/symbol.zig");
const scope_mod = @import("../semantic/scope.zig");
const purity = @import("../bundler/domain/analysis/purity.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const numeric = @import("minify/numeric.zig");
const unused_expr = @import("minify/unused_expr.zig");
const hoisted_vars = @import("minify/hoisted_vars.zig");
const string_escape = @import("../string_escape.zig");
const Trace = @import("../bundler/ports/runtime.zig").Trace;
const module_parser = @import("../parser/module.zig");

// RFC #3411 PR-1: bundle-context `export const X=...` 는 codegen 이 bare
// `const X=...` 로 출력하나 AST tag 는 `.export_named_declaration` 으로 남아
// 기존 decl-coalescing(tryMergeWithPrev, `.variable_declaration` 만)에서
// 원천 제외된다 (effect 841 미병합). 이제 export-wrapper 도 병합 후보로
// 인식 — `export const a=1,b=2;` 는 ESM 어디서나 valid 하고 export↔
// non-export 혼합 가드(resolveMergeableVarDecl.is_export 동치)가 intrinsic
// 이라 build-mode 무관 안전. 측정: effect −2.0%, 전수 144-lib 회귀 0,
// 27 lib 개선. `ZNTC_NO_DECL_COALESCE` 는 kill-switch (회귀 시 강제 비활성
// → pre-PR byte-identical). force-ON 미제공 (footgun 회피).

/// statement 노드를 "병합 가능한 내부 variable_declaration + export 여부" 로
/// 해석. plain `.variable_declaration` → {ni, is_export=false}. flag on 시
/// `.export_named_declaration` 중 *specifier/source/attrs 없는 local
/// `export const/let/var X=...`* → {inner_decl_ni, is_export=true}.
/// 그 외 (export {a} from / export * / export default / specifier-only) →
/// null (비대상 — 안전 우선).
const MergeableDecl = struct { vardecl_ni: u32, is_export: bool };

fn resolveMergeableVarDecl(ast: *const Ast, ni: u32, coalesce_exports: bool) ?MergeableDecl {
    if (ni >= ast.nodes.items.len) return null;
    const node = ast.nodes.items[ni];
    if (node.tag == .variable_declaration) return .{ .vardecl_ni = ni, .is_export = false };
    if (!coalesce_exports) return null;
    if (node.tag != .export_named_declaration) return null;
    // 방어: 파서 불변상 export_named_declaration 은 항상 6슬롯이나, 코드베이스
    // 관례(metadata.zig/binding_scanner.zig 의 `e+N >= len` 가드)와 일치시켜
    // extras read 전 바운드 확인 (transformer 가 이 tag 를 생성하진 않음).
    if (@as(usize, node.data.extra) + 6 > ast.extra_data.items.len) return null;
    const x = module_parser.readExportNamedExtras(ast, node.data.extra);
    if (x.decl.isNone() or x.specs_len != 0 or !x.source.isNone() or x.attrs_len != 0) return null;
    const decl_ni: u32 = @backingInt(x.decl);
    if (decl_ni >= ast.nodes.items.len) return null;
    if (ast.nodes.items[decl_ni].tag != .variable_declaration) return null;
    return .{ .vardecl_ni = decl_ni, .is_export = true };
}

/// Minify pass 컨텍스트. semantic 정보가 있을 때만 dead store 제거가 동작한다.
/// `symbols` 는 read-only 로 사용한다 — 과거엔 `reference_count` 를 직접 감산했지만,
/// `module.semantic` 이 `PersistentModuleStore` 에 캐시되어 rebuild 간 재사용되므로
/// 영구 뮤테이션은 누적 감산 → live 선언 오제거로 이어진다. emit 당 임시 delta
/// 는 `minify` 내부 scratch 배열에 기록하고, check/rewrite 는 그 조합으로 판정한다.
/// `scopes` 는 eval / with 포함 여부 조회용 (dynamic lookup 보호).
pub const SemanticJournal = @import("minify/semantic_journal.zig").SemanticJournal;

pub const MinifyCtx = struct {
    dead_toplevel_audit: ?*DeadToplevelAudit = null,
    symbols: []const symbol_mod.Symbol,
    symbol_ids: []const ?u32,
    /// `symbol_ids` 의 mutable view (동일 backing). single-use **identifier-alias** inline
    /// 이 read 위치 노드의 symbol_id 를 init 식별자(`S`)의 것으로 갱신하는 데 필요 —
    /// codegen/mangler 의 rename 조회가 symbol_id 기준이라(둘 다 `transformer.symbol_ids` 를
    /// 읽음 = 단일 진실의 원천). null 이면 alias inline 자체를 skip (constant inline 무관).
    symbol_ids_mut: ?[]?u32 = null,
    /// What the program contains before the first change, when the caller knows it already.
    reachable: ?*const ast_walk.NodeMap(void) = null,
    /// Exact in-place producer events; caller must apply before publishing.
    semantic_journal: ?*SemanticJournal = null,
    scopes: []const scope_mod.Scope,
    unresolved_globals: ?*const purity.GlobalRefSet,
    /// per-reference 배열. #1666 single-use inline 이 declaration ↔ read adjacency
    /// 를 판단하는 데 사용 (`scope_stmt_idx`). 비어있으면 inline pass 는 skip.
    references: []const symbol_mod.Reference = &.{},
    /// symbol 별 누적 감산량 (이번 emit 한정). length == symbols.len 또는 0.
    /// 비어있으면 `symbols[*].reference_count` 를 그대로 사용 (최초 호출 경로).
    /// `minify()` 진입부에서 scratch 로 할당 → `decrementRefsInExpr` 가 증가.
    ref_deltas: []u32 = &.{},
    /// The reads that `ref_deltas` counts already, by node.
    taken_reads: ?*std.DynamicBitSet = null,
    /// Top-level constant inline is a size optimization that can make debug/non-minified
    /// output less readable. Keep it behind minify_syntax.
    allow_top_level_inline: bool = false,
    /// Module-level dead store removal.
    ///
    /// 기본은 false — transpile 단독 경로에선 entry top-level 선언이 사라지면
    /// 외부 host 의 `import {x} from "./mod"` 가 깨진다. bundle 경로에선 tree-shaker
    /// 가 cross-module ref 보존을 이미 보장하고, 진짜 dead 인 module-level binding
    /// (sym.isExported()==false + intra-module ref==0 + pure init) 은 안전하게
    /// elide 가능. caller (emitter) 가 `shaker != null` 일 때만 true 세팅.
    allow_top_level_dead: bool = false,
    /// Top-level `var`s of a script are properties of the global object, which other scripts read.
    keep_script_globals: bool = false,
    /// An anonymous function or class takes its `.name` from the binding it
    /// initializes; inlining it into the read site leaves it unnamed. Only
    /// identifier mangling without keep-names already gives up `.name`.
    preserve_inferred_names: bool = true,

    /// statement 자리 삭제 가능성 판정(`purity.isRemovableAtStmtPos`) 에 필요한 부분만
    /// 추린 뷰. dead-store 제거 패스와 같은 술어를 공유하기 위한 어댑터 (#4514).
    pub fn stmtRemovalCtx(self: MinifyCtx) purity.StmtRemovalCtx {
        return .{
            .symbol_ids = self.symbol_ids,
            .symbols = self.symbols,
            .scopes = self.scopes,
            .unresolved_globals = self.unresolved_globals,
        };
    }

    /// semantic 없이 호출할 때 사용. dead store pass 는 skip 된다.
    pub const empty: MinifyCtx = .{
        .symbols = &.{},
        .symbol_ids = &.{},
        .scopes = &.{},
        .unresolved_globals = null,
    };

    /// `module.semantic` + 호출 사이트의 `symbol_ids` 로 ctx 를 생성. transformer 진행 중에는
    /// transformer.symbol_ids 를, 정착된 분석 산출물을 다룰 때는 sem.symbol_ids 를 넘긴다.
    pub fn fromSemantic(
        sem: anytype,
        symbol_ids: []const ?u32,
        allow_top_level_inline: bool,
    ) MinifyCtx {
        return .{
            .symbols = sem.symbols.items,
            .symbol_ids = symbol_ids,
            .scopes = sem.scopes,
            .unresolved_globals = &sem.unresolved_references,
            .references = sem.references,
            .allow_top_level_inline = allow_top_level_inline,
        };
    }

    /// semantic 정보 3축 (symbols / symbol_ids / scopes) 이 모두 채워졌는지 확인.
    /// scopes 누락 시 eval / with 가드가 silent 통과되어 직접 eval 스코프 안의 변수가
    /// 잘못 제거될 수 있으므로, 세 필드 모두 요구하는 all-or-nothing 계약.
    pub inline fn hasSemantic(self: MinifyCtx) bool {
        return self.symbols.len > 0 and self.symbol_ids.len > 0 and self.scopes.len > 0;
    }

    /// 심볼 id 의 effective reference_count (ref_deltas 적용).
    /// The read at `node` is gone. Each one counts once, also when an outer fold drops it again.
    fn takeRead(self: MinifyCtx, node: u32, sid: u32) void {
        if (sid >= self.ref_deltas.len or self.effectiveRefCount(sid) == 0) return;
        if (self.taken_reads) |taken| {
            if (node >= taken.capacity()) taken.resize(node + 1, false) catch return;
            if (taken.isSet(node)) return;
            taken.set(node);
        }
        self.ref_deltas[sid] += 1;
    }

    inline fn effectiveRefCount(self: MinifyCtx, sid: u32) u32 {
        const base = self.symbols[sid].reference_count;
        if (sid >= self.ref_deltas.len) return base;
        const delta = self.ref_deltas[sid];
        return if (delta >= base) 0 else base - delta;
    }
};

/// 따옴표를 포함한 문자열 리터럴을 string_table에 추가한다.
fn makeQuotedString(ast: *Ast, text: []const u8) ?Span {
    var buf: [256]u8 = undefined;
    if (text.len + 2 > buf.len) return null;
    buf[0] = '"';
    @memcpy(buf[1 .. 1 + text.len], text);
    buf[1 + text.len] = '"';
    return ast.addString(buf[0 .. text.len + 2]) catch null;
}

/// `(expr)` 래핑을 재귀적으로 벗겨 실제 노드를 반환.
/// parenthesized_expression는 semantic상 투명이므로 타입 판별/치환 전에 unwrap.
fn unwrapParens(ast: *const Ast, node: Node) Node {
    var cur = node;
    while (cur.tag == .parenthesized_expression) {
        const inner_ni: u32 = @backingInt(cur.data.unary.operand);
        if (inner_ni >= ast.nodes.items.len) break;
        cur = ast.nodes.items[inner_ni];
    }
    return cur;
}

/// 노드가 boolean primitive를 반환함이 정적으로 보장되는지 판별.
/// `!!x → x` / `x === true → x` 류 축약에서 operand 타입 가드로 사용한다.
/// 증명 못 하면 false — 축약을 거부해 semantic 보존 (#1577).
///
/// 참고:
///   - oxc: peephole/minimize_not_expression.rs — `value_type().is_boolean()`
///   - esbuild: js_ast_helpers.go — `KnownPrimitiveType() == PrimitiveBoolean`
///   - swc: compress/optimize/ops.rs — `get_type() == Known(Type::Bool)`
fn isGuaranteedBoolean(ast: *const Ast, node: Node) bool {
    const inner = unwrapParens(ast, node);
    return switch (inner.tag) {
        .boolean_literal => true,
        .unary_expression => blk: {
            const e = inner.data.extra;
            if (e + 1 >= ast.extra_data.items.len) break :blk false;
            const op: Kind = @fromBackingInt(@intCast(@as(u8, @truncate(ast.extra_data.items[e + 1]))));
            break :blk switch (op) {
                .bang, .kw_delete => true,
                else => false,
            };
        },
        .binary_expression => blk: {
            const op: Kind = @fromBackingInt(@intCast(inner.data.binary.flags));
            break :blk switch (op) {
                .eq3, .neq2, .eq2, .neq, .l_angle, .r_angle, .lt_eq, .gt_eq, .kw_in, .kw_instanceof => true,
                else => false,
            };
        },
        else => false,
    };
}

/// fixed-point loop 반복 상한. oxc `PeepholeOptimizations::run_in_loop` 와 동일 값.
/// pathological AST 에서 무한 교환 (e.g. A↔B) 을 방지.
const max_fixpoint_iterations: u32 = 5;

/// 전체 노드 치환 + fixed-point 신호. fold / simplify 사이트가 반복적으로 쓰는 패턴.
inline fn replaceNode(ast: *Ast, idx: u32, new_node: Node, changed: *bool) void {
    ast.nodes.items[idx] = new_node;
    changed.* = true;
}

/// Replace an AST slot with a child node and move the child's semantic identity
/// to the surviving NodeIndex. Identifier names are resolved by NodeIndex during
/// code generation, so copying only the Node payload can leave a stale source name.
pub inline fn replaceNodeFromChild(
    ast: *Ast,
    ctx: MinifyCtx,
    idx: u32,
    child_idx: u32,
    new_node: Node,
    changed: *bool,
) void {
    if (ctx.semantic_journal) |journal| journal.recordCopy(ast, child_idx, idx, ctx.symbol_ids);
    replaceNode(ast, idx, new_node, changed);
    if (ctx.symbol_ids_mut) |symbol_ids| {
        if (idx < symbol_ids.len and child_idx < symbol_ids.len) {
            symbol_ids[idx] = symbol_ids[child_idx];
        }
    }
}

/// Conditional/logical evaluation returns a value, even when its selected
/// child is a Reference or an anonymous definition. Keep that semantic edge
/// in the AST so later codegen cannot turn it into this-binding/direct eval,
/// delete/typeof Reference handling, or a new NamedEvaluation context.
fn replaceValueFromChild(ast: *Ast, ctx: MinifyCtx, idx: u32, child: u32, changed: *bool) bool {
    const selected = ast.nodes.items[child];
    switch (selected.tag) {
        .numeric_literal, .string_literal, .boolean_literal, .null_literal, .bigint_literal => {
            replaceNodeFromChild(ast, ctx, idx, child, selected, changed);
            return true;
        },
        else => {},
    }
    // Prepare all allocations before changing the selected source slot or its
    // reference counts. The child keeps its actual NodeIndex and identity.
    const zero_span = numeric.formatNumber(ast, 0) orelse return false;
    const zero = ast.addNode(.{ .tag = .numeric_literal, .span = zero_span, .data = .{ .none = 0 } }) catch return false;
    const list = ast.addNodeList(&.{ zero, @as(NodeIndex, @fromBackingInt(child)) }) catch return false;
    replaceNode(ast, idx, .{ .tag = .sequence_expression, .span = ast.nodes.items[idx].span, .data = .{ .list = list } }, changed);
    return true;
}

inline fn sourceSpanStart(node: Node) u32 {
    return node.span.start & ~ast_mod.Ast.STRING_TABLE_BIT;
}

/// AST minify 패스를 실행한다. ast를 in-place 수정.
/// `ctx` 에 semantic 정보가 있으면 dead store (unused declaration) 제거도 함께 수행.
///
/// **Fixed-point loop** (#1650): constant fold → simplify → dead store 가 서로의 제거
/// 기회를 만들기 때문에 (`let y = 1 + 2; let x = y;` → 1 iter: fold + x dead, y.ref 감산
/// → 2 iter: y dead), `runOnce` 를 변경 없을 때까지 반복한다.
///
/// `root` 가 .none 이 아니면 root 에서 도달 가능한 노드만 dead-store 제거 대상으로 삼는다.
/// transformer 가 `visitNode` 에서 매번 새 노드를 만들어 원본을 `ast.nodes` 에 orphan 으로
/// 남기는데, orphan 의 init 을 제거하면서 `decrementRefsInExpr` 가 살아있는 심볼의
/// `reference_count` 를 중복 감산해 live 선언까지 잘못 제거되는 문제를 막는다 (#번개 실측).
///
/// `scratch` 는 skip/live bitset 과 BFS 큐 전용 임시 allocator. 호출 종료 시 해제되는
/// ephemeral arena 를 권장한다 (예: bundler 의 emit_arena). `ast.allocator` (parse_arena)
/// 를 넘기면 watch 모드 rebuild 마다 버퍼가 모듈 수명 동안 누적되므로 피할 것.
pub fn minify(ast: *Ast, ctx_in: MinifyCtx, scratch: std.mem.Allocator, root: NodeIndex) void {
    var ctx = ctx_in;
    // per-emit ref delta 배열: dead-store 가 `symbols.reference_count` 를 직접
    // 감산하던 경로를 대체. semantic 이 `PersistentModuleStore` 에 캐시되어 rebuild
    // 마다 누적 감산되던 live 선언 오제거 (#번개 실측: react-devtools-core 의
    // `operatorResMap` 이 2회차 rebuild 에서 사라짐) 를 방지한다. 호출자가
    // 이미 ref_deltas 를 제공하면 재사용.
    var owned_deltas: ?[]u32 = null;
    defer if (owned_deltas) |d| scratch.free(d);
    if (ctx.hasSemantic() and ctx.ref_deltas.len == 0) {
        if (scratch.alloc(u32, ctx.symbols.len)) |buf| {
            @memset(buf, 0);
            owned_deltas = buf;
            ctx.ref_deltas = buf;
        } else |_| {
            // OOM — ref_deltas 없이 진행 (기존 동작: ctx.symbols 바로 읽음).
            // symbols 는 const slice 이므로 여기서 쓸 수 없어 decrement 는 noop 된다.
        }
    }

    // for-loop binding 은 fold passes 가 새로 만들지 않아 iter-invariant — 미리 1회만 수집.
    // (죽은 분기 대신 남기는 `var x;` 는 새 노드지만 loop header 가 아니다.)
    var skip_for_binding: ?std.DynamicBitSet = null;
    defer if (skip_for_binding) |*b| b.deinit();
    if (ctx.hasSemantic()) {
        skip_for_binding = std.DynamicBitSet.initEmpty(scratch, ast.nodes.items.len) catch null;
    }

    // Value-sensitive roots include conditional/logical slots that folding
    // will turn into sequences later in this pass. Collect once up front.
    var protected_sequences: ?std.DynamicBitSet = std.DynamicBitSet.initEmpty(scratch, ast.nodes.items.len) catch null;
    defer if (protected_sequences) |*b| b.deinit();
    if (protected_sequences) |*b| {
        markProtectedSites(ast, b, if (skip_for_binding) |*skip| skip else null);
    } else if (skip_for_binding) |*skip| markForLoopBindings(ast, skip);

    // live reachable set + BFS 큐: iter 간 재사용하여 watch 모드 누적 할당 회피.
    // fold pass 들이 var_declaration 을 새로 만들지 않고 paren/empty_statement 만 추가하므로
    // dead-store 탐지 대상은 기존 노드 인덱스로 충분하지만, ast.nodes.items.len 이 커지면
    // 리사이즈가 필요하므로 매 iter 재확인한다.
    var live_nodes: ?LiveNodes = null;
    defer if (live_nodes) |*live| live.deinit(scratch);
    if (ctx.hasSemantic() and !root.isNone()) {
        // Publish only a complete value. The deferred cleanup reads the
        // optional even when the bitset allocation fails.
        const set = std.DynamicBitSet.initEmpty(scratch, ast.nodes.items.len) catch return;
        live_nodes = .{ .set = set };
    }
    var taken_reads: ?std.DynamicBitSet = if (ctx.hasSemantic()) std.DynamicBitSet.initEmpty(scratch, ast.nodes.items.len) catch null else null;
    defer if (taken_reads) |*set| set.deinit();
    if (taken_reads) |*set| ctx.taken_reads = set;

    var i: u32 = 0;
    while (i < max_fixpoint_iterations) : (i += 1) {
        const skip_ptr: ?*const std.DynamicBitSet = if (skip_for_binding) |*b| b else null;
        const protected_ptr: ?*const std.DynamicBitSet = if (protected_sequences) |*b| b else null;
        const known = if (i == 0) ctx.reachable else null;
        const live_ptr: ?*LiveNodes = if (live_nodes) |*live| blk: {
            if (!live.current and !live.refresh(ast, root, known, scratch)) return;
            break :blk live;
        } else null;
        if (!runOnce(ast, ctx, skip_ptr, live_ptr, protected_ptr, root, scratch)) break;
    }
}

/// The nodes that the program still contains. A fold makes some of them unreachable.
const LiveNodes = struct {
    // Folding refreshes this before inlining. If the declaration passes
    // leave the tree as it is, the next iteration can use the same set.
    current: bool = false,
    set: std.DynamicBitSet,
    queue: std.ArrayList(NodeIndex) = .empty,

    fn refresh(self: *LiveNodes, ast: *const Ast, root: NodeIndex, known: ?*const ast_walk.NodeMap(void), scratch: std.mem.Allocator) bool {
        self.current = false;
        if (self.set.capacity() < ast.nodes.items.len) {
            self.set.resize(ast.nodes.items.len, false) catch return false;
        }
        clearBitSet(&self.set);
        if (known) |nodes| if (nodes.present.bit_length == self.set.capacity()) {
            self.set.unmanaged.setUnion(nodes.present);
            self.current = true;
            return true;
        };
        if (root.isNone()) return false;
        ast_walk.markReachable(scratch, ast, root, &self.set.unmanaged, &self.queue) catch return false;
        self.current = true;
        return true;
    }

    fn deinit(self: *LiveNodes, scratch: std.mem.Allocator) void {
        self.set.deinit();
        self.queue.deinit(scratch);
    }
};

fn clearBitSet(b: *std.DynamicBitSet) void {
    const len = b.capacity();
    if (len > 0) b.setRangeValue(.{ .start = 0, .end = len }, false);
}

// Keep the read-only check and the mutating pass on the same dispatch table.
// A new rewrite must also say whether the prepass can prove it is inert.
const Rewrite = enum {
    none,
    binary_expression,
    logical_expression,
    unary_expression,
    call_expression,
    conditional_expression,
    if_statement,
    while_statement,
    statements,
    sequence_expression,
    expression_statement,
    function_expression,
    trailing_return,
};

inline fn rewriteFor(tag: Node.Tag) Rewrite {
    return switch (tag) {
        .binary_expression => .binary_expression,
        .logical_expression => .logical_expression,
        .unary_expression => .unary_expression,
        .call_expression => .call_expression,
        .conditional_expression => .conditional_expression,
        .if_statement => .if_statement,
        .while_statement => .while_statement,
        .block_statement, .function_body, .switch_case => .statements,
        .sequence_expression => .sequence_expression,
        .expression_statement => .expression_statement,
        .function_expression => .function_expression,
        .function_declaration, .function, .arrow_function_expression, .method_definition => .trailing_return,
        else => .none,
    };
}

// Match dead-store removal, single-use inlining, and top-level constant
// propagation. The outer scan still checks every initializer for folds.
fn declarationsNeedNoRewrite(ast: *const Ast, node: Node, ctx: MinifyCtx) bool {
    const e = node.data.extra;
    if (!ast.hasExtra(e, 2)) return false;
    const first = ast.readExtra(e, 1);
    const count = ast.readExtra(e, 2);
    if (first > ast.extra_data.items.len or count > ast.extra_data.items.len - first) return false;
    for (ast.extra_data.items[first..][0..count]) |index| {
        if (index >= ast.nodes.items.len) return false;
        const decl = ast.nodes.items[index];
        if (decl.tag != .variable_declarator or !ast.hasExtra(decl.data.extra, 2)) return false;
        const raw = ast.readExtra(decl.data.extra, 0);
        if (raw >= ast.nodes.items.len or ast.nodes.items[raw].tag != .binding_identifier or raw >= ctx.symbol_ids.len) return false;
        const sid = ctx.symbol_ids[raw] orelse return false;
        if (sid >= ctx.symbols.len) return false;
        const sym = ctx.symbols[sid];
        if (sym.isExported() or sym.write_count != 0) continue;

        const reads = ctx.effectiveRefCount(sid);
        if (reads == 0) return false;
        const init_raw = ast.readExtra(decl.data.extra, 2);
        if (init_raw >= ast.nodes.items.len) return false;
        const init: NodeIndex = @fromBackingInt(@intCast(init_raw));
        // Primitive constants at module scope can be propagated to many uses.
        if (@backingInt(sym.scope_id) == 0 and isPrimitiveConstantExpr(ast, init)) return false;
        if (reads > 1) continue;

        // A single read is eligible for inlining only with a pure initializer.
        switch (ast.nodes.items[init_raw].tag) {
            .call_expression, .new_expression => if (purity.isExprPure(ast, init, ctx.unresolved_globals)) return false,
            else => return false,
        }
    }
    return true;
}

// foldBinary needs two literals of the same kind, a boolean comparison,
// or a typeof comparison against a string. Every operand is checked by the
// outer scan too, so a fold in a child still sends the whole tree to minify.
fn binaryMayFold(ast: *const Ast, node: Node) bool {
    const lhs = @backingInt(node.data.binary.left);
    const rhs = @backingInt(node.data.binary.right);
    if (lhs >= ast.nodes.items.len or rhs >= ast.nodes.items.len) return true;
    const left = ast.nodes.items[lhs].tag;
    const right = ast.nodes.items[rhs].tag;
    if (left == .boolean_literal or right == .boolean_literal) return true;
    if (left == .unary_expression and right == .string_literal) return true;
    return left == right and (left == .numeric_literal or left == .string_literal or left == .null_literal);
}

// All branch folds require a known truth value. Keep parentheses on the
// full path to avoid descending into a subtree here. The outer scan still
// checks every child that could turn a runtime condition into a literal.
fn conditionMayFold(ast: *const Ast, ctx: MinifyCtx, idx: NodeIndex) bool {
    if (idx.isNone() or @backingInt(idx) >= ast.nodes.items.len) return true;
    return switch (ast.getNode(idx).tag) {
        .identifier_reference => evalTruthiness(ast, ctx, idx) != null,
        .call_expression, .static_member_expression, .computed_member_expression, .binary_expression, .logical_expression, .conditional_expression => false,
        else => true,
    };
}

/// A graph prepass can omit the rollback copy and journal only when the
/// journal would also accept the existing reference anchors.
pub fn canSkipPrepassMinify(ast: *const Ast, ctx: MinifyCtx) bool {
    return hasNoRewrites(ast, ctx) and
        SemanticJournal.hasDistinctAnchors(ctx.references, ast.nodes.items.len, ctx.symbol_ids.len);
}

/// Inspect the output tree itself. Linking can change the input to folding
/// even when the earlier graph pass had nothing to do. Keep the normal pass
/// for callers collecting dead-store observations or carrying prior edits.
pub fn minifyForOutput(ast: *Ast, ctx: MinifyCtx, scratch: std.mem.Allocator, root: NodeIndex) void {
    if (ctx.dead_toplevel_audit == null and ctx.semantic_journal == null and
        ctx.ref_deltas.len == 0 and hasNoRewrites(ast, ctx)) return;
    minify(ast, ctx, scratch, root);
}

fn hasNoRewrites(ast: *const Ast, ctx: MinifyCtx) bool {
    for (ast.nodes.items, 0..) |node, index| switch (rewriteFor(node.tag)) {
        .none => switch (node.tag) {
            .variable_declaration => if (!declarationsNeedNoRewrite(ast, node, ctx)) return false,
            .return_statement => if (node.data.unary.operand.isNone()) return false,
            else => {},
        },
        // The return_statement check above covers all bodies.
        .trailing_return => {},
        .statements => if (@import("minify/unreachable_statements.zig").hasUnreachableTail(ast, node)) return false,
        .conditional_expression, .if_statement => if (conditionMayFold(ast, ctx, node.data.ternary.a)) return false,
        .while_statement => if (conditionMayFold(ast, ctx, node.data.binary.left)) return false,
        .logical_expression => {
            const left = node.data.binary.left;
            if (conditionMayFold(ast, ctx, left)) return false;
            // foldNullishCheck can also combine two comparisons without
            // knowing either one's value.
            if (ast.getNode(left).tag == .binary_expression) return false;
        },
        .binary_expression => if (binaryMayFold(ast, node)) return false,
        .call_expression => {
            if (!ast.hasExtra(node.data.extra, 3)) return false;
            const callee = ast.readExtra(node.data.extra, 0);
            if (callee >= ast.nodes.items.len) return false;
            const target = ast.nodes.items[callee];
            if (target.tag == .identifier_reference) continue;
            // A direct member call cannot be an arrow IIFE. foldCall only
            // rewrites methods whose receiver is itself a string literal.
            const receiver = staticMemberObject(ast, target) orelse return false;
            if (receiver.tag == .string_literal) return false;
        },
        .sequence_expression => {
            // Parsing (a, b) => ... can leave a comma expression outside
            // the live tree. runOnce ignores it when it has an exact walk.
            const live = ctx.reachable orelse return false;
            if (!ctx.hasSemantic() or live.present.bit_length != ast.nodes.items.len or live.present.isSet(index)) return false;
        },
        .unary_expression, .expression_statement, .function_expression => return false,
    };
    return true;
}

/// minify 1 iteration. 변경이 있었으면 true 반환 (fixed-point 종료 판정용).
/// `changed` 는 보수적 true 허용 — 실제 mutation 없이 true 설정해도 최악 1 iter 더 돌고 끝.
///
/// **Index-based loop**: rewrite 중 `ast.nodes.append` (e.g. paren 노드 생성) 로
/// items slice 가 재할당되어도 안전 — 매 iter `ast.nodes.items[i]` 재슬라이스.
/// 새로 append 된 노드는 `items.len` 증가로 자동 순회됨.
fn runOnce(
    ast: *Ast,
    ctx: MinifyCtx,
    skip_for_binding: ?*const std.DynamicBitSet,
    live: ?*LiveNodes,
    protected_sequences: ?*const std.DynamicBitSet,
    root: NodeIndex,
    scratch: std.mem.Allocator,
) bool {
    var changed = false;
    const live_nodes: ?*const std.DynamicBitSet = if (live) |known| &known.set else null;
    var hoisted: hoisted_vars.HoistedVars = .{ .scratch = scratch, .root = root };
    defer hoisted.deinit();
    var has_declarations = false;
    var i: u32 = 0;
    while (i < ast.nodes.items.len) : (i += 1) {
        // The top-level constant pass examines detached declarations too.
        const node = ast.nodes.items[i];
        if (node.tag == .variable_declaration) has_declarations = true;
        if (!isLiveMinifyNode(live_nodes, i)) continue;
        switch (rewriteFor(node.tag)) {
            .binary_expression => foldBinary(ast, scratch, i, node, &changed),
            .logical_expression => {
                if (!foldNullishCheck(ast, ctx, i, node, &changed))
                    foldLogical(ast, ctx, i, node, &changed);
            },
            .unary_expression => foldUnary(ast, ctx, i, node, &changed),
            .call_expression => foldCall(ast, ctx, i, node, &changed),
            .conditional_expression => foldConditional(ast, ctx, i, node, &changed),
            .if_statement => foldIf(ast, ctx, i, node, &hoisted, &changed),
            .while_statement => foldWhile(ast, ctx, i, node, &hoisted, &changed),
            .statements => @import("minify/unreachable_statements.zig").drop(ast, ctx, i, &hoisted, &changed),
            .sequence_expression => {
                // bitset alloc 실패 시 보수적으로 모든 sequence 를 protected 로 — `(0,eval)()` 같은
                // callee 자리 sequence 를 잘못 unwrap 해서 indirect→direct eval 로 의미 바꾸느니
                // simplification 을 통째로 건너뛴다.
                const is_protected = if (protected_sequences) |set| i < set.capacity() and set.isSet(i) else true;
                if (!is_protected) unused_expr.simplifySequence(ast, ctx, i, node, &changed);
            },
            // PR1.5 (a): unused expression statement 축약 — semantic 정보 있을 때만
            // (symbol_ids 가 없으면 identifier local binding 판정 불가)
            .expression_statement => if (ctx.hasSemantic()) unused_expr.simplifyUnusedExprStmt(ast, ctx, i, node, &changed),
            // function expression 의 name 이 self-reference 안 쓰면 elide. function expression
            // 의 name binding 은 *그 함수 body 안에서만* visible (spec) — reference_count == 0
            // 이면 name 안전하게 anonymous. mobx 같은 ES5 class transpile 패턴 큰 영향.
            // debug/stack-trace 식별성을 깨므로 minify_syntax 일 때만 적용 (line 596/753 패턴).
            .function_expression => {
                if (ctx.hasSemantic() and ctx.allow_top_level_inline and !ctx.preserve_inferred_names) elideUnusedFnExprName(ast, ctx, i, node, &changed);
                if (ctx.allow_top_level_inline) elideTrailingEmptyReturn(ast, node, &changed);
            },
            // 함수 body 마지막 `return;` (no operand) → empty_statement. implicit return undefined
            // 와 동등. minify_whitespace 가 empty 자동 elide. arrow body 도 block 일 때만 적용
            // (concise body 는 expression — functionBodyBlock 가 block 만 반환해 자동 skip).
            .trailing_return => if (ctx.allow_top_level_inline) elideTrailingEmptyReturn(ast, node, &changed),
            .none => {},
        }
    }
    if (ctx.hasSemantic()) {
        // All three remaining passes start at declarations. A rewrite can
        // expose a declaration at an earlier index, so only skip a clean pass.
        if (!changed and !has_declarations) return false;
        // The reads in a branch that was dropped above must not count for what follows.
        if (changed) if (live) |known| if (!known.refresh(ast, root, null, scratch)) return true;
        // 순서 고정 (#1631): inlineSingleUse → inlineTopLevelPrimitiveConstants.
        // 뒤집으면 multi-use inline 이 ref_count 를 0 으로 떨궈 single-use declaration 이
        // 잔존 (e.g. `const kn="["; const out=\`<!--${kn}-->\`;` → `const e="["` 잔존).
        var sites: InlineSites = .{ .root = root };
        defer sites.deinit(scratch);
        var declarations_changed = false;
        inlineSingleUse(ast, ctx, skip_for_binding, live_nodes, &sites, &declarations_changed, scratch);
        inlineTopLevelPrimitiveConstants(ast, ctx, live_nodes, &sites, &declarations_changed, scratch);
        removeDeadStores(ast, ctx, skip_for_binding, live_nodes, &sites, &declarations_changed, scratch);
        if (declarations_changed) {
            if (live) |known| known.current = false;
            return true;
        }
    }
    return changed;
}

fn isLiveMinifyNode(live_nodes: ?*const std.DynamicBitSet, node_idx: u32) bool {
    const lives = live_nodes orelse return true;
    return node_idx < lives.capacity() and lives.isSet(node_idx);
}

fn markProtectedSites(ast: *const Ast, protected_sequences: *std.DynamicBitSet, skip: ?*std.DynamicBitSet) void {
    for (ast.nodes.items) |node| {
        if (skip) |bits| markForLoopBinding(ast, node, bits);
        // Unwrapping `(0, function(){})` at a binding/assignment RHS adds a
        // NamedEvaluation name which that source value never had.
        const named_value: NodeIndex = switch (node.tag) {
            .assignment_expression, .assignment_pattern, .assignment_target_with_default => switch (ast.getNode(node.data.binary.left).tag) {
                .identifier_reference, .assignment_target_identifier, .binding_identifier => node.data.binary.right,
                else => .none,
            },
            .variable_declarator => if (ast.getNode(ast.readExtraNode(node.data.extra, 0)).tag == .binding_identifier) ast.readExtraNode(node.data.extra, 2) else .none,
            .formal_parameter => ast.readExtraNode(node.data.extra, 2),
            // Shorthand defaults and values named after their key.
            .object_property, .binding_property, .assignment_target_property_identifier => node.data.binary.right,
            .property_definition, .accessor_property => ast.readExtraNode(node.data.extra, ast_mod.PropertyExtra.init),
            .export_default_declaration => node.data.unary.operand,
            else => .none,
        };
        markAnonymousValueSequence(ast, named_value, protected_sequences);
        if (node.tag == .unary_expression and ast.hasExtra(node.data.extra, 1)) {
            // UnaryExtra is [operand, operator_and_flags]; only the low byte
            // is Kind (the remaining bits are the registered UnaryFlags).
            const op: Kind = @fromBackingInt(@as(u8, @truncate(ast.readExtra(node.data.extra, 1))));
            if (op == .kw_delete or op == .kw_typeof) markSequenceInCallee(ast, ast.readExtraNode(node.data.extra, 0), protected_sequences);
        }
        // tagged template 의 tag 도 callee 자리다(extra[0]) — `` (0, o.tag)`x` `` 의 sequence 를
        // 풀면 tag 가 this=o 로 호출된다(`` o.tag`x` ``). #4500 의 파서 수정으로 tagged template 이
        // new 의 callee 로도 들어오면서(`` new (0, o.tag)`x`() ``) 같은 경로가 새로 열렸다.
        if (node.tag != .call_expression and node.tag != .new_expression and
            node.tag != .tagged_template_expression) continue;
        markSequenceInCallee(ast, @fromBackingInt(@intCast(ast.readExtra(node.data.extra, 0))), protected_sequences);
    }
}

fn markAnonymousValueSequence(ast: *const Ast, idx: NodeIndex, protected: *std.DynamicBitSet) void {
    if (idx.isNone() or @backingInt(idx) >= ast.nodes.items.len) return;
    const node = ast.getNode(idx);
    if (node.tag == .parenthesized_expression) return markAnonymousValueSequence(ast, node.data.unary.operand, protected);
    if (node.tag == .conditional_expression or node.tag == .logical_expression) {
        if (@backingInt(idx) < protected.capacity()) protected.set(@backingInt(idx));
        return;
    }
    if (node.tag != .sequence_expression or node.data.list.len == 0) return;
    const last: NodeIndex = @fromBackingInt(ast.extra_data.items[node.data.list.start + node.data.list.len - 1]);
    if (ast.isAnonymousFunctionDefinition(last) and @backingInt(idx) < protected.capacity()) protected.set(@backingInt(idx));
}

fn markSequenceInCallee(ast: *const Ast, idx: NodeIndex, protected_sequences: *std.DynamicBitSet) void {
    if (idx.isNone()) return;
    const ni = @backingInt(idx);
    if (ni >= ast.nodes.items.len or ni >= protected_sequences.capacity()) return;
    const node = ast.nodes.items[ni];
    switch (node.tag) {
        .sequence_expression, .conditional_expression, .logical_expression => protected_sequences.set(ni),
        .parenthesized_expression => markSequenceInCallee(ast, node.data.unary.operand, protected_sequences),
        else => {},
    }
}

// ================================================================
// Dead Store Elimination — Unused Declaration (#1644 PR1)
// ================================================================
//
// 제거 조건 (모두 만족):
//   - `var` / `let` / `const` 의 `binding_identifier` declarator (여러 개면 죽은 것만 뺀다)
//   - symbol 의 `scope_id != 0` (함수/블록 local 만) — top-level 은 tree-shaker 영역
//   - `reference_count == 0` and `write_count == 0`
//   - `is_exported` / `is_default_export` 둘 다 false
//   - source-authored init 이 없거나 `purity.isExprPure` 가 true
//
// 제외:
//   - top-level (module scope) 선언     — tree-shaker 가 커버, 중복 제거는 fixture 회귀
//   - `using` / `await using`           — `[Symbol.dispose]` 호출이 side-effect
//   - destructuring / non-identifier    — pattern 은 간접 getter 호출 가능
//   - synthetic no-init temp 선언       — transformer 가 나중에 만든 assignment ref 는
//                                        원본 semantic refcount 와 어긋날 수 있음
//   - init 이 불순                      — "강등" (→ expression_statement) 은 PR1.5
//
// 제거 시 init expression 내 모든 identifier_reference 의 `reference_count` 를
// 감산해 semantic scalar 와의 정합성을 유지한다 — fixed-point loop 의 다음 iter 가
// 연쇄 dead 탐지를 위해 정확한 ref_count 를 필요로 한다.

/// `skip_for_binding` 은 `minify` 가 1회 수집해 모든 iter 에 공유 — fold passes 가
/// for-loop 을 새로 만들지 않아 재계산 불필요. null 이면 (OOM) 보수적으로 전부 skip.
///
/// `live_nodes` 가 주어지면 root 에서 도달 가능한 var_declaration 만 처리한다.
/// orphan (transformer 가 visit 중 복제하고 root 에서 연결 안 한 원본) 을 건드리면
/// `decrementRefsInExpr` 가 공유 symbol table 의 refcount 를 중복 감산해 live 선언이
/// 잘못 dead 판정된다.
fn removeDeadStores(ast: *Ast, ctx: MinifyCtx, skip_for_binding: ?*const std.DynamicBitSet, live_nodes: ?*const std.DynamicBitSet, sites: *const InlineSites, changed: *bool, scratch: std.mem.Allocator) void {
    const skip = skip_for_binding orelse return;

    // inline 패스가 rewrite 하지 않는 shorthand object property key(=value) 위치에
    // 라이브 ref 를 가진 symbol 집합 (#3559). 이 symbol 들은 effectiveRefCount 가 0 으로
    // 보여도 — ref_deltas 누적과 base count 불일치로 — 실제로는 emit 되는 ref 가 살아
    // 있으므로 dead 제거에서 보호한다. 패스당 1회 O(n) 선계산 (per-decl O(n²) 회피).
    var fallback: ?std.DynamicBitSet = null;
    defer if (fallback) |*bits| bits.deinit();
    const shorthand_ref_syms = if (sites.shorthand) |*bits| bits else blk: {
        fallback = std.DynamicBitSet.initEmpty(scratch, ctx.symbols.len) catch return;
        for (ast.nodes.items) |node| markShorthandSymbol(ast, node, ctx, live_nodes, &fallback.?);
        break :blk &fallback.?;
    };

    var catch_names: std.StringHashMapUnmanaged(void) = .empty;
    defer catch_names.deinit(scratch);
    for (ctx.symbols) |*sym| {
        if (sym.kind == .catch_binding) catch_names.put(scratch, declaredName(ast, sym), {}) catch return;
    }

    var declarations = sites.variables(ast);
    while (declarations.next()) |raw| {
        if (raw < skip.capacity() and skip.isSet(raw)) continue;
        if (!isLiveMinifyNode(live_nodes, raw)) continue;
        removeDeadDeclarators(ast, ctx, raw, ast.nodes.items[raw], changed, shorthand_ref_syms, &catch_names, scratch) catch return;
    }
}

fn markShorthandSymbol(ast: *const Ast, node: Node, ctx: MinifyCtx, live_nodes: ?*const std.DynamicBitSet, bits: *std.DynamicBitSet) void {
    if (node.tag != .object_property or !node.data.binary.right.isNone()) return;
    const key = @backingInt(node.data.binary.left);
    if (key >= ast.nodes.items.len or key >= ctx.symbol_ids.len) return;
    if (ast.nodes.items[key].tag != .identifier_reference or !isLiveMinifyNode(live_nodes, key)) return;
    const sid = ctx.symbol_ids[key] orelse return;
    if (sid < bits.capacity()) bits.set(sid);
}

fn declaredName(ast: *const Ast, sym: *const symbol_mod.Symbol) []const u8 {
    return if (sym.synthetic_name.len != 0) sym.synthetic_name else ast.getText(sym.name);
}

/// for-loop (for / for-in / for-of / for-await-of) 의 init/left 자리에 있는
/// variable_declaration 노드 인덱스를 bitset 에 set. 해당 binding 은 body 에서
/// 사용되지 않더라도 구문상 필수이므로 dead store 제거 대상이 아니다.
fn markForLoopBindings(ast: *const Ast, skip: *std.DynamicBitSet) void {
    for (ast.nodes.items) |node| markForLoopBinding(ast, node, skip);
}

fn markForLoopBinding(ast: *const Ast, node: Node, skip: *std.DynamicBitSet) void {
    switch (node.tag) {
        .for_statement => {
            // extra = [init, test, update, body] — init 이 자식 0
            const ei = node.data.extra;
            if (ei >= ast.extra_data.items.len) return;
            const raw = ast.extra_data.items[ei];
            if (raw < ast.nodes.items.len and
                ast.nodes.items[raw].tag == .variable_declaration)
            {
                skip.set(raw);
            }
        },
        .for_in_statement, .for_of_statement, .for_await_of_statement => {
            // ternary: a = LHS (variable_declaration 또는 assignment target)
            const raw = @backingInt(node.data.ternary.a);
            if (raw < ast.nodes.items.len and
                ast.nodes.items[raw].tag == .variable_declaration)
            {
                skip.set(raw);
            }
        },
        else => {},
    }
}

fn removeDeadDeclarators(ast: *Ast, ctx: MinifyCtx, node_idx: u32, node: Node, changed: *bool, shorthand_ref_syms: *const std.DynamicBitSet, catch_names: *const std.StringHashMapUnmanaged(void), scratch: std.mem.Allocator) std.mem.Allocator.Error!void {
    const kind = ast.variableDeclarationKind(node);
    // `using` / `await using`: Symbol.dispose 호출 side-effect → 보존
    if (kind.isUsing()) return;

    const extra = node.data.extra;
    if (extra + 2 >= ast.extra_data.items.len) return;
    const list_start = ast.extra_data.items[extra + 1];
    const list_len = ast.extra_data.items[extra + 2];
    if (list_start > ast.extra_data.items.len or list_len > ast.extra_data.items.len - list_start) return;

    var kept: std.ArrayList(NodeIndex) = .empty;
    defer kept.deinit(scratch);
    // 목록을 다 만들 수 있을 때만 참조 수를 줄인다.
    if (list_len > 1) try kept.ensureTotalCapacity(scratch, list_len);
    try ast.extra_data.ensureUnusedCapacity(ast.allocator, list_len);
    for (0..list_len) |at| {
        const declarator = ast.extra_data.items[list_start + at];
        if (removeDeadDeclarator(ast, ctx, node, kind, declarator, shorthand_ref_syms, catch_names)) continue;
        if (list_len == 1) return;
        kept.appendAssumeCapacity(@fromBackingInt(declarator));
    }
    if (kept.items.len == list_len) return;
    if (kept.items.len != 0) {
        const shorter = try ast.addNodeList(kept.items);
        ast.extra_data.items[extra + 1] = shorter.start;
        ast.extra_data.items[extra + 2] = shorter.len;
        changed.* = true;
        return;
    }
    // variable_declaration 전체를 empty_statement 로 교체
    replaceNode(ast, node_idx, .{
        .tag = .empty_statement,
        .span = node.span,
        .data = .{ .none = 0 },
    }, changed);
}

/// 죽은 declarator 면 초기값의 참조를 세지 않게 하고 true. 목록에서 빼는 일은 호출자가 한다.
fn removeDeadDeclarator(ast: *Ast, ctx: MinifyCtx, node: Node, kind: ast_mod.VariableDeclarationKind, decl_raw: u32, shorthand_ref_syms: *const std.DynamicBitSet, catch_names: *const std.StringHashMapUnmanaged(void)) bool {
    if (decl_raw >= ast.nodes.items.len) return false;
    const decl = ast.nodes.items[decl_raw];
    if (decl.tag != .variable_declarator) return false;

    // variable_declarator: extra = [name, type_ann, init]
    const de = decl.data.extra;
    if (de + 2 >= ast.extra_data.items.len) return false;
    const name_raw = ast.extra_data.items[de];
    const init_raw = ast.extra_data.items[de + 2];

    if (name_raw >= ast.nodes.items.len) return false;
    const name_node = ast.nodes.items[name_raw];
    // 단일 binding_identifier 만 — destructuring/array/object pattern 제외
    if (name_node.tag != .binding_identifier) return false;

    const init_idx: NodeIndex = @fromBackingInt(@intCast(init_raw));
    // Transformer-generated temp declarations (`var _a;`) use interned string-table
    // spans and are paired with assignment reads that may be introduced after the
    // original semantic pass. Dropping the declaration can turn valid downlevel
    // output into `_a = ...` ReferenceError in strict-mode wrappers.
    if (init_idx.isNone() and (name_node.data.string_ref.start & Ast.STRING_TABLE_BIT) != 0) return false;

    // symbol_ids[name_node_idx] → symbol index
    if (name_raw >= ctx.symbol_ids.len) return false;
    const sym_id = ctx.symbol_ids[name_raw] orelse return false;
    if (sym_id >= ctx.symbols.len) return false;
    const sym = ctx.symbols[sym_id];

    // top-level (module scope=0) 의 dead store 는 기본 보수 보호.
    // - transpile 단독 경로: cross-module ref 정보가 없어 외부 host 의 `import {x} from
    //   "./mod"` 가 깨질 수 있다 → 그대로 보존.
    // - bundle 경로 (`ctx.allow_top_level_dead == true`, emitter 가 tree-shaker active 일
    //   때 세팅): tree-shaker 가 cross-module ref 보존을 이미 보장한다. 같은 binding 이
    //   외부에서 쓰이면 `is_exported=true` 가드로 보호되고, 아니면 진짜 dead → elide 안전.
    //   N RFC (#3267) 의 mobx 4KB cascade-dead 회수 경로.
    const scope_idx = @backingInt(sym.scope_id);
    if (scope_idx == 0 and !ctx.allow_top_level_dead) {
        // audit: 다른 가드 (eval/with/exported/ref/purity) 통과한 candidate 의 size 추적.
        // bundle 모드 (allow_top_level_dead) 에선 진짜 elide 로 가니 여기 안 옴.
        if (ctx.dead_toplevel_audit) |audit| {
            tryAuditDeadToplevel(audit, ast, ctx, sym_id, sym, node, init_idx);
        }
        return false;
    }

    // eval / with 스코프 안의 선언은 동적 lookup 대상이 될 수 있다. mangler 와 동일 보호
    // (Scope.blocksMangling — subtree_has_direct_eval / subtree_has_with).
    if (scope_idx < ctx.scopes.len and ctx.scopes[scope_idx].blocksMangling()) return false;

    // exported binding 보호 — transpile 단독 경로는 tree-shaker 가 없어 직접 지키는 외엔 없다
    if (sym.isExported()) return false;

    // reference 가 있거나 다른 곳에서 쓰이면 dead 아님.
    // ref_deltas 가 이번 emit 에서 감산된 양을 반영.
    if (ctx.effectiveRefCount(sym_id) != 0 or sym.write_count != 0) return false;

    if (blocksFunctionHoisting(ast, ctx, sym)) return false;

    // `function f(x) { var x = 2; return arguments[0] }`: 매개변수를 다시 선언한 초기값은
    // `arguments` 로 읽힌다.
    if (sym.kind == .parameter and !init_idx.isNone()) return false;
    // `catch (e) { var e = 2; f(e) }`: 선언은 함수에 속하지만 초기값은 `catch` 의 `e` 에 쓴다.
    if (kind == .@"var" and !init_idx.isNone() and catch_names.count() != 0) {
        const name = declaredName(ast, &sym);
        if (catch_names.contains(name) or std.mem.indexOfScalar(u8, name, '\\') != null) return false;
    }

    // shorthand object property `{ x }` 의 key(=value) 위치 identifier_reference 는
    // inline 패스가 의도적으로 rewrite 하지 않는다 (markForbiddenInlineSites — replace
    // 하면 `{[1,2,3]}` 같은 잘못된 구문). 그 ref 는 emit 에 그대로 살아남는데,
    // effectiveRefCount 는 base reference_count − ref_deltas 누적이라
    // inlineTopLevelPrimitiveConstants 가 다른(비-forbidden) ref 를 인라인하며 delta 를
    // 올리면 base 와 어긋나 0 으로 포화될 수 있다 (#3559). 그 상태로 선언을 제거하면
    // 살아있는 shorthand-key ref 가 dangling → `ReferenceError`.
    //
    // effectiveRefCount==0 은 어디까지나 휴리스틱이고, "실제로 살아있는 ref 가 있는가"
    // 가 권위 기준이다. inline 이 손대지 않는 forbidden(shorthand-key) ref 가 라이브로
    // 남아있으면 — count 가 0 으로 보여도 — 선언을 보존한다. 이 가드는 반드시
    // decrementRefsInExpr 앞에 둔다 — 뒤에서 bail 하면 보존된 init 의 ref 가 이미
    // 감산돼 동일 drift 를 한 단계 아래에서 재생산한다 (다른 보호 return 과 동일 위치).
    if (sym_id < shorthand_ref_syms.capacity() and shorthand_ref_syms.isSet(sym_id)) return false;

    // init 이 있으면 purity 검사 — 불순하면 RHS 보존을 위해 (아직) 제거 불가
    if (!init_idx.isNone()) {
        // Discarding an unused initializer must retain exceptions, including
        // reads of lexical bindings before their ordered initialization.
        if (!purity.isRemovableAtStmtPos(ast, init_idx, ctx.stmtRemovalCtx())) return false;
        // init 내부의 pure identifier_reference 들의 reference_count 를 감산
        decrementRefsInExpr(ast, ctx, init_idx);
    }

    return true;
}

/// sloppy 코드의 블록 함수는 바깥 함수의 `var` 로도 끌어올려진다. 그 사이 블록에 같은 이름의
/// `let`/`const` 가 있으면 끌어올리지 않으므로, 안 쓰이는 선언이라도 지우면 의미가 바뀐다:
/// `{ let x = 1; { function x() {} } } typeof x` 는 "undefined" 여야 한다.
fn blocksFunctionHoisting(ast: *const Ast, ctx: MinifyCtx, sym: symbol_mod.Symbol) bool {
    if (sym.kind != .variable_let and sym.kind != .variable_const) return false;
    const owner = sym.scope_id;
    if (owner.isNone() or owner.toIndex() >= ctx.scopes.len) return false;
    const block = ctx.scopes[owner.toIndex()];
    if (block.is_strict or block.kind.isVarScope()) return false;
    const name = sym.nameText(ast.source);
    for (ctx.symbols) |candidate| {
        if (candidate.kind != .function_decl or candidate.scope_id == owner or
            !std.mem.eql(u8, candidate.nameText(ast.source), name)) continue;
        var scope = candidate.scope_id;
        while (!scope.isNone() and scope.toIndex() < ctx.scopes.len and scope != owner) {
            if (ctx.scopes[scope.toIndex()].kind.isVarScope()) break;
            scope = ctx.scopes[scope.toIndex()].parent;
        }
        if (scope == owner) return true;
    }
    return false;
}

/// N RFC (#3267) audit 누적기 — `dead_toplevel_audit` 활성 시 minify pass 동안
/// module-level dead candidate (다른 가드 통과 후 scope_idx==0 으로만 차단된 binding)
/// 의 개수 + span size 누적. 호출자가 빌드 종료 시 직접 dump 또는 외부 grep.
///
/// emit_arena 는 chunk 단위 thread pool 로 병렬 호출되므로 audit 카운터는 atomic.
/// `.monotonic` 으로 충분 — counter 의 정확한 합만 필요하고 다른 메모리 ordering 보장
/// 의존 없음. 빌드가 모든 emit 작업을 회수한 뒤 한 번만 출력한다.
pub const DeadToplevelAudit = struct {
    trace: Trace,
    count: std.atomic.Value(usize) = .init(0),
    size: std.atomic.Value(usize) = .init(0),

    pub fn dump(self: *const DeadToplevelAudit) void {
        self.trace.print(.dead_toplevel_audit, "module-level dead candidates: count={d} size={d}\n", .{
            self.count.load(.monotonic),
            self.size.load(.monotonic),
        });
    }
};

fn tryAuditDeadToplevel(audit: *DeadToplevelAudit, ast: *Ast, ctx: MinifyCtx, sym_id: u32, sym: symbol_mod.Symbol, node: Node, init_idx: NodeIndex) void {
    if (sym.isExported()) return;
    if (ctx.effectiveRefCount(sym_id) != 0 or sym.write_count != 0) return;
    if (!init_idx.isNone() and !purity.isExprPure(ast, init_idx, ctx.unresolved_globals)) return;
    const size = @as(usize, node.span.end) -| @as(usize, node.span.start);
    _ = audit.count.fetchAdd(1, .monotonic);
    _ = audit.size.fetchAdd(size, .monotonic);
    // per-binding dump — count+size 만으로는 어떤 declaration 인지 식별 불가.
    // root cause 분석 (mobx error message dict 류 / runtime helper 잔여 / TS-emit
    // temp 등 분류) 에 필요. `sym.nameText(ast.source)` 는 binding identifier span 을
    // 원본 source 에서 가져오므로 transform 후에도 정확. synthetic 심볼은 합성 이름 반환.
    const name = sym.nameText(ast.source);
    audit.trace.print(.dead_toplevel_audit, "  - {s}  size={d}  span={d}..{d}\n", .{
        name,
        size,
        node.span.start,
        node.span.end,
    });
}

/// expression 안의 모든 `identifier_reference` 노드를 찾아, symbol_ids 로 symbol 을
/// 역매핑해 `reference_count` 를 1 감산한다. init expression 은 RHS 이므로
/// assignment_target_identifier 는 등장하지 않아 read 경로만 처리.
pub fn decrementRefsInExpr(ast: *const Ast, ctx: MinifyCtx, idx: NodeIndex) void {
    decrementRefsImpl(ast, ctx, idx, false);
}

/// `decrementRefsInExpr` 의 cascade 안전 variant — function/class declaration/expression
/// 의 body 는 walk 하지 않는다. `if (false) f();` 같은 dead branch 안 statement 의 ref 를
/// 감산해 cascade dead 를 발견할 때 쓰인다. branch 안에 `function foo() { return bar; }` 가
/// 있어도 그 함수가 *다른 곳* 에서 호출 가능하므로 body 안 `bar` 의 ref 는 보존해야 한다
/// — full walk 시 over-decrement → bar 가 사실은 살아있는데 dead 마크되어 회귀
/// (RN codegen snapshot 24 fail 확인 후 도입).
pub fn decrementRefsShallow(ast: *const Ast, ctx: MinifyCtx, idx: NodeIndex) void {
    decrementRefsImpl(ast, ctx, idx, true);
}

const DecrementRefsCtx = struct { mc: MinifyCtx, skip_fn_body: bool };

fn decrementRefsVisit(ctx: *DecrementRefsCtx, idx: NodeIndex, node: Node) ast_walk.WalkAction {
    if (node.tag == .identifier_reference) {
        const ni = @backingInt(idx);
        if (ni < ctx.mc.symbol_ids.len) {
            if (ctx.mc.symbol_ids[ni]) |sid| {
                ctx.mc.takeRead(ni, sid);
            }
        }
        return .skip_children; // identifier_reference 는 자식 없음
    }
    if (ctx.skip_fn_body) switch (node.tag) {
        // 함수/클래스 body 는 호출/인스턴스화 시점에 평가. dead branch 안에 함수
        // declaration 이 있어도 그 함수가 외부 ref 면 body 안 read 는 살아 있음.
        .function_declaration,
        .function_expression,
        .arrow_function_expression,
        .class_declaration,
        .class_expression,
        => return .skip_children,
        else => {},
    };
    return .descend;
}

fn decrementRefsImpl(ast: *const Ast, ctx: MinifyCtx, idx: NodeIndex, comptime skip_fn_body: bool) void {
    // 반복 순회(#4123): 깊은 좌결합 체인(`if(false) a+b+c+…`)의 dead branch 를 감산할 때
    // 재귀면 스택 오버플로우. OOM 시 일부 감산 누락 → 해당 심볼이 보수적으로 live 유지 → 출력 정상.
    var c = DecrementRefsCtx{ .mc = ctx, .skip_fn_body = skip_fn_body };
    ast_walk.walkPreorderIterative(ast.allocator, ast, idx, &c, decrementRefsVisit) catch {};
}

// ================================================================
// Single-use Identifier Inline (#1666 Phase 2+3)
// ================================================================
//
// 제거 조건 (모두 만족):
//   - `const` / `let` 선언, 단일 `binding_identifier` declarator (using/var 제외)
//   - `scope_id != 0` — top-level 은 tree-shaker 영역
//   - `reference_count == 1` and `write_count == 0`
//   - init 이 `isConstantExpr` — literal 또는 literal 만 담은 array/object (식별자
//     의존성 없음). mutable state 와 무관해 선언→read 사이 개입 write 가 결과를
//     바꿀 수 없으므로 adjacency 검사 불필요.
//   - init 이 purity.isExprPure (이중 안전망 — constant expr 은 자동 pure).
//   - `is_exported` / `is_default_export` 아님
//   - eval / with 스코프 아님
//
// 동작: 유일한 read 위치의 identifier_reference 노드를 init 노드의 내용으로 in-place
// 덮어쓴다 (같은 NodeIndex 유지, tag/span/data 교체 — init 의 자식은 extra_data 를
// 공유하므로 별도 복제 불필요). 선언 statement 는 empty_statement 로 교체.
//
// **Traversal-based** (esbuild `substituteSingleUseSymbolInExpr`, oxc
// `peephole/inline.rs` 방식). `ctx.references` 의 `node_index` 는 parser 시점
// 캡처라 transformer 의 copyNodeDirect 이후 orphan 이 되므로 **사용하지 않고**,
// live AST 를 직접 walk 해서 symbol_ids 로 read 위치를 찾는다.
//
// 일반 expression inline (식별자 포함 init) 은 이 PR 범위 밖 — 개입 write 의
// evaluate-order 안전성을 별도로 증명해야 함 (esbuild 의 sequence-rewrite).

pub fn markForbiddenInlineSites(ast: *const Ast, forbidden: *std.DynamicBitSet) void {
    for (ast.nodes.items) |node| markForbiddenInlineSite(node, forbidden);
}

fn markForbiddenInlineSite(node: Node, forbidden: *std.DynamicBitSet) void {
    switch (node.tag) {
        .object_property => {
            if (!node.data.binary.right.isNone()) return;
            const key_ni = @backingInt(node.data.binary.left);
            if (key_ni < forbidden.capacity()) forbidden.set(key_ni);
        },
        .export_specifier => {
            // Local binding and public export name are lexical slots;
            // neither accepts a value expression.
            // Implicit exports can share their local/public identifier node.
            for ([_]NodeIndex{ node.data.binary.left, node.data.binary.right }) |name| {
                const raw = @backingInt(name);
                if (raw < forbidden.capacity()) forbidden.set(raw);
            }
        },
        else => {},
    }
}

/// 각 statement 의 root expression NodeIndex 를 set — `return X;` /
/// `X;` (expression_statement) / `var x = X;` (variable_declarator init).
/// pure compound inline 시 이 위치엔 paren wrap 불필요 — caller context 가
/// statement 라 precedence 무관.
pub fn markStatementRootExpressions(ast: *const Ast, roots: *std.DynamicBitSet) void {
    for (ast.nodes.items) |node| markStatementRootExpression(ast, node, roots);
}

fn markStatementRootExpression(ast: *const Ast, node: Node, roots: *std.DynamicBitSet) void {
    const cap = roots.capacity();
    switch (node.tag) {
        .return_statement, .expression_statement => {
            const operand_ni = @backingInt(node.data.unary.operand);
            if (operand_ni < cap) roots.set(operand_ni);
        },
        .variable_declarator => {
            const e = node.data.extra;
            if (e + 2 >= ast.extra_data.items.len) return;
            const init_ni = ast.extra_data.items[e + 2];
            if (init_ni < cap) roots.set(init_ni);
        },
        else => {},
    }
}

/// 선언 뒤에 적힌 read 가 실제로도 선언 뒤에 실행되는지 (#4739).
///
/// 같은 함수 안의 read 는 적힌 순서대로 실행된다. 하지만 함수·클래스 안의 read 는 선언보다
/// 뒤에 적혀 있어도 선언 **전에** 실행될 수 있다(호이스팅된 함수 선언, 먼저 만들어 호출한
/// 클로저). 그때 `const` 는 TDZ 라 `ReferenceError` 여야 하는데, 값을 인라인하면 그 에러가
/// 사라진다. esbuild 와 같이, 선언이 스코프 맨 앞의 "상수 리터럴 `const` 연속 구간"(지시문
/// 허용)에 있을 때만 그런 read 에 인라인한다 — 그 앞에선 어떤 코드도 실행되지 않으므로 클로저가
/// 선언 전에 불릴 수 없다.
///
/// 노드별 가장 가까운 함수/클래스 경계와 문장 목록 부모는 처음 필요할 때 한 번 계산한다.
const InlineSites = struct {
    root: NodeIndex,
    // Filled after folding, for this iteration only. Inlining replaces reads
    // and erases declarations. Neither inliner can rewrite a shorthand key
    // or the names of an export, and neither creates a declaration.
    declarations: ?std.DynamicBitSet = null,
    forbidden: ?std.DynamicBitSet = null,
    shorthand: ?std.DynamicBitSet = null,
    built: bool = false,
    /// 노드 → 가장 가까운 함수/클래스 경계 노드 (`none_owner` 는 최상위).
    owner: []u32 = &.{},
    /// 노드 → 자신을 여러 번 평가할 수 있는 가장 가까운 함수·클래스·반복문 (`none_owner` 는 최상위).
    repeat: []u32 = &.{},
    /// 문장 노드 → 그 문장을 담은 목록 노드 (program/block/static block). 아니면 `none_owner`.
    stmt_parent: []u32 = &.{},

    const none_owner = std.math.maxInt(u32);

    const Variables = struct {
        ast: *const Ast,
        indexed: ?std.DynamicBitSet.Iterator(.{}),
        next_raw: usize = 0,

        fn next(self: *Variables) ?u32 {
            while (true) {
                const raw = if (self.indexed) |*bits| bits.next() orelse return null else blk: {
                    if (self.next_raw == self.ast.nodes.items.len) return null;
                    self.next_raw += 1;
                    break :blk self.next_raw - 1;
                };
                // An earlier pass may already have erased this declaration.
                if (self.ast.nodes.items[raw].tag == .variable_declaration) return @intCast(raw);
            }
        }
    };

    fn variables(self: *const InlineSites, ast: *const Ast) Variables {
        return .{ .ast = ast, .indexed = if (self.declarations) |*bits| bits.iterator(.{}) else null };
    }

    fn deinit(self: *InlineSites, scratch: std.mem.Allocator) void {
        if (self.declarations) |*bits| bits.deinit();
        if (self.forbidden) |*bits| bits.deinit();
        if (self.shorthand) |*bits| bits.deinit();
        if (self.owner.len > 0) scratch.free(self.owner);
        if (self.repeat.len > 0) scratch.free(self.repeat);
        if (self.stmt_parent.len > 0) scratch.free(self.stmt_parent);
    }

    fn isBoundary(tag: Node.Tag) bool {
        return switch (tag) {
            .function_declaration,
            .function_expression,
            .function,
            .arrow_function_expression,
            .method_definition,
            .class_declaration,
            .class_expression,
            => true,
            else => false,
        };
    }

    fn isLoop(tag: Node.Tag) bool {
        return switch (tag) {
            .for_statement, .for_in_statement, .for_of_statement, .for_await_of_statement, .while_statement, .do_while_statement => true,
            else => false,
        };
    }

    fn build(self: *InlineSites, ast: *const Ast, scratch: std.mem.Allocator) bool {
        if (self.built) return self.owner.len > 0;
        self.built = true;
        self.fill(ast, scratch) catch return false;
        return self.owner.len > 0;
    }

    fn fill(self: *InlineSites, ast: *const Ast, scratch: std.mem.Allocator) std.mem.Allocator.Error!void {
        var root = self.root;
        if (root.isNone()) {
            // 루트를 모르는 호출(유닛 테스트 등) — 마지막 program 노드를 루트로 쓴다.
            var i = ast.nodes.items.len;
            while (i > 0) {
                i -= 1;
                if (ast.nodes.items[i].tag == .program) {
                    root = @fromBackingInt(@intCast(i));
                    break;
                }
            }
            if (root.isNone()) return;
        }
        const len = ast.nodes.items.len;
        const owner = try scratch.alloc(u32, len);
        errdefer scratch.free(owner);
        const repeat = try scratch.alloc(u32, len);
        errdefer scratch.free(repeat);
        const stmt_parent = try scratch.alloc(u32, len);
        errdefer scratch.free(stmt_parent);
        @memset(owner, none_owner);
        @memset(repeat, none_owner);
        @memset(stmt_parent, none_owner);
        var visited = try std.DynamicBitSet.initEmpty(scratch, len);
        defer visited.deinit();
        const Work = struct { node: NodeIndex, owner: u32, repeat: u32 };
        var stack: std.ArrayList(Work) = .empty;
        defer stack.deinit(scratch);
        try stack.append(scratch, .{ .node = root, .owner = none_owner, .repeat = none_owner });
        while (stack.pop()) |work| {
            const ni = @backingInt(work.node);
            if (ni >= len or visited.isSet(ni)) continue;
            visited.set(ni);
            owner[ni] = work.owner;
            repeat[ni] = work.repeat;
            const node = ast.nodes.items[ni];
            const child_owner = if (isBoundary(node.tag)) ni else work.owner;
            const child_repeat = if (isBoundary(node.tag) or isLoop(node.tag)) ni else work.repeat;
            const is_list = switch (node.tag) {
                .program, .block_statement, .function_body, .static_block => true,
                else => false,
            };
            var it = ast_walk.children(ast, node);
            while (it.next()) |child| {
                if (child.isNone()) continue;
                const ci = @backingInt(child);
                if (is_list and ci < len) stmt_parent[ci] = ni;
                try stack.append(scratch, .{ .node = child, .owner = child_owner, .repeat = child_repeat });
            }
        }
        self.owner = owner;
        self.repeat = repeat;
        self.stmt_parent = stmt_parent;
    }

    /// 선언이 한 번 평가될 때 읽기도 한 번만 평가되는지. 클로저나 반복문 안의 읽기는 여러 번 실행될 수 있어,
    /// 객체 리터럴을 거기로 옮기면 실행할 때마다 새 객체가 생긴다.
    fn readRunsOncePerDecl(self: *InlineSites, ast: *const Ast, scratch: std.mem.Allocator, read_ni: u32, decl_stmt: u32) bool {
        if (!self.build(ast, scratch)) return false;
        if (read_ni >= self.repeat.len or decl_stmt >= self.repeat.len) return false;
        return self.repeat[read_ni] == self.repeat[decl_stmt];
    }

    /// 선언문 다음부터 읽기 직전까지 평가되는 코드가 아무 값도 바꾸지 않는지. 평가 순서대로 훑다가 읽는 자리를
    /// 만나면 true, 값을 바꿀 수 있는 코드가 먼저 끝나면 false.
    fn nothingChangesBeforeRead(self: *InlineSites, ast: *const Ast, ctx: MinifyCtx, scratch: std.mem.Allocator, read_ni: u32, decl_stmt: u32, reads_unset_var: bool) bool {
        if (!self.build(ast, scratch) or decl_stmt >= self.stmt_parent.len) return false;
        const parent = self.stmt_parent[decl_stmt];
        if (parent == none_owner or parent >= ast.nodes.items.len) return false;
        const list = ast.nodes.items[parent].data.list;
        if (list.start + list.len > ast.extra_data.items.len) return false;
        const statements = ast.extra_data.items[list.start .. list.start + list.len];
        const position = std.mem.findScalar(u32, statements, decl_stmt) orelse return false;

        const Step = struct { node: NodeIndex, done: bool };
        var stack: std.ArrayList(Step) = .empty;
        defer stack.deinit(scratch);
        // 멀리 떨어진 읽기까지 매번 훑으면 긴 문장 목록에서 느려진다.
        var budget: u32 = 512;
        var in_var = false;
        for (statements[position + 1 ..]) |statement| {
            stack.append(scratch, .{ .node = @fromBackingInt(statement), .done = false }) catch return false;
            while (stack.pop()) |step| {
                if (step.node.isNone()) continue;
                const raw = @backingInt(step.node);
                if (raw >= ast.nodes.items.len) return false;
                const node = ast.nodes.items[raw];
                if (step.done) {
                    if (!changesNothing(ast, ctx, step.node, node)) return false;
                    if (reads_unset_var and in_var and node.tag == .variable_declarator and
                        !ast.readExtraNode(node.data.extra, 2).isNone()) return false;
                    continue;
                }
                if (raw == read_ni) return true;
                if (budget == 0) return false;
                budget -= 1;
                switch (node.tag) {
                    .function_declaration, .function_expression, .function, .arrow_function_expression => continue,
                    .for_statement,
                    .for_in_statement,
                    .for_of_statement,
                    .for_await_of_statement,
                    .while_statement,
                    .do_while_statement,
                    .switch_statement,
                    .try_statement,
                    .with_statement,
                    .class_declaration,
                    .class_expression,
                    => return false,
                    .variable_declaration => {
                        const kind = ast.variableDeclarationKind(node);
                        if (kind.isUsing()) return false;
                        in_var = kind == .@"var";
                    },
                    else => {},
                }
                stack.append(scratch, .{ .node = step.node, .done = true }) catch return false;
                const first_child = stack.items.len;
                var it = ast_walk.children(ast, node);
                while (it.next()) |child| stack.append(scratch, .{ .node = child, .done = false }) catch return false;
                std.mem.reverse(Step, stack.items[first_child..]);
            }
        }
        return false;
    }

    /// 자식까지 평가를 마친 노드가 그 자체로는 아무 값도 바꾸지 않는지.
    fn changesNothing(ast: *const Ast, ctx: MinifyCtx, idx: NodeIndex, node: Node) bool {
        return switch (node.tag) {
            .empty_statement,
            .directive,
            .block_statement,
            .if_statement,
            .expression_statement,
            .return_statement,
            .throw_statement,
            .break_statement,
            .continue_statement,
            .variable_declaration,
            .variable_declarator,
            .binding_identifier,
            .identifier_reference,
            .assignment_target_identifier,
            .private_identifier,
            .this_expression,
            .super_expression,
            .meta_property,
            .numeric_literal,
            .string_literal,
            .bigint_literal,
            .boolean_literal,
            .null_literal,
            .regexp_literal,
            .template_literal,
            .template_element,
            .elision,
            .parenthesized_expression,
            .conditional_expression,
            .logical_expression,
            .binary_expression,
            .sequence_expression,
            .array_expression,
            .object_expression,
            .object_property,
            .computed_property_key,
            .chain_expression,
            => true,
            .static_member_expression,
            .computed_member_expression,
            .private_field_expression,
            => !purity.memberReadMayRunGetter(ast, node),
            .unary_expression => @as(u8, @truncate(ast.readExtra(node.data.extra, 1))) != @backingInt(Kind.kw_delete),
            .call_expression, .new_expression => purity.isExprPure(ast, idx, ctx.unresolved_globals),
            else => false,
        };
    }

    /// 실패(OOM 등)면 보수적으로 false — 인라인하지 않는다.
    fn readRunsAfterDecl(self: *InlineSites, ast: *const Ast, scratch: std.mem.Allocator, read_ni: u32, decl_stmt: u32) bool {
        if (!self.build(ast, scratch)) return false;
        if (read_ni >= self.owner.len or decl_stmt >= self.owner.len) return false;
        if (self.owner[read_ni] == self.owner[decl_stmt]) return true;
        return self.declLeadsItsScope(ast, decl_stmt);
    }

    fn lexicalBindingPrecedes(self: *InlineSites, ast: *const Ast, ctx: MinifyCtx, scratch: std.mem.Allocator, sid: u32, decl_stmt: u32) bool {
        if (!self.build(ast, scratch) or decl_stmt >= self.stmt_parent.len) return false;
        const parent = self.stmt_parent[decl_stmt];
        if (parent == none_owner or parent >= ast.nodes.items.len) return false;
        const list = ast.nodes.items[parent].data.list;
        for (ast.extra_data.items[list.start .. list.start + list.len]) |raw| {
            if (raw == decl_stmt) return false;
            const statement = ast.nodes.items[raw];
            if (statement.tag == .class_declaration) {
                const name = ast.readExtraNode(statement.data.extra, ast_mod.ClassExtra.name);
                if (!name.isNone() and @backingInt(name) < ctx.symbol_ids.len and ctx.symbol_ids[@backingInt(name)] == sid) return true;
            }
            if (statement.tag != .variable_declaration) continue;
            const extra = statement.data.extra;
            const start = ast.readExtra(extra, 1);
            const len = ast.readExtra(extra, 2);
            for (ast.extra_data.items[start .. start + len]) |declarator| {
                const pattern = ast.readExtraNode(ast.nodes.items[declarator].data.extra, 0);
                var bindings = ast_walk.bindingIdentifiers(scratch, ast, pattern, .{}) catch return false;
                defer bindings.deinit();
                while (bindings.next() catch return false) |binding| {
                    if (@backingInt(binding) < ctx.symbol_ids.len and ctx.symbol_ids[@backingInt(binding)] == sid) return true;
                }
            }
        }
        return false;
    }

    fn initializerLexicalReadsInitialized(self: *InlineSites, ast: *const Ast, ctx: MinifyCtx, scratch: std.mem.Allocator, init: NodeIndex, scope: scope_mod.ScopeId, decl_stmt: u32) bool {
        var stack: std.ArrayList(NodeIndex) = .empty;
        defer stack.deinit(scratch);
        stack.append(scratch, init) catch return false;
        while (stack.pop()) |idx| {
            if (idx.isNone()) continue;
            const raw = @backingInt(idx);
            if (raw >= ast.nodes.items.len) return false;
            const node = ast.nodes.items[raw];
            switch (node.tag) {
                .function, .function_expression, .arrow_function_expression => continue,
                .identifier_reference => {
                    if (raw < ctx.symbol_ids.len) {
                        if (ctx.symbol_ids[raw]) |sid| {
                            if (sid >= ctx.symbols.len) return false;
                            const dependency = ctx.symbols[sid];
                            if (dependency.decl_flags.block_scoped and !dependency.decl_flags.is_function) {
                                // Source position cannot prove initialization:
                                // an outer closure can run before its binding.
                                if (dependency.decl_flags.is_import or dependency.scope_id != scope or
                                    !self.lexicalBindingPrecedes(ast, ctx, scratch, sid, decl_stmt)) return false;
                            }
                        }
                    }
                },
                else => {},
            }
            var children = ast_walk.children(ast, node);
            while (children.next()) |child| stack.append(scratch, child) catch return false;
        }
        return true;
    }

    fn declLeadsItsScope(self: *const InlineSites, ast: *const Ast, decl_stmt: u32) bool {
        const parent = self.stmt_parent[decl_stmt];
        if (parent == none_owner) return false;
        const list = ast.nodes.items[parent].data.list;
        if (list.start + list.len > ast.extra_data.items.len) return false;
        for (ast.extra_data.items[list.start .. list.start + list.len]) |raw| {
            if (raw == decl_stmt) return true;
            if (raw >= ast.nodes.items.len) return false;
            const stmt = ast.nodes.items[raw];
            switch (stmt.tag) {
                .directive, .empty_statement => continue,
                .variable_declaration => if (!isConstantConstDeclaration(ast, stmt)) return false,
                else => return false,
            }
        }
        return false;
    }

    /// `const a = 1, b = "x";` — 모든 declarator 가 원시 리터럴로 초기화되는 `const`.
    fn isConstantConstDeclaration(ast: *const Ast, stmt: Node) bool {
        if (ast.variableDeclarationKind(stmt) != .@"const") return false;
        const extra = stmt.data.extra;
        if (extra + 2 >= ast.extra_data.items.len) return false;
        const list_start = ast.extra_data.items[extra + 1];
        const list_len = ast.extra_data.items[extra + 2];
        if (list_start + list_len > ast.extra_data.items.len) return false;
        for (ast.extra_data.items[list_start .. list_start + list_len]) |decl_raw| {
            if (decl_raw >= ast.nodes.items.len) return false;
            const decl = ast.nodes.items[decl_raw];
            if (decl.tag != .variable_declarator) return false;
            const de = decl.data.extra;
            if (de + 2 >= ast.extra_data.items.len) return false;
            if (!isPrimitiveConstantExpr(ast, @fromBackingInt(@intCast(ast.extra_data.items[de + 2])))) return false;
        }
        return true;
    }
};

fn isPrimitiveConstantExpr(ast: *const Ast, idx: NodeIndex) bool {
    if (idx.isNone()) return false;
    const ni = @backingInt(idx);
    if (ni >= ast.nodes.items.len) return false;
    return switch (ast.nodes.items[ni].tag) {
        .numeric_literal, .string_literal, .boolean_literal, .null_literal => true,
        else => false,
    };
}

/// The preceding single-use pass can move references and change their IDs.
/// Within this pass, a read can only become a literal. Build from the current
/// AST once, keeping declaration order and the original node order per symbol.
const PrimitiveReads = struct {
    offsets: []u32 = &.{},
    nodes: []u32 = &.{},
    direct_left: u8 = 2,
    failed: bool = false,

    fn deinit(self: PrimitiveReads, scratch: std.mem.Allocator) void {
        scratch.free(self.nodes);
        scratch.free(self.offsets);
    }

    /// Null means use the ordinary scan. Tiny trees and the first two
    /// candidates avoid the two walks and allocations needed for the index.
    fn lookup(self: *PrimitiveReads, ast: *const Ast, ctx: MinifyCtx, sid: u32, scratch: std.mem.Allocator) ?[]const u32 {
        if (self.offsets.len == 0) {
            if (self.failed or ast.nodes.items.len < 64) return null;
            if (self.direct_left != 0) {
                self.direct_left -= 1;
                return null;
            }
            self.build(ast, ctx, scratch) catch {
                self.failed = true;
                return null;
            };
        }
        return self.nodes[self.offsets[sid]..self.offsets[sid + 1]];
    }

    fn topLevelRead(node: Node, raw: usize, ctx: MinifyCtx) ?u32 {
        if (node.tag != .identifier_reference) return null;
        const sid = ctx.symbol_ids[raw] orelse return null;
        if (sid >= ctx.symbols.len or @backingInt(ctx.symbols[sid].scope_id) != 0) return null;
        return sid;
    }

    fn build(self: *PrimitiveReads, ast: *const Ast, ctx: MinifyCtx, scratch: std.mem.Allocator) !void {
        const nodes = ast.nodes.items[0..@min(ast.nodes.items.len, ctx.symbol_ids.len)];
        const offsets = try scratch.alloc(u32, ctx.symbols.len + 1);
        errdefer scratch.free(offsets);
        @memset(offsets, 0);
        for (nodes, 0..) |node, raw| {
            const sid = topLevelRead(node, raw, ctx) orelse continue;
            offsets[sid] += 1;
        }
        // Cumulative ends become starts when filling backwards. The final
        // sentinel remains the total number of reads.
        var total: u32 = 0;
        for (offsets) |*offset| {
            total += offset.*;
            offset.* = total;
        }
        const reads = try scratch.alloc(u32, total);
        var raw = nodes.len;
        while (raw != 0) {
            raw -= 1;
            const sid = topLevelRead(nodes[raw], raw, ctx) orelse continue;
            offsets[sid] -= 1;
            reads[offsets[sid]] = @intCast(raw);
        }
        self.* = .{ .offsets = offsets, .nodes = reads };
    }
};

fn inlineTopLevelPrimitiveConstants(ast: *Ast, ctx: MinifyCtx, live_nodes: ?*const std.DynamicBitSet, sites: *InlineSites, changed: *bool, scratch: std.mem.Allocator) void {
    if (!ctx.allow_top_level_inline or !ctx.hasSemantic() or ctx.scopes[0].blocksMangling()) return;

    var forbidden: ?std.DynamicBitSet = null;
    defer if (forbidden) |*bits| bits.deinit();
    var reads: PrimitiveReads = .{};
    defer reads.deinit(scratch);

    var declarations = sites.variables(ast);
    while (declarations.next()) |node_i| {
        const node = ast.nodes.items[node_i];
        const kind = ast.variableDeclarationKind(node);
        if (kind == .@"var" or kind.isUsing()) continue;

        const extra = node.data.extra;
        if (extra + 2 >= ast.extra_data.items.len) continue;
        const list_start = ast.extra_data.items[extra + 1];
        const list_len = ast.extra_data.items[extra + 2];
        if (list_start + list_len > ast.extra_data.items.len) continue;

        for (ast.extra_data.items[list_start .. list_start + list_len]) |decl_raw| {
            if (decl_raw >= ast.nodes.items.len) continue;
            const decl = ast.nodes.items[decl_raw];
            if (decl.tag != .variable_declarator) continue;
            const de = decl.data.extra;
            if (de + 2 >= ast.extra_data.items.len) continue;
            const name_raw = ast.extra_data.items[de];
            const init_raw = ast.extra_data.items[de + 2];
            if (name_raw >= ast.nodes.items.len) continue;
            if (ast.nodes.items[name_raw].tag != .binding_identifier) continue;
            if (name_raw >= ctx.symbol_ids.len) continue;
            const sym_id = ctx.symbol_ids[name_raw] orelse continue;
            if (sym_id >= ctx.symbols.len) continue;
            const sym = ctx.symbols[sym_id];
            if (@backingInt(sym.scope_id) != 0) continue;
            if (sym.isExported()) continue;
            if (sym.write_count != 0) continue;

            const init_idx: NodeIndex = @fromBackingInt(@intCast(init_raw));
            if (!isPrimitiveConstantExpr(ast, init_idx)) continue;
            const init_ni = @backingInt(init_idx);
            if (init_ni >= ast.nodes.items.len) continue;
            const init_node = ast.nodes.items[init_ni];
            const decl_start = sourceSpanStart(node);

            if (sites.forbidden == null and forbidden == null) {
                forbidden = std.DynamicBitSet.initEmpty(scratch, ast.nodes.items.len) catch return;
                markForbiddenInlineSites(ast, &forbidden.?);
            }
            const blocked = if (sites.forbidden) |*bits| bits else &forbidden.?;
            const indexed = reads.lookup(ast, ctx, sym_id, scratch);
            const count = if (indexed) |list| list.len else ast.nodes.items.len;
            for (0..count) |pos| {
                const read_i: usize = if (indexed) |list| list[pos] else pos;
                const read_node = ast.nodes.items[read_i];
                if (read_node.tag != .identifier_reference) continue;
                if (read_i >= ctx.symbol_ids.len) continue;
                if ((ctx.symbol_ids[read_i] orelse continue) != sym_id) continue;
                if (blocked.isSet(read_i)) continue;
                if (!isLiveMinifyNode(live_nodes, @intCast(read_i))) continue;
                if (sourceSpanStart(read_node) <= decl_start) continue;
                if (!sites.readRunsAfterDecl(ast, scratch, @intCast(read_i), node_i)) continue;
                if (ctx.semantic_journal) |journal| journal.recordReadConsumption(ast, @intCast(read_i), ctx.symbol_ids);
                ast.nodes.items[read_i] = .{
                    .tag = init_node.tag,
                    .span = init_node.span,
                    .data = init_node.data,
                };
                ctx.takeRead(@intCast(read_i), sym_id);
                changed.* = true;
            }
        }
    }
}

test "prepass minify skip agrees with a full iteration on inert trees" {
    for ([_][]const u8{
        "export * from './mod.js';",
        "import {render} from './ui.js'; export function view(x) { return render(x); }",
        "export const version = 1, description = {key:'text'};",
        "export function view() { const result = getData(); return result.name; }",
        "export function view() { const result = new Widget(); return result; }",
        "export function view(x) { const v = x.name; return v + v; }",
        "const result = getData(); export const a = result.x, b = result.y;",
        "export function noop(){}",
        "export const id = x => x;",
        "export function total(x, y) { return x + y * 3; }",
        "export const label = item => item.name + ' operations';",
        "export const active = row => row.status === 'active';",
        "export function budget(amount, target) { return Math.round(amount / target * 100); }",
        "import { z } from 'zod'; export const schema = z.object({ id: z.string().min(1) });",
        "export const lower = text => text.toLowerCase();",
        "export const total = rows => average(rows) ?? 0;",
        "export const name = data => data.name || data.defaultName;",
        "export const allowed = x => x && x.enabled ? x.label : null;",
        "export function range(x) { if (x > 0) return x; return 0; }",
        "export function search(x) { while (x.active) { break; } return x; }",
        "export function read(x) { switch(x) { case 1: return x; default: return 0; } }",
    }) |input| {
        try checkMinifySkip(input, true);
    }
}

test "prepass minify skip keeps possible folds, inlining and side effects on the journal path" {
    for ([_][]const u8{
        "export const a = 1 + 2;",
        "export const a = false && never();",
        "export const a = null ?? fallback;",
        "export const a = x => x === null || x === void 0;",
        "export const a = x => x !== null && x !== undefined;",
        "export const a = (true) ? 1 : 2;",
        "export const a = x => (1 === 1) ? x : null;",
        "export function read(x) { if (x) return x; else throw x; return 0; }",
        "export function read(x) { switch(x) { default: break; return x; } }",
        "export const a = !false;",
        "export const a = true ? 1 : 2;",
        "export const a = (() => 1)();",
        "export const a = 'Hi'.toLowerCase();",
        "export const a = 'Hi'.startsWith('H');",
        "export const a = 'Hello' + 'world';",
        "export const a = null === null;",
        "export const same = x => (x > 0) === true;",
        "export const kind = x => typeof x === 'undefined';",
        "export const add = x => x + (1 + 2);",
        "export const total = x => Math.round(x * (2 + 3));",
        "export const schema = z.object({ name: 'A'.toLowerCase() });",
        "export const name = (() => value)().toLowerCase();",
        "export const a = (1, 2);",
        "export const a = function named() {};",
        "export function f() { return; }",
        "export function f() { return 1; sideEffect(); }",
        "export function f() { if (false) never(); }",
        "export function f() { while (false) never(); }",
        "const used = 2; export const a = used, b = used;",
        "export function view() { const result = getData(1 + 2); return result.name; }",
        "export function view() { const result = /* @__PURE__ */ getData(); return result; }",
        "export function view() { const result = getData(); return 2; }",
        "const used = 2; export default used;",
        "function f(){const unused = 1;}",
        "export const a=1; const privateName=2;",
        "export const {a} = source;",
        "call();",
    }) |input| {
        try checkMinifySkip(input, false);
    }
}

test "prepass minify skip requires proof that the comma expression is detached" {
    try checkMinifyWithWalk("export const sum = (a, b) => a + b;", true, true);
    try checkMinifyWithWalk("export const read = (a, b) => (a, b);", false, true);
    try checkMinifyWithWalk("export const sum = (a, b) => a + (1 + 2);", false, true);
}

fn checkMinifySkip(input: []const u8, expected: bool) !void {
    return checkMinifyWithWalk(input, expected, false);
}

fn checkMinifyWithWalk(input: []const u8, expected: bool, use_walk: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(a, input);
    scanner.is_module = true;
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    parser.is_module = true;
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    const ast = &parser.ast;
    var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(a, ast);
    analyzer.is_module = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    const ids = try a.dupe(?u32, analyzer.symbol_ids.items);
    var ctx: MinifyCtx = .{
        .symbols = analyzer.symbols.items,
        .symbol_ids = ids,
        .symbol_ids_mut = ids,
        .scopes = analyzer.scopes.items,
        .references = analyzer.references.items,
        .unresolved_globals = null,
        .allow_top_level_inline = true,
    };
    errdefer std.debug.print("input: {s}\n", .{input});
    var live: ast_walk.NodeMap(void) = .empty;
    if (use_walk) {
        try std.testing.expect(!canSkipPrepassMinify(ast, ctx));
        ctx.reachable = &live;
        try std.testing.expect(!canSkipPrepassMinify(ast, ctx));
        live = try ast_walk.reachableSet(a, ast, root);
    }
    try std.testing.expectEqual(expected, canSkipPrepassMinify(ast, ctx));
    // The emitter may drop module-level dead stores as well. An inert
    // module should not even allocate the reachability bitset.
    var output = ctx;
    output.allow_top_level_dead = true;
    try std.testing.expectEqual(expected, hasNoRewrites(ast, output));
    if (!expected) return;
    const before = try ast.cloneForOutput(a);
    var fail = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    minifyForOutput(ast, output, fail.allocator(), root);
    try std.testing.expect(!fail.has_induced_failure);
    for ([_]MinifyCtx{ ctx, output }) |full| {
        minify(ast, full, a, root);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(before.nodes.items), std.mem.sliceAsBytes(ast.nodes.items));
        try std.testing.expectEqualSlices(u32, before.extra_data.items, ast.extra_data.items);
        try std.testing.expectEqualSlices(?u32, analyzer.symbol_ids.items, ids);
    }
}

test "prepass minify skip refuses ambiguous or out-of-bounds reference anchors" {
    const use: symbol_mod.Reference = .{ .node_index = @fromBackingInt(1), .scope_id = @fromBackingInt(0), .symbol_id = @fromBackingInt(0) };
    var decl = use;
    decl.flags.declare = true;
    decl.node_index = .none;
    decl.declaration_node_index = @fromBackingInt(0);
    try std.testing.expect(SemanticJournal.hasDistinctAnchors(&.{ decl, use }, 2, 2));
    try std.testing.expect(!SemanticJournal.hasDistinctAnchors(&.{ decl, decl }, 2, 2));
    try std.testing.expect(!SemanticJournal.hasDistinctAnchors(&.{ use, use }, 2, 2));
    try std.testing.expect(!SemanticJournal.hasDistinctAnchors(&.{use}, 1, 2));
    try std.testing.expect(!SemanticJournal.hasDistinctAnchors(&.{use}, 2, 1));
    var high = use;
    high.node_index = @fromBackingInt(256);
    try std.testing.expect(!SemanticJournal.hasDistinctAnchors(&.{high}, 257, 257));
}

test "minifier shared declaration scan preserves shorthand and export names with and without indexes" {
    const input = "const key=1; const shared=2; const once=3; const publicValue=4; const dead=5;" ++
        "sink({key},shared,shared,once); export {publicValue as renamed};";
    for ([_]bool{ true, false }) |use_indexes| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var scanner = try @import("../lexer/scanner.zig").Scanner.init(a, input);
        scanner.is_module = true;
        var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
        parser.is_module = true;
        const root = try parser.parse();
        try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
        const ast = &parser.ast;
        var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(a, ast);
        analyzer.is_module = true;
        try analyzer.analyze();
        const deltas = try a.alloc(u32, analyzer.symbols.items.len);
        @memset(deltas, 0);
        const key = analyzer.scope_maps.items[0].get("key").?;
        // A count reduced by another pass must not erase a shorthand key.
        deltas[key] = analyzer.symbols.items[key].reference_count;
        const ctx: MinifyCtx = .{
            .symbols = analyzer.symbols.items,
            .symbol_ids = analyzer.symbol_ids.items,
            .scopes = analyzer.scopes.items,
            .unresolved_globals = null,
            .ref_deltas = deltas,
            .allow_top_level_inline = true,
            .allow_top_level_dead = true,
        };
        var skip = try std.DynamicBitSet.initEmpty(a, ast.nodes.items.len);
        var sites: InlineSites = .{ .root = root };
        var changed = false;
        inlineSingleUse(ast, ctx, &skip, null, &sites, &changed, a);
        try std.testing.expect(changed);
        try std.testing.expect(sites.shorthand.?.isSet(key));
        var forbidden = try std.DynamicBitSet.initEmpty(a, ast.nodes.items.len);
        markForbiddenInlineSites(ast, &forbidden);
        try std.testing.expect(forbidden.unmanaged.eql(sites.forbidden.?.unmanaged));
        // Exercise the scan fallback, also used if an index allocation failed.
        if (!use_indexes) {
            sites.declarations = null;
            sites.shorthand = null;
            sites.forbidden = null;
        }
        inlineTopLevelPrimitiveConstants(ast, ctx, null, &sites, &changed, a);
        removeDeadStores(ast, ctx, &skip, null, &sites, &changed, a);
        var cg = @import("../codegen/codegen.zig").Codegen.initWithOptions(a, ast, .{ .minify_whitespace = true });
        const code = try cg.generate(root);
        try std.testing.expect(std.mem.indexOf(u8, code, "const key=1") != null);
        try std.testing.expect(std.mem.indexOf(u8, code, "sink({key},2,2,3)") != null);
        try std.testing.expect(std.mem.indexOf(u8, code, "publicValue as renamed") != null);
        try std.testing.expect(std.mem.indexOf(u8, code, "dead") == null);
        try std.testing.expect(std.mem.indexOf(u8, code, "once") == null);
        try std.testing.expect(std.mem.indexOf(u8, code, "shared") == null);
    }
}

test "minifier shared declaration scan leaves the AST intact if live set allocation fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(a, "const n=1+2; sink(n);");
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    const root = try parser.parse();
    const ast = &parser.ast;
    var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(a, ast);
    try analyzer.analyze();
    const count = ast.nodes.items.len;
    const Codegen = @import("../codegen/codegen.zig").Codegen;
    var original = Codegen.initWithOptions(a, ast, .{ .minify_whitespace = true });
    const before = try original.generate(root);
    const ctx: MinifyCtx = .{
        .symbols = analyzer.symbols.items,
        .symbol_ids = analyzer.symbol_ids.items,
        .scopes = analyzer.scopes.items,
        .unresolved_globals = null,
    };
    // Allocate the counters, loop bindings and protected sequences, then
    // fail the reachability set. Check the scratch buffers were reclaimed.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 3 });
    minify(ast, ctx, failing.allocator(), root);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try std.testing.expectEqual(count, ast.nodes.items.len);
    var result = Codegen.initWithOptions(a, ast, .{ .minify_whitespace = true });
    try std.testing.expectEqualStrings(before, try result.generate(root));
}

test "minifier shared declaration scan invalidates reachability after inlining and incomplete walks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(a, "const n=1+2; sink(n);");
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    const root = try parser.parse();
    const ast = &parser.ast;
    var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(a, ast);
    try analyzer.analyze();
    var ctx: MinifyCtx = .{
        .symbols = analyzer.symbols.items,
        .symbol_ids = analyzer.symbol_ids.items,
        .scopes = analyzer.scopes.items,
        .unresolved_globals = null,
    };
    var live: LiveNodes = .{ .set = try std.DynamicBitSet.initEmpty(a, ast.nodes.items.len) };
    var skip = try std.DynamicBitSet.initEmpty(a, ast.nodes.items.len);
    try std.testing.expect(live.refresh(ast, root, null, a));
    try std.testing.expect(runOnce(ast, ctx, &skip, &live, null, root, a));
    try std.testing.expect(live.current);
    const actual = try ast_walk.reachableSet(a, ast, root);
    try std.testing.expect(actual.present.eql(live.set.unmanaged));
    ctx.allow_top_level_inline = true;
    try std.testing.expect(runOnce(ast, ctx, &skip, &live, null, root, a));
    try std.testing.expect(!live.current);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    live.queue = .empty;
    try std.testing.expect(!live.refresh(ast, root, null, failing.allocator()));
    try std.testing.expect(!live.current);
    try std.testing.expect(live.refresh(ast, root, null, a));
    const after = try ast_walk.reachableSet(a, ast, root);
    try std.testing.expect(after.present.eql(live.set.unmanaged));
}

test "inline (top-level): primitive reads keep declaration order and survive index OOM" {
    const source =
        "const a=1,b=2,c=3,d=c,e=d; sink(a,a,b,b,c,c,d,d,e,e);" ++
        "function inner(c){return c} sink({c}); sink(later); const later=11; sink(later,later);" ++
        "sink(a,b,c,d,e,later); sink(a,b,c,d,e,later);";
    // The first allocation holds forbidden sites. Fail each of the two index
    // allocations separately, with the lexical owner proof already available.
    for ([_]usize{ std.math.maxInt(usize), 1, 2 }) |fail_index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var scanner = try @import("../lexer/scanner.zig").Scanner.init(a, source);
        var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
        const root = try parser.parse();
        try std.testing.expect(parser.errors.items.len == 0 and parser.ast.nodes.items.len >= 64);
        var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
        try analyzer.analyze();
        const deltas = try a.alloc(u32, analyzer.symbols.items.len);
        @memset(deltas, 0);
        const ctx: MinifyCtx = .{
            .symbols = analyzer.symbols.items,
            .symbol_ids = analyzer.symbol_ids.items,
            .scopes = analyzer.scopes.items,
            .unresolved_globals = null,
            .ref_deltas = deltas,
            .allow_top_level_inline = true,
        };
        var sites: InlineSites = .{ .root = root };
        try std.testing.expect(sites.build(&parser.ast, a));
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var changed = false;
        inlineTopLevelPrimitiveConstants(&parser.ast, ctx, null, &sites, &changed, failing.allocator());
        try std.testing.expect(changed);
        try std.testing.expectEqual(fail_index != std.math.maxInt(usize), failing.has_induced_failure);
        const bindings = analyzer.scope_maps.items[0];
        try std.testing.expectEqual(@as(u32, 5), deltas[bindings.get("c").?]);
        try std.testing.expectEqual(@as(u32, 4), deltas[bindings.get("later").?]);
        var cg = @import("../codegen/codegen.zig").Codegen.initWithOptions(a, &parser.ast, .{ .minify_whitespace = true });
        const code = try cg.generate(root);
        try std.testing.expect(std.mem.indexOf(u8, code, "sink(1,1,2,2,3,3,3,3,3,3)") != null);
        try std.testing.expect(std.mem.indexOf(u8, code, "return c") != null);
        try std.testing.expect(std.mem.indexOf(u8, code, "sink({c})") != null);
        try std.testing.expect(std.mem.indexOf(u8, code, "sink(later)") != null);
        try std.testing.expect(std.mem.indexOf(u8, code, "sink(11,11)") != null);
    }
}

test "inline (top-level): primitive reads avoid index allocations for sparse inputs" {
    for ([_][]const u8{ "var a=1,b=2;", "const a=1,b=2;" }, 0..) |decl, expected_allocations| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const calls = "sink(a,b);sink(a,b);sink(a,b);sink(a,b);sink(a,b);";
        const source = try std.mem.concat(a, u8, &.{ decl, calls, calls, calls, calls });
        var scanner = try @import("../lexer/scanner.zig").Scanner.init(a, source);
        var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
        const root = try parser.parse();
        try std.testing.expect(parser.errors.items.len == 0 and parser.ast.nodes.items.len >= 64);
        var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
        try analyzer.analyze();
        const ctx: MinifyCtx = .{
            .symbols = analyzer.symbols.items,
            .symbol_ids = analyzer.symbol_ids.items,
            .scopes = analyzer.scopes.items,
            .unresolved_globals = null,
            .allow_top_level_inline = true,
        };
        var sites: InlineSites = .{ .root = root };
        try std.testing.expect(sites.build(&parser.ast, a));
        var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var changed = false;
        inlineTopLevelPrimitiveConstants(&parser.ast, ctx, null, &sites, &changed, backing.allocator());
        try std.testing.expectEqual(expected_allocations, backing.allocations);
        try std.testing.expectEqual(expected_allocations != 0, changed);
    }
}

/// Phase 2+3 inline: constant-expr init 을 유일 read 에 inline.
fn inlineSingleUse(ast: *Ast, ctx: MinifyCtx, skip_for_binding: ?*const std.DynamicBitSet, live_nodes: ?*const std.DynamicBitSet, sites: *InlineSites, changed: *bool, scratch: std.mem.Allocator) void {
    if (!ctx.hasSemantic()) return;
    const skip = skip_for_binding orelse return;

    // Collect the three passes' inputs together. A parent marking a read
    // forbidden can occur after the read in the node table. Check the mask
    // only after the walk, when the unique read for a symbol is known.
    var stmt_roots = std.DynamicBitSet.initEmpty(scratch, ast.nodes.items.len) catch return;
    defer stmt_roots.deinit();
    const counts = scratch.alloc(u8, ctx.symbols.len) catch return;
    defer scratch.free(counts);
    const locations = scratch.alloc(u32, ctx.symbols.len) catch return;
    defer scratch.free(locations);
    @memset(counts, 0);
    sites.forbidden = std.DynamicBitSet.initEmpty(scratch, ast.nodes.items.len) catch return;
    // If an auxiliary index cannot be allocated, keep the ordinary scans.
    sites.declarations = std.DynamicBitSet.initEmpty(scratch, ast.nodes.items.len) catch null;
    sites.shorthand = std.DynamicBitSet.initEmpty(scratch, ctx.symbols.len) catch null;

    for (ast.nodes.items, 0..) |node, i| switch (node.tag) {
        .variable_declaration => if (sites.declarations) |*bits| bits.set(i),
        .object_property, .export_specifier => {
            markForbiddenInlineSite(node, &sites.forbidden.?);
            if (sites.shorthand) |*bits| markShorthandSymbol(ast, node, ctx, live_nodes, bits);
        },
        .return_statement, .expression_statement, .variable_declarator => markStatementRootExpression(ast, node, &stmt_roots),
        .identifier_reference => {
            if (i >= ctx.symbol_ids.len or !isLiveMinifyNode(live_nodes, @intCast(i))) continue;
            const sid = ctx.symbol_ids[i] orelse continue;
            if (sid >= counts.len) continue;
            counts[sid] +|= 1;
            locations[sid] = @intCast(i);
        },
        else => {},
    };

    var declarations = sites.variables(ast);
    while (declarations.next()) |raw| {
        if (raw < skip.capacity() and skip.isSet(raw)) continue;
        if (!isLiveMinifyNode(live_nodes, raw)) continue;
        tryInlineDecl(ast, ctx, counts, locations, &stmt_roots, sites, scratch, raw, ast.nodes.items[raw], changed);
    }
}

fn tryInlineDecl(ast: *Ast, ctx: MinifyCtx, counts: []const u8, locations: []const u32, stmt_roots: *const std.DynamicBitSet, sites: *InlineSites, scratch: std.mem.Allocator, decl_stmt_idx: u32, node: Node, changed: *bool) void {
    const kind = ast.variableDeclarationKind(node);
    if (kind.isUsing()) return;
    if (kind == .@"var") return;

    const extra = node.data.extra;
    if (extra + 2 >= ast.extra_data.items.len) return;
    const list_len = ast.extra_data.items[extra + 2];
    if (list_len != 1) return;
    const list_start = ast.extra_data.items[extra + 1];
    if (list_start >= ast.extra_data.items.len) return;

    const decl_raw = ast.extra_data.items[list_start];
    if (decl_raw >= ast.nodes.items.len) return;
    const decl = ast.nodes.items[decl_raw];
    if (decl.tag != .variable_declarator) return;

    const de = decl.data.extra;
    if (de + 2 >= ast.extra_data.items.len) return;
    const name_raw = ast.extra_data.items[de];
    const init_raw = ast.extra_data.items[de + 2];

    if (name_raw >= ast.nodes.items.len) return;
    const name_node = ast.nodes.items[name_raw];
    if (name_node.tag != .binding_identifier) return;

    if (name_raw >= ctx.symbol_ids.len) return;
    const sym_id = ctx.symbol_ids[name_raw] orelse return;
    if (sym_id >= ctx.symbols.len) return;
    const sym = ctx.symbols[sym_id];

    const scope_idx = @backingInt(sym.scope_id);
    if (scope_idx < ctx.scopes.len and ctx.scopes[scope_idx].blocksMangling()) return;
    if (scope_idx == 0 and !ctx.allow_top_level_inline) return;
    if (sym.isExported()) return;

    if (ctx.effectiveRefCount(sym_id) != 1 or sym.write_count != 0) return;
    if (counts[sym_id] != 1) return;
    const read_ni = locations[sym_id];
    if (sites.forbidden.?.isSet(read_ni)) return;

    const init_idx: NodeIndex = @fromBackingInt(@intCast(init_raw));
    if (init_idx.isNone()) return;
    const init_ni = @backingInt(init_idx);
    if (init_ni >= ast.nodes.items.len) return;
    const init_node = ast.nodes.items[init_ni];
    if (ctx.preserve_inferred_names and ast.isAnonymousFunctionDefinition(init_idx)) return;

    // inline 대상 세 종류:
    //   ① constant expr (mutable state 무관 → 위치 자유)
    //   ② **immutable binding alias** — `const x = foo;` 에서 `foo` 가 write_count==0
    //   ③ **pure compound expr** — `const x = a+1;` 처럼 binary/unary/conditional/
    //      member access 등. 안 의 모든 reference 가 immutable 이어야 ordering 안전.
    // ②/③ 는 read 가 declaration 과 **같은 scope** 일 때만 (아래 scope 검사) —
    // 다른 scope 로 ref 를 옮기면 mangle/shadow collision 위험.
    var alias_sym: ?u32 = null;
    var needs_scope_check = false;
    if (!isConstantExpr(ast, init_idx)) {
        if (ctx.symbol_ids_mut == null) return; // symbol_ids mutation 필요한 케이스
        if (init_node.tag == .identifier_reference) {
            if (init_ni >= ctx.symbol_ids.len) return;
            const s = ctx.symbol_ids[init_ni] orelse return;
            if (s == sym_id) return; // self-ref(`const x = x;`) 방어
            if (!isImmutableSymbol(ctx, s)) return;
            alias_sym = s;
        } else {
            // pure compound expression — 모든 내부 reference 의 referenced symbol 이
            // immutable(write_count==0) 이어야 inline 후 ordering 보존.
            if (!allInnerReferencesImmutable(ast, ctx, init_idx, sym_id)) return;
        }
        needs_scope_check = true;
    }
    if (!purity.isExprPure(ast, init_idx, ctx.unresolved_globals)) return;
    // Keep the existing pure-expression optimization, but require actual
    // preceding initialization before moving an immutable lexical dependency.
    if (!sites.initializerLexicalReadsInitialized(ast, ctx, scratch, init_idx, sym.scope_id, decl_stmt_idx)) return;

    // alias / pure compound inline: read 위치가 `x` 선언과 같은 scope 여야 안전 (위
    // 주석). read 의 scope 는 pre-minify `references` 에서 `node_index == read_ni` 인
    // 항목으로 조회 — transformer 가 노드를 copy 했으면 매칭 실패(orphan) → 안전
    // 보수적 skip.
    if (needs_scope_check) {
        var read_scope_ok = false;
        for (ctx.references) |r| {
            if (@backingInt(r.node_index) != read_ni) continue;
            if (@backingInt(r.symbol_id) != sym_id) continue;
            read_scope_ok = @backingInt(r.scope_id) == @backingInt(sym.scope_id);
            break;
        }
        if (!read_scope_ok) return;
    }
    // Forward-reference 검증 (#2195). read 가 declaration 이전이면 TDZ throw 대상이라
    // inline 금지 — `let x = 1; console.log(x)` 와 `console.log(x); let x = 1;` 의 의미가
    // 다름 (전자는 1, 후자는 ReferenceError). 이전엔 top-level 만 검증해 block-scoped
    // TDZ (try/if/{} 안 let) 의 semantic 이 깨졌었음.
    //
    // closure 안의 read 는 textually 이전이라도 *실행 시점* 이 declaration 이후라 TDZ
    // 위반 아님인데, 그래도 sourceSpan 비교만으로 conservative 하게 inline 거부 →
    // 안전 우선 (semantic-preserving).
    if (sourceSpanStart(ast.nodes.items[read_ni]) <= sourceSpanStart(node)) return;
    if (!sites.readRunsAfterDecl(ast, scratch, read_ni, decl_stmt_idx)) return;
    const move = InitMove.of(ast, ctx, sites, scratch, init_idx, sym.scope_id, decl_stmt_idx) orelse return;
    if (move.creates_object and !sites.readRunsOncePerDecl(ast, scratch, read_ni, decl_stmt_idx)) return;
    if ((move.reads_state or move.reads_unset_var) and
        !sites.nothingChangesBeforeRead(ast, ctx, scratch, read_ni, decl_stmt_idx, move.reads_unset_var)) return;

    // in-place swap: read 위치의 identifier_reference 를 init 의 tag/data 로 덮어쓴다.
    // init 의 자식은 extra_data 공유 → codegen 은 read_ni 에서 init 전체를 출력.
    // span 은 init 의 것을 사용 (source map 에서 inlined 값의 위치 유지).
    //
    // pure compound expression 은 parenthesized_expression 으로 wrap — codegen 이
    // precedence-based paren 을 자동 추가하지 않으므로 `const a=x+1; b=a*2;` 가
    // `b=x+1*2` (잘못, `1*2` 먼저) 가 되는 회귀 방지. constant / alias 분기는 단일
    // 토큰이라 paren 불필요.
    const pure_compound = alias_sym == null and needs_scope_check;
    // statement-root 위치 (return/expression_statement/variable_declarator init) 면
    // caller context 가 statement 라 precedence 무관 → paren skip.
    const at_stmt_root = read_ni < stmt_roots.capacity() and stmt_roots.isSet(read_ni);
    if (ctx.semantic_journal) |journal| {
        if (!journal.recordInlinedLocalBinding(ast, decl_stmt_idx, decl_raw, name_raw, init_ni, read_ni, sym_id, pure_compound and !at_stmt_root, ctx.symbol_ids)) return;
    }
    if (pure_compound and !at_stmt_root) {
        if (ctx.semantic_journal) |journal| journal.recordReadConsumption(ast, read_ni, ctx.symbol_ids);
        ast.nodes.items[read_ni] = .{
            .tag = .parenthesized_expression,
            .span = init_node.span,
            .data = .{ .unary = .{ .operand = init_idx, .flags = 0 } },
        };
    } else {
        if (ctx.semantic_journal) |journal| journal.recordCopy(ast, init_ni, read_ni, ctx.symbol_ids);
        ast.nodes.items[read_ni] = .{
            .tag = init_node.tag,
            .span = init_node.span,
            .data = init_node.data,
        };
    }
    // alias inline: codegen/mangler 의 rename 조회가 symbol_id 기준이므로 read 위치의
    // symbol_id 를 `S` 로 갱신. ref count 는 불변 — init 의 `S`-ref 가 read 위치로 "이동"
    // 하고, decl 제거로 orphan 되는 init 노드가 `reference_count(S)` 를 balance.
    if (alias_sym) |s| {
        if (ctx.symbol_ids_mut) |sids| {
            if (read_ni < sids.len) sids[read_ni] = s;
        }
    }

    replaceNode(ast, decl_stmt_idx, .{
        .tag = .empty_statement,
        .span = node.span,
        .data = .{ .none = 0 },
    }, changed);
    if (sym_id < ctx.ref_deltas.len) ctx.ref_deltas[sym_id] += 1;
    changed.* = true;
}

/// 선언의 초깃값을 읽는 자리로 옮길 때 지켜야 할 조건.
const InitMove = struct {
    /// 평가할 때마다 새 객체를 만든다. 여러 번 실행되는 자리로 옮기면 객체가 여러 개 생긴다.
    creates_object: bool = false,
    /// 속성 값이나 객체의 형 변환 결과를 읽는다. 언제 평가하느냐에 따라 값이 달라진다:
    /// `const t = a[i]; a[i] = a[j]; a[j] = t`.
    reads_state: bool = false,
    /// 같은 함수에서 뒤늦게 초기화될 수 있는 `var` 를 읽는다: `const a = x; var x = 5;`.
    reads_unset_var: bool = false,

    const Visit = struct {
        ctx: MinifyCtx,
        sites: *InlineSites,
        scratch: std.mem.Allocator,
        scope: scope_mod.ScopeId,
        decl_stmt: u32,
        move: InitMove = .{},
        ast: *const Ast,
    };

    fn of(ast: *const Ast, ctx: MinifyCtx, sites: *InlineSites, scratch: std.mem.Allocator, init: NodeIndex, scope: scope_mod.ScopeId, decl_stmt: u32) ?InitMove {
        var visit_ctx = Visit{ .ctx = ctx, .sites = sites, .scratch = scratch, .scope = scope, .decl_stmt = decl_stmt, .ast = ast };
        ast_walk.walkPreorderIterative(ast.allocator, ast, init, &visit_ctx, visit) catch return null;
        return visit_ctx.move;
    }

    fn visit(self: *Visit, idx: NodeIndex, node: Node) ast_walk.WalkAction {
        switch (node.tag) {
            .function_expression, .function, .arrow_function_expression => {
                self.move.creates_object = true;
                return .skip_children;
            },
            .array_expression, .object_expression, .regexp_literal => self.move.creates_object = true,
            .class_expression, .call_expression, .new_expression => {
                self.move.creates_object = true;
                self.move.reads_state = true;
            },
            .static_member_expression,
            .computed_member_expression,
            .private_field_expression,
            .spread_element,
            .template_literal,
            // Only after `super()` there is one.
            .this_expression,
            => self.move.reads_state = true,
            .binary_expression => switch (@as(Kind, @fromBackingInt(@intCast(node.data.binary.flags)))) {
                // 형 변환 없이 비교한다.
                .eq3, .neq2 => {},
                else => self.move.reads_state = true,
            },
            .unary_expression => {
                const op: Kind = @fromBackingInt(@intCast(@as(u8, @truncate(self.ast.readExtra(node.data.extra, 1)))));
                switch (op) {
                    .bang, .kw_typeof, .kw_void => {},
                    else => self.move.reads_state = true,
                }
            },
            .identifier_reference => if (mayInitializeLater(self, idx)) {
                self.move.reads_unset_var = true;
            },
            else => {},
        }
        return .descend;
    }
};

/// `idx` 가 읽는 `var` 가 같은 함수 안에서 선언문보다 나중에 초기화될 수 있는지.
fn mayInitializeLater(self: *InitMove.Visit, idx: NodeIndex) bool {
    const raw = @backingInt(idx);
    if (raw >= self.ctx.symbol_ids.len) return false;
    const sid = self.ctx.symbol_ids[raw] orelse return false;
    if (sid >= self.ctx.symbols.len) return false;
    const dependency = self.ctx.symbols[sid];
    if (dependency.kind != .variable_var) return false;
    var scope = self.scope;
    while (!scope.isNone() and scope.toIndex() < self.ctx.scopes.len) {
        if (scope == dependency.scope_id) return !self.sites.lexicalBindingPrecedes(self.ast, self.ctx, self.scratch, sid, self.decl_stmt);
        if (self.ctx.scopes[scope.toIndex()].kind.isVarScope()) return false;
        scope = self.ctx.scopes[scope.toIndex()].parent;
    }
    return false;
}

/// 심볼이 어디서도 재할당되지 않는지 (`write_count == 0`). out-of-bounds
/// 보수적 false. alias inline / pure compound inline 양쪽에서 공유.
inline fn isImmutableSymbol(ctx: MinifyCtx, sid: u32) bool {
    if (sid >= ctx.symbols.len) return false;
    const symbol = ctx.symbols[sid];
    // Imports are read-only in this module, but their exporter can update the
    // live binding between acquisition of a snapshot and its later use.
    return !symbol.decl_flags.is_import and symbol.kind != .import_binding and symbol.write_count == 0;
}

/// `idx` 안의 모든 identifier_reference 의 referenced symbol 이 immutable 인지
/// 재귀 판정. self-reference 도 거부 (decl_sym_id 와 같은 symbol → `const x = x;`
/// 같은 self-cycle 방어). unresolved global 또는 symbol_ids 미매핑이면 보수적
/// false.
///
/// pure compound expression inline 안전성 — `const a = x+1; b = a*2;` 에서
/// `x` 가 mutable 이면 inline 후 `b = (x+1)*2;` 의 `x` 평가 시점이 declaration
/// 위치에서 read 위치로 옮겨가 ordering 의미 변경 위험.
const ImmutableRefsCtx = struct { mc: MinifyCtx, decl_sym_id: u32, all_immutable: bool };

fn immutableRefsVisit(ctx: *ImmutableRefsCtx, idx: NodeIndex, node: Node) ast_walk.WalkAction {
    if (node.tag == .identifier_reference) {
        const ni = @backingInt(idx);
        // 원본과 동일: ni 범위 밖 / symbol_id 없음 / decl 자기참조 / mutable 심볼 → 즉시 false.
        const immutable = ni < ctx.mc.symbol_ids.len and blk: {
            const sid = ctx.mc.symbol_ids[ni] orelse break :blk false;
            if (sid == ctx.decl_sym_id) break :blk false;
            break :blk isImmutableSymbol(ctx.mc, sid);
        };
        if (!immutable) {
            ctx.all_immutable = false;
            return .stop;
        }
        return .skip_children; // identifier_reference 는 자식 없음
    }
    return .descend;
}

fn allInnerReferencesImmutable(
    ast: *const Ast,
    ctx: MinifyCtx,
    idx: NodeIndex,
    decl_sym_id: u32,
) bool {
    // 반복 순회(#4123): 단일-use inline 대상 init(`const x = a+b+c+…`)이 깊은 체인이면
    // 재귀 시 스택 오버플로우. OOM 시 보수적으로 false(=inline 안 함) 반환 → 출력 정상.
    var c = ImmutableRefsCtx{ .mc = ctx, .decl_sym_id = decl_sym_id, .all_immutable = true };
    ast_walk.walkPreorderIterative(ast.allocator, ast, idx, &c, immutableRefsVisit) catch return false;
    return c.all_immutable;
}

/// init 이 식별자 의존성 없는 constant expression 인지 판정.
/// - numeric / string / bigint / boolean / null / regexp literal
/// - template_literal (정적 — expression 슬롯 없음)
/// - array_expression / object_expression: 모든 원소/값이 재귀적으로 constant
///   (object_property 의 key 는 identifier/string/numeric/bigint 만 허용, computed/
///   shorthand 제외)
///
/// identifier_reference, this_expression, call_expression, binary/unary 등은 전부 false
/// 반환. 식별자 의존성이 있으면 "개입 write" 의 evaluate-order 안전성을 증명해야 하는데,
/// 그건 esbuild 의 substituteSingleUseSymbolInExpr sequence-rewrite 수준이라 본 PR
/// 범위 밖. 이 pass 는 mutable state 의존이 전혀 없는 constant-only subset 에 한정.
fn isConstantExpr(ast: *const Ast, idx: NodeIndex) bool {
    if (idx.isNone()) return false;
    const ni = @backingInt(idx);
    if (ni >= ast.nodes.items.len) return false;
    const node = ast.nodes.items[ni];
    return switch (node.tag) {
        .numeric_literal,
        .string_literal,
        .bigint_literal,
        .boolean_literal,
        .null_literal,
        .regexp_literal,
        => true,
        .template_literal => node.data.list.len == 0,
        .array_expression => blk: {
            const list = node.data.list;
            var j: u32 = 0;
            while (j < list.len) : (j += 1) {
                if (list.start + j >= ast.extra_data.items.len) break :blk false;
                const child_raw = ast.extra_data.items[list.start + j];
                const child_idx: NodeIndex = @fromBackingInt(@intCast(child_raw));
                if (child_idx.isNone()) continue; // elision NodeIndex.none
                const child_ni = @backingInt(child_idx);
                if (child_ni < ast.nodes.items.len and ast.nodes.items[child_ni].tag == .elision) continue;
                if (!isConstantExpr(ast, child_idx)) break :blk false;
            }
            break :blk true;
        },
        .object_expression => blk: {
            const list = node.data.list;
            var j: u32 = 0;
            while (j < list.len) : (j += 1) {
                if (list.start + j >= ast.extra_data.items.len) break :blk false;
                const prop_raw = ast.extra_data.items[list.start + j];
                if (prop_raw >= ast.nodes.items.len) break :blk false;
                const prop = ast.nodes.items[prop_raw];
                if (prop.tag != .object_property) break :blk false;
                // object_property: binary = { left: key, right: value }.
                const key_idx = prop.data.binary.left;
                const value_idx = prop.data.binary.right;
                const key_ni = @backingInt(key_idx);
                if (key_ni >= ast.nodes.items.len) break :blk false;
                const key_tag = ast.nodes.items[key_ni].tag;
                // 정적 key 만: identifier_reference (속성명 자체), string/numeric literal.
                // computed_property_key 는 expression 이 들어갈 수 있어 제외. 쇼트핸드 `{a}` 는
                // value 도 identifier_reference 라 value 검사에서 자연히 false.
                switch (key_tag) {
                    .identifier_reference, .string_literal, .numeric_literal, .bigint_literal => {},
                    else => break :blk false,
                }
                if (!isConstantExpr(ast, value_idx)) break :blk false;
            }
            break :blk true;
        },
        // 그 외 (identifier_reference, member_expression, call_expression, new_expression,
        // arrow_function_expression, function_expression, unary, binary, ...) 는 보수적
        // 으로 false. unary (!1) / binary (1+2) 등 constant fold 대상은 다른 pass 가
        // 이미 리터럴로 접었을 것.
        else => false,
    };
}

/// Top-level `const` / `let` 선언을 `var` 로 다운그레이드 (#1630).
///
/// **호출자 계약**: `scope_hoist = true` 일 때만 호출 — module top-level 이 IIFE / CJS wrap
/// 으로 function scope 에 통합되어 block-scope 의미가 function-scope 와 동일해진다.
/// 그 외엔 TDZ / block-scope hoisting 의미 변경 위험.
///
/// 범위: `program` 노드의 직속 statement 중 `variable_declaration` 의 kind 만 수정.
/// 함수/블록 내부는 건드리지 않음 (block scope 내 let/const 를 var 로 바꾸면 function scope
/// 로 hoist 되어 semantic 변경). for-loop init/left binding 은 각 iter 새 바인딩 특성을
/// 유지해야 하므로 `markForLoopBindings` 로 제외.
///
/// **merge 와 조합**: `mergeDecls` 직전에 호출하면 같은 kind(`.var`) 끼리 연쇄 merge —
/// svelte-mount-min 에서 `const 168개 → var` 전환 후 단일 `var a=1,b=2,...` 로 압축.
pub fn downgradeToVar(ast: *Ast) void {
    // program 노드 찾기 (codegen 이 쓰는 최종 program)
    var prog_ni = ast.nodes.items.len;
    while (prog_ni > 0) {
        prog_ni -= 1;
        if (ast.nodes.items[prog_ni].tag == .program) break;
    } else return;
    const prog = ast.nodes.items[prog_ni];
    const list = prog.data.list;
    if (list.start + list.len > ast.extra_data.items.len) return;
    // Compiled files often have no other kind than `var`.
    for (ast.extra_data.items[list.start .. list.start + list.len]) |raw| {
        if (raw < ast.nodes.items.len and ast.nodes.items[raw].tag == .variable_declaration and
            ast.variableDeclarationKind(ast.nodes.items[raw]) != .@"var") break;
    } else return;

    // for-loop binding 은 각 iter 새 바인딩 의미 → downgrade 금지.
    var skip_for_binding = std.DynamicBitSet.initEmpty(ast.allocator, ast.nodes.items.len) catch return;
    defer skip_for_binding.deinit();
    markForLoopBindings(ast, &skip_for_binding);

    for (ast.extra_data.items[list.start .. list.start + list.len]) |raw| {
        if (raw >= ast.nodes.items.len) continue;
        if (skip_for_binding.isSet(raw)) continue;
        if (std.mem.indexOfScalar(u32, ast.preserve_lexical_declaration_indices.items, raw) != null) continue;
        const stmt = ast.nodes.items[raw];
        if (stmt.tag != .variable_declaration) continue;

        const kind = ast.variableDeclarationKind(stmt);
        // var / using / await_using 은 유지 — using 은 dispose semantic, var 는 이미 target.
        if (kind != .let and kind != .@"const") continue;

        const e = stmt.data.extra;
        if (e >= ast.extra_data.items.len) continue;
        ast.setVariableDeclarationKind(stmt, .@"var");
    }
}

/// `const` → `let` 으로 변환 (전체 AST 순회).
///
/// **호출자 계약**: minify_syntax 모드에서만 호출 + `mergeDecls` 직전. *재할당 의미 변경*
/// (TypeError → silent) 을 허용하므로 minify-only 파이프라인 외에선 호출 금지.
/// for-loop init / for-of/for-in left binding 의 const 도 let 으로 변환해 동일 (각 iter
/// 새 binding 의미 유지). esbuild/rolldown/rspack/terser 동일.
///
/// **목적**: `mergeDecls` 가 *동일 kind* 만 merge — `const a=1; let b=2; const c=3;` 같은
/// *섞인 시퀀스* 는 *3 declaration* 으로 남는다. const → let 통일 후 `let a=1,b=2,c=3;`
/// 로 합쳐져 *2 declaration + 2 byte* 절감.
pub fn convertConstToLet(ast: *Ast) void {
    return convertConstToLetPreserving(ast, &.{});
}

/// Convert source const declarations for minified output while keeping
/// compiler-generated bindings whose const behavior carries class identity.
/// This low-level API visits all stored nodes. Graph-owned output passes use
/// convertConstToLetPreservingFromRoot to preserve detached source witnesses.
pub fn convertConstToLetPreserving(ast: *Ast, preserved_declarations: []const u32) void {
    for (0..ast.nodes.items.len) |raw| convertConstDeclaration(ast, raw, preserved_declarations);
}

/// Output passes must not mutate detached source nodes retained as witnesses.
/// Collect the complete live walk before editing, so allocation failure leaves
/// every declaration unchanged.
pub fn convertConstToLetPreservingFromRoot(ast: *Ast, root: NodeIndex, preserved_declarations: []const u32, scratch: std.mem.Allocator) std.mem.Allocator.Error!void {
    if (@backingInt(root) >= ast.nodes.items.len) return;
    for (ast.nodes.items) |node| {
        if (isConstDeclaration(ast, node)) break;
    } else return;
    // Changing a declaration kind leaves the edges intact. Keep just the
    // membership bits and finish the walk before changing any declaration.
    var live = try ast_walk.reachableSet(scratch, ast, root);
    defer live.deinit(scratch);
    var nodes = live.present.iterator(.{});
    while (nodes.next()) |raw| convertConstDeclaration(ast, raw, preserved_declarations);
}

fn isConstDeclaration(ast: *const Ast, node: Node) bool {
    return node.tag == .variable_declaration and node.data.extra < ast.extra_data.items.len and
        ast.extra_data.items[node.data.extra] == @backingInt(VariableDeclarationKind.@"const");
}

fn convertConstDeclaration(ast: *Ast, raw: usize, preserved_declarations: []const u32) void {
    const stmt = ast.nodes.items[raw];
    if (!isConstDeclaration(ast, stmt)) return;
    for (preserved_declarations) |preserved| if (preserved == raw) return;
    ast.setVariableDeclarationKind(stmt, .let);
}

/// 인접한 같은-kind `var`/`let`/`const` 선언을 단일 선언으로 병합한다 (#1588).
///
/// 반드시 tree-shaking **이후**에 호출해야 한다. 번들러는 `var A=1; var B=2;`에서
/// `B`만 tree-shake로 skip_nodes에 마킹하는데, merge가 이를 무시하면 B가 A와 합쳐져
/// tree-shaker가 단일 statement를 제거하지 못해 미사용 declarator가 최종 출력에 남는다.
/// `skip_nodes`가 주어지면 마킹된 statement는 merge 대상에서 제외해 tree-shaker 효과를 보존한다.
/// 변환 전/중간 블록은 살아있는 선언 노드를 공유할 수 있다. 그런 블록에서 병합하면
/// 선언을 죽은 부모로 옮기고 실제 출력 위치를 비우므로, 출력 root에서 도달한 부모만 쓴다.
/// 순회 할당이 실패하면 AST를 바꾸기 전에 최적화 전체를 건너뛴다.
/// `scratch_allocator`는 emit 단위 allocator를 사용한다. 캐시된 AST allocator에
/// 방문 표를 할당하면 watch 재빌드마다 모듈 수명 동안 임시 메모리가 누적된다.
pub fn mergeDecls(ast: *Ast, root: NodeIndex, skip_nodes: ?*const std.DynamicBitSet, scratch_allocator: std.mem.Allocator) void {
    mergeDeclsPreserving(ast, root, skip_nodes, &.{}, scratch_allocator);
}

/// Known declaration owners are merge boundaries, including when adjacent
/// declarations are otherwise compatible. They remain live and keep their order.
pub fn mergeDeclsPreserving(ast: *Ast, root: NodeIndex, skip_nodes: ?*const std.DynamicBitSet, preserved_declarations: []const NodeIndex, scratch_allocator: std.mem.Allocator) void {
    mergeDeclsWithPolicy(ast, root, skip_nodes, preserved_declarations, scratch_allocator, true);
}

/// Disabling export coalescing still allows ordinary variable declarations to merge.
pub fn mergeDeclsWithPolicy(ast: *Ast, root: NodeIndex, skip_nodes: ?*const std.DynamicBitSet, preserved_declarations: []const NodeIndex, scratch_allocator: std.mem.Allocator, coalesce_exports: bool) void {
    var arena = std.heap.ArenaAllocator.init(scratch_allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var visited = std.DynamicBitSet.initEmpty(scratch, ast.nodes.items.len) catch return;
    var shared = std.DynamicBitSet.initEmpty(scratch, ast.nodes.items.len) catch return;
    var stack: std.ArrayList(NodeIndex) = .empty;
    var parents: std.ArrayList(u32) = .empty;
    stack.append(scratch, root) catch return;
    while (stack.pop()) |idx| {
        if (idx.isNone()) continue;
        const raw = @backingInt(idx);
        if (raw >= ast.nodes.items.len) continue;
        if (visited.isSet(raw)) {
            shared.set(raw);
            continue;
        }
        visited.set(raw);
        if (skip_nodes) |skip| {
            if (raw < skip.capacity() and skip.isSet(raw)) continue;
        }
        const node = ast.nodes.items[raw];
        switch (node.tag) {
            .program, .block_statement, .function_body => parents.append(scratch, raw) catch return,
            else => {},
        }
        // Visit the last child first, as before.
        if (node.tag.dataKind() != .leaf) ast_walk.appendChildren(scratch, ast, node, &stack) catch return;
    }
    for (preserved_declarations) |declaration| {
        if (!declaration.isNone() and @backingInt(declaration) < shared.capacity()) shared.set(@backingInt(declaration));
    }
    for (parents.items) |raw| mergeAdjacentDecls(ast, raw, ast.nodes.items[raw], skip_nodes, &shared, coalesce_exports);
}

// ================================================================
// Constant Folding — Binary Expression
// ================================================================

/// 함수 body 마지막 `return;` (operand 없음) 을 `empty_statement` 로 변환.
/// implicit `return undefined` 와 의미 동등 — 함수 끝 자연 도달 시 undefined 반환.
/// emit 시 minify_whitespace 가 empty_statement 자동 elide → ~7 byte 절감.
/// arrow function 의 concise body (expression) 는 functionBodyBlock 가 block 만 반환해 자동 skip.
fn elideTrailingEmptyReturn(ast: *Ast, node: Node, changed: *bool) void {
    const body_idx = ast.functionBodyBlock(node) orelse return;
    const body_ni = @backingInt(body_idx);
    if (body_ni >= ast.nodes.items.len) return;
    const body = ast.nodes.items[body_ni];
    if (body.tag != .block_statement) return;
    const list = body.data.list;
    if (list.len == 0) return;
    if (list.start + list.len > ast.extra_data.items.len) return;
    const indices = ast.extra_data.items[list.start .. list.start + list.len];
    var last_raw: u32 = 0;
    var found = false;
    var k: usize = indices.len;
    while (k > 0) {
        k -= 1;
        const raw = indices[k];
        if (raw >= ast.nodes.items.len) continue;
        if (ast.nodes.items[raw].tag == .empty_statement) continue;
        last_raw = raw;
        found = true;
        break;
    }
    if (!found) return;
    const last_node = ast.nodes.items[last_raw];
    if (last_node.tag != .return_statement) return;
    if (!last_node.data.unary.operand.isNone()) return;
    ast.nodes.items[last_raw] = .{
        .tag = .empty_statement,
        .span = last_node.span,
        .data = .{ .none = 0 },
    };
    changed.* = true;
}

/// function expression 의 name 이 self-reference 안 쓰이면 elide (anonymous 화).
/// `function Name() {...}` (expression context, e.g. `prototype.method = function Name() {}`)
/// 의 Name 은 spec 상 *그 함수 body 안에서만* visible — reference_count == 0 이면
/// 외부에서 안 보이고 self-ref 도 없음. AST mutate (extra[0] → NodeIndex.none).
/// mobx 같은 ES5 transpile class 패턴 큰 영향 (모든 prototype method 의 name elide).
fn elideUnusedFnExprName(ast: *Ast, ctx: MinifyCtx, owner: u32, node: Node, changed: *bool) void {
    const e = node.data.extra;
    if (e + 4 > ast.extra_data.items.len) return;
    const name_raw = ast.extra_data.items[e];
    const name_idx: NodeIndex = @fromBackingInt(@intCast(name_raw));
    if (name_idx.isNone()) return;
    const name_ni = @backingInt(name_idx);
    if (name_ni >= ctx.symbol_ids.len) return;
    const sym_id = ctx.symbol_ids[name_ni] orelse return;
    if (sym_id >= ctx.symbols.len) return;
    // A lowered named class expression has an observable constructor `.name`
    // even when no runtime read refers to its inner binding.
    if (ctx.symbols[sym_id].decl_flags.preserve_class_name) return;
    if (ctx.symbols[sym_id].reference_count != 0) return;
    if (ctx.semantic_journal) |journal| if (!journal.recordFunctionNameElision(ast, owner, ctx.symbol_ids)) return;
    ast.extra_data.items[e] = @backingInt(NodeIndex.none);
    changed.* = true;
}

fn foldBinary(ast: *Ast, allocator: std.mem.Allocator, node_idx: u32, node: Node, changed: *bool) void {
    const left_ni = @backingInt(node.data.binary.left);
    const right_ni = @backingInt(node.data.binary.right);
    if (left_ni >= ast.nodes.items.len or right_ni >= ast.nodes.items.len) return;

    const left = ast.nodes.items[left_ni];
    const right = ast.nodes.items[right_ni];
    const op: Kind = @fromBackingInt(@intCast(node.data.binary.flags));

    // 비교 연산 (산술보다 먼저 — 숫자 === 숫자도 여기서 처리)
    if (op == .eq3 or op == .neq2) {
        // typeof X === "undefined" → typeof X > "u", typeof X !== "undefined" → typeof X < "u".
        // esbuild/rolldown 표준 minify trick. transformer 의 clone 패턴 (binary deep clone, leaf
        // string_literal share) 때문에 같은 right_ni 를 갖는 binary 가 여러 개 (orphan + clone)
        // 존재 — `foldTypeofUndefinedComparison` 내부에서 *원본* 과 *이미 short 된 상태* 둘 다
        // 매치해 모든 share binary 의 flags 가 일관되게 갱신된다.
        if (foldTypeofUndefinedComparison(ast, node_idx, left, right, right_ni, op)) {
            changed.* = true;
            return;
        }
        // typeof X === "string-literal" → `==`, `!==` → `!=` (per-occurrence 1B 절감).
        // typeof 결과는 항상 string 이므로 양쪽 type 보장 → `==` 의 type coercion 안전.
        if (foldTypeofStringComparison(ast, node_idx, left, right, op)) {
            changed.* = true;
            return;
        }
        // x === true → x, x === false → !x (한쪽만 boolean이면 축약)
        if (simplifyBooleanComparison(ast, node_idx, left, right, left_ni, right_ni, op)) {
            changed.* = true;
            return;
        }

        if (foldStrictEquality(ast, allocator, left, right)) |result| {
            const value = if (op == .neq2) !result else result;
            const text = if (value) "true" else "false";
            if (ast.addString(text)) |span| {
                replaceNode(ast, node_idx, .{
                    .tag = .boolean_literal,
                    .span = span,
                    .data = .{ .none = 0 },
                }, changed);
            } else |_| {}
        }
        return;
    }

    // 형식이 같은 두 값은 `==` 도 형 변환 없이 비교한다.
    if (op == .eq2 or op == .neq) {
        const result = foldStrictEquality(ast, allocator, left, right) orelse return;
        const span = ast.addString(if (result == (op == .eq2)) "true" else "false") catch return;
        return replaceNode(ast, node_idx, .{ .tag = .boolean_literal, .span = span, .data = .{ .none = 0 } }, changed);
    }

    // 숫자 산술
    if (left.tag == .numeric_literal and right.tag == .numeric_literal) {
        if (numeric.foldBinary(ast, left, right, op)) |result| {
            if (numeric.formatNumber(ast, result)) |new_span| {
                const orig_len = (node.span.end & ~ast_mod.Ast.STRING_TABLE_BIT) -| (node.span.start & ~ast_mod.Ast.STRING_TABLE_BIT);
                const new_len = (new_span.end & ~ast_mod.Ast.STRING_TABLE_BIT) -| (new_span.start & ~ast_mod.Ast.STRING_TABLE_BIT);
                if (new_len <= orig_len) {
                    replaceNode(ast, node_idx, .{
                        .tag = .numeric_literal,
                        .span = new_span,
                        .data = .{ .none = 0 },
                    }, changed);
                }
            }
        }
        return;
    }

    // 문자열 연결 (+ 연산자만)
    if (left.tag == .string_literal and right.tag == .string_literal and op == .plus) {
        foldStringConcat(ast, node_idx, left, right, changed);
        return;
    }
}

pub fn foldNumericLiteralExpression(ast: *Ast, root: NodeIndex) ?Span {
    return numeric.foldLiteralExpression(ast, root);
}

/// `typeof X === "undefined"` → `typeof X > "u"`, `typeof X !== "undefined"` → `typeof X < "u"`.
/// `typeof` 결과 8 종 중 `"undefined"` 만 lexicographically `> "u"` 이고 나머지
/// (bigint/boolean/function/number/object/string/symbol) 모두 `< "u"`. 의미 동등 +
/// per-occurrence 8 byte 절감.
///
/// transformer 가 binary 를 deep clone 하지만 leaf string_literal 은 share — 같은 right_ni 를
/// 갖는 binary 가 여러 개 (orphan + clone) 존재. 첫 fold 가 string 을 `"u"` 로 변경하면 후속
/// binary fold 시 right_text 가 이미 short. 따라서 *원본 ("undefined", len 11)* 과 *이미
/// short 된 상태 ("u", len 3)* 두 형태 모두 매치해 flags 만 갱신 (string 은 첫 fold 시만 변경).
/// 이게 없으면 emit 가 사용하는 clone binary 의 flags 가 안 바뀌어 operator 변경이 보이지 않음.
fn foldTypeofUndefinedComparison(
    ast: *Ast,
    node_idx: u32,
    left: Node,
    right: Node,
    right_ni: u32,
    op: Kind,
) bool {
    if (left.tag != .unary_expression) return false;
    const left_e = left.data.extra;
    if (left_e + 1 >= ast.extra_data.items.len) return false;
    const left_op: Kind = @fromBackingInt(@intCast(@as(u8, @truncate(ast.extra_data.items[left_e + 1]))));
    if (left_op != .kw_typeof) return false;

    if (right.tag != .string_literal) return false;
    const rt = ast.getText(right.span);
    const is_undef = rt.len == 11 and (rt[0] == '"' or rt[0] == '\'') and std.mem.eql(u8, rt[1..10], "undefined");
    const is_short = rt.len == 3 and (rt[0] == '"' or rt[0] == '\'') and rt[1] == 'u' and rt[2] == rt[0];
    if (!is_undef and !is_short) return false;

    const new_op: Kind = if (op == .neq2) .l_angle else .r_angle;
    ast.nodes.items[node_idx].data.binary.flags = @backingInt(new_op);
    if (is_undef) {
        const new_text: []const u8 = if (rt[0] == '"') "\"u\"" else "'u'";
        const new_span = ast.addString(new_text) catch return true;
        ast.nodes.items[right_ni].span = new_span;
    }
    return true;
}

/// `typeof X === "literal"` → `typeof X == "literal"`, `typeof X !== "literal"` → `typeof X != "literal"`.
/// `typeof` 결과는 항상 string 이므로 right 가 string literal 이면 양쪽 type 보장 — `===`/`!==`
/// 의 strict 검사가 `==`/`!=` 의 abstract 검사와 동일 결과 (type coercion 안 일어남).
/// per-occurrence 1 byte 절감. operator 만 변경 — leaf node 무관, share binary 모두 자연 갱신.
fn foldTypeofStringComparison(
    ast: *Ast,
    node_idx: u32,
    left: Node,
    right: Node,
    op: Kind,
) bool {
    if (left.tag != .unary_expression) return false;
    const left_e = left.data.extra;
    if (left_e + 1 >= ast.extra_data.items.len) return false;
    const left_op: Kind = @fromBackingInt(@intCast(@as(u8, @truncate(ast.extra_data.items[left_e + 1]))));
    if (left_op != .kw_typeof) return false;
    if (right.tag != .string_literal) return false;
    const new_op: Kind = if (op == .neq2) .neq else .eq2;
    ast.nodes.items[node_idx].data.binary.flags = @backingInt(new_op);
    return true;
}

fn foldStringConcat(ast: *Ast, node_idx: u32, left: Node, right: Node, changed: *bool) void {
    const left_text = ast.getText(left.span);
    const right_text = ast.getText(right.span);

    // escape 규칙이 동일한 경우만 concat — 양쪽 모두 같은 quote char(`"` / `'` / backtick)여야.
    // 다른 quote를 합치면 내부 escape 변환 필요(예: `'..."x"...'`를 double quote로 재포장하면
    // `"`를 `\"`로 바꿔야 hermesc 같은 엄격 파서 통과). 재escape 비용 대신 fold 포기가 안전.
    // 같은 quote끼리는 내부 텍스트가 이미 해당 quote에 대해 escape 되어 있어 그대로 합쳐도 OK.
    const lq = detectQuote(left_text) orelse return;
    const rq = detectQuote(right_text) orelse return;
    if (lq != rq) return;

    const a = left_text[1 .. left_text.len - 1];
    const b = right_text[1 .. right_text.len - 1];

    var buf: [4096]u8 = undefined;
    if (a.len + b.len + 2 > buf.len) return;
    buf[0] = lq;
    @memcpy(buf[1 .. 1 + a.len], a);
    @memcpy(buf[1 + a.len .. 1 + a.len + b.len], b);
    buf[1 + a.len + b.len] = lq;
    const total = 2 + a.len + b.len;

    const span = ast.addString(buf[0..total]) catch return;
    replaceNode(ast, node_idx, .{
        .tag = .string_literal,
        .span = span,
        .data = .{ .none = 0 },
    }, changed);
}

/// 문자열 리터럴의 quote char — `"` / `'` / backtick. 리터럴 형식이 아니면 null.
fn detectQuote(text: []const u8) ?u8 {
    if (text.len < 2) return null;
    const q = text[0];
    if (q != '"' and q != '\'' and q != '`') return null;
    if (text[text.len - 1] != q) return null;
    return q;
}

fn stripQuotes(text: []const u8) []const u8 {
    if (text.len >= 2) {
        if ((text[0] == '"' or text[0] == '\'' or text[0] == '`') and text[text.len - 1] == text[0]) {
            return text[1 .. text.len - 1];
        }
    }
    return text;
}

fn simpleStringLiteralValue(ast: *const Ast, node: Node) ?[]const u8 {
    if (node.tag != .string_literal) return null;
    const value = stripQuotes(ast.getText(node.span));
    for (value) |c| {
        // Avoid changing semantics for escape sequences or unicode case mapping.
        if (c == '\\' or c >= 0x80) return null;
    }
    return value;
}

fn staticMemberName(ast: *const Ast, node: Node) ?[]const u8 {
    if (node.tag != .static_member_expression) return null;
    const e = node.data.extra;
    if (!ast.hasExtra(e, 2)) return null;
    const flags = ast.readExtra(e, 2);
    if ((flags & ast_mod.MemberFlags.optional_chain) != 0) return null;
    const prop_idx: NodeIndex = @fromBackingInt(@intCast(ast.readExtra(e, 1)));
    const prop_ni = @backingInt(prop_idx);
    if (prop_ni >= ast.nodes.items.len) return null;
    const prop = ast.nodes.items[prop_ni];
    return switch (prop.tag) {
        .identifier_reference, .binding_identifier => ast.getText(prop.data.string_ref),
        else => null,
    };
}

fn staticMemberObject(ast: *const Ast, node: Node) ?Node {
    if (node.tag != .static_member_expression) return null;
    const e = node.data.extra;
    if (!ast.hasExtra(e, 2)) return null;
    const obj_idx: NodeIndex = @fromBackingInt(@intCast(ast.readExtra(e, 0)));
    const obj_ni = @backingInt(obj_idx);
    if (obj_ni >= ast.nodes.items.len) return null;
    return ast.nodes.items[obj_ni];
}

fn callHasNoArgs(ast: *const Ast, node: Node) bool {
    const e = node.data.extra;
    if (!ast.hasExtra(e, 3)) return false;
    return ast.readExtra(e, 2) == 0;
}

fn singleStringArg(ast: *const Ast, node: Node) ?[]const u8 {
    const e = node.data.extra;
    if (!ast.hasExtra(e, 3)) return null;
    const args_start = ast.readExtra(e, 1);
    const args_len = ast.readExtra(e, 2);
    if (args_len != 1 or args_start >= ast.extra_data.items.len) return null;
    const arg_idx: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[args_start]));
    const arg_ni = @backingInt(arg_idx);
    if (arg_ni >= ast.nodes.items.len) return null;
    return simpleStringLiteralValue(ast, ast.nodes.items[arg_ni]);
}

fn makeBoolNode(ast: *Ast, value: bool) ?Node {
    const text = if (value) "true" else "false";
    const span = ast.addString(text) catch return null;
    return .{
        .tag = .boolean_literal,
        .span = span,
        .data = .{ .none = 0 },
    };
}

fn foldCall(ast: *Ast, ctx: MinifyCtx, node_idx: u32, node: Node, changed: *bool) void {
    const e = node.data.extra;
    if (!ast.hasExtra(e, 3)) return;
    const flags = ast.readExtra(e, 3);
    if ((flags & ast_mod.CallFlags.optional_chain) != 0) return;

    // IIFE collapse 시도 — `(()=>X)()` / `(()=>{return X})()` → X.
    // oxc `substitute_iife_call` (substitute_alternate_syntax.rs) 의 최소 스펙.
    if (tryFoldIife(ast, ctx, node_idx, e, changed)) return;

    const callee_idx: NodeIndex = @fromBackingInt(@intCast(ast.readExtra(e, 0)));
    const callee_ni = @backingInt(callee_idx);
    if (callee_ni >= ast.nodes.items.len) return;
    const callee = ast.nodes.items[callee_ni];
    const method = staticMemberName(ast, callee) orelse return;
    const object = staticMemberObject(ast, callee) orelse return;

    if (std.mem.eql(u8, method, "toLowerCase") and callHasNoArgs(ast, node)) {
        const value = simpleStringLiteralValue(ast, object) orelse return;
        var buf: [4096]u8 = undefined;
        if (value.len > buf.len) return;
        for (value, 0..) |c, i| buf[i] = std.ascii.toLower(c);
        if (makeQuotedString(ast, buf[0..value.len])) |span| {
            replaceNode(ast, node_idx, .{
                .tag = .string_literal,
                .span = span,
                .data = .{ .none = 0 },
            }, changed);
        }
        return;
    }

    if (std.mem.eql(u8, method, "startsWith")) {
        const value = simpleStringLiteralValue(ast, object) orelse return;
        const prefix = singleStringArg(ast, node) orelse return;
        if (makeBoolNode(ast, std.mem.startsWith(u8, value, prefix))) |bool_node| {
            replaceNode(ast, node_idx, bool_node, changed);
        }
    }
}

/// IIFE collapse — arrow function 만, args/params 0, async 아님, body 가
/// expression(concise) 또는 single-return statement block 인 케이스. callee 의
/// return expression 으로 call_expression 노드를 in-place 대체. function expression
/// 은 `this`/`arguments` 의미가 다르고 hoisted name 도 있어 제외.
///
/// 보수 가드: returned expression 이 object/function/class literal 이면 abandon
/// — codegen 이 statement-context paren wrap 보장 안 함 ('{a:1};' 가 block 으로
/// 파싱되는 statement-level IIFE 회피). expression context (var initializer 등)
/// 가 99%지만 statement 단독 IIFE side-effect 패턴도 존재.
fn tryFoldIife(ast: *Ast, ctx: MinifyCtx, node_idx: u32, e: u32, changed: *bool) bool {
    const args_len = ast.readExtra(e, 2);
    if (args_len != 0) return false;

    const callee_raw = ast.readExtra(e, 0);
    if (callee_raw >= ast.nodes.items.len) return false;
    var owner_raw = callee_raw;
    var hops: usize = 0;
    while (ast.nodes.items[owner_raw].tag == .parenthesized_expression) {
        if (hops >= ast.nodes.items.len) return false;
        hops += 1;
        owner_raw = @backingInt(ast.nodes.items[owner_raw].data.unary.operand);
        if (owner_raw >= ast.nodes.items.len) return false;
    }
    const callee = ast.nodes.items[owner_raw];
    if (callee.tag != .arrow_function_expression) return false;

    const arrow_e = callee.data.extra;
    if (!ast.hasExtra(arrow_e, ast_mod.ArrowExtra.flags)) return false;
    const arrow_flags = ast.readExtra(arrow_e, ast_mod.ArrowExtra.flags);
    if ((arrow_flags & ast_mod.ArrowFlags.is_async) != 0) return false;

    if (ast.functionParams(callee).len != 0) return false;

    const body_idx = ast.functionBodyBlock(callee) orelse return false;
    const body_ni = @backingInt(body_idx);
    if (body_ni >= ast.nodes.items.len) return false;
    const body = ast.nodes.items[body_ni];

    var return_ni: u32 = undefined;
    if (body.tag == .block_statement) {
        const list = body.data.list;
        if (list.len != 1) return false;
        if (list.start >= ast.extra_data.items.len) return false;
        const stmt_raw = ast.extra_data.items[list.start];
        if (stmt_raw >= ast.nodes.items.len) return false;
        const stmt = ast.nodes.items[stmt_raw];
        if (stmt.tag != .return_statement) return false;
        const arg = stmt.data.unary.operand;
        if (arg.isNone()) return false;
        return_ni = @backingInt(arg);
    } else {
        return_ni = body_ni;
    }

    if (return_ni >= ast.nodes.items.len) return false;
    const return_node = ast.nodes.items[return_ni];
    if (ctx.semantic_journal) |journal| if (!journal.recordInlineArrow(ast, owner_raw, node_idx)) return false;

    // 호출 노드 자리를 반환식 노드를 **가리키는** 괄호 노드로 바꾼다. 반환식을 값 복사하면
    // 복사본은 원래 노드의 심볼·참조와 끊긴다 — 이후 패스(한 번만 쓰는 상수 인라인 등)가
    // 분석기 참조로 원래 노드만 고치고 선언을 지워, 복사본이 없는 변수를 가리켰다
    // (`const v = 1; return (() => v)();` → `return v;` ReferenceError, minify 없는 번들 포함).
    // 괄호 노드는 codegen 에서 투명(함수류만 괄호 강제)이라 출력은 같고, object/function/class
    // 를 statement 문맥에서 감싸 `{a:1};` 가 block 으로 파싱되는 위험도 그대로 막는다.
    //
    // **span 은 inner 그대로 유지** — string_literal/template_literal 등은 span 이
    // 곧 source text 위치라 call expression span (`(()=>"hi")()` 전체) 으로 덮으면
    // emit 시 wrong text 가 출력된다. esbuild/oxc 도 inner span 사용.
    ast.nodes.items[node_idx] = .{
        .tag = .parenthesized_expression,
        .span = return_node.span,
        .data = .{ .unary = .{ .operand = @fromBackingInt(@intCast(return_ni)), .flags = 0 } },
    };
    changed.* = true;
    return true;
}

/// x === true → x, x === false → !x, x !== true → !x, x !== false → x
/// 한쪽이 boolean 리터럴이고 다른 쪽이 non-literal이면 축약.
fn simplifyBooleanComparison(
    ast: *Ast,
    node_idx: u32,
    left: Node,
    right: Node,
    left_ni: u32,
    right_ni: u32,
    op: Kind,
) bool {
    // 어느 쪽이 boolean 리터럴인지 판별
    const bool_val: ?bool = if (left.tag == .boolean_literal)
        getBoolValue(ast, left)
    else if (right.tag == .boolean_literal)
        getBoolValue(ast, right)
    else
        null;
    const bv = bool_val orelse return false;

    // 양쪽 다 리터럴이면 foldStrictEquality에서 처리 (여기서는 축약하지 않음)
    const other_ni = if (left.tag == .boolean_literal) right_ni else left_ni;
    const other_raw = ast.nodes.items[other_ni];
    if (other_raw.tag == .boolean_literal or other_raw.tag == .numeric_literal or
        other_raw.tag == .string_literal or other_raw.tag == .null_literal) return false;

    // other가 boolean임이 보장되지 않으면 축약 거부 — `y === true` 와 `y`는 다르다
    // (y=1일 때 y===true는 false, y는 1). `!!x`와 같은 이유로 #1577에서 가드.
    const other = unwrapParens(ast, other_raw);
    if (!isGuaranteedBoolean(ast, other)) return false;

    // x === true → x, x === false → !x
    // x !== true → !x, x !== false → x
    const need_negate = (op == .eq3 and !bv) or (op == .neq2 and bv);

    if (need_negate) {
        // !x — unary_expression을 새로 만들어야 하는데, in-place 수정으로는
        // extra_data에 추가가 필요. addExtra가 실패할 수 있으므로 try 없이 catch 처리.
        const operand_extra = ast.addExtra(other_ni) catch return false;
        _ = ast.addExtra(@backingInt(Kind.bang)) catch return false;
        ast.nodes.items[node_idx] = .{
            .tag = .unary_expression,
            .span = ast.nodes.items[node_idx].span,
            .data = .{ .extra = operand_extra },
        };
    } else {
        // x 그대로
        ast.nodes.items[node_idx] = other;
    }
    return true;
}

fn foldStrictEquality(ast: *const Ast, allocator: std.mem.Allocator, left: Node, right: Node) ?bool {
    // 숫자 === 숫자
    if (left.tag == .numeric_literal and right.tag == .numeric_literal) {
        const a = numeric.parseLiteral(ast, left) orelse return null;
        const b = numeric.parseLiteral(ast, right) orelse return null;
        if (std.math.isNan(a) or std.math.isNan(b)) return false;
        return a == b;
    }
    // boolean === boolean
    if (left.tag == .boolean_literal and right.tag == .boolean_literal) {
        const a = getBoolValue(ast, left);
        const b = getBoolValue(ast, right);
        if (a != null and b != null) return a.? == b.?;
    }
    // null === null
    if (left.tag == .null_literal and right.tag == .null_literal) return true;
    // string === string
    if (left.tag == .string_literal and right.tag == .string_literal) {
        return stringLiteralValuesEqual(allocator, ast.getText(left.span), ast.getText(right.span));
    }
    return null;
}

/// JS string literal equality must compare decoded string values, not raw literal
/// bodies. For example `"Ā"` and `"\u0100"` are the same runtime string.
fn stringLiteralValuesEqual(allocator: std.mem.Allocator, left_raw: []const u8, right_raw: []const u8) ?bool {
    const left = string_escape.decodeJsStringLiteral(allocator, left_raw) catch return null;
    defer allocator.free(left);
    const right = string_escape.decodeJsStringLiteral(allocator, right_raw) catch return null;
    defer allocator.free(right);
    return std.mem.eql(u8, left, right);
}

// ================================================================
// Constant Folding — Unary Expression
// ================================================================

fn foldUnary(ast: *Ast, ctx: MinifyCtx, node_idx: u32, node: Node, changed: *bool) void {
    const e = node.data.extra;
    if (e + 1 >= ast.extra_data.items.len) return;
    const operand_idx: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[e]));
    const op: Kind = @fromBackingInt(@intCast(@as(u8, @truncate(ast.extra_data.items[e + 1]))));
    const operand_ni = @backingInt(operand_idx);
    if (operand_ni >= ast.nodes.items.len) return;
    const operand = ast.nodes.items[operand_ni];

    switch (op) {
        .bang => {
            // !!x → x — inner operand가 이미 boolean일 때만 안전 (#1577).
            // 예: !!(a === b) → a === b. 그러나 !!variable은 ToBoolean 강제변환이
            // 사라지므로 유지해야 함 (undefined/null/0 → false 보존).
            if (operand.tag == .unary_expression) {
                const inner_e = operand.data.extra;
                if (inner_e + 1 < ast.extra_data.items.len) {
                    const inner_op: Kind = @fromBackingInt(@intCast(@as(u8, @truncate(ast.extra_data.items[inner_e + 1]))));
                    if (inner_op == .bang) {
                        const inner_operand_ni = ast.extra_data.items[inner_e];
                        if (inner_operand_ni < ast.nodes.items.len) {
                            const unwrapped = unwrapParens(ast, ast.nodes.items[inner_operand_ni]);
                            if (isGuaranteedBoolean(ast, unwrapped)) {
                                replaceNode(ast, node_idx, unwrapped, changed);
                                return;
                            }
                        }
                    }
                }
            }
            // !true → false, !false → true, !0 → true, !1 → false
            if (evalTruthiness(ast, ctx, operand_idx)) |truthy| {
                const text = if (!truthy) "true" else "false";
                if (ast.addString(text)) |span| {
                    replaceNode(ast, node_idx, .{
                        .tag = .boolean_literal,
                        .span = span,
                        .data = .{ .none = 0 },
                    }, changed);
                } else |_| {}
            }
        },
        .kw_typeof => {
            // typeof "str" → "string", typeof 42 → "number", typeof true → "boolean"
            // typeof null → "object", typeof undefined → "undefined"
            if (foldTypeof(ast, ctx, operand_idx)) |type_str| {
                if (makeQuotedString(ast, type_str)) |span| {
                    replaceNode(ast, node_idx, .{
                        .tag = .string_literal,
                        .span = span,
                        .data = .{ .none = 0 },
                    }, changed);
                }
            }
        },
        .minus => {
            // -리터럴 → 음수 리터럴 (-1 → numeric_literal(-1))
            if (operand.tag == .numeric_literal) {
                if (numeric.parseLiteral(ast, operand)) |val| {
                    if (numeric.formatNumber(ast, -val)) |span| {
                        // binary fold 와 동일한 size 가드: fold 결과가 원본보다 길면
                        // 접지 않는다. `-1e21` 의 {d} 전개(`-1000…0`, 23자)가 원본
                        // `-1e21`(5자)보다 커지는 팽창을 막는다 (esbuild 기준).
                        const orig_len = (node.span.end & ~ast_mod.Ast.STRING_TABLE_BIT) -| (node.span.start & ~ast_mod.Ast.STRING_TABLE_BIT);
                        const new_len = (span.end & ~ast_mod.Ast.STRING_TABLE_BIT) -| (span.start & ~ast_mod.Ast.STRING_TABLE_BIT);
                        if (new_len <= orig_len) {
                            replaceNode(ast, node_idx, .{
                                .tag = .numeric_literal,
                                .span = span,
                                .data = .{ .none = 0 },
                            }, changed);
                        }
                    }
                }
            }
        },
        .plus => {
            // +리터럴 → 그대로 (불필요한 단항 + 제거)
            if (operand.tag == .numeric_literal) {
                replaceNode(ast, node_idx, operand, changed);
            }
        },
        .kw_void => {
            // void 0 → undefined는 minify에서 하지 않음 (codegen에서 처리)
        },
        else => {},
    }
}

// ================================================================
// Helpers
// ================================================================

/// A spelling is not builtin authority. Every attached source SymbolKind
/// shadows the global value; only an actual unresolved read in a static
/// analyzed domain may use the immutable global constants. Scope0 carries
/// the existing propagated eval/with subtree flags, so this is O(1), not a
/// per-identifier scope/reference/AST walk. Graphless contexts keep the read.
fn isUnshadowedGlobalConstant(ast: *const Ast, ctx: MinifyCtx, idx: NodeIndex, name: []const u8) bool {
    if (!ctx.hasSemantic() or idx.isNone() or @backingInt(idx) >= ast.nodes.items.len or
        @backingInt(idx) >= ctx.symbol_ids.len or ctx.symbol_ids[@backingInt(idx)] != null or
        ctx.scopes[0].blocksMangling()) return false;
    const globals = ctx.unresolved_globals orelse return false;
    const node = ast.getNode(idx);
    return node.tag == .identifier_reference and std.mem.eql(u8, ast.identifierNameText(node), name) and globals.contains(name);
}

/// 노드의 truthiness를 정적으로 평가한다. 결정 불가능하면 null.
fn evalTruthiness(ast: *const Ast, ctx: MinifyCtx, idx: NodeIndex) ?bool {
    if (idx.isNone() or @backingInt(idx) >= ast.nodes.items.len) return null;
    const node = ast.getNode(idx);
    return switch (node.tag) {
        .boolean_literal => getBoolValue(ast, node),
        .numeric_literal => blk: {
            const val = numeric.parseLiteral(ast, node) orelse break :blk null;
            if (std.math.isNan(val)) break :blk false;
            break :blk val != 0;
        },
        .null_literal => false,
        .string_literal => blk: {
            const text = stripQuotes(ast.getText(node.span));
            break :blk text.len > 0;
        },
        .identifier_reference => blk: {
            if (isUnshadowedGlobalConstant(ast, ctx, idx, "undefined") or isUnshadowedGlobalConstant(ast, ctx, idx, "NaN")) break :blk false;
            break :blk null;
        },
        .parenthesized_expression => blk: {
            const inner_ni = @backingInt(node.data.unary.operand);
            if (inner_ni >= ast.nodes.items.len) break :blk null;
            break :blk evalTruthiness(ast, ctx, node.data.unary.operand);
        },
        .unary_expression => if (ast.isVoidLiteral(node)) false else null,
        else => null,
    };
}

fn getBoolValue(ast: *const Ast, node: Node) ?bool {
    if (node.tag != .boolean_literal) return null;
    const text = ast.getText(node.span);
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    return null;
}

fn foldTypeof(ast: *const Ast, ctx: MinifyCtx, idx: NodeIndex) ?[]const u8 {
    if (idx.isNone() or @backingInt(idx) >= ast.nodes.items.len) return null;
    const operand = ast.getNode(idx);
    return switch (operand.tag) {
        .string_literal => "string",
        .numeric_literal => "number",
        .boolean_literal => "boolean",
        .null_literal => "object",
        .identifier_reference => blk: {
            if (isUnshadowedGlobalConstant(ast, ctx, idx, "undefined")) break :blk "undefined";
            break :blk null;
        },
        .function_expression, .arrow_function_expression => "function",
        else => null,
    };
}

// ================================================================
// Phase 2: Dead Code Elimination
// ================================================================

/// conditional_expression: false ? a : b → b, true ? a : b → a.
///
/// dead 분기 안 ref 는 `decrementRefsShallow` 로 감산 — function/class body 는 호출 시점
/// 평가라 skip (over-decrement 회피, #3267 N-step4).
fn foldConditional(ast: *Ast, ctx: MinifyCtx, node_idx: u32, node: Node, changed: *bool) void {
    const cond_ni = @backingInt(node.data.ternary.a);
    if (cond_ni >= ast.nodes.items.len) return;

    const truthy = evalTruthiness(ast, ctx, node.data.ternary.a) orelse return;
    const kept = if (truthy) node.data.ternary.b else node.data.ternary.c;
    const dropped = if (truthy) node.data.ternary.c else node.data.ternary.b;
    const kept_ni = @backingInt(kept);
    if (kept_ni >= ast.nodes.items.len) return;
    if (!replaceValueFromChild(ast, ctx, node_idx, kept_ni, changed)) return;
    if (ctx.hasSemantic() and !dropped.isNone()) decrementRefsShallow(ast, ctx, dropped);
}

/// if_statement: if (false) { A } else { B } → B, if (true) { A } → A.
/// dead 분기의 cascade decrement (#3267 N-step4).
fn foldIf(ast: *Ast, ctx: MinifyCtx, node_idx: u32, node: Node, hoisted: *hoisted_vars.HoistedVars, changed: *bool) void {
    const cond_ni = @backingInt(node.data.ternary.a);
    if (cond_ni >= ast.nodes.items.len) return;

    const truthy = evalTruthiness(ast, ctx, node.data.ternary.a) orelse return;
    const kept = if (truthy) node.data.ternary.b else node.data.ternary.c;
    const dropped = if (truthy) node.data.ternary.c else node.data.ternary.b;
    if (kept.isNone()) {
        if (truthy) return;
    } else {
        if (@backingInt(kept) >= ast.nodes.items.len) return;
        if (ast.getNode(kept).tag == .function_declaration) return;
    }
    // `var` 는 실행되지 않는 분기에 있어도 함수 전체에 선언된다. 밖에서 쓰는 이름은 남긴다.
    const left_behind = hoisted.drop(ast, ctx, dropped);
    if (left_behind == .keep) return;
    if (ctx.hasSemantic()) {
        if (ctx.semantic_journal) |journal| {
            const retirable = left_behind == .unused or !journal.ownsGeneratedScope(ast, dropped);
            if (!retirable or !journal.recordDiscardedBranch(ast, node_idx, dropped, kept, truthy)) return hoisted.restore(ast, ctx, dropped);
        }
        if (!dropped.isNone()) decrementRefsShallow(ast, ctx, dropped);
    }
    if (left_behind == .declaration) {
        const declaration = left_behind.declaration;
        if (kept.isNone() or ast.getNode(kept).tag == .empty_statement)
            return replaceNode(ast, node_idx, ast.getNode(declaration), changed);
        if (!hoisted_vars.mergeInto(ast, kept, declaration)) {
            // `if (true) f(); else var x;`
            const branch = &ast.nodes.items[node_idx].data.ternary;
            if (truthy) branch.c = declaration else branch.b = declaration;
            changed.* = true;
            return;
        }
    }
    if (kept.isNone()) {
        replaceNode(ast, node_idx, .{ .tag = .empty_statement, .span = node.span, .data = .{ .none = 0 } }, changed);
    } else {
        replaceNodeFromChild(ast, ctx, node_idx, @backingInt(kept), ast.getNode(kept), changed);
    }
}

/// while (false) { ... } → empty_statement. body cascade (#3267 N-step4).
fn foldWhile(ast: *Ast, ctx: MinifyCtx, node_idx: u32, node: Node, hoisted: *hoisted_vars.HoistedVars, changed: *bool) void {
    const cond_ni = @backingInt(node.data.binary.left);
    if (cond_ni >= ast.nodes.items.len) return;

    const truthy = evalTruthiness(ast, ctx, node.data.binary.left) orelse return;
    if (truthy) return;
    const left_behind = hoisted.drop(ast, ctx, node.data.binary.right);
    if (left_behind == .keep) return;
    if (ctx.hasSemantic()) decrementRefsShallow(ast, ctx, node.data.binary.right);
    replaceNode(ast, node_idx, switch (left_behind) {
        .declaration => |declaration| ast.getNode(declaration),
        else => .{ .tag = .empty_statement, .span = node.span, .data = .{ .none = 0 } },
    }, changed);
}

/// `X` 가 side-effect-free identifier 이고 `undefined`(예약어 식별자)가 아니면 텍스트.
/// member (`a.b`) 는 의도적으로 제외 — getter side-effect 시 2회→1회 평가가
/// observable behavior 변경 (folding 으로 getter 호출 횟수 감소). identifier 만 안전.
fn simpleIdentText(ast: *const Ast, idx: ast_mod.NodeIndex) ?[]const u8 {
    const ni = @backingInt(idx);
    if (ni >= ast.nodes.items.len) return null;
    const n = ast.nodes.items[ni];
    if (n.tag != .identifier_reference) return null;
    const t = ast.getText(n.span);
    if (std.mem.eql(u8, t, "undefined")) return null;
    return t;
}

/// `null` literal 또는 `undefined`(식별자)/`void <expr>` 인지.
fn isNullOrUndefinedLit(ast: *const Ast, ctx: MinifyCtx, idx: ast_mod.NodeIndex) enum { null_lit, undef, no } {
    const ni = @backingInt(idx);
    if (ni >= ast.nodes.items.len) return .no;
    const n = ast.nodes.items[ni];
    switch (n.tag) {
        .null_literal => return .null_lit,
        .identifier_reference => {
            if (isUnshadowedGlobalConstant(ast, ctx, idx, "undefined")) return .undef;
            return .no;
        },
        .unary_expression => {
            // `void <expr>` 는 operand 무관하게 항상 undefined — `void g()` 도 .undef.
            // (dropped 시 decrementRefsShallow 가 operand subtree ref 정확 처리.)
            const e = n.data.extra;
            if (e + 1 >= ast.extra_data.items.len) return .no;
            const op: Kind = @fromBackingInt(@intCast(@as(u8, @truncate(ast.extra_data.items[e + 1]))));
            return if (op == .kw_void) .undef else .no;
        },
        else => return .no,
    }
}

/// `X===null||X===void 0` → `X==null`, `X!==null&&X!==void 0` → `X!=null`
/// (terser/esbuild 표준). X 는 side-effect-free identifier (1회 평가 — 2회→1회
/// 안전). ECMAScript: `X==null` ⟺ X is null 또는 undefined. 매칭 시 true 반환
/// (이 경우 foldLogical skip), 아니면 false.
fn foldNullishCheck(ast: *Ast, ctx: MinifyCtx, node_idx: u32, node: Node, changed: *bool) bool {
    const op: Kind = @fromBackingInt(@intCast(node.data.binary.flags));
    // || → 양쪽 `===`, 결과 `==` / && → 양쪽 `!==`, 결과 `!=`
    const want_cmp: Kind = switch (op) {
        .pipe2 => .eq3,
        .amp2 => .neq2,
        else => return false,
    };
    const result_op: Kind = if (op == .pipe2) .eq2 else .neq;

    const lni = @backingInt(node.data.binary.left);
    const rni = @backingInt(node.data.binary.right);
    if (lni >= ast.nodes.items.len or rni >= ast.nodes.items.len) return false;
    const L = ast.nodes.items[lni];
    const R = ast.nodes.items[rni];
    if (L.tag != .binary_expression or R.tag != .binary_expression) return false;
    if (@as(Kind, @fromBackingInt(@intCast(L.data.binary.flags))) != want_cmp) return false;
    if (@as(Kind, @fromBackingInt(@intCast(R.data.binary.flags))) != want_cmp) return false;

    const lx = simpleIdentText(ast, L.data.binary.left) orelse return false;
    const rx = simpleIdentText(ast, R.data.binary.left) orelse return false;
    if (!std.mem.eql(u8, lx, rx)) return false;

    const lkind = isNullOrUndefinedLit(ast, ctx, L.data.binary.right);
    const rkind = isNullOrUndefinedLit(ast, ctx, R.data.binary.right);
    // {null, undefined} 한 쌍이어야 — (null,null)/(undef,undef) 등은 다른 의미.
    if (!((lkind == .null_lit and rkind == .undef) or (lkind == .undef and rkind == .null_lit)))
        return false;

    // 최종: binary(result_op, X=L.left, null_node). null literal 노드 재사용.
    const keep_null: ast_mod.NodeIndex = if (lkind == .null_lit) L.data.binary.right else R.data.binary.right;
    const keep_x = L.data.binary.left;

    // dropped (semantic 시 cascade): X 중복 ref(R.left) + undefined-side 노드.
    if (ctx.hasSemantic()) {
        decrementRefsShallow(ast, ctx, R.data.binary.left);
        const undef_side = if (lkind == .undef) L.data.binary.right else R.data.binary.right;
        decrementRefsShallow(ast, ctx, undef_side);
    }

    ast.nodes.items[node_idx] = .{
        .tag = .binary_expression,
        .span = node.span,
        .data = .{ .binary = .{
            .left = keep_x,
            .right = keep_null,
            .flags = @backingInt(result_op),
        } },
    };
    changed.* = true;
    return true;
}

/// logical_expression: true && x → x, false && x → false, true || x → true, false || x → x.
/// dropped side 의 cascade decrement (#3267 N-step4).
fn foldLogical(ast: *Ast, ctx: MinifyCtx, node_idx: u32, node: Node, changed: *bool) void {
    const left_ni = @backingInt(node.data.binary.left);
    if (left_ni >= ast.nodes.items.len) return;
    const left = ast.nodes.items[left_ni];
    const op: Kind = @fromBackingInt(@intCast(node.data.binary.flags));

    const truthy = evalTruthiness(ast, ctx, node.data.binary.left) orelse return;
    const semantic = ctx.hasSemantic();

    switch (op) {
        .amp2 => { // &&
            if (truthy) {
                // true && x → x (left literal — 영향 0)
                const right_ni = @backingInt(node.data.binary.right);
                if (right_ni >= ast.nodes.items.len) return;
                _ = replaceValueFromChild(ast, ctx, node_idx, right_ni, changed);
            } else {
                // false && x → false. right (x) drop → cascade.
                if (!replaceValueFromChild(ast, ctx, node_idx, left_ni, changed)) return;
                if (semantic) decrementRefsShallow(ast, ctx, node.data.binary.right);
            }
        },
        .pipe2 => { // ||
            if (truthy) {
                // true || x → true. right (x) drop → cascade.
                if (!replaceValueFromChild(ast, ctx, node_idx, left_ni, changed)) return;
                if (semantic) decrementRefsShallow(ast, ctx, node.data.binary.right);
            } else {
                // false || x → x (left literal — 영향 0)
                const right_ni = @backingInt(node.data.binary.right);
                if (right_ni >= ast.nodes.items.len) return;
                _ = replaceValueFromChild(ast, ctx, node_idx, right_ni, changed);
            }
        },
        .question2 => { // ??
            // null ?? x → x, undefined ?? x → x
            if (left.tag == .null_literal) {
                const right_ni = @backingInt(node.data.binary.right);
                if (right_ni >= ast.nodes.items.len) return;
                _ = replaceValueFromChild(ast, ctx, node_idx, right_ni, changed);
            } else if (left.tag == .identifier_reference) {
                if (isUnshadowedGlobalConstant(ast, ctx, node.data.binary.left, "undefined")) {
                    const right_ni = @backingInt(node.data.binary.right);
                    if (right_ni >= ast.nodes.items.len) return;
                    _ = replaceValueFromChild(ast, ctx, node_idx, right_ni, changed);
                }
            }
        },
        else => {},
    }
}

// ================================================================
// Phase 5: Adjacent Same-Kind Declaration Merge (#1588)
// ================================================================
//
// `var a=1; var b=2;` → `var a=1,b=2;` — 선언당 4-6 바이트 절감.
// 참고: esbuild `mangleStmts`, rolldown `mergeable_declarations.rs`.

// `ast.allocator`는 parse_arena라 `free`가 no-op — watch 재빌드 시 캐시된 모듈의
// arena에 임시 할당이 누적되므로 스택 버퍼만 사용. 상한 초과 블록은 merge 스킵.
const MAX_STMTS_PER_BLOCK: usize = 4096;
const MAX_DECLS_PER_MERGE: usize = 1024;

/// Program/BlockStatement/FunctionBody 내 연속된 같은-kind 선언을 병합한다.
///
/// `skip_nodes`가 주어지면 tree-shake로 마킹된 statement는 accumulator에 넣지 않아
/// merge 대상에서도 제외된다 (statement 자체는 새 리스트에 그대로 남음 — codegen이
/// skip_nodes를 보고 출력을 생략).
fn mergeAdjacentDecls(ast: *Ast, node_idx: u32, node: Node, skip_nodes: ?*const std.DynamicBitSet, shared: *const std.DynamicBitSet, coalesce_exports: bool) void {
    const list = node.data.list;
    if (list.len < 2) return;
    if (list.len > MAX_STMTS_PER_BLOCK) return;
    if (@as(usize, list.start) + list.len > ast.extra_data.items.len) return;

    // 원본 리스트 복사 — 이후 extra_data append가 슬라이스를 무효화할 수 있음.
    var stmts_buf: [MAX_STMTS_PER_BLOCK]u32 = undefined;
    const stmts = stmts_buf[0..list.len];
    @memcpy(stmts, ast.extra_data.items[list.start .. list.start + list.len]);

    var out_buf: [MAX_STMTS_PER_BLOCK]u32 = undefined;
    var out_len: usize = 0;
    var changed = false;

    for (stmts) |stmt_ni| {
        // skip_nodes 마킹된 statement는 merge 후보에서 제외. prev로도, cur로도 취급 안 함.
        // 대신 원본 순서대로 out_buf에 포함 — codegen이 skip_nodes 보고 출력 생략.
        const is_skipped = if (skip_nodes) |s| (stmt_ni < s.capacity() and s.isSet(stmt_ni)) else false;

        if (!is_skipped and tryMergeWithPrev(ast, stmt_ni, out_buf[0..out_len], skip_nodes, shared, coalesce_exports)) {
            changed = true;
            continue;
        }
        out_buf[out_len] = stmt_ni;
        out_len += 1;
    }

    if (!changed) return;

    // 새 리스트를 extra_data 끝에 append — 원본 슬롯은 garbage로 남는다.
    // 두 번째 호출 시엔 이미 merge 완료 상태라 `changed=false`로 조기 반환 → idempotent.
    const new_start = ast.addExtras(out_buf[0..out_len]) catch return;
    ast.nodes.items[node_idx].data = .{
        .list = .{ .start = new_start, .len = @intCast(out_len) },
    };
}

/// `cur_ni`가 `accumulated`의 마지막 non-skipped 선언과 병합 가능하면 병합하고 true 반환.
/// 병합 시: prev의 declarator list를 `[prev_decls ++ cur_decls]`로 확장.
fn tryMergeWithPrev(ast: *Ast, cur_ni: u32, accumulated: []const u32, skip_nodes: ?*const std.DynamicBitSet, shared: *const std.DynamicBitSet, coalesce_exports: bool) bool {
    if (accumulated.len == 0) return false;
    if (cur_ni >= ast.nodes.items.len) return false;
    const cur_info = resolveMergeableVarDecl(ast, cur_ni, coalesce_exports) orelse return false;
    // 두 출력 위치가 공유하는 선언은 병합의 경계다. NodeIndex를 직접 비우거나
    // 다른 선언의 초기화식을 붙이면 다른 부모의 출력·평가 순서까지 바뀐다.
    if (shared.isSet(cur_ni) or shared.isSet(cur_info.vardecl_ni)) return false;

    // prev 탐색 시 skip_nodes 마킹된 항목은 건너뜀 — 이들은 codegen에서도 출력 안 되므로
    // 인접성 기준으로 삼으면 tree-shake 결과와 어긋날 수 있다.
    var prev_ni: u32 = 0;
    var found_prev = false;
    var idx: usize = accumulated.len;
    while (idx > 0) {
        idx -= 1;
        const candidate = accumulated[idx];
        const is_skipped = if (skip_nodes) |s| (candidate < s.capacity() and s.isSet(candidate)) else false;
        if (is_skipped) continue;
        prev_ni = candidate;
        found_prev = true;
        break;
    }
    if (!found_prev) return false;

    if (prev_ni >= ast.nodes.items.len) return false;
    const prev_info = resolveMergeableVarDecl(ast, prev_ni, coalesce_exports) orelse return false;
    if (shared.isSet(prev_ni) or shared.isSet(prev_info.vardecl_ni)) return false;

    // correctness 핵심: export↔non-export 혼합 금지. `export const a=1; const b=2;`
    // 를 한 선언으로 합치면 b 가 잘못 export 되거나 a 가 un-export 됨. 둘 다
    // plain 이거나 둘 다 export-wrapper 일 때만 병합 (단일파일·번들 양쪽 안전).
    if (prev_info.is_export != cur_info.is_export) return false;

    const prev_vd = ast.nodes.items[prev_info.vardecl_ni];
    const cur_vd = ast.nodes.items[cur_info.vardecl_ni];
    const kind_prev = ast.variableDeclarationKind(prev_vd);
    const kind_cur = ast.variableDeclarationKind(cur_vd);
    if (kind_prev != kind_cur) return false;
    // `using`/`await using`: declarator 좌→우로 dispose 스택에 push되고 block 끝에서
    // LIFO로 pop되므로, 개별 선언과 merged 선언의 dispose 순서가 동일 → 안전하게 merge.

    // 병합은 *내부* variable_declaration 의 declarator list 에 수행. export-wrapper
    // 의 경우 prev 의 inner vardecl 에 cur 의 inner declarator 를 이어붙이고 prev
    // wrapper 는 그대로 두면 emit 시 `export const a=1,b=2;` (또는 번들 ctx 에선
    // `const a=1,b=2;`) 로 정상. cur (외곽 노드) 은 아래에서 empty_statement 치환.
    const pe = prev_vd.data.extra;
    const ce = cur_vd.data.extra;
    if (pe + 2 >= ast.extra_data.items.len) return false;
    if (ce + 2 >= ast.extra_data.items.len) return false;

    const p_start = ast.extra_data.items[pe + 1];
    const p_len = ast.extra_data.items[pe + 2];
    const c_start = ast.extra_data.items[ce + 1];
    const c_len = ast.extra_data.items[ce + 2];

    if (@as(usize, p_start) + p_len > ast.extra_data.items.len) return false;
    if (@as(usize, c_start) + c_len > ast.extra_data.items.len) return false;

    const total_len: usize = @as(usize, p_len) + c_len;
    if (total_len > MAX_DECLS_PER_MERGE) return false;

    var buf: [MAX_DECLS_PER_MERGE]u32 = undefined;
    @memcpy(buf[0..p_len], ast.extra_data.items[p_start .. p_start + p_len]);
    @memcpy(buf[p_len..total_len], ast.extra_data.items[c_start .. c_start + c_len]);

    const new_start = ast.addExtras(buf[0..total_len]) catch return false;
    // pe+1/pe+2는 고정 인덱스이므로 addExtras 후에도 직접 쓰기 가능.
    ast.extra_data.items[pe + 1] = new_start;
    ast.extra_data.items[pe + 2] = @intCast(total_len);
    // `cur` 노드를 empty_statement로 교체한다. 이유:
    // 1) idempotency: 같은 AST가 여러 container에 걸쳐 있을 때(module-program /
    //    wrapper-program) 두 번째 container가 동일 pair를 재병합하면 prev에 cur의
    //    declarator가 중복(a,b,b)으로 붙는다.
    // 2) shared-node 안전성: 클래스 lowering처럼 pass1이 중간 function_declaration을
    //    남기고 pass2(`lowerAllFunctionParams`)가 dead/live 양쪽 body를 모두 수정하면,
    //    dead block은 `[var_gestures, var_this]`가 인접해 merge되지만 live block은
    //    `[var_gestures, __classCallCheck, var_this]`로 비인접이다. cur의 list_len만 0으로
    //    비우면(기존 구현) live block의 var_this가 `var ;`로 깨진다. 노드 자체를
    //    empty_statement로 바꾸면 live block은 `;`를 emit하여 구문상 무해하다.
    ast.nodes.items[cur_ni] = .{
        .tag = .empty_statement,
        .span = ast.nodes.items[cur_ni].span,
        .data = .{ .none = 0 },
    };
    return true;
}
