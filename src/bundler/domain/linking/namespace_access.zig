//! Namespace import access analysis — *unified* analyzer for binding_scanner
//! (parse-time, text-based) and linker (link-time, symbol-aware) paths.
//!
//! 통합 설계 (#3680 PR #3736): 두 path 가 동일 함수 `analyzeNamespaceAccessWithIndex` 호출.
//! `symbol_ids` 가 null 이면 text-only mode (binding_scanner 동치),
//! 있으면 symbol-aware mode + text fallback (옵션 A).
//!
//! 둘 다 같은 `NamespaceAccessIndex` 사용 — 두 path 의 결과가 *동일 입력에 대해 동일* 보장.

const std = @import("std");
const Span = @import("../../../lexer/token.zig").Span;
const Scanner = @import("../../../lexer/scanner.zig").Scanner;
const Ast = @import("../../../parser/ast.zig").Ast;
const ast_walk = @import("../../../parser/ast_walk.zig");
const stmt_info_mod = @import("../analysis/stmt_info.zig");
const Reference = @import("../../../semantic/symbol.zig").Reference;

/// namespace 식별자가 member access 이외의 위치에서 사용되는지 판별.
/// `ns.prop`만 사용되면 false (직접 치환 가능), `console.log(ns)` 등이면 true (객체 필요).
pub fn isNamespaceUsedAsValue(allocator: std.mem.Allocator, ast: *const Ast, symbol_ids: []const ?u32, ns_sym_id: u32) bool {
    const node_count = ast.nodes.items.len;
    if (node_count == 0) return false;

    var safe = std.DynamicBitSet.initEmpty(allocator, node_count) catch return true;
    defer safe.deinit();

    for (ast.nodes.items) |node| {
        if (node.tag == .static_member_expression or node.tag == .private_field_expression) {
            const e = node.data.extra;
            if (ast.hasExtra(e, 2)) {
                const obj_idx = ast.readExtra(e, 0);
                if (obj_idx < node_count) safe.set(obj_idx);
            }
        } else if (node.tag == .import_specifier or node.tag == .export_specifier) {
            // The name in `import { ns }` declares it. What `export { ns }` needs depends on its readers.
            const local = if (node.tag == .import_specifier) node.data.binary.right else node.data.binary.left;
            if (!local.isNone() and @backingInt(local) < node_count) safe.set(@backingInt(local));
        }
        // (#4596) ⚠️ `jsx_member_expression` 의 object 는 **의도적으로 safe 로 세지 않는다**.
        // 이 술어의 실제 질문은 "namespace 객체 생성을 생략하고 멤버를 직접 치환할 수 있나" 다
        // (`linker/metadata.zig` 의 force_inline). 그런데 `codegen/jsx.zig::emitJsxMemberExpression`
        // 은 `meta.ns_member_rewrites` 를 보지 않으므로, JSX 가 원형으로 남는 경로
        // (`jsx_runtime = .preserve`) 에서는 `<NS.Root>` 의 `NS` 를 치환하지 못한다. 여기서 safe
        // 로 세면 force_inline 이 켜져 namespace 객체가 생성되지 않는데 출력엔 `<NS.Root>` 가
        // 그대로 남아 **선언 없는 참조**가 된다(`NS.helper()` 같은 static member 만 재작성되는
        // 반쪽 상태). `NamespaceAccessIndex` 가 JSX 멤버를 색인하는 것과 이 술어가 JSX 를
        // escape 로 보는 것은 모순이 아니다 — 전자는 "어떤 export 가 살아야 하나"(tree-shake),
        // 후자는 "객체를 생략해도 되나"(codegen 능력) 라는 서로 다른 질문에 답한다.
        // codegen 이 preserve JSX 멤버 재작성을 지원하게 되면 그때 이 arm 을 추가해야 한다.
    }

    for (symbol_ids, 0..) |maybe_sid, node_i| {
        if (maybe_sid) |sid| {
            if (sid == ns_sym_id) {
                if (node_i < node_count) {
                    const tag = ast.nodes.items[node_i].tag;
                    if (tag == .import_namespace_specifier or tag == .import_default_specifier or
                        tag == .import_specifier or tag == .binding_identifier) continue;
                }
                if (node_i >= node_count or !safe.isSet(node_i)) return true;
            }
        }
    }
    return false;
}

/// namespace 심볼에 대한 AST 수준의 멤버 접근 정밀도 분석 결과 (#1603 Phase 1).
pub const NamespaceAccess = struct {
    kind: Kind,
    /// property → 해당 `ns.prop` 접근이 발생한 top-level stmt 인덱스 목록.
    /// stmt_spans가 전달된 경우에만 채워지며, 없으면 빈 리스트.
    members: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty,
    /// `ns.f()` 처럼 namespace 를 `this` 로 넘기며 부르는 멤버. `opaque` 여도 채운다.
    called: std.StringArrayHashMapUnmanaged(void) = .empty,

    pub const Kind = enum { member_only, @"opaque" };

    pub fn deinit(self: *NamespaceAccess, allocator: std.mem.Allocator) void {
        var it = self.members.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        self.members.deinit(allocator);
        self.called.deinit(allocator);
    }

    fn makeOpaque(self: *NamespaceAccess, allocator: std.mem.Allocator) void {
        var it = self.members.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        self.members.deinit(allocator);
        self.members = .empty;
        self.kind = .@"opaque";
    }
};

/// `analyzeNamespaceAccess` 의 ns_sym_id-독립 인덱스.
/// 같은 AST 를 여러 namespace import 로 분석할 때 공유해 AST 전체 순회를 줄인다 (#1735).
pub const NamespaceAccessIndex = struct {
    /// obj_node_idx → 그 obj 의 멤버를 읽는 노드.
    /// 대상: `static_member_expression` / `private_field_expression` / (#4596)
    /// `jsx_member_expression`. **key/value 노드가 `identifier_reference` 라고 가정하지 말 것** —
    /// JSX 항목은 `jsx_identifier` 이고 symbol_id 가 안 붙어 있을 수 있다.
    member_by_obj: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// `obj.prop()` 와 `obj.prop``` 의 obj_node_idx.
    called_objects: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// import declaration span 범위 — 이 안의 identifier_reference 는 선언이므로 skip.
    decl_ranges: std.ArrayListUnmanaged(DeclRange) = .empty,
    /// text-fallback 색인 (#3680 옵션 A): obj 가 identifier_reference 인 member access 를
    /// `obj_text → [IdentAccess...]` 로 색인. transformer 가 namespace local 의 symbol_id 를
    /// rebind/invalidate 해서 symbol_id 매칭이 0건이 되는 case 의 fallback 전용.
    ///
    /// 키 lifetime: `ast.getText` 결과 (source buffer 또는 string_table 슬라이스). ast 수명 동안만 유효.
    /// 즉 build → analyze 동안 ast 가 mutate (transformer 의 addString 등) 되면 invalidate. 단일 단계 사용 강제.
    accesses_by_obj_text: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(IdentAccess)) = .empty,

    /// escape 색인 (F1 fix): `text → [(node_idx, span_start)...]`.
    /// 대상: 모든 `identifier_reference` + (#4596) JSX 태그 root 인 `jsx_identifier`
    /// (bare `<NS/>` = 값 위치. 소문자 시작 intrinsic 태그는 제외).
    /// text fallback 진입 시 `idents_by_text[local_name]` 의 각 node_idx 가 `member_by_obj` 에
    /// 있으면 member-obj, 없으면 escape (value position) — opaque return 으로 over-prune 회피.
    /// **node_idx 가 `identifier_reference` 라고 가정하지 말 것** — `jsx_identifier` 항목이 섞여
    /// 있고 symbol_ids/rename 테이블에 그대로 넘기면 symbol 이 null 이라 판정이 뒤집힌다.
    idents_by_text: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(IdentRef)) = .empty,
    /// computed_member_expression 의 obj 가 identifier_reference 인 경우 `text → [...]`.
    /// `M[dyn]` 같은 dynamic access — text-only mode 의 escape 감지에 사용 (binding_scanner 동치).
    computed_by_obj_text: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(ComputedObj)) = .empty,

    pub const DeclRange = struct { start: u32, end: u32 };

    pub const IdentAccess = struct {
        obj_node_idx: u32,
        prop_node_idx: u32,
        obj_span_start: u32,
    };

    pub const IdentRef = struct {
        node_idx: u32,
        span_start: u32,
    };

    /// 기본 `build` — 옛 linker 동작 유지 (모든 nodes 순회, 모든 ident text 색인).
    /// 새 caller (binding_scanner) 는 `buildOpt(..., true, &interest_set)` 명시 → orphan 제외, gating 활성.
    pub fn build(allocator: std.mem.Allocator, ast: *const Ast) std.mem.Allocator.Error!NamespaceAccessIndex {
        return buildOpt(allocator, ast, false, null);
    }

    /// computed_member_expression (e.g. `M[dyn]`) 의 obj 가 identifier_reference 인 set.
    /// text-only mode 의 dynamic-access escape 감지에 사용.
    pub const ComputedObj = struct { obj_text_span_start: u32 };

    /// `buildOpt` (C5 perf, PR #3737): `interest_text_set` 가 주어지면 ident text 색인 시
    /// 그 set 에 있는 text 만 색인 — 큰 모듈 (10k+ LOC, 5-20k unique ident text) 에서
    /// `idents_by_text` / `accesses_by_obj_text` / `computed_by_obj_text` 메모리 X10~X100 절감.
    /// null 이면 옛 동작 (모든 text 색인).
    /// `member_by_obj` 와 `decl_ranges` 는 interest 무관 (정확성 필요).
    pub fn buildOpt(
        allocator: std.mem.Allocator,
        ast: *const Ast,
        reachable_only: bool,
        interest_text_set: ?*const std.StringHashMapUnmanaged(void),
    ) std.mem.Allocator.Error!NamespaceAccessIndex {
        var self: NamespaceAccessIndex = .{};
        errdefer self.deinit(allocator);
        const node_count = ast.nodes.items.len;

        // 두 path 정합 — binding_scanner 가 reachable 만 봐서 일치시켜야.
        var reachable_buf: []u32 = &.{};
        var owns_reachable = false;
        defer if (owns_reachable) allocator.free(reachable_buf);

        const NodeIter = struct {
            mode: enum { reachable, all },
            reach: []const u32,
            all_len: usize,
            i: usize = 0,
            pub fn next(it: *@This()) ?u32 {
                if (it.mode == .reachable) {
                    if (it.i >= it.reach.len) return null;
                    const ni = it.reach[it.i];
                    it.i += 1;
                    return ni;
                }
                if (it.i >= it.all_len) return null;
                const ni: u32 = @intCast(it.i);
                it.i += 1;
                return ni;
            }
        };
        var iter: NodeIter = blk: {
            if (reachable_only) {
                reachable_buf = try ast_walk.collectReachableNodeIndices(allocator, ast);
                // ast_walk 가 node_count==0 시 comptime &.{} 반환 — 그건 free 불필요 (사용자 alloc 안 함).
                owns_reachable = reachable_buf.len > 0;
                break :blk .{ .mode = .reachable, .reach = reachable_buf, .all_len = node_count };
            }
            break :blk .{ .mode = .all, .reach = &.{}, .all_len = node_count };
        };

        while (iter.next()) |node_i| {
            if (node_i >= node_count) continue;
            const node = ast.nodes.items[node_i];
            if (node.tag == .static_member_expression or node.tag == .private_field_expression) {
                const e = node.data.extra;
                if (!ast.hasExtra(e, 2)) continue;
                const obj_idx = ast.readExtra(e, 0);
                const prop_idx = ast.readExtra(e, 1);
                if (obj_idx >= node_count or prop_idx >= node_count) continue;
                try self.member_by_obj.put(allocator, obj_idx, node_i);
                // text fallback 색인: obj 가 identifier_reference 인 경우만.
                const obj_node = ast.nodes.items[obj_idx];
                if (obj_node.tag != .identifier_reference) continue;
                const obj_text = try Scanner.decodeIdentifierEscapesAlloc(allocator, ast.getText(obj_node.span));
                if (obj_text.len == 0) continue;
                if (interest_text_set) |s| if (!s.contains(obj_text)) continue;
                const gop = try self.accesses_by_obj_text.getOrPut(allocator, obj_text);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(allocator, .{
                    .obj_node_idx = obj_idx,
                    .prop_node_idx = prop_idx,
                    .obj_span_start = obj_node.span.start,
                });
            } else if (node.tag == .jsx_member_expression) {
                // (#4596) JSX 엘리먼트 이름의 namespace 멤버 접근(`<NS.Root>`)도 static_member_expression
                // 과 동일하게 색인한다. `jsx_member_expression` 은 data.binary { left=object, right=property }.
                //
                // 이 index 가 구축되는 시점은 두 번이다: parse 직후 (parser_metadata.zig — JSX 원본
                // 그대로) 와 transform pre-pass 후 (transform_prepass.zig — 덮어씀, linker 가 읽는 쪽).
                // 후자 AST 에서 classic/automatic JSX 는 이미 `static_member_expression` 으로 lowered 라
                // 위 브랜치가 잡는다. 이 JSX 브랜치가 실제로 유일한 근거가 되는 경우:
                //   - `jsx_runtime = .preserve` — JSX 가 link 시점까지 원형 유지
                //   - parse 직후 1차 pass — 그 결과(`namespace_used_properties`)는 2차 결과와 union
                //     되므로(transform_prepass.zig, counter$4 fix), 2차가 놓쳐도 1차가 보강한다
                // 안 잡으면 "JSX 로만 쓰인 export" 가 미사용으로 판정돼 제거되고, 출력엔 `_jsx(Root)`
                // 참조만 남아 dangling ReferenceError 가 된다.
                const obj_idx: u32 = @backingInt(node.data.binary.left);
                const prop_idx: u32 = @backingInt(node.data.binary.right);
                if (obj_idx >= node_count or prop_idx >= node_count) continue;
                try self.member_by_obj.put(allocator, obj_idx, node_i);
                // text fallback 색인: object 가 root 식별자(jsx_identifier)인 경우만. 중첩
                // `<NS.A.B>` 의 바깥 노드는 object 가 다시 jsx_member 라 skip — 안쪽 노드가 NS→A 를
                // 이미 기록한다(static_member 의 non-identifier obj skip 과 동일 규칙).
                const obj_node = ast.nodes.items[obj_idx];
                if (obj_node.tag != .jsx_identifier) continue;
                const obj_text = try Scanner.decodeIdentifierEscapesAlloc(allocator, ast.getText(obj_node.span));
                if (obj_text.len == 0) continue;
                if (interest_text_set) |s| if (!s.contains(obj_text)) continue;
                const gop = try self.accesses_by_obj_text.getOrPut(allocator, obj_text);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(allocator, .{
                    .obj_node_idx = obj_idx,
                    .prop_node_idx = prop_idx,
                    .obj_span_start = obj_node.span.start,
                });
            } else if (node.tag == .jsx_element) {
                // (#4596) `<NS/>` — namespace 자체가 JSX 태그 = *값* 위치 사용(factory 에 객체째
                // 전달)이다. escape 색인(`idents_by_text`) 은 `identifier_reference` 만 담으므로
                // JSX 태그 root (`jsx_identifier`) 는 보이지 않는다. 위 JSX 멤버 브랜치로 멤버
                // 집합이 non-empty 가 된 뒤에도 이 escape 를 못 보면, `<NS.Root/>` 하나 때문에
                // member_only{Root} 로 좁혀지고 `<NS/>` 는 멤버가 사라진 객체를 받아 undefined
                // 컴포넌트가 된다. 그래서 태그 root 를 escape 후보로 색인한다 — 멤버 접근의
                // object 였다면 `member_by_obj` 에 있어 escape 로 세지 않는다(검사 로직 그대로).
                //
                // `jsx_element` extras[0] = tag_name. tag_name 이 `jsx_member_expression` 이면
                // 위 브랜치가 이미 처리하므로 여기선 bare `jsx_identifier` 만 본다.
                // `hasExtra(base, max_offset)` 는 `base + max_offset < len` — jsx_element 는
                // 5 슬롯(offset 0..4)이므로 최대 offset 은 4.
                const e = node.data.extra;
                if (!ast.hasExtra(e, 4)) continue;
                const name_idx = ast.readExtra(e, 0);
                if (name_idx >= node_count) continue;
                const name_node = ast.nodes.items[name_idx];
                if (name_node.tag != .jsx_identifier) continue;
                const name_text = try Scanner.decodeIdentifierEscapesAlloc(allocator, ast.getText(name_node.span));
                if (name_text.len == 0) continue;
                // 소문자 시작 = intrinsic element (`<div>`) — jsx_lowering 이 string literal 로
                // 낮추므로 값 참조가 아니다 (lowerTagName 의 판정 규칙과 동일하게 유지).
                if (name_text[0] >= 'a' and name_text[0] <= 'z') continue;
                if (interest_text_set) |s| if (!s.contains(name_text)) continue;
                const gop = try self.idents_by_text.getOrPut(allocator, name_text);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(allocator, .{
                    .node_idx = name_idx,
                    .span_start = name_node.span.start,
                });
            } else if (node.tag == .computed_member_expression) {
                // dynamic access — text-only mode 의 escape 감지에 활용.
                const e = node.data.extra;
                if (!ast.hasExtra(e, 0)) continue;
                const obj_idx = ast.readExtra(e, 0);
                if (obj_idx >= node_count) continue;
                const obj_node = ast.nodes.items[obj_idx];
                if (obj_node.tag != .identifier_reference) continue;
                const obj_text = try Scanner.decodeIdentifierEscapesAlloc(allocator, ast.getText(obj_node.span));
                if (obj_text.len == 0) continue;
                if (interest_text_set) |s| if (!s.contains(obj_text)) continue;
                const gop = try self.computed_by_obj_text.getOrPut(allocator, obj_text);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(allocator, .{
                    .obj_text_span_start = obj_node.span.start,
                });
            } else if (node.tag == .identifier_reference) {
                // F1 fix: escape 검사용 — 모든 identifier_reference 의 text 색인.
                const text = try Scanner.decodeIdentifierEscapesAlloc(allocator, ast.getText(node.span));
                if (text.len == 0) continue;
                if (interest_text_set) |s| if (!s.contains(text)) continue;
                const gop = try self.idents_by_text.getOrPut(allocator, text);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(allocator, .{
                    .node_idx = node_i,
                    .span_start = node.span.start,
                });
            } else if (node.tag == .call_expression or node.tag == .tagged_template_expression) {
                const callee = @import("../../../transformer/es_helpers.zig").unwrapTransparentWrappersAst(ast, ast.readExtraNode(node.data.extra, 0));
                if (callee.isNone() or @backingInt(callee) >= node_count) continue;
                const member = ast.nodes.items[@backingInt(callee)];
                if (member.tag != .static_member_expression or !ast.hasExtra(member.data.extra, 0)) continue;
                try self.called_objects.put(allocator, ast.readExtra(member.data.extra, 0), {});
            } else if (node.tag == .import_declaration) {
                try self.decl_ranges.append(allocator, .{ .start = node.span.start, .end = node.span.end });
            }
        }
        return self;
    }

    pub fn deinit(self: *NamespaceAccessIndex, allocator: std.mem.Allocator) void {
        self.member_by_obj.deinit(allocator);
        self.called_objects.deinit(allocator);
        self.decl_ranges.deinit(allocator);
        var it = self.accesses_by_obj_text.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        self.accesses_by_obj_text.deinit(allocator);
        var it2 = self.idents_by_text.valueIterator();
        while (it2.next()) |list| list.deinit(allocator);
        self.idents_by_text.deinit(allocator);
        var it3 = self.computed_by_obj_text.valueIterator();
        while (it3.next()) |list| list.deinit(allocator);
        self.computed_by_obj_text.deinit(allocator);
    }
};

/// namespace 심볼의 모든 참조를 스캔해 member-only 접근 여부와 접근된 프로퍼티 집합을 수집.
///
/// member_only 조건:
///   - 모든 ns 참조가 `static_member_expression` / `private_field_expression`의 object 위치
///   - import specifier / binding_identifier 등 선언 위치는 제외 (참조 아님)
///
/// opaque 처리되는 경우:
///   - 값 전달(`f(ns)`), spread(`{...ns}`), 리플렉션(`Object.keys(ns)`)
///   - computed access (`ns[key]`) — key가 동적이라 정밀도 보장 불가
///
/// 주의: members의 문자열은 `ast.getText` 결과 (source 버퍼 참조). ast 수명 동안만 유효.
pub fn analyzeNamespaceAccess(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    symbol_ids: []const ?u32,
    ns_sym_id: u32,
    /// top-level statement의 source span. 전달하면 각 access의 owning stmt 인덱스를
    /// `members[prop]`에 기록 (#1626 dead-scope gating). null이면 기록하지 않는다.
    stmt_spans: ?[]const Span,
) std.mem.Allocator.Error!NamespaceAccess {
    var index = try NamespaceAccessIndex.build(allocator, ast);
    defer index.deinit(allocator);
    return analyzeNamespaceAccessWithIndex(allocator, ast, symbol_ids, ns_sym_id, stmt_spans, &.{}, &index, null, null);
}

/// `analyzeNamespaceAccess` 의 ns_sym_id-의존 후반부만 분리.
/// 호출자가 `NamespaceAccessIndex` 를 한 번 구축해 여러 namespace 심볼에 재사용 (#1735).
///
/// `ns_local_name` 이 주어지면 (#3680 옵션 A) text fallback 활성화:
/// transformer 가 namespace local 의 symbol_id 를 rebind/invalidate 해 *symbol_id 매칭 0건* 인 경우만
/// text 매칭으로 보강. **symbol_id 매칭이 1건이라도 있으면 fallback skip** — symbol_id 가 정확하다고
/// 신뢰. 이렇게 게이팅 하지 않으면 function param / block-scope 의 같은 이름 binding 도 잡혀
/// shadow false-positive (counter$4 fix 후 #1603 wrapper-barrel lazy 정밀성 회귀).
///
/// 즉 fallback 은 "정상 case (symbol matched > 0) 는 영향 없음, rebind case 만 회복" 의 narrow recovery.
pub fn analyzeNamespaceAccessWithIndex(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    symbol_ids: []const ?u32,
    ns_sym_id: u32,
    stmt_spans: ?[]const Span,
    /// 분석기 참조. 각 참조의 `stmt_idx` 는 **순회 중 들어 있던** 최상위 문장이라, 변환이 만든
    /// 문장(원래 위치 span 을 가진 노드를 옮겨 담은 `_a = ns.x` 등)에서도 맞다. 여기서 문장을
    /// 찾으면 span 추정보다 우선한다 (#4744). 비어 있으면 span 으로만 찾는다.
    references: []const Reference,
    index: *const NamespaceAccessIndex,
    ns_local_name: ?[]const u8,
    /// Knows which members are namespaces themselves. Their members are recorded as paths.
    inner: ?Inner,
) std.mem.Allocator.Error!NamespaceAccess {
    const node_count = ast.nodes.items.len;
    var access: NamespaceAccess = .{ .kind = .member_only };
    errdefer access.deinit(allocator);
    if (node_count == 0) return access;

    // namespace 식별자 노드 → 그 참조가 속한 최상위 문장.
    var stmt_by_node: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer stmt_by_node.deinit(allocator);
    if (stmt_spans != null) {
        for (references) |r| {
            if (@backingInt(r.symbol_id) != ns_sym_id or r.stmt_idx == Reference.NO_STMT) continue;
            try stmt_by_node.put(allocator, @backingInt(r.node_index), r.stmt_idx);
        }
    }

    // symbol_id 매칭 — symbol_ids 가 정확하면 가장 정확. transformer rebind 시 누락 가능.
    var symbol_matched: usize = 0;
    for (symbol_ids, 0..) |maybe_sid, node_i| {
        const sid = maybe_sid orelse continue;
        if (sid != ns_sym_id) continue;
        if (node_i >= node_count) {
            access.makeOpaque(allocator);
            return access;
        }

        const node = ast.nodes.items[node_i];
        const tag = node.tag;
        if (tag == .import_namespace_specifier or tag == .import_default_specifier or
            tag == .import_specifier or tag == .binding_identifier) continue;

        if (isInDecl(node.span.start, node.span.end, index.decl_ranges.items)) continue;

        symbol_matched += 1;
        if (index.member_by_obj.get(@intCast(node_i))) |member| {
            const own = memberName(ast, member);
            const name = if (inner) |namespaces| try namespaces.path(ast, index, member) else own;
            try recordNameInStmt(allocator, &access, name, node.span.start, stmt_spans, stmt_by_node.get(@intCast(node_i)));
            if (name.len == own.len and index.called_objects.contains(@intCast(node_i))) try access.called.put(allocator, name, {});
        } else {
            access.makeOpaque(allocator);
        }
    }

    // text fallback (#3680 옵션 A): **symbol matched = 0 일 때만** 활성화.
    // symbol_id 가 1건이라도 잡았다면 그게 정확 — fallback 으로 shadow 까지 끌어오는 대신 신뢰.
    if (symbol_matched == 0) {
        if (ns_local_name) |local_name| {
            if (local_name.len > 0) {
                // F1 fix: escape 검사 — `idents_by_text[local]` 의 어떤 identifier_reference 가
                // `member_by_obj` 에 없으면 (member-obj 아닌 value-position 사용) opaque 로 처리.
                // 예: `import * as M from 'x'; const ref = M; ref.foo()` — `M` 이 const init 의
                // RHS 로 escape. 안 잡으면 over-prune 으로 dangling.
                if (index.idents_by_text.get(local_name)) |refs| {
                    for (refs.items) |ir| {
                        // decl range 안의 identifier (import specifier 자체 등) 는 skip.
                        if (isInDecl(ir.span_start, ir.span_start + 1, index.decl_ranges.items)) continue;
                        if (!index.member_by_obj.contains(ir.node_idx)) {
                            // escape detected — over-prune 방지 위해 opaque.
                            access.makeOpaque(allocator);
                            break;
                        }
                    }
                }

                if (index.accesses_by_obj_text.get(local_name)) |list| {
                    for (list.items) |ia| {
                        // decl range 의 identifier (import specifier 자체) 는 skip.
                        if (isInDecl(ia.obj_span_start, ia.obj_span_start + 1, index.decl_ranges.items)) continue;
                        try recordAccess(allocator, &access, ast, index, ia, stmt_spans);
                    }
                }
            }
        }
    }

    return access;
}

/// `[start, end)` 가 `decl_ranges` 중 하나의 `[r.start, r.end)` 안에 완전히 포함되는지.
/// span 은 half-open `[start, end)` 컨벤션 — 두 path (symbol_id + text fallback) 의 비교 통일.
fn isInDecl(start: u32, end: u32, decl_ranges: []const NamespaceAccessIndex.DeclRange) bool {
    for (decl_ranges) |r| {
        if (start >= r.start and end <= r.end) return true;
    }
    return false;
}

/// text-only namespace access 분석 (binding_scanner 동치, PR #3736 통합).
/// `symbol_ids = null` 인 호출자가 사용. computed access / escape 검사 포함.
///
/// 결과:
/// - opaque (escape 또는 computed access 존재) → kind=.@"opaque", members={}
/// - member-only → kind=.member_only, members={prop1, prop2, ...}
/// - 사용 안 됨 → kind=.member_only, members={} (= `&.{}` 표현)
pub fn analyzeNamespaceAccessTextOnly(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    index: *const NamespaceAccessIndex,
    ns_local_name: []const u8,
    stmt_spans: ?[]const Span,
) std.mem.Allocator.Error!NamespaceAccess {
    var access: NamespaceAccess = .{ .kind = .member_only };
    errdefer access.deinit(allocator);
    if (ns_local_name.len == 0) return access;

    // 1. computed access — `M[dyn]` 발견 시 즉시 opaque (binding_scanner 동치 line 624-637).
    if (index.computed_by_obj_text.get(ns_local_name)) |list| {
        for (list.items) |co| {
            if (isInDecl(co.obj_text_span_start, co.obj_text_span_start + 1, index.decl_ranges.items)) continue;
            access.makeOpaque(allocator);
            break;
        }
    }

    // 2. escape — identifier_reference 가 member_obj 가 아닌 위치에서 사용 (binding_scanner 동치 line 642-649).
    if (index.idents_by_text.get(ns_local_name)) |refs| {
        for (refs.items) |ir| {
            if (isInDecl(ir.span_start, ir.span_start + 1, index.decl_ranges.items)) continue;
            if (!index.member_by_obj.contains(ir.node_idx)) {
                access.makeOpaque(allocator);
                break;
            }
        }
    }

    // 3. member access 수집.
    if (index.accesses_by_obj_text.get(ns_local_name)) |list| {
        for (list.items) |ia| {
            if (isInDecl(ia.obj_span_start, ia.obj_span_start + 1, index.decl_ranges.items)) continue;
            try recordAccess(allocator, &access, ast, index, ia, stmt_spans);
        }
    }

    return access;
}

fn recordAccess(
    allocator: std.mem.Allocator,
    access: *NamespaceAccess,
    ast: *const Ast,
    index: *const NamespaceAccessIndex,
    found: NamespaceAccessIndex.IdentAccess,
    stmt_spans: ?[]const Span,
) std.mem.Allocator.Error!void {
    try recordNameInStmt(allocator, access, ast.getText(ast.nodes.items[found.prop_node_idx].span), found.obj_span_start, stmt_spans, null);
    if (index.called_objects.contains(found.obj_node_idx)) try access.called.put(allocator, ast.getText(ast.nodes.items[found.prop_node_idx].span), {});
}

/// The name that `member` reads, an `object.name` or `<object.name>`.
fn memberName(ast: *const Ast, member: u32) []const u8 {
    const node = ast.nodes.items[member];
    const name = if (node.tag == .jsx_member_expression) @backingInt(node.data.binary.right) else ast.readExtra(node.data.extra, 1);
    return ast.getText(ast.nodes.items[name].span);
}

/// Follows members that are namespaces themselves: `z.inner.used` is one read of `z`.
pub const Inner = struct {
    linker: *const @import("linker.zig").Linker,
    /// The file whose namespace is read.
    target: @import("../types.zig").ModuleIndex,
    arena: std.mem.Allocator,
    /// The names inside of functions, where they could hide a variable (null: they get other names).
    hidden: ?*const std.StringHashMapUnmanaged(void),
    /// The members that are known to be no namespaces.
    plain: *std.StringHashMapUnmanaged(void),

    fn path(self: Inner, ast: *const Ast, index: *const NamespaceAccessIndex, member: u32) std.mem.Allocator.Error![]const u8 {
        const paths = @import("../symbol/namespace_path.zig");
        var name = memberName(ast, member);
        var node = member;
        while (!self.plain.contains(name)) {
            if (!self.linker.readableNamespace(self.target, name)) {
                try self.plain.put(self.linker.allocator, name, {});
                break;
            }
            const outer = index.member_by_obj.get(node) orelse break;
            // JSX that stays JSX keeps its names.
            if (ast.nodes.items[node].tag != .static_member_expression or ast.nodes.items[outer].tag != .static_member_expression) break;
            var buffer: [paths.max_length]u8 = undefined;
            const read = memberName(ast, outer);
            if (self.hidden) |names| if (names.contains(read)) break;
            // A function that reads `this` is called on its namespace.
            if (index.called_objects.contains(node)) {
                const object = self.linker.exportedNamespace(self.target, name) orelse break;
                if (@import("../graph/export_reads_this.zig").ofExport(self.linker.graph, object, read) == .yes) break;
            }
            // The linker keeps the names of its answers.
            const longer = try self.arena.dupe(u8, paths.join(&buffer, name, read) orelse break);
            if (!self.linker.readableMember(self.target, longer)) break;
            name = longer;
            node = outer;
        }
        return name;
    }
};

/// `known_stmt` 가 있으면(분석기 참조로 찾은 문장) 그것을, 없으면 span 으로 찾은 문장을 기록한다.
/// span 은 소스 위치라 변환이 앞에 끼워 넣은 문장(`var _a;`·`_a = ns.x;`)에서는 원래 위치를 가리켜
/// 엉뚱한 문장이 나온다 — 그러면 트리 셰이커가 실제 사용 문장에서 이 멤버를 못 보고 export 를 지운다.
fn recordNameInStmt(
    allocator: std.mem.Allocator,
    access: *NamespaceAccess,
    name: []const u8,
    obj_span_start: u32,
    stmt_spans: ?[]const Span,
    known_stmt: ?u32,
) std.mem.Allocator.Error!void {
    if (access.kind == .@"opaque") return;
    if (name.len == 0) return;

    const gop = try access.members.getOrPut(allocator, name);
    if (!gop.found_existing) gop.value_ptr.* = .empty;

    if (stmt_spans) |spans| {
        if (known_stmt orelse stmt_info_mod.findStmtForPos(spans, obj_span_start)) |stmt_idx| {
            const list = gop.value_ptr;
            for (list.items) |existing| if (existing == stmt_idx) return;
            try list.append(allocator, stmt_idx);
        }
    }
}
