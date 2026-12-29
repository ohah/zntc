//! 디버그: 트랜스포머가 **새로 만든** 사용자 식별자 노드의 심볼 ID 누락을 찾는다 (#4760).
//!
//! 심볼 기준 블록 스코핑(`symbol_ids` → 코드 생성 `renames`)은 출력 식별자가 모두 제 심볼을
//! 가리켜야 동작한다. 트랜스포머가 사용자 식별자를 새 노드로 다시 만들며 `propagateSymbolId`
//! 를 빠뜨리면 그 노드만 옛 이름으로 나간다(#4703·#4712 의 minify 결함이 이 경우).
//!
//! 판정:
//! - 파서 노드(`< parser_node_count`)는 분석기가 준 심볼을 그대로 가지므로 보지 않는다
//!   (거기서 심볼이 없으면 전역 등 미해결 참조다).
//! - 새 노드 중 이름(리네임 접미사 `$N` 제외)이 모듈에 선언된 심볼 이름과 같으면 "사용자
//!   식별자"로 보고, 심볼 ID 가 없으면 누락이다. 합성 임시 변수(`_a`·`_step` …)는 사용자
//!   이름과 겹치지 않게 만들어지므로 대상이 아니다.
//!
//! `ZNTC_DEBUG_SYMBOL_COVERAGE=1` 일 때만 변환 경로에서 돈다.

const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const Ast = ast_mod.Ast;
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Symbol = @import("../semantic/symbol.zig").Symbol;
const SymbolId = @import("../semantic/symbol.zig").SymbolId;
const SymbolKind = @import("../semantic/symbol.zig").SymbolKind;
const SyntheticKind = @import("../semantic/symbol.zig").SyntheticKind;
const Reference = @import("../semantic/symbol.zig").Reference;
const Scope = @import("../semantic/scope.zig").Scope;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const ScopeKind = @import("../semantic/scope.zig").ScopeKind;
const Span = @import("../lexer/token.zig").Span;
const Scanner = @import("../lexer/scanner.zig").Scanner;
const module_parser = @import("../parser/module.zig");
const NodeSet = ast_walk.NodeMap(void);
const Parents = ast_walk.NodeMap(u32);
const reference_walk = @import("../semantic/reference_walk.zig");

pub const Finding = struct { name: []const u8, tag: Node.Tag };

pub const Report = struct {
    /// 새로 만든 사용자 식별자 노드 수
    new_user_idents: usize = 0,
    /// 그중 심볼 ID 가 없는 노드
    missing: std.ArrayList(Finding) = .empty,
    /// 새 노드인데 **다른 변수의** 심볼을 가진 것 — 심볼 이름과 텍스트(리네임 접미사 제외)가
    /// 다르다. 빠진 심볼보다 위험하다: 심볼 기준 리네임이 엉뚱한 변수를 따라간다 (#4763).
    wrong: std.ArrayList(Finding) = .empty,

    pub fn deinit(self: *Report, allocator: std.mem.Allocator) void {
        self.missing.deinit(allocator);
        self.wrong.deinit(allocator);
    }
};

/// `x$12` → `x`. 접미사가 없으면 그대로.
fn baseName(name: []const u8) []const u8 {
    const dollar = std.mem.lastIndexOfScalar(u8, name, '$') orelse return name;
    if (dollar == 0 or dollar + 1 == name.len) return name;
    for (name[dollar + 1 ..]) |c| {
        if (c < '0' or c > '9') return name;
    }
    return name[0..dollar];
}

const Ctx = struct {
    allocator: std.mem.Allocator,
    ast: *const Ast,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    /// 합성 생성 함수가 만든 노드 — 사용자 이름을 빌려 써도 사용자 식별자가 아니다.
    synthetic: ?*const std.AutoHashMapUnmanaged(u32, void),
    names: *const std.StringHashMapUnmanaged(void),
    symbols: []const Symbol,
    report: *Report,
    /// 속성·키 자리의 식별자 — 변수가 아니라 이름이므로 세지 않는다.
    name_positions: std.AutoHashMapUnmanaged(u32, void) = .empty,
    oom: bool = false,

    fn ownsName(ctx: *Ctx, name: []const u8) bool {
        const base = baseName(name);
        const decoded = Scanner.decodeIdentifierEscapesAlloc(ctx.allocator, base) catch {
            ctx.oom = true;
            return false;
        };
        defer if (decoded.ptr != base.ptr) ctx.allocator.free(decoded);
        return ctx.names.contains(decoded);
    }

    fn markName(ctx: *Ctx, idx: NodeIndex) void {
        if (idx.isNone()) return;
        if (ctx.ast.getNode(idx).tag == .computed_property_key) return;
        ctx.name_positions.put(ctx.allocator, @backingInt(idx), {}) catch {
            ctx.oom = true;
        };
    }
};

fn visit(ctx: *Ctx, idx: NodeIndex, node: Node) ast_walk.WalkAction {
    switch (node.tag) {
        .identifier_reference, .binding_identifier, .assignment_target_identifier => {},
        // `o.x` 의 x, `{ k: v }`·`{ k: pattern }` 의 k, 메서드·필드 이름은 변수가 아니다.
        // 축약형(`{ x }`)은 키가 곧 값 참조라 센다.
        .static_member_expression => {
            ctx.markName(@fromBackingInt(@intCast(ctx.ast.extra_data.items[node.data.extra + 1])));
            return .descend;
        },
        .object_property, .binding_property => {
            const k = node.data.binary.left;
            const v = node.data.binary.right;
            if (!v.isNone() and v != k) ctx.markName(k);
            return .descend;
        },
        .method_definition, .property_definition, .accessor_property => {
            ctx.markName(@fromBackingInt(@intCast(ctx.ast.extra_data.items[node.data.extra])));
            return .descend;
        },
        // 공용 순회는 export 지정자 목록으로 내려가지 않는다 — 로컬 export(`export { a as b }`)의
        // 로컬 쪽은 변수 참조라 직접 본다. 내보내는 이름(`b`)은 변수가 아니다.
        .export_named_declaration => {
            const e = node.data.extra;
            const source = ctx.ast.extra_data.items[e + 3];
            if (source != @backingInt(NodeIndex.none)) return .descend;
            const specs_start = ctx.ast.extra_data.items[e + 1];
            const specs_len = ctx.ast.extra_data.items[e + 2];
            for (ctx.ast.extra_data.items[specs_start .. specs_start + specs_len]) |raw| {
                const spec = ctx.ast.getNode(@fromBackingInt(@intCast(raw)));
                if (spec.tag != .export_specifier) continue;
                const local = spec.data.binary.left;
                if (local.isNone()) continue;
                if (local != spec.data.binary.right) ctx.markName(spec.data.binary.right);
                _ = checkIdentifier(ctx, local, ctx.ast.getNode(local));
            }
            return .descend;
        },
        .export_all_declaration => {
            const extra = node.data.extra;
            if (extra <= ctx.ast.extra_data.items.len and
                ctx.ast.extra_data.items.len - extra >= 4)
            {
                const exported_name: NodeIndex = @fromBackingInt(
                    @intCast(ctx.ast.extra_data.items[extra]),
                );
                if (!exported_name.isNone() and @backingInt(exported_name) < ctx.ast.nodes.items.len)
                    ctx.markName(exported_name);
            }
            return .descend;
        },
        else => return .descend,
    }
    return checkIdentifier(ctx, idx, node);
}

fn checkIdentifier(ctx: *Ctx, idx: NodeIndex, node: Node) ast_walk.WalkAction {
    switch (node.tag) {
        .identifier_reference, .binding_identifier, .assignment_target_identifier => {},
        else => return .descend,
    }
    const i = @backingInt(idx);
    if (i < ctx.parser_node_count) return .descend;
    if (ctx.synthetic) |set| {
        if (set.contains(i)) return .descend;
    }
    if (ctx.name_positions.contains(i)) return .descend;
    const name = ctx.ast.getText(node.data.string_ref);
    const sym = if (i < ctx.symbol_ids.len) ctx.symbol_ids[i] else null;
    if (sym) |sid| {
        if (sid >= ctx.symbols.len or !Scanner.identifierNamesEqual(baseName(exactSymbolName(ctx.ast, &ctx.symbols[sid])), baseName(name))) {
            ctx.report.wrong.append(ctx.allocator, .{ .name = name, .tag = node.tag }) catch {
                ctx.oom = true;
            };
        }
    }
    if (!ctx.ownsName(name)) return .descend;
    ctx.report.new_user_idents += 1;
    if (sym == null) ctx.report.missing.append(ctx.allocator, .{ .name = name, .tag = node.tag }) catch {
        ctx.oom = true;
    };
    return .descend;
}

pub fn check(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    synthetic: ?*const std.AutoHashMapUnmanaged(u32, void),
) std.mem.Allocator.Error!Report {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(allocator);
    // `x` and `\u0078` are one name, so names are compared after decoding.
    var decoded = std.heap.ArenaAllocator.init(allocator);
    defer decoded.deinit();
    for (symbols) |*sym| try names.put(allocator, try Scanner.decodeIdentifierEscapesAlloc(decoded.allocator(), baseName(exactSymbolName(ast, sym))), {});

    var report: Report = .{};
    errdefer report.deinit(allocator);
    var ctx: Ctx = .{
        .allocator = allocator,
        .ast = ast,
        .parser_node_count = parser_node_count,
        .symbol_ids = symbol_ids,
        .synthetic = synthetic,
        .names = &names,
        .symbols = symbols,
        .report = &report,
    };
    defer ctx.name_positions.deinit(allocator);
    try ast_walk.walkPreorderIterative(allocator, ast, root, &ctx, visit);
    if (ctx.oom) return error.OutOfMemory;
    return report;
}

/// Exact post-transform semantic identity audit. This deliberately includes
/// synthetic identifiers; spelling and `synthetic_idents` are not evidence of
/// which binding a node denotes.
const no_legacy_debt_fingerprint: u64 = 0xcbf29ce484222325;

pub const ExactReport = struct {
    generated_bindings: usize = 0,
    generated_references: usize = 0,
    /// Live transform-created scopes whose AST owner is reachable and valid.
    generated_scope_owners_checked: usize = 0,
    external_references: usize = 0,
    missing_binding: usize = 0,
    invalid_reference_node: usize = 0,
    unreachable_reference: usize = 0,
    ambiguous_ast_parent: usize = 0,
    cyclic_ast_edges: usize = 0,
    invalid_ast_root: usize = 0,
    invalid_ast_edge: usize = 0,
    invalid_ast_layout: usize = 0,
    shadowed_external_reference: usize = 0,
    invalid_id: usize = 0,
    missing_reference: usize = 0,
    duplicate_reference: usize = 0,
    identity_mismatch: usize = 0,
    binding_scope_mismatch: usize = 0,
    binding_scope_unknown: usize = 0,
    invalid_scope: usize = 0,
    reference_scope_mismatch: usize = 0,
    reference_statement_mismatch: usize = 0,
    reference_scope_statement_alias: usize = 0,
    reference_node_use_alias: usize = 0,
    declaration_scope_mismatch: usize = 0,
    declaration_identity_mismatch: usize = 0,
    declaration_anchor_mismatch: usize = 0,
    declaration_anchors_checked: usize = 0,
    scope_map_mismatch: usize = 0,
    scope_owner_mismatch: usize = 0,
    scope_owner_parent_mismatch: usize = 0,
    duplicate_scope_owner: usize = 0,
    scope_strictness_mismatch: usize = 0,
    namespace_iife_params: usize = 0,
    namespace_iife_param_mismatch: usize = 0,
    enum_iife_params: usize = 0,
    enum_iife_param_mismatch: usize = 0,
    helper_symbol_mismatch: usize = 0,
    scope_resolution_mismatch: usize = 0,
    invisible_reference: usize = 0,
    unclassified_reference: usize = 0,
    reference_count_mismatch: usize = 0,
    write_count_mismatch: usize = 0,
    legacy_debt_fingerprint: u64 = no_legacy_debt_fingerprint,
    first_missing_binding: ?ExactFinding = null,
    first_missing_reference: ?ExactFinding = null,
    first_declaration_anchor_mismatch: ?ExactFinding = null,
    first_unclassified_reference: ?ExactFinding = null,
    first_scope_owner_mismatch: ?ScopeOwnerFinding = null,
    first_scope_owner_parent_mismatch: ?ScopeOwnerFinding = null,
    first_duplicate_scope_owner: ?ScopeOwnerFinding = null,
    first_scope_strictness_mismatch: ?ScopeStrictnessFinding = null,
    first_scope_map_mismatch: ?ScopeMapFinding = null,
    first_ambiguous_ast_parent: ?AstParentFinding = null,
    first_invalid_ast_root: ?u32 = null,
    first_invalid_ast_edge: ?AstEdgeFinding = null,
    first_invalid_ast_layout: ?AstLayoutFinding = null,
    first_reference_statement_mismatch: ?ReferenceStatementFinding = null,
    first_reference_scope_statement_alias: ?ReferenceScopeStatementAliasFinding = null,
    first_reference_node_use_alias: ?ReferenceNodeUseAliasFinding = null,
    first_shadowed_external_reference: ?ExactFinding = null,

    fn isObservationField(comptime name: []const u8) bool {
        return std.mem.eql(u8, name, "generated_bindings") or
            std.mem.eql(u8, name, "generated_references") or
            std.mem.eql(u8, name, "generated_scope_owners_checked") or
            std.mem.eql(u8, name, "external_references") or
            std.mem.eql(u8, name, "declaration_anchors_checked") or
            std.mem.eql(u8, name, "namespace_iife_params") or
            std.mem.eql(u8, name, "enum_iife_params") or
            std.mem.eql(u8, name, "legacy_debt_fingerprint");
    }

    fn isDiagnosticField(comptime name: []const u8) bool {
        @setEvalBranchQuota(4000);
        return std.mem.eql(u8, name, "first_missing_binding") or
            std.mem.eql(u8, name, "first_missing_reference") or
            std.mem.eql(u8, name, "first_declaration_anchor_mismatch") or
            std.mem.eql(u8, name, "first_unclassified_reference") or
            std.mem.eql(u8, name, "first_scope_owner_mismatch") or
            std.mem.eql(u8, name, "first_scope_owner_parent_mismatch") or
            std.mem.eql(u8, name, "first_duplicate_scope_owner") or
            std.mem.eql(u8, name, "first_scope_strictness_mismatch") or
            std.mem.eql(u8, name, "first_scope_map_mismatch") or
            std.mem.eql(u8, name, "first_ambiguous_ast_parent") or
            std.mem.eql(u8, name, "first_invalid_ast_root") or
            std.mem.eql(u8, name, "first_invalid_ast_edge") or
            std.mem.eql(u8, name, "first_invalid_ast_layout") or
            std.mem.eql(u8, name, "first_reference_statement_mismatch") or
            std.mem.eql(u8, name, "first_reference_scope_statement_alias") or
            std.mem.eql(u8, name, "first_reference_node_use_alias") or
            std.mem.eql(u8, name, "first_shadowed_external_reference");
    }

    pub const SchemaCounts = struct {
        invariant_counters: usize = 0,
        observation_fields: usize = 0,
        diagnostic_fields: usize = 0,
    };

    /// Expose the complete report classification so the integration gate can
    /// prove its explicit zero-counter list still covers the emitted schema.
    /// A new field changes one of these counts and requires an intentional
    /// update to the independent fixture-gate expectations.
    pub fn schemaCounts() SchemaCounts {
        var counts: SchemaCounts = .{};
        const info = @typeInfo(ExactReport).@"struct";
        inline for (info.field_names, info.field_types) |name, field_type| {
            if (comptime isObservationField(name)) {
                if (comptime std.mem.eql(u8, name, "legacy_debt_fingerprint")) {
                    if (comptime field_type != u64) @compileError("ExactReport legacy fingerprint must remain u64");
                } else if (comptime field_type != usize) {
                    @compileError("ExactReport observation fields must remain usize except the legacy fingerprint");
                }
                counts.observation_fields += 1;
            } else if (comptime isDiagnosticField(name)) {
                const diagnostic_schema = comptime exactDiagnosticFieldSchema(name);
                if (comptime field_type != diagnostic_schema.expected_type)
                    @compileError("ExactReport diagnostic field payload type changed");
                counts.diagnostic_fields += 1;
            } else {
                if (comptime field_type != usize) @compileError("unclassified ExactReport field");
                counts.invariant_counters += 1;
            }
        }
        return counts;
    }

    /// Stable schema signature pinned independently by the integration gate.
    /// Counts alone cannot detect one field replacing another or changing its payload shape.
    pub fn schemaFingerprint() u64 {
        var hash: u64 = 0xcbf29ce484222325;
        feedSchemaFingerprint(&hash, "zntc.ExactReport/v2\x00");
        const info = @typeInfo(ExactReport).@"struct";
        inline for (info.field_names, info.field_types) |name, field_type| {
            const category = if (comptime isObservationField(name))
                "observation"
            else if (comptime isDiagnosticField(name))
                "diagnostic"
            else
                "invariant";
            const shape = if (comptime isDiagnosticField(name))
                exactDiagnosticFieldSchema(name).fingerprint_shape
            else if (comptime std.mem.eql(u8, name, "legacy_debt_fingerprint"))
                "u64"
            else if (comptime field_type == usize)
                "usize"
            else
                @compileError("unclassified ExactReport field type shape");
            feedSchemaFingerprint(&hash, name);
            feedSchemaFingerprint(&hash, "\x00");
            feedSchemaFingerprint(&hash, category);
            feedSchemaFingerprint(&hash, "\x00");
            feedSchemaFingerprint(&hash, shape);
            feedSchemaFingerprint(&hash, "\n");
        }
        return hash;
    }

    /// Output graph identity precedes physical emitted-name allocation. Keep
    /// a lexical collision observable here: it must be resolved by the final
    /// name consumer, not turned into a missing or different binding identity.
    /// This exception does not change isClean(), counters, details, or report printing.
    pub fn hasCompleteOutputIdentityBeforeNames(self: ExactReport) bool {
        if (self.legacy_debt_fingerprint != no_legacy_debt_fingerprint) return false;
        if ((self.shadowed_external_reference == 0) != (self.first_shadowed_external_reference == null)) return false;
        const info = @typeInfo(ExactReport).@"struct";
        inline for (info.field_names, info.field_types) |name, field_type| {
            if (comptime isObservationField(name)) continue;
            if (comptime std.mem.eql(u8, name, "shadowed_external_reference") or
                std.mem.eql(u8, name, "first_shadowed_external_reference")) continue;
            if (comptime isDiagnosticField(name)) {
                if (@field(self, name) != null) return false;
                continue;
            }
            if (comptime field_type != usize) @compileError("unclassified ExactReport output-identity field");
            if (@field(self, name) != 0) return false;
        }
        return true;
    }

    /// Observations are allowed to be nonzero. Every other numeric field is
    /// an invariant counter and fails closed by default, so adding a new
    /// counter cannot silently leave the aggregate exact-coverage gate green.
    pub fn isClean(self: ExactReport) bool {
        if (self.legacy_debt_fingerprint != no_legacy_debt_fingerprint) return false;
        const info = @typeInfo(ExactReport).@"struct";
        inline for (info.field_names, info.field_types) |name, field_type| {
            if (comptime isObservationField(name)) continue;
            if (comptime isDiagnosticField(name)) {
                if (@field(self, name) != null) return false;
                continue;
            }
            if (comptime field_type != usize) @compileError("unclassified ExactReport field; classify it as an observation, diagnostic, or usize invariant counter");
            if (@field(self, name) != 0) return false;
        }
        return true;
    }
};

fn feedSchemaFingerprint(hash: *u64, bytes: []const u8) void {
    for (bytes) |byte| {
        hash.* ^= byte;
        hash.* *%= 0x100000001b3;
    }
}

pub const ExactFinding = struct {
    name: []const u8,
    tag: Node.Tag,
    node_index: u32,
    span_start: u32,
};

pub const ScopeOwnerFinding = struct {
    node_index: u32,
    tag: Node.Tag,
    issue: []const u8,
    scope_id: ?u32 = null,
    expected_kind: ?ScopeKind = null,
    actual_kind: ?ScopeKind = null,
    expected_parent_scope_id: ?u32 = null,
    actual_parent_scope_id: ?u32 = null,
    first_owner_node_index: ?u32 = null,
};

pub const ScopeStrictnessFinding = struct {
    scope_id: u32,
    parent_scope_id: ?u32 = null,
    issue: []const u8,
};

pub const ScopeMapFinding = struct {
    issue: []const u8,
    scope_id: ?u32 = null,
    symbol_id: ?u32 = null,
    name: ?[]const u8 = null,
};

pub const AstParentFinding = struct {
    node_index: u32,
    first_parent: ?u32,
    additional_parent: u32,
};

pub const ReferenceStatementFinding = struct {
    node_index: u32,
    reference_stmt_idx: ?u32,
    expected_stmt_idx: ?u32,
    first_parent: ?u32 = null,
    additional_parent: ?u32 = null,
};

pub const ReferenceScopeStatementAliasFinding = struct {
    node_index: u32,
    first_parent: u32,
    additional_parent: u32,
    first_owner: u32,
    additional_owner: u32,
    first_statement_index: u32,
    additional_statement_index: u32,
};

pub const ReferenceNodeUseAliasFinding = struct {
    node_index: u32,
    name: []const u8,
    tag: Node.Tag,
    span_start: u32,
    first_parent: u32,
    first_parent_tag: Node.Tag,
    additional_parent: u32,
    additional_parent_tag: Node.Tag,
    additional_uses: usize,
};

pub const AstEdgeFinding = struct {
    parent_node_index: u32,
    parent_tag: Node.Tag,
    child_node_index: u32,
};

pub const AstLayoutIssue = enum {
    list_range,
    extra_child_slot,
    enum_prelude_kind,
    extra_list_descriptor,
    extra_list_range,
};

pub const AstLayoutFinding = struct {
    node_index: u32,
    tag: Node.Tag,
    issue: AstLayoutIssue,
    data_index: ?usize = null,
};

const ExactDiagnosticFieldSchema = struct {
    expected_type: type,
    fingerprint_shape: []const u8,
};

fn exactDiagnosticFieldSchema(comptime name: []const u8) ExactDiagnosticFieldSchema {
    @setEvalBranchQuota(20_000);
    if (comptime std.mem.eql(u8, name, "first_missing_binding") or
        std.mem.eql(u8, name, "first_missing_reference") or
        std.mem.eql(u8, name, "first_declaration_anchor_mismatch") or
        std.mem.eql(u8, name, "first_unclassified_reference") or
        std.mem.eql(u8, name, "first_shadowed_external_reference"))
        return .{ .expected_type = ?ExactFinding, .fingerprint_shape = "optional<ExactFinding>" };
    if (comptime std.mem.eql(u8, name, "first_scope_owner_mismatch") or
        std.mem.eql(u8, name, "first_scope_owner_parent_mismatch") or
        std.mem.eql(u8, name, "first_duplicate_scope_owner"))
        return .{ .expected_type = ?ScopeOwnerFinding, .fingerprint_shape = "optional<ScopeOwnerFinding>" };
    if (comptime std.mem.eql(u8, name, "first_scope_strictness_mismatch"))
        return .{ .expected_type = ?ScopeStrictnessFinding, .fingerprint_shape = "optional<ScopeStrictnessFinding>" };
    if (comptime std.mem.eql(u8, name, "first_scope_map_mismatch"))
        return .{ .expected_type = ?ScopeMapFinding, .fingerprint_shape = "optional<ScopeMapFinding>" };
    if (comptime std.mem.eql(u8, name, "first_ambiguous_ast_parent"))
        return .{ .expected_type = ?AstParentFinding, .fingerprint_shape = "optional<AstParentFinding>" };
    if (comptime std.mem.eql(u8, name, "first_invalid_ast_root"))
        return .{ .expected_type = ?u32, .fingerprint_shape = "optional<u32>" };
    if (comptime std.mem.eql(u8, name, "first_invalid_ast_edge"))
        return .{ .expected_type = ?AstEdgeFinding, .fingerprint_shape = "optional<AstEdgeFinding>" };
    if (comptime std.mem.eql(u8, name, "first_invalid_ast_layout"))
        return .{ .expected_type = ?AstLayoutFinding, .fingerprint_shape = "optional<AstLayoutFinding>" };
    if (comptime std.mem.eql(u8, name, "first_reference_statement_mismatch"))
        return .{ .expected_type = ?ReferenceStatementFinding, .fingerprint_shape = "optional<ReferenceStatementFinding>" };
    if (comptime std.mem.eql(u8, name, "first_reference_scope_statement_alias"))
        return .{ .expected_type = ?ReferenceScopeStatementAliasFinding, .fingerprint_shape = "optional<ReferenceScopeStatementAliasFinding>" };
    if (comptime std.mem.eql(u8, name, "first_reference_node_use_alias"))
        return .{ .expected_type = ?ReferenceNodeUseAliasFinding, .fingerprint_shape = "optional<ReferenceNodeUseAliasFinding>" };
    @compileError("unmapped ExactReport diagnostic field type shape");
}

fn invalidExactAstLayout(ast: *const Ast, node_index: u32) ?AstLayoutFinding {
    const node = ast.nodes.items[node_index];
    const extras = ast.extra_data.items;
    switch (Node.Tag.dataKind(node.tag)) {
        .leaf, .unary, .binary, .ternary => return null,
        .list => {
            const start: usize = node.data.list.start;
            const len: usize = node.data.list.len;
            if (start > extras.len or len > extras.len - start) return .{
                .node_index = node_index,
                .tag = node.tag,
                .issue = .list_range,
                .data_index = start,
            };
        },
        .extra => {
            const base: usize = node.data.extra;
            for (Node.Tag.extraChildOffsets(node.tag)) |offset| {
                const relative_index: usize = offset;
                if (base > extras.len or relative_index >= extras.len - base) return .{
                    .node_index = node_index,
                    .tag = node.tag,
                    .issue = .extra_child_slot,
                    .data_index = base,
                };
            }
            if (node.tag == .ts_enum_declaration) {
                const prelude = ast.readExtraNode(node.data.extra, ast_mod.EnumExtra.runtime_prelude);
                if (!prelude.isNone() and @backingInt(prelude) < ast.nodes.items.len and ast.getNode(prelude).tag != .block_statement) return .{
                    .node_index = node_index,
                    .tag = node.tag,
                    .issue = .enum_prelude_kind,
                    .data_index = base + ast_mod.EnumExtra.runtime_prelude,
                };
            }
            for (Node.Tag.extraListOffsets(node.tag)) |offsets| {
                const start_offset: usize = offsets[0];
                const len_offset: usize = offsets[1];
                if (base > extras.len or start_offset >= extras.len - base or len_offset >= extras.len - base) return .{
                    .node_index = node_index,
                    .tag = node.tag,
                    .issue = .extra_list_descriptor,
                    .data_index = base,
                };
                const start_index = base + start_offset;
                const len_index = base + len_offset;
                const start: usize = extras[start_index];
                const len: usize = extras[len_index];
                if (start > extras.len or len > extras.len - start) return .{
                    .node_index = node_index,
                    .tag = node.tag,
                    .issue = .extra_list_range,
                    .data_index = start,
                };
            }
        },
    }
    return null;
}

fn recordScopeOwnerMismatch(
    report: *ExactReport,
    node_index: u32,
    tag: Node.Tag,
    issue: []const u8,
    scope_id: ?u32,
    expected_kind: ?ScopeKind,
    actual_kind: ?ScopeKind,
) void {
    report.scope_owner_mismatch += 1;
    if (report.first_scope_owner_mismatch == null) report.first_scope_owner_mismatch = .{
        .node_index = node_index,
        .tag = tag,
        .issue = issue,
        .scope_id = scope_id,
        .expected_kind = expected_kind,
        .actual_kind = actual_kind,
    };
}

fn recordScopeOwnerParentMismatch(
    report: *ExactReport,
    node_index: u32,
    tag: Node.Tag,
    scope_id: u32,
    expected_parent_scope_id: ?u32,
    actual_parent_scope_id: ?u32,
) void {
    report.scope_owner_mismatch += 1;
    report.scope_owner_parent_mismatch += 1;
    if (report.first_scope_owner_parent_mismatch == null) report.first_scope_owner_parent_mismatch = .{
        .node_index = node_index,
        .tag = tag,
        .issue = "owner-parent-scope",
        .scope_id = scope_id,
        .expected_parent_scope_id = expected_parent_scope_id,
        .actual_parent_scope_id = actual_parent_scope_id,
    };
    if (report.first_scope_owner_mismatch == null) report.first_scope_owner_mismatch = .{
        .node_index = node_index,
        .tag = tag,
        .issue = "owner-parent-scope",
        .scope_id = scope_id,
        .expected_parent_scope_id = expected_parent_scope_id,
        .actual_parent_scope_id = actual_parent_scope_id,
    };
}

fn recordDuplicateScopeOwner(
    report: *ExactReport,
    node_index: u32,
    tag: Node.Tag,
    scope_id: u32,
    first_owner_node_index: u32,
) void {
    report.duplicate_scope_owner += 1;
    if (report.first_duplicate_scope_owner == null) report.first_duplicate_scope_owner = .{
        .node_index = node_index,
        .tag = tag,
        .issue = "duplicate-reachable-scope-owner",
        .scope_id = scope_id,
        .first_owner_node_index = first_owner_node_index,
    };
}

fn recordScopeStrictnessMismatch(
    report: *ExactReport,
    scope_id: u32,
    parent_scope_id: ?u32,
    issue: []const u8,
) void {
    report.scope_strictness_mismatch += 1;
    if (report.first_scope_strictness_mismatch == null) report.first_scope_strictness_mismatch = .{
        .scope_id = scope_id,
        .parent_scope_id = parent_scope_id,
        .issue = issue,
    };
}

/// A named function expression has an intentional, ownerless block scope for
/// its self-binding between the surrounding scope and the function scope.
/// The analyzer enters both scopes while the function-expression node is the
/// current owner, so the owner map retains only the inner function scope.
fn isFunctionExpressionNameScope(
    ast: *const Ast,
    owner_node: u32,
    actual_parent: ScopeId,
    expected_parent: ScopeId,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
) bool {
    if (owner_node >= ast.nodes.items.len or ast.nodes.items[owner_node].tag != .function_expression or
        !exactValidScope(scopes, actual_parent) or !exactValidScope(scopes, expected_parent) or
        actual_parent.toIndex() >= scope_maps.len) return false;
    const extra = ast.nodes.items[owner_node].data.extra;
    if (extra >= ast.extra_data.items.len) return false;
    const name_node: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[extra]));
    if (name_node.isNone() or @backingInt(name_node) >= ast.nodes.items.len or
        @backingInt(name_node) >= symbol_ids.len) return false;
    const name = ast.getNode(name_node);
    if (name.tag != .binding_identifier) return false;
    const symbol_id = symbol_ids[@backingInt(name_node)] orelse return false;
    if (symbol_id >= symbols.len) return false;
    const symbol = symbols[symbol_id];
    if (symbol.scope_id != actual_parent or !symbol.kind.isFunctionLike() or
        scopes[actual_parent.toIndex()].kind != .block or
        scopes[actual_parent.toIndex()].parent != expected_parent) return false;
    return scope_maps[actual_parent.toIndex()].get(exactSymbolName(ast, &symbol)) == @as(?usize, symbol_id);
}

fn ownerParentMatchesAst(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    parent_by_node: *const Parents,
    reachable_nodes: *const NodeSet,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    owner_node: u32,
    owner_scope: u32,
    expected_parent_scope: u32,
    pre_transform_scope_count: ?usize,
    lowered_classes: ?*const @import("../semantic/lowered_worklet_class.zig").Proof,
) std.mem.Allocator.Error!bool {
    var parent = scopes[owner_scope].parent;
    var hops: usize = 0;
    while (!parent.isNone() and hops < scopes.len) : (hops += 1) {
        if (!exactValidScope(scopes, parent)) return false;
        const parent_id = parent.toIndex();
        if (parent_id == expected_parent_scope) return true;
        if (lowered_classes) |proof| {
            if (proof.bridge(parent)) |bridge| {
                parent = bridge.actual_iife_scope;
                continue;
            }
            // A lowered method can acquire its own actual function-name
            // environment. Prove that exact name-slot/SID/map role first,
            // then compose it with this class's independently proven bridge.
            const lexical_parent = scopes[parent_id].parent;
            if (exactValidScope(scopes, lexical_parent)) if (proof.bridge(lexical_parent)) |bridge| {
                if (bridge.actual_iife_scope.toIndex() == expected_parent_scope and isFunctionExpressionNameScope(
                    ast,
                    owner_node,
                    parent,
                    lexical_parent,
                    symbol_ids,
                    symbols,
                    scopes,
                    scope_maps,
                )) {
                    parent = lexical_parent;
                    continue;
                }
            };
        }

        // Lowering can retain analyzer-owned lexical scopes after their AST
        // owners move or disappear. Those source scopes can remain between a
        // generated owner and its nearest emitted AST parent. Permit only
        // source scopes with an owner in the final owner map, and keep walking
        // until the exact emitted parent is reached. Appended transform scopes
        // never act as bridges, so a sibling generated scope remains invalid.
        // Named function expressions are handled separately because their
        // self-name scope is intentionally ownerless.
        if (isFunctionExpressionNameScope(
            ast,
            owner_node,
            parent,
            @fromBackingInt(@intCast(expected_parent_scope)),
            symbol_ids,
            symbols,
            scopes,
            scope_maps,
        )) {
            parent = scopes[parent_id].parent;
            continue;
        }
        if (functionParameterNode(ast, owner_node)) |params_node| {
            if (scope_owner_map.get(params_node) == @as(?u32, parent_id)) {
                parent = scopes[parent_id].parent;
                continue;
            }
            if (try retainedLoweredParameterScopeOwner(
                allocator,
                ast,
                reachable_nodes,
                symbol_ids,
                symbols,
                scopes,
                scope_maps,
                scope_owner_map,
                references,
                parent_id,
            )) {
                parent = scopes[parent_id].parent;
                continue;
            }
        }
        if (pre_transform_scope_count) |source_scope_count| {
            if (parent_id < source_scope_count and sourceScopeBridgeHasValidOwner(
                ast,
                parent_by_node,
                reachable_nodes,
                owner_node,
                scope_owner_map,
                parent_id,
            )) {
                parent = scopes[parent_id].parent;
                continue;
            }
        }
        return false;
    }
    return false;
}

fn functionParameterNode(ast: *const Ast, function_raw: u32) ?u32 {
    if (function_raw >= ast.nodes.items.len) return null;
    const function = ast.nodes.items[function_raw];
    const slot: u32 = switch (function.tag) {
        .arrow_function_expression => 0,
        .function_declaration, .function_expression, .function, .method_definition => 1,
        else => return null,
    };
    if (!ast.hasExtra(function.data.extra, slot)) return null;
    const raw = ast.extra_data.items[function.data.extra + slot];
    if (raw == @backingInt(NodeIndex.none) or raw >= ast.nodes.items.len) return null;
    return raw;
}

fn parameterScopeFunctionOwner(
    ast: *const Ast,
    parent_by_node: *const Parents,
    params_raw: u32,
) ?u32 {
    const function_raw = parent_by_node.get(params_raw) orelse return null;
    if (functionParameterNode(ast, function_raw) == params_raw) return function_raw;
    return null;
}

fn recordScopeMapMismatch(
    report: *ExactReport,
    issue: []const u8,
    scope_id: ?u32,
    symbol_id: ?u32,
    name: ?[]const u8,
) void {
    report.scope_map_mismatch += 1;
    if (report.first_scope_map_mismatch == null) report.first_scope_map_mismatch = .{
        .issue = issue,
        .scope_id = scope_id,
        .symbol_id = symbol_id,
        .name = name,
    };
}

fn hashDebtPart(hash: *u64, bytes: []const u8) void {
    for (bytes) |byte| {
        hash.* ^= byte;
        hash.* *%= 0x100000001b3;
    }
    hash.* ^= 0xff;
    hash.* *%= 0x100000001b3;
}

fn recordLegacyDebt(report: *ExactReport, issue: []const u8, finding: ExactFinding) void {
    hashDebtPart(&report.legacy_debt_fingerprint, issue);
    hashDebtPart(&report.legacy_debt_fingerprint, finding.name);
    hashDebtPart(&report.legacy_debt_fingerprint, @tagName(finding.tag));
    var index = finding.node_index;
    for (0..4) |_| {
        hashDebtPart(&report.legacy_debt_fingerprint, &.{@truncate(index)});
        index >>= 8;
    }
}

const IndexedReference = struct {
    symbol_id: u32,
    scope_id: ScopeId,
    count: usize = 1,
};

const ExternalReferenceClassification = enum {
    external,
    shadowed,
    unknown_scope,
};

fn exactValidScope(scopes: []const Scope, id: ScopeId) bool {
    return !id.isNone() and id.toIndex() < scopes.len;
}

/// A marked scope has marked ancestors.
fn markScopeAndAncestors(marked: *std.DynamicBitSet, scopes: []const Scope, start: u32) void {
    var current = start;
    while (current < scopes.len and !marked.isSet(current)) {
        marked.set(current);
        const parent = scopes[current].parent;
        if (parent.isNone()) return;
        current = parent.toIndex();
    }
}

fn spanKey(span: Span) u64 {
    return (@as(u64, span.start) << 32) | span.end;
}

fn exactSymbolName(ast: *const Ast, symbol: *const Symbol) []const u8 {
    if (symbol.synthetic_kind == .enum_iife_parameter) return ast.getText(symbol.name);
    return if (symbol.synthetic_name.len > 0) symbol.synthetic_name else ast.getText(symbol.name);
}

fn exactScopeMapKeyMatchesSymbol(ast: *const Ast, symbol: *const Symbol, map_key: []const u8) bool {
    const source_name = exactSymbolName(ast, symbol);
    if (std.mem.eql(u8, map_key, source_name)) return true;
    if (std.mem.indexOfScalar(u8, source_name, '\\') == null) return false;

    // Semantic scope maps keep both source spelling and the decoded identifier
    // key. The exact audit must accept those two spellings for the same SymbolId.
    const decoded_name = Scanner.decodeIdentifierEscapesAlloc(ast.allocator, source_name) catch return false;
    defer if (decoded_name.ptr != source_name.ptr) ast.allocator.free(decoded_name);
    return std.mem.eql(u8, map_key, decoded_name);
}

test "exact scope-map audit accepts only source and decoded escaped names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const raw_name = try ast.addString("\\u006cocalName");
    const symbol: Symbol = .{
        .name = raw_name,
        .scope_id = .none,
        .kind = .variable_let,
        .declaration_span = raw_name,
    };

    try std.testing.expect(exactScopeMapKeyMatchesSymbol(&ast, &symbol, "\\u006cocalName"));
    try std.testing.expect(exactScopeMapKeyMatchesSymbol(&ast, &symbol, "localName"));
    try std.testing.expect(!exactScopeMapKeyMatchesSymbol(&ast, &symbol, "otherName"));

    const long_raw_name = try allocator.alloc(u8, 6 * 300);
    for (0..300) |index| {
        @memcpy(long_raw_name[index * 6 ..][0..6], "\\u0061");
    }
    const long_name_span = try ast.addString(long_raw_name);
    const long_symbol: Symbol = .{
        .name = long_name_span,
        .scope_id = .none,
        .kind = .variable_let,
        .declaration_span = long_name_span,
    };
    const decoded_long_name = try allocator.alloc(u8, 300);
    @memset(decoded_long_name, 'a');
    try std.testing.expect(exactScopeMapKeyMatchesSymbol(&ast, &long_symbol, decoded_long_name));
}

const ExactCjsWrapperBindings = struct {
    scope_id: u32,
    exports_symbol_id: u32,
    module_symbol_id: u32,
};

/// Bundling a parsed CommonJS Program gives its original body scope a virtual
/// callback parent. Accept that one parentless function scope only when its
/// two exact parameter identities and owner shape match the linker contract.
fn exactCjsWrapperBindings(
    ast: *const Ast,
    root: NodeIndex,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
) ?ExactCjsWrapperBindings {
    if (root.isNone() or @backingInt(root) >= ast.nodes.items.len or ast.nodes.items[@backingInt(root)].tag != .program)
        return null;
    if (scopes.len < 2 or scope_maps.len != scopes.len or scope_maps.len == 0) return null;
    if (scope_owner_map.get(@backingInt(root)) != 0) return null;

    const wrapper_id = scopes[0].parent;
    if (!exactValidScope(scopes, wrapper_id) or wrapper_id.toIndex() == 0) return null;
    const wrapper_raw = wrapper_id.toIndex();
    const wrapper_scope = scopes[wrapper_raw];
    if (wrapper_scope.kind != .function or !wrapper_scope.parent.isNone() or wrapper_scope.symbol_count != 2)
        return null;
    if (scopeOwnerNode(scope_owner_map, wrapper_raw) != null) return null;

    const wrapper_map = scope_maps[wrapper_raw];
    if (wrapper_map.count() != 2) return null;
    const exports_id = wrapper_map.get("exports") orelse return null;
    const module_id = wrapper_map.get("module") orelse return null;
    if (exports_id == module_id or exports_id >= symbols.len or module_id >= symbols.len) return null;

    const params = .{
        .{ .id = exports_id, .name = "exports", .kind = SyntheticKind.cjs_wrapper_exports_parameter },
        .{ .id = module_id, .name = "module", .kind = SyntheticKind.cjs_wrapper_module_parameter },
    };
    inline for (params) |param| {
        const symbol = symbols[param.id];
        if (symbol.scope_id != wrapper_id or symbol.kind != .parameter or !symbol.decl_flags.is_parameter or
            symbol.synthetic_kind != param.kind or symbol.synthetic_name.len == 0 or
            !std.mem.eql(u8, exactSymbolName(ast, &symbol), param.name)) return null;
    }

    return .{
        .scope_id = wrapper_raw,
        .exports_symbol_id = @intCast(exports_id),
        .module_symbol_id = @intCast(module_id),
    };
}

/// Graph-wide runtime identities are intentionally outside a module's lexical
/// scope tree. Keep this exception to the exact output-owned synthetic kinds,
/// and reject them if they acquire any source AST or lexical-scope edge.
fn exactDetachedOutputSymbolShape(symbol: *const Symbol) bool {
    if (symbol.synthetic_name.len == 0) return false;
    const kind = symbol.synthetic_kind orelse return false;
    return switch (kind) {
        .cjs_runtime_factory => symbol.kind == .variable_var and std.mem.eql(u8, symbol.synthetic_name, "__commonJS"),
        .cjs_runtime_internal_local => switch (symbol.kind) {
            .variable_var, .function_decl, .parameter, .catch_binding => true,
            else => false,
        },
        .esm_runtime_internal_local => switch (symbol.kind) {
            .parameter => std.mem.eql(u8, symbol.synthetic_name, "fn") or std.mem.eql(u8, symbol.synthetic_name, "res"),
            .catch_binding => std.mem.eql(u8, symbol.synthetic_name, "e"),
            .function_decl => std.mem.eql(u8, symbol.synthetic_name, "__init"),
            .variable_var => std.mem.eql(u8, symbol.synthetic_name, "f"),
            else => false,
        },
        .esm_interop_runtime_internal_local => switch (symbol.kind) {
            .parameter => std.mem.eql(u8, symbol.synthetic_name, "copy_props.to") or
                std.mem.eql(u8, symbol.synthetic_name, "copy_props.from") or
                std.mem.eql(u8, symbol.synthetic_name, "copy_props.desc") or
                std.mem.eql(u8, symbol.synthetic_name, "copy_props.closure_key") or
                std.mem.eql(u8, symbol.synthetic_name, "to_esm.module") or
                std.mem.eql(u8, symbol.synthetic_name, "to_esm.node_mode") or
                std.mem.eql(u8, symbol.synthetic_name, "to_esm.target") or
                std.mem.eql(u8, symbol.synthetic_name, "export.target") or
                std.mem.eql(u8, symbol.synthetic_name, "export.all") or
                std.mem.eql(u8, symbol.synthetic_name, "to_common_js.module"),
            .variable_var => std.mem.eql(u8, symbol.synthetic_name, "copy_props.keys") or
                std.mem.eql(u8, symbol.synthetic_name, "copy_props.index") or
                std.mem.eql(u8, symbol.synthetic_name, "copy_props.key") or
                std.mem.eql(u8, symbol.synthetic_name, "export.name"),
            else => false,
        },
        .hmr_runtime_internal_local => switch (symbol.kind) {
            .variable_var => std.mem.eql(u8, symbol.synthetic_name, "hmr.global") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.modules") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.hot_callbacks") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.hot_data") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.reload") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.refresh_timer") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.original_commonjs") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.original_esm") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.module_function") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.run_module"),
            .function_decl => std.mem.eql(u8, symbol.synthetic_name, "hmr.schedule") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.resolve_refresh") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.refresh_boundary") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.enqueue_update") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.make_hot") or
                std.mem.eql(u8, symbol.synthetic_name, "hmr.apply_update"),
            else => false,
        },
        .require_shim_local => symbol.kind == .import_binding and std.mem.eql(u8, symbol.synthetic_name, "createRequire"),
        .esm_init, .cjs_require => symbol.kind == .function_decl,
        .cjs_exports, .bundler_runtime_helper => symbol.kind == .variable_var,
        else => false,
    };
}

fn exactDetachedOutputSymbolHasNoLexicalEdges(
    symbol_id: u32,
    symbol_ids: []const ?u32,
    references: []const Reference,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
) bool {
    for (symbol_ids) |mapped_symbol| {
        if (mapped_symbol == symbol_id) return false;
    }
    for (references) |reference| {
        if (@backingInt(reference.symbol_id) == symbol_id) return false;
    }
    for (scope_maps) |scope_map| {
        var bindings = scope_map.valueIterator();
        while (bindings.next()) |mapped_symbol| {
            if (mapped_symbol.* == symbol_id) return false;
        }
    }
    return true;
}

fn collectBindingPatternNodes(
    walker: *ast_walk.BindingIdentifierWalker,
    root: NodeIndex,
    bindings: *NodeSet,
) std.mem.Allocator.Error!void {
    if (root.isNone() or @backingInt(root) >= walker.ast.nodes.items.len) return;
    if (walker.ast.getNode(root).tag == .binding_identifier)
        return bindings.put(walker.allocator, @backingInt(root), {});
    // The preceding pattern drained the stack. Keep its capacity for the next one.
    std.debug.assert(walker.stack.items.len == 0);
    try walker.stack.append(walker.allocator, root);
    while (try walker.next()) |idx| try bindings.put(walker.allocator, @backingInt(idx), {});
}

test "declaration patterns share scratch across direct bindings and nested defaults" {
    const a = std.testing.allocator;
    var ast = Ast.init(a, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const read = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    var reachable: NodeSet = .empty;
    defer reachable.deinit(a);
    var expected: [128]NodeIndex = undefined;
    for (&expected, 0..) |*leaf, i| {
        leaf.* = try makeTestIdentifierNode(&ast, if (i % 2 == 0) .binding_identifier else .assignment_target_identifier, name);
        const pattern = if (i % 2 == 0) leaf.* else blk: {
            const default = try ast.addNode(.{ .tag = .assignment_expression, .span = name, .data = .{ .binary = .{ .left = leaf.*, .right = read, .flags = 0 } } });
            break :blk try ast.addListNode(.array_pattern, name, try ast.addNodeList(&.{ default, .none }));
        };
        const extra = try ast.addExtras(&.{ @backingInt(pattern), @backingInt(read), @backingInt(NodeIndex.none) });
        const declarator = try ast.addExtraNode(.variable_declarator, name, extra);
        try reachable.put(a, @backingInt(declarator), {});
    }
    var measured = std.testing.FailingAllocator.init(a, .{});
    var bindings = try collectDeclarationNodes(measured.allocator(), &ast, &reachable);
    defer bindings.deinit(measured.allocator());
    try std.testing.expectEqual(expected.len, bindings.count());
    for (expected) |leaf| try std.testing.expect(bindings.contains(@backingInt(leaf)));
    try std.testing.expect(!bindings.contains(@backingInt(read)));
    // One bitset and one stack for all patterns of this width.
    try std.testing.expect(measured.allocations <= 2);
}

pub fn collectDeclarationNodes(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    reachable: anytype,
) std.mem.Allocator.Error!NodeSet {
    return collectDeclarationNodesImpl(allocator, ast, reachable, null);
}

fn collectDeclarationNodesImpl(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    reachable: anytype,
    strict_leaves: ?*std.DynamicBitSetUnmanaged,
) std.mem.Allocator.Error!NodeSet {
    var walker = try ast_walk.bindingIdentifiers(allocator, ast, .none, .{ .cover_grammar_assignment = true });
    defer walker.deinit();
    var bindings: NodeSet = .empty;
    errdefer bindings.deinit(allocator);
    try bindings.ensureNodes(allocator, ast.nodes.items.len);
    var nodes = reachable.iterator();
    while (nodes.next()) |entry| {
        const raw = entry.key_ptr.*;
        const node = ast.nodes.items[raw];
        switch (node.tag) {
            .binding_identifier => if (strict_leaves) |leaves| leaves.set(raw),
            .function_declaration, .function_expression, .function => {
                if (ast.hasExtra(node.data.extra, 0)) {
                    const name: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[node.data.extra]));
                    if (@backingInt(name) < ast.nodes.items.len) try bindings.put(allocator, @backingInt(name), {});
                }
                if (ast.hasExtra(node.data.extra, 1)) {
                    const params: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[node.data.extra + 1]));
                    try collectBindingPatternNodes(&walker, params, &bindings);
                }
            },
            .arrow_function_expression, .method_definition => {
                const slot: u32 = if (node.tag == .arrow_function_expression) 0 else 1;
                if (ast.hasExtra(node.data.extra, slot)) {
                    const params: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[node.data.extra + slot]));
                    try collectBindingPatternNodes(&walker, params, &bindings);
                }
            },
            .class_declaration, .class_expression => {
                if (ast.hasExtra(node.data.extra, 0)) {
                    const name: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[node.data.extra]));
                    if (@backingInt(name) < ast.nodes.items.len) try bindings.put(allocator, @backingInt(name), {});
                }
            },
            .ts_enum_declaration, .flow_enum_declaration => {
                if (ast.hasExtra(node.data.extra, 0)) {
                    const name: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[node.data.extra]));
                    if (@backingInt(name) < ast.nodes.items.len and ast.getNode(name).tag == .binding_identifier) try bindings.put(allocator, @backingInt(name), {});
                }
            },
            .ts_module_declaration => {
                const name = node.data.binary.left;
                if (!name.isNone() and @backingInt(name) < ast.nodes.items.len and
                    ast.getNode(name).tag == .binding_identifier)
                    try bindings.put(allocator, @backingInt(name), {});
            },
            .ts_import_equals_declaration => {
                const name = node.data.binary.left;
                if (@backingInt(name) < ast.nodes.items.len) try bindings.put(allocator, @backingInt(name), {});
            },
            .catch_clause => try collectBindingPatternNodes(&walker, node.data.binary.left, &bindings),
            .variable_declarator => {
                if (ast.hasExtra(node.data.extra, 1)) {
                    const pattern: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[node.data.extra]));
                    try collectBindingPatternNodes(&walker, pattern, &bindings);
                }
            },
            .import_declaration => {
                const extra = node.data.extra;
                if (extra + 1 >= ast.extra_data.items.len) continue;
                const specs_start = ast.extra_data.items[extra];
                const specs_len = ast.extra_data.items[extra + 1];
                if (specs_start + specs_len > ast.extra_data.items.len) continue;
                for (ast.extra_data.items[specs_start .. specs_start + specs_len]) |raw_spec| {
                    const spec_idx: NodeIndex = @fromBackingInt(@intCast(raw_spec));
                    if (spec_idx.isNone() or @backingInt(spec_idx) >= ast.nodes.items.len) continue;
                    const spec = ast.getNode(spec_idx);
                    switch (spec.tag) {
                        .import_default_specifier, .import_namespace_specifier => try bindings.put(allocator, @backingInt(spec_idx), {}),
                        .import_specifier => try collectBindingPatternNodes(&walker, spec.data.binary.right, &bindings),
                        else => {},
                    }
                }
            },
            else => {},
        }
    }
    return bindings;
}

fn exactVisibleFrom(scopes: []const Scope, symbols: []const Symbol, symbol_id: SymbolId, use_scope: ScopeId) bool {
    const sid = @backingInt(symbol_id);
    if (sid >= symbols.len or !exactValidScope(scopes, use_scope)) return false;
    const declared_scope = symbols[sid].scope_id;
    if (!exactValidScope(scopes, declared_scope)) return false;
    var current = use_scope;
    var hops: usize = 0;
    while (hops < scopes.len) : (hops += 1) {
        if (current == declared_scope) return true;
        current = scopes[current.toIndex()].parent;
        if (current.isNone() or !exactValidScope(scopes, current)) return false;
    }
    return false;
}

fn resolveInScopes(
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    name: []const u8,
    use_scope: ScopeId,
) ?u32 {
    if (!exactValidScope(scopes, use_scope)) return null;
    if (resolveInScopesByName(scopes, scope_maps, name, use_scope)) |symbol_id| return symbol_id;
    const normalized = baseName(name);
    if (std.mem.eql(u8, name, normalized)) return null;
    return resolveInScopesByName(scopes, scope_maps, normalized, use_scope);
}

fn resolveInScopesByName(
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    name: []const u8,
    use_scope: ScopeId,
) ?u32 {
    var current = use_scope;
    var hops: usize = 0;
    while (exactValidScope(scopes, current) and hops < scopes.len) : (hops += 1) {
        if (current.toIndex() < scope_maps.len) {
            if (scope_maps[current.toIndex()].get(name)) |sid| return @intCast(sid);
        }
        current = scopes[current.toIndex()].parent;
    }
    return null;
}

fn namespaceMemberForOwner(ctx: *const ExactCtx, owner_id: u32, name: []const u8) ?u32 {
    const owners = ctx.namespace_member_owners orelse return null;
    var entries = owners.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.* != owner_id or entry.key_ptr.* >= ctx.symbols.len) continue;
        const symbol_name = exactOutputSymbolName(ctx, entry.key_ptr.*);
        if (Scanner.identifierNamesEqual(symbol_name, name)) return entry.key_ptr.*;
    }
    return null;
}

fn hasNamespaceMemberNamed(ctx: *const ExactCtx, name: []const u8) bool {
    const owners = ctx.namespace_member_owners orelse return false;
    var entries = owners.keyIterator();
    while (entries.next()) |member_id| {
        if (member_id.* < ctx.symbols.len and
            Scanner.identifierNamesEqual(exactOutputSymbolName(ctx, member_id.*), name)) return true;
    }
    return false;
}

fn exactOutputSymbolName(ctx: *const ExactCtx, symbol_id: u32) []const u8 {
    if (ctx.known_output_names) |names| {
        if (names.get(symbol_id)) |name| return name;
    }
    if (symbol_id >= ctx.symbols.len) return "";
    return exactSymbolName(ctx.ast, &ctx.symbols[symbol_id]);
}

fn resolveInExactScopesForSymbol(ctx: *const ExactCtx, source_name: []const u8, symbol_id: u32, use_scope: ScopeId) ?u32 {
    const output_name = if (ctx.known_output_names) |names|
        names.get(symbol_id) orelse source_name
    else
        source_name;
    return resolveInExactScopes(ctx, output_name, use_scope);
}

/// Resolve like SemanticAnalyzer.visitIdentifier: a namespace member proxy is
/// considered after lexical bindings in its namespace IIFE scope and before
/// moving to the parent scope. Proxies intentionally do not live in scope_maps.
fn resolveInExactScopes(ctx: *const ExactCtx, name: []const u8, use_scope: ScopeId) ?u32 {
    if (!exactValidScope(ctx.scopes, use_scope)) return null;
    // Escaped references must be compared against each lexical scope's decoded
    // keys before walking outward. The streaming comparison has no fixed-size
    // decode buffer, so long names preserve normal shadowing too (#5667).
    if (resolveInExactScopesByName(ctx, name, use_scope)) |symbol_id| return symbol_id;
    const normalized = baseName(name);
    if (std.mem.eql(u8, name, normalized)) return null;
    return resolveInExactScopesByName(ctx, normalized, use_scope);
}

fn resolveInExactScopesByName(ctx: *const ExactCtx, name: []const u8, use_scope: ScopeId) ?u32 {
    const resolution_scope_maps = ctx.resolution_scope_maps orelse ctx.scope_maps;
    const known: HashedName = .{ .value = std.hash_map.hashString(name) };
    var current = use_scope;
    var hops: usize = 0;
    while (exactValidScope(ctx.scopes, current) and hops < ctx.scopes.len) : (hops += 1) {
        const scope_index = current.toIndex();
        if (scope_index < resolution_scope_maps.len) {
            if (resolveExactScopeMapName(&resolution_scope_maps[scope_index], name, known)) |sid| return sid;
        }
        if (ctx.namespace_scope_owners) |namespace_owners| {
            if (namespace_owners.get(scope_index)) |owner_id| {
                if (namespaceMemberForOwner(ctx, owner_id, name)) |sid| return sid;
            }
        }
        current = ctx.scopes[scope_index].parent;
    }
    return null;
}

/// The hash of one name that is looked up in several scopes.
const HashedName = struct {
    value: u64,

    pub fn hash(self: HashedName, _: []const u8) u64 {
        return self.value;
    }
    pub fn eql(_: HashedName, a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
};

fn resolveExactScopeMapName(scope_map: *const std.StringHashMapUnmanaged(usize), name: []const u8, known: HashedName) ?u32 {
    if (scope_map.getAdapted(name, known)) |symbol_id| return @intCast(symbol_id);
    if (std.mem.indexOfScalar(u8, name, '\\') == null) return null;
    var entries = scope_map.iterator();
    while (entries.next()) |entry| {
        if (Scanner.identifierNamesEqual(name, entry.key_ptr.*)) return @intCast(entry.value_ptr.*);
    }
    return null;
}

/// Scope maps retain analyzer spellings for binding and declaration checks.
/// Output identity resolution needs a separate projection through selected
/// block-renamed names so a moved reference sees the names codegen will emit.
fn buildExactOutputScopeMaps(
    allocator: std.mem.Allocator,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    known_output_names: *const std.AutoHashMapUnmanaged(u32, []const u8),
    collisions: *usize,
) std.mem.Allocator.Error![]std.StringHashMapUnmanaged(usize) {
    const output_maps = try allocator.alloc(std.StringHashMapUnmanaged(usize), scope_maps.len);
    @memset(output_maps, .empty);
    errdefer {
        for (output_maps) |*scope_map| scope_map.deinit(allocator);
        allocator.free(output_maps);
    }

    for (scope_maps, 0..) |source_map, scope_index| {
        var entries = source_map.iterator();
        while (entries.next()) |source_entry| {
            const symbol_id: u32 = @intCast(source_entry.value_ptr.*);
            const output_name = known_output_names.get(symbol_id) orelse source_entry.key_ptr.*;
            if (output_name.len == 0) {
                collisions.* += 1;
                continue;
            }
            const entry = try output_maps[scope_index].getOrPut(allocator, output_name);
            if (entry.found_existing and entry.value_ptr.* != symbol_id) {
                collisions.* += 1;
                continue;
            }
            entry.value_ptr.* = symbol_id;
        }
    }
    return output_maps;
}

test "exact output scope maps resolve block renames and reject alias collisions" {
    const allocator = std.testing.allocator;
    var root_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer root_map.deinit(allocator);
    try root_map.put(allocator, "label", 0);
    var block_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer block_map.deinit(allocator);
    try block_map.put(allocator, "label", 1);
    const source_maps = [_]std.StringHashMapUnmanaged(usize){ root_map, block_map };
    var output_names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    defer output_names.deinit(allocator);
    try output_names.put(allocator, 1, "label$1");
    var collisions: usize = 0;
    const projected = try buildExactOutputScopeMaps(allocator, &source_maps, &output_names, &collisions);
    defer {
        for (projected) |*scope_map| scope_map.deinit(allocator);
        allocator.free(projected);
    }

    try std.testing.expectEqual(@as(usize, 0), collisions);
    try std.testing.expectEqual(@as(?u32, null), resolveExactScopeMapName(&projected[1], "label", .{ .value = std.hash_map.hashString("label") }));
    try std.testing.expectEqual(@as(?u32, 1), resolveExactScopeMapName(&projected[1], "label$1", .{ .value = std.hash_map.hashString("label$1") }));
    try std.testing.expectEqual(@as(?u32, 0), resolveExactScopeMapName(&projected[0], "label", .{ .value = std.hash_map.hashString("label") }));

    var conflicting_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer conflicting_map.deinit(allocator);
    try conflicting_map.put(allocator, "label", 1);
    try conflicting_map.put(allocator, "other", 2);
    try conflicting_map.put(allocator, "label$1", 3);
    const conflicting_source_maps = [_]std.StringHashMapUnmanaged(usize){conflicting_map};
    try output_names.put(allocator, 2, "label$1");
    var hostile_collisions: usize = 0;
    const hostile = try buildExactOutputScopeMaps(allocator, &conflicting_source_maps, &output_names, &hostile_collisions);
    defer {
        for (hostile) |*scope_map| scope_map.deinit(allocator);
        allocator.free(hostile);
    }
    try std.testing.expectEqual(@as(usize, 2), hostile_collisions);
}

fn resolveInAnyScope(
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    name: []const u8,
) bool {
    const normalized = baseName(name);
    for (scope_maps) |map| {
        if (map.get(name) != null) return true;
        if (!std.mem.eql(u8, name, normalized) and map.get(normalized) != null) return true;
    }
    return helper_scope_map.get(name) != null or
        (!std.mem.eql(u8, name, normalized) and helper_scope_map.get(normalized) != null);
}

fn exactExecutionUnit(scopes: []const Scope, start: ScopeId) ?u32 {
    var current = start;
    var hops: usize = 0;
    while (!current.isNone() and hops < scopes.len) : (hops += 1) {
        if (!exactValidScope(scopes, current)) return null;
        const scope = scopes[current.toIndex()];
        switch (scope.kind) {
            .global, .module, .function, .class_body, .class_static_block => return current.toIndex(),
            .block, .switch_block, .catch_clause => {},
        }
        current = scope.parent;
    }
    return null;
}

fn hasExactExternalEvidence(
    ast: *const Ast,
    node: u32,
    parser_node_count: u32,
    unresolved_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    origins: *const std.AutoHashMapUnmanaged(u32, u32),
) bool {
    if (explicit_global_nodes.contains(node)) return true;
    const origin = origins.get(node) orelse node;
    const has_evidence = explicit_global_nodes.contains(origin) or
        (origin < parser_node_count and unresolved_nodes.contains(origin));
    if (!has_evidence) return false;
    if (origin == node) return true;
    if (origin >= ast.nodes.items.len or node >= ast.nodes.items.len) return false;
    const origin_node = ast.nodes.items[origin];
    const generated_node = ast.nodes.items[node];
    if (origin_node.tag != .identifier_reference or generated_node.tag != .identifier_reference) return false;
    return std.mem.eql(u8, ast.getText(origin_node.data.string_ref), ast.getText(generated_node.data.string_ref));
}

fn containsExtraListNode(ast: *const Ast, start: u32, len: u32, child: u32) bool {
    if (start > ast.extra_data.items.len or len > ast.extra_data.items.len - start) return false;
    for (ast.extra_data.items[start .. start + len]) |raw| {
        if (raw == child) return true;
    }
    return false;
}

/// Some scope-owner nodes are entered only after selected child expressions are
/// evaluated. Ignore that owner while walking from those children to their AST
/// ancestors so the expected scope mirrors the analyzer's evaluation order.
fn childSkipsScopeOwner(ast: *const Ast, parent_raw: u32, child_raw: u32) bool {
    if (parent_raw >= ast.nodes.items.len) return false;
    const parent = ast.nodes.items[parent_raw];
    switch (parent.tag) {
        .ts_enum_declaration => {
            const extra = parent.data.extra;
            return extra < ast.extra_data.items.len and ast.extra_data.items[extra] == child_raw;
        },
        .function_declaration => {
            const extra = parent.data.extra;
            return extra < ast.extra_data.items.len and ast.extra_data.items[extra] == child_raw;
        },
        .ts_module_declaration => return @backingInt(parent.data.binary.left) == child_raw,
        .switch_statement => {
            const extra = parent.data.extra;
            return extra < ast.extra_data.items.len and ast.extra_data.items[extra] == child_raw;
        },
        .method_definition => {
            const extra = parent.data.extra;
            if (extra + ast_mod.MethodExtra.deco_len >= ast.extra_data.items.len) return false;
            if (ast.extra_data.items[extra + ast_mod.MethodExtra.key] == child_raw) return true;
            return containsExtraListNode(
                ast,
                ast.extra_data.items[extra + ast_mod.MethodExtra.deco_start],
                ast.extra_data.items[extra + ast_mod.MethodExtra.deco_len],
                child_raw,
            );
        },
        .class_declaration => {
            const extra = parent.data.extra;
            if (extra < ast.extra_data.items.len and ast.extra_data.items[extra] == child_raw) return true;
            if (extra + ast_mod.ClassExtra.deco_len >= ast.extra_data.items.len) return false;
            return containsExtraListNode(
                ast,
                ast.extra_data.items[extra + ast_mod.ClassExtra.deco_start],
                ast.extra_data.items[extra + ast_mod.ClassExtra.deco_len],
                child_raw,
            );
        },
        .class_expression => {
            const extra = parent.data.extra;
            if (extra + ast_mod.ClassExtra.deco_len >= ast.extra_data.items.len) return false;
            return containsExtraListNode(
                ast,
                ast.extra_data.items[extra + ast_mod.ClassExtra.deco_start],
                ast.extra_data.items[extra + ast_mod.ClassExtra.deco_len],
                child_raw,
            );
        },
        else => return false,
    }
}

/// The self-name scope of a reachable named function expression, accepted as
/// owned when it has exactly the analyzer's shape: a block scope directly
/// around the function (or parameter) scope, declaring only the function's
/// own function-like name, with no reference recorded in it directly.
fn generatedFunctionExpressionNameScope(
    ast: *const Ast,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    referenced_scopes: *const std.DynamicBitSet,
    function_raw: u32,
) ?u32 {
    if (function_raw >= ast.nodes.items.len or ast.nodes.items[function_raw].tag != .function_expression) return null;
    const extra = ast.nodes.items[function_raw].data.extra;
    if (extra >= ast.extra_data.items.len) return null;
    const name_raw = ast.extra_data.items[extra];
    var name_scope = functionExpressionNameScope(ast, scope_owner_map, scopes, function_raw, name_raw);
    if (name_scope == null or name_scope.? >= scopes.len or name_scope.? >= scope_maps.len or
        !isFunctionExpressionNameScope(
            ast,
            function_raw,
            @fromBackingInt(@intCast(name_scope.?)),
            scopes[name_scope.?].parent,
            symbol_ids,
            symbols,
            scopes,
            scope_maps,
        ))
    {
        name_scope = functionExpressionNameScopeFromNameBinding(
            ast,
            scope_owner_map,
            scopes,
            symbol_ids,
            symbols,
            function_raw,
        );
    }
    const name_scope_id = name_scope orelse return null;
    if (name_scope_id >= scopes.len or name_scope_id >= scope_maps.len) return null;
    if (scope_maps[name_scope_id].count() != 1 or referenced_scopes.isSet(name_scope_id)) return null;
    if (!isFunctionExpressionNameScope(
        ast,
        function_raw,
        @fromBackingInt(@intCast(name_scope_id)),
        scopes[name_scope_id].parent,
        symbol_ids,
        symbols,
        scopes,
        scope_maps,
    )) return null;
    return name_scope_id;
}

fn functionExpressionNameScope(
    ast: *const Ast,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    scopes: []const Scope,
    parent_raw: u32,
    child_raw: u32,
) ?u32 {
    if (parent_raw >= ast.nodes.items.len or ast.nodes.items[parent_raw].tag != .function_expression) return null;
    const extra = ast.nodes.items[parent_raw].data.extra;
    if (extra >= ast.extra_data.items.len or ast.extra_data.items[extra] != child_raw) return null;
    const function_scope = scope_owner_map.get(parent_raw) orelse return null;
    if (function_scope >= scopes.len) return null;
    var name_scope = scopes[function_scope].parent;
    if (ast.hasExtra(extra, 1)) {
        const params = ast.readExtraNode(extra, 1);
        if (!params.isNone() and scope_owner_map.get(@backingInt(params)) == @as(?u32, @backingInt(name_scope))) {
            if (name_scope.isNone() or name_scope.toIndex() >= scopes.len) return null;
            name_scope = scopes[name_scope.toIndex()].parent;
        }
    }
    if (name_scope.isNone() or name_scope.toIndex() >= scopes.len) return null;
    return name_scope.toIndex();
}

/// Parameter lowering can replace the formal-parameters container and leave
/// it intentionally ownerless. In that case, accept the self-name block only
/// when the function expression's exact name SymbolId and scope ancestry prove
/// the analyzer's named-function shape.
fn functionExpressionNameScopeFromNameBinding(
    ast: *const Ast,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    scopes: []const Scope,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    function_raw: u32,
) ?u32 {
    if (function_raw >= ast.nodes.items.len or ast.nodes.items[function_raw].tag != .function_expression) return null;
    const extra = ast.nodes.items[function_raw].data.extra;
    if (extra + 1 >= ast.extra_data.items.len) return null;
    const params_raw = ast.extra_data.items[extra + 1];
    if (params_raw >= ast.nodes.items.len or ast.nodes.items[params_raw].tag != .formal_parameters or
        scope_owner_map.contains(params_raw)) return null;

    const name_raw = ast.extra_data.items[extra];
    if (name_raw >= ast.nodes.items.len or name_raw >= symbol_ids.len or
        ast.nodes.items[name_raw].tag != .binding_identifier) return null;
    const name_symbol_id = symbol_ids[name_raw] orelse return null;
    if (name_symbol_id >= symbols.len) return null;
    const name_scope = @backingInt(symbols[name_symbol_id].scope_id);
    if (name_scope == @backingInt(ScopeId.none) or name_scope >= scopes.len) return null;

    const function_scope = scope_owner_map.get(function_raw) orelse return null;
    if (function_scope >= scopes.len) return null;
    const function_parent = scopes[function_scope].parent;
    if (!exactValidScope(scopes, function_parent)) return null;
    if (name_scope == @backingInt(function_parent)) return name_scope;

    // The parameter environment is the single function scope between the
    // self-name block and the function/body scope.
    if (scopes[function_parent.toIndex()].kind == .function and
        @backingInt(scopes[function_parent.toIndex()].parent) == name_scope)
        return name_scope;
    return null;
}

/// A lowered named function can retain its source parameter environment as
/// the parent of the emitted body scope after all parameter expressions have
/// moved into the body. In that case the replacement simple formal list is
/// intentionally ownerless, while the old formal carrier is unreachable.
/// Accept that ScopeId only when the old carrier proves a non-simple list,
/// the live function proves the exact self-name/parameter/body ancestry, and
/// the retained parameter scope has no remaining bindings or reference rows.
fn retainedLoweredParameterScopeOwner(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    reachable_nodes: *const NodeSet,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    parameter_scope_raw: u32,
) std.mem.Allocator.Error!bool {
    if (parameter_scope_raw >= scopes.len or parameter_scope_raw >= scope_maps.len or
        scopes[parameter_scope_raw].kind != .function or scopes[parameter_scope_raw].parent.isNone()) return false;

    var source_owner: ?u32 = null;
    var source_owner_count: usize = 0;
    var owners = scope_owner_map.iterator();
    while (owners.next()) |entry| if (entry.value_ptr.* == parameter_scope_raw) {
        source_owner = entry.key_ptr.*;
        source_owner_count += 1;
    };
    if (source_owner_count != 1) return false;
    const old_params_raw = source_owner.?;
    if (old_params_raw >= ast.nodes.items.len or reachable_nodes.contains(old_params_raw) or
        ast.nodes.items[old_params_raw].tag != .formal_parameters or
        !try ast_walk.parameterListHasExpressions(allocator, ast, ast.nodes.items[old_params_raw].data.list) or
        scope_maps[parameter_scope_raw].count() != 0) return false;
    for (symbols) |symbol| if (@backingInt(symbol.scope_id) == parameter_scope_raw) return false;
    for (references) |reference| if (@backingInt(reference.scope_id) == parameter_scope_raw) return false;

    var candidate_count: usize = 0;
    var live_nodes = reachable_nodes.keyIterator();
    while (live_nodes.next()) |raw_ptr| {
        const function_raw = raw_ptr.*;
        if (function_raw >= ast.nodes.items.len or ast.nodes.items[function_raw].tag != .function_expression) continue;
        const body_scope_raw = scope_owner_map.get(function_raw) orelse continue;
        if (body_scope_raw >= scopes.len or scopes[body_scope_raw].kind != .function or
            @backingInt(scopes[body_scope_raw].parent) != parameter_scope_raw) continue;
        const params_raw = functionParameterNode(ast, function_raw) orelse continue;
        if (!reachable_nodes.contains(params_raw) or ast.nodes.items[params_raw].tag != .formal_parameters or
            scope_owner_map.contains(params_raw) or
            try ast_walk.parameterListHasExpressions(allocator, ast, ast.nodes.items[params_raw].data.list)) continue;
        const name_scope_raw = functionExpressionNameScopeFromNameBinding(
            ast,
            scope_owner_map,
            scopes,
            symbol_ids,
            symbols,
            function_raw,
        ) orelse continue;
        if (name_scope_raw != @backingInt(scopes[parameter_scope_raw].parent) or name_scope_raw >= scope_maps.len or
            !isFunctionExpressionNameScope(
                ast,
                function_raw,
                @fromBackingInt(name_scope_raw),
                scopes[name_scope_raw].parent,
                symbol_ids,
                symbols,
                scopes,
                scope_maps,
            )) continue;
        candidate_count += 1;
    }
    return candidate_count == 1;
}

const ExpectedScopeOwner = struct { node: u32, scope: u32 };

fn expectedReferenceScopeFromParent(
    ast: *const Ast,
    root: NodeIndex,
    parent_by_node: *const Parents,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    node: u32,
    initial_parent: u32,
) ?ExpectedScopeOwner {
    var child = node;
    var parent: ?u32 = initial_parent;
    var hops: usize = 0;
    while (hops <= ast.nodes.items.len) : (hops += 1) {
        const parent_raw = parent orelse return if (scope_owner_map.get(child)) |scope|
            .{ .node = child, .scope = scope }
        else
            null;
        if (!childSkipsScopeOwner(ast, parent_raw, child)) {
            if (scope_owner_map.get(parent_raw)) |scope| return .{ .node = parent_raw, .scope = scope };
        }
        child = parent_raw;
        if (child == @backingInt(root)) return if (scope_owner_map.get(child)) |scope|
            .{ .node = child, .scope = scope }
        else
            null;
        parent = parent_by_node.get(child);
    }
    return null;
}

fn expectedReferenceScope(
    ast: *const Ast,
    root: NodeIndex,
    parent_by_node: *const Parents,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    node: u32,
) ?ExpectedScopeOwner {
    const parent = parent_by_node.get(node) orelse return if (scope_owner_map.get(node)) |scope|
        .{ .node = node, .scope = scope }
    else
        null;
    return expectedReferenceScopeFromParent(ast, root, parent_by_node, scope_owner_map, node, parent);
}

/// Few nodes own a scope, and walks ask about every node.
fn collectScopeOwnerNodes(allocator: std.mem.Allocator, ast: *const Ast, scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32)) std.mem.Allocator.Error!NodeSet {
    var owners: NodeSet = .empty;
    errdefer owners.deinit(allocator);
    try owners.ensureNodes(allocator, ast.nodes.items.len);
    var nodes = scope_owner_map.keyIterator();
    while (nodes.next()) |raw| if (raw.* < ast.nodes.items.len) try owners.put(allocator, raw.*, {});
    return owners;
}

/// Without any the output has no expression whose scope could be wrong.
fn hasProvenanceUse(ast: *const Ast, provenance: *const @import("../semantic/node_scope_provenance.zig").Map, live: *const std.DynamicBitSetUnmanaged) bool {
    if (live.bit_length != ast.nodes.items.len) return true;
    var nodes = provenance.keyIterator();
    while (nodes.next()) |node| if (!node.isNone() and @backingInt(node.*) < live.bit_length and live.isSet(@backingInt(node.*))) return true;
    for (ast.nodes.items, 0..) |node, raw| if (node.tag == .import_expression and live.isSet(raw)) return true;
    return false;
}

/// Validate expression-use provenance against real AST lexical owners. This
/// shares the same parameter/body and computed-key boundary rules as the exact
/// reference audit; expressions never become scope owners to satisfy it.
pub fn validateNodeScopeProvenance(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    provenance: *const @import("../semantic/node_scope_provenance.zig").Map,
    known_reachable: ?*const std.DynamicBitSetUnmanaged,
) std.mem.Allocator.Error!bool {
    if (known_reachable) |live| if (!hasProvenanceUse(ast, provenance, live)) return true;
    var parents: Parents = .empty;
    defer parents.deinit(allocator);
    try parents.ensureNodes(allocator, ast.nodes.items.len);
    var reachable: NodeSet = .empty;
    defer reachable.deinit(allocator);
    try reachable.ensureNodes(allocator, ast.nodes.items.len);
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);
    var has_with = false;
    while (stack.pop()) |idx| {
        if (idx.isNone() or @backingInt(idx) >= ast.nodes.items.len) continue;
        const raw = @backingInt(idx);
        if ((try reachable.getOrPut(allocator, raw)).found_existing) continue;
        const node = ast.nodes.items[raw];
        if (node.tag == .with_statement) has_with = true;
        if (node.tag == .import_expression and !provenance.contains(idx)) return false;
        const first = stack.items.len;
        try ast_walk.pushChildren(allocator, ast, node, &stack);
        for (stack.items[first..]) |child| {
            if (@backingInt(child) >= ast.nodes.items.len) return false;
            const entry = try parents.getOrPut(allocator, @backingInt(child));
            if (entry.found_existing and entry.value_ptr.* != raw and provenance.contains(child)) return false;
            entry.value_ptr.* = raw;
        }
    }
    var uses = provenance.iterator();
    while (uses.next()) |use| {
        const node = use.key_ptr.*;
        const raw = @backingInt(node);
        if (!reachable.contains(raw)) continue;
        const entry = use.value_ptr.*;
        if (entry.source_node.isNone() or @backingInt(entry.source_node) >= ast.nodes.items.len) return false;
        const expected = expectedReferenceScope(ast, root, &parents, scope_owner_map, raw) orelse return false;
        if (entry.scope.isNone() or @backingInt(entry.scope) != expected.scope) return false;
        var child = raw;
        var with_environment = false;
        var hops: usize = 0;
        while (has_with) : (hops += 1) {
            const parent = parents.get(child) orelse break;
            if (hops >= ast.nodes.items.len) return false;
            const ancestor = ast.nodes.items[parent];
            if (ancestor.tag == .with_statement and @backingInt(ancestor.data.binary.right) == child) with_environment = true;
            child = parent;
        }
        if (entry.with_environment != with_environment) return false;
        if (entry.external_import != null or entry.source_external != null) {
            if (entry.external_import != null and entry.source_external != null) return false;
            const actual = ast.getNode(node);
            var flags: @import("../semantic/symbol.zig").ReferenceFlags = switch (actual.tag) {
                .identifier_reference, .jsx_identifier => .{ .read = true },
                .assignment_target_identifier => .{ .write = true },
                else => return false,
            };
            if (parents.get(raw)) |parent_raw| {
                const parent = ast.nodes.items[parent_raw];
                if (parent.tag == .update_expression and parent.data.extra < ast.extra_data.items.len and ast.extra_data.items[parent.data.extra] == raw) {
                    flags = .{ .read = true, .write = true };
                } else if ((parent.tag == .assignment_target_property_identifier or parent.tag == .assignment_target_with_default or parent.tag == .assignment_pattern) and parent.data.binary.left == node) {
                    flags = .{ .write = true };
                } else if (parent.tag == .assignment_expression and parent.data.binary.left == node) {
                    const op = std.enums.fromInt(@import("../lexer/token.zig").Kind, parent.data.binary.flags) orelse return false;
                    flags = if (op.isCompoundAssignment()) .{ .read = true, .write = true } else .{ .write = true };
                }
            }
            const recorded_flags = if (entry.external_import) |origin| origin.before.flags else entry.source_external.?.flags;
            if (!std.meta.eql(flags, recorded_flags)) return false;
        }
    }
    return true;
}

fn topLevelStatementIndex(
    ast: *const Ast,
    root: NodeIndex,
    parent_by_node: *const Parents,
    node: u32,
    initial_parent: ?u32,
) ?u32 {
    if (root.isNone() or @backingInt(root) >= ast.nodes.items.len or
        ast.nodes.items[@backingInt(root)].tag != .program) return null;
    const root_raw = @backingInt(root);
    const child_parent = initial_parent orelse parent_by_node.get(node) orelse return null;
    var child = node;
    var parent = child_parent;
    var hops: usize = 0;
    while (parent != root_raw) : (hops += 1) {
        if (hops > ast.nodes.items.len) return null;
        child = parent;
        parent = parent_by_node.get(child) orelse return null;
    }
    const list = ast.nodes.items[root_raw].data.list;
    const extra = ast.extra_data.items;
    if (list.start > extra.len or list.len > extra.len - list.start) return null;
    for (extra[list.start .. list.start + list.len], 0..) |child_raw, index| {
        if (child_raw == child) return @intCast(index);
    }
    return null;
}

const StatementListPosition = struct {
    owner_node_index: u32,
    statement_index: u32,
};

fn scopeStatementPosition(
    ast: *const Ast,
    root: NodeIndex,
    parent_by_node: *const Parents,
    node: u32,
    initial_parent: ?u32,
) ?StatementListPosition {
    if (root.isNone() or @backingInt(root) >= ast.nodes.items.len or node >= ast.nodes.items.len) return null;
    const root_raw = @backingInt(root);
    var child = node;
    var parent = initial_parent orelse parent_by_node.get(child) orelse return null;
    var hops: usize = 0;
    while (hops <= ast.nodes.items.len) : (hops += 1) {
        if (parent >= ast.nodes.items.len) return null;
        const parent_node = ast.nodes.items[parent];
        if (parent_node.tag == .program or parent_node.tag == .block_statement) {
            const list = parent_node.data.list;
            const extra = ast.extra_data.items;
            if (list.start > extra.len or list.len > extra.len - list.start) return null;
            for (extra[list.start .. list.start + list.len], 0..) |child_raw, index| {
                if (child_raw == child) return .{
                    .owner_node_index = parent,
                    .statement_index = @intCast(index),
                };
            }
            return null;
        }
        child = parent;
        if (child == root_raw) return null;
        parent = parent_by_node.get(child) orelse return null;
    }
    return null;
}

fn recordReferenceStatementMismatch(
    report: *ExactReport,
    node_index: u32,
    reference_stmt_idx: ?u32,
    expected_stmt_idx: ?u32,
    first_parent: ?u32,
    additional_parent: ?u32,
) void {
    report.reference_statement_mismatch += 1;
    if (report.first_reference_statement_mismatch == null) report.first_reference_statement_mismatch = .{
        .node_index = node_index,
        .reference_stmt_idx = reference_stmt_idx,
        .expected_stmt_idx = expected_stmt_idx,
        .first_parent = first_parent,
        .additional_parent = additional_parent,
    };
}

fn recordReferenceScopeStatementAlias(
    report: *ExactReport,
    node_index: u32,
    parents: anytype,
) void {
    report.reference_scope_statement_alias += 1;
    if (report.first_reference_scope_statement_alias == null) report.first_reference_scope_statement_alias = .{
        .node_index = node_index,
        .first_parent = parents.first_parent,
        .additional_parent = parents.additional_parent,
        .first_owner = parents.first_owner,
        .additional_owner = parents.additional_owner,
        .first_statement_index = parents.first_stmt_idx,
        .additional_statement_index = parents.additional_stmt_idx,
    };
}

fn isExactReferenceNodeTag(tag: Node.Tag) bool {
    return switch (tag) {
        .identifier_reference, .assignment_target_identifier, .jsx_identifier => true,
        else => false,
    };
}

fn isAliasedImportExportNamePair(parent: Node, child: NodeIndex) bool {
    if (parent.tag != .import_specifier and parent.tag != .export_specifier) return false;
    return parent.data.binary.left == child and parent.data.binary.right == child;
}

fn scopeOwnerNode(scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32), scope: u32) ?u32 {
    var it = scope_owner_map.iterator();
    while (it.next()) |entry| if (entry.value_ptr.* == scope) return entry.key_ptr.*;
    return null;
}

fn isAstAncestorOrSelf(
    parent_by_node: *const Parents,
    node: u32,
    ancestor: u32,
) bool {
    var current = node;
    var hops: usize = 0;
    while (true) : (hops += 1) {
        if (current == ancestor) return true;
        if (hops > parent_by_node.count()) return false;
        current = parent_by_node.get(current) orelse return false;
    }
}

fn sourceOwnerSpanContainsGeneratedOwner(ast: *const Ast, source_owner: u32, owner_node: u32) bool {
    const outer = ast.nodes.items[source_owner].span;
    const inner = ast.nodes.items[owner_node].span;
    const string_table_bit = Ast.STRING_TABLE_BIT;
    if (((outer.start | outer.end | inner.start | inner.end) & string_table_bit) != 0 or
        outer.end <= outer.start or inner.end <= inner.start) return false;
    const contains = outer.start <= inner.start and outer.end >= inner.end;
    if (!contains) return false;
    // Equal spans cannot distinguish two sibling lexical block owners that
    // were cloned from one source range. A loop/class/function source owner
    // may legitimately retain the complete source range for a moved closure.
    if (outer.start == inner.start and outer.end == inner.end and
        ast.nodes.items[source_owner].tag == .block_statement) return false;
    return true;
}

/// A retained source scope can bridge a generated scope to its emitted AST
/// parent after lowering moves the source owner. A reachable owner must be an
/// AST ancestor or its original source span must contain the generated owner;
/// a sibling scope cannot bridge just because its parent chain is valid.
fn sourceScopeBridgeHasValidOwner(
    ast: *const Ast,
    parent_by_node: *const Parents,
    reachable_nodes: *const NodeSet,
    owner_node: u32,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    scope_id: u32,
) bool {
    var found_owner = false;
    var owners = scope_owner_map.iterator();
    while (owners.next()) |entry| {
        if (entry.value_ptr.* != scope_id) continue;
        const source_owner = entry.key_ptr.*;
        if (source_owner >= ast.nodes.items.len) return false;
        found_owner = true;
        if (reachable_nodes.contains(source_owner) and
            !isAstAncestorOrSelf(parent_by_node, owner_node, source_owner) and
            !sourceOwnerSpanContainsGeneratedOwner(ast, source_owner, owner_node))
        {
            return false;
        }
    }
    return found_owner;
}

fn scopeOwnerKindMatches(tag: Node.Tag, kind: ScopeKind) bool {
    return switch (tag) {
        .program => kind == .global or kind == .module,
        // Function and catch bodies reuse their owner block node for the
        // enclosing execution scope in the source analyzer.
        .block_statement => kind == .block or kind == .function or kind == .catch_clause or kind == .class_static_block,
        // A lowered for-await loop reuses its lexical loop scope on the
        // generated while node (remapCopiedScopeOwner in semantic_edit.zig).
        .for_statement, .for_in_statement, .for_of_statement, .for_await_of_statement, .while_statement => kind == .block,
        .switch_statement => kind == .switch_block,
        .catch_clause => kind == .catch_clause or kind == .block,
        .class_declaration, .class_expression => kind == .class_body,
        .static_block => kind == .class_static_block,
        .function_declaration, .function_expression, .function, .arrow_function_expression, .method_definition, .formal_parameters, .formal_parameter, .assignment_pattern, .assignment_expression, .assignment_target_with_default, .object_pattern, .object_assignment_target, .array_pattern, .array_assignment_target, .parenthesized_expression, .sequence_expression => kind == .function,
        // Namespace and enum lowering attach their generated IIFE scope to
        // the surviving declaration node instead of a generated function node.
        .ts_module_declaration, .ts_enum_declaration => kind == .function,
        else => false,
    };
}

fn isNamespaceBodyBlock(
    ast: *const Ast,
    parent_by_node: *const Parents,
    block_raw: u32,
) bool {
    const parent_raw = parent_by_node.get(block_raw) orelse return false;
    if (parent_raw >= ast.nodes.items.len) return false;
    const parent = ast.nodes.items[parent_raw];
    return parent.tag == .ts_module_declaration and @backingInt(parent.data.binary.right) == block_raw;
}

fn statementRequiresLexicalScopeOwner(ast: *const Ast, raw: u32) bool {
    var current = raw;
    // Follow only declaration wrappers. Bound malformed cyclic ASTs without
    // imposing a nesting limit on valid chains of labeled statements.
    for (0..ast.nodes.items.len) |_| {
        if (current >= ast.nodes.items.len) return true;
        const node = ast.nodes.items[current];
        switch (node.tag) {
            .variable_declaration => {
                if (node.data.extra >= ast.extra_data.items.len) return true;
                return ast.variableDeclarationKind(node).isLexical();
            },
            .function_declaration,
            .class_declaration,
            .ts_enum_declaration,
            .flow_enum_declaration,
            .ts_module_declaration,
            .ts_import_equals_declaration,
            .import_declaration,
            => return true,
            .flow_component_wrapper => {
                // The wrapper's synthetic binding is a lexical const declaration.
                const extra: usize = node.data.extra;
                if (extra >= ast.extra_data.items.len or ast.extra_data.items.len - extra < 2) return true;
                current = ast.extra_data.items[extra + 1];
            },
            .export_named_declaration => {
                if (node.data.extra >= ast.extra_data.items.len) return true;
                current = ast.extra_data.items[node.data.extra];
            },
            .export_default_declaration => {
                current = @backingInt(node.data.unary.operand);
                if (current == @backingInt(NodeIndex.none)) return true;
            },
            .labeled_statement => {
                current = @backingInt(node.data.binary.right);
                if (current == @backingInt(NodeIndex.none)) return true;
            },
            else => return false,
        }
        if (current == @backingInt(NodeIndex.none)) return false;
    }
    return true;
}

fn statementListRequiresLexicalScopeOwner(ast: *const Ast, list: ast_mod.NodeList) bool {
    const start: usize = list.start;
    const len: usize = list.len;
    if (start > ast.extra_data.items.len or len > ast.extra_data.items.len - start) return true;
    for (ast.extra_data.items[start .. start + len]) |raw| {
        if (statementRequiresLexicalScopeOwner(ast, raw)) return true;
    }
    return false;
}

fn generatedOwnerlessScopeRequiresOwner(ast: *const Ast, raw: u32, tag: Node.Tag) bool {
    if (raw >= ast.nodes.items.len) return false;
    const node = ast.nodes.items[raw];
    return switch (tag) {
        .program, .block_statement => statementListRequiresLexicalScopeOwner(ast, node.data.list),
        .for_statement => blk: {
            const extra = node.data.extra;
            if (extra >= ast.extra_data.items.len or ast.extra_data.items.len - extra < 4) break :blk true;
            const init_raw = ast.extra_data.items[extra];
            if (init_raw == @backingInt(NodeIndex.none)) break :blk false;
            if (init_raw >= ast.nodes.items.len) break :blk true;
            break :blk statementRequiresLexicalScopeOwner(ast, init_raw);
        },
        .for_in_statement, .for_of_statement, .for_await_of_statement => blk: {
            const left = node.data.ternary.a;
            if (left.isNone()) break :blk true;
            if (@backingInt(left) >= ast.nodes.items.len) break :blk true;
            break :blk statementRequiresLexicalScopeOwner(ast, @backingInt(left));
        },
        else => false,
    };
}

fn canonicalNamespaceBodyOwner(
    ast: *const Ast,
    parents: *const Parents,
    owners: *const std.AutoHashMapUnmanaged(u32, u32),
    scopes: []const Scope,
    body: u32,
) ?u32 {
    if (body >= ast.nodes.items.len) return null;
    const tag = ast.nodes.items[body].tag;
    if (tag != .block_statement and tag != .ts_module_block) return null;
    const primary = parents.get(body) orelse return null;
    if (primary >= ast.nodes.items.len) return null;
    const node = ast.nodes.items[primary];
    if (node.tag != .ts_module_declaration or node.data.binary.flags != 0 or
        @backingInt(node.data.binary.right) != body) return null;
    const scope = owners.get(body) orelse return null;
    if (scope >= scopes.len or scopes[scope].kind != .function or owners.get(primary) != scope) return null;
    return primary;
}

fn isCanonicalScopeOwnerAlias(
    ast: *const Ast,
    parent_by_node: *const Parents,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    scopes: []const Scope,
    owner_node: u32,
    scope_id: u32,
) bool {
    if (enumPreludeOwner(ast, parent_by_node, owner_node)) |owner| {
        if (scope_owner_map.get(owner) == scope_id and scopes[scope_id].kind == .function) return true;
    }
    if (staticBlockBodyOwner(ast, parent_by_node, owner_node)) |owner| {
        if (scope_owner_map.get(owner) == scope_id and scopes[scope_id].kind == .class_static_block) return true;
    }
    return canonicalNamespaceBodyOwner(ast, parent_by_node, scope_owner_map, scopes, owner_node) != null;
}

/// Check reachable scope-owner identities and their exact reference scopes.
/// Enum/static-block/namespace body nodes are aliases of their declaration
/// owners by construction; every other live scope must have one owner. This
/// strict form is suitable for syntax minification, where an unprovable
/// retained source-scope bridge can conservatively fall back to reanalysis.
pub fn hasExactReachableScopeOwnership(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    reachable: []const u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
) std.mem.Allocator.Error!bool {
    var parent_by_node: Parents = .empty;
    defer parent_by_node.deinit(allocator);
    try parent_by_node.ensureNodes(allocator, ast.nodes.items.len);
    for (reachable) |raw| {
        if (raw >= ast.nodes.items.len) return false;
        var children = ast_walk.children(ast, ast.nodes.items[raw]);
        while (children.next()) |child| {
            if (child.isNone()) continue;
            const child_raw = @backingInt(child);
            if (child_raw >= ast.nodes.items.len) return false;
            const parent = try parent_by_node.getOrPut(allocator, child_raw);
            if (!parent.found_existing) parent.value_ptr.* = raw;
        }
    }

    var first_owner_by_scope: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer first_owner_by_scope.deinit(allocator);
    for (reachable) |raw| {
        const scope_id = scope_owner_map.get(raw) orelse continue;
        if (scope_id >= scopes.len or raw >= ast.nodes.items.len) continue;
        if (!scopeOwnerKindMatches(ast.nodes.items[raw].tag, scopes[scope_id].kind)) return false;
        if (isCanonicalScopeOwnerAlias(ast, &parent_by_node, scope_owner_map, scopes, raw, scope_id)) continue;
        const owner = try first_owner_by_scope.getOrPut(allocator, scope_id);
        if (owner.found_existing and owner.value_ptr.* != raw) return false;
        if (!owner.found_existing) owner.value_ptr.* = raw;
    }

    for (references) |reference| {
        if (reference.flags.declare) {
            if (reference.declaration_node_index.isNone()) continue;
            const node = @backingInt(reference.declaration_node_index);
            const symbol_id = @backingInt(reference.symbol_id);
            if (node >= ast.nodes.items.len or symbol_id >= symbols.len or node >= symbol_ids.len or
                symbol_ids[node] != symbol_id) return false;
            const expected = expectedGraphBindingScope(
                ast,
                root,
                &parent_by_node,
                scope_owner_map,
                scopes,
                node,
                symbols[symbol_id].kind,
            ) orelse return false;
            if (symbols[symbol_id].scope_id.isNone() or @backingInt(symbols[symbol_id].scope_id) != expected)
                return false;
            continue;
        }
        if (reference.node_index.isNone()) continue;
        const raw = @backingInt(reference.node_index);
        if (raw >= ast.nodes.items.len) return false;
        const expected = expectedReferenceScope(ast, root, &parent_by_node, scope_owner_map, raw) orelse return false;
        if (reference.scope_id.isNone() or @backingInt(reference.scope_id) != expected.scope) return false;
    }
    return true;
}

fn expectedGraphBindingScope(
    ast: *const Ast,
    root: NodeIndex,
    parent_by_node: *const Parents,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    scopes: []const Scope,
    node: u32,
    kind: SymbolKind,
) ?u32 {
    if (node >= ast.nodes.items.len) return null;
    if (ast.nodes.items[node].tag != .binding_identifier) {
        return if (expectedReferenceScope(ast, root, parent_by_node, scope_owner_map, node)) |expected|
            expected.scope
        else
            null;
    }

    var child = node;
    var parent = parent_by_node.get(child);
    var hops: usize = 0;
    while (parent) |raw| : (hops += 1) {
        if (hops >= ast.nodes.items.len or raw >= ast.nodes.items.len) return null;
        const ancestor = ast.nodes.items[raw];
        if (ancestor.tag == .function_expression and ancestor.data.extra < ast.extra_data.items.len and
            ast.extra_data.items[ancestor.data.extra] == child)
        {
            const function_scope = scope_owner_map.get(raw) orelse return null;
            if (function_scope >= scopes.len or scopes[function_scope].parent.isNone()) return null;
            const name_scope = scopes[function_scope].parent;
            return if (@backingInt(name_scope) < scopes.len) @backingInt(name_scope) else null;
        }
        child = raw;
        parent = parent_by_node.get(child);
    }

    const lexical = expectedReferenceScope(ast, root, parent_by_node, scope_owner_map, node) orelse return null;
    if (kind == .variable_var or graphBindingOutputIsVar(ast, parent_by_node, node))
        return nearestVarScope(lexical.scope, scopes);
    return lexical.scope;
}

fn graphBindingOutputIsVar(
    ast: *const Ast,
    parent_by_node: *const Parents,
    node: u32,
) bool {
    var child = node;
    var parent = parent_by_node.get(child);
    var hops: usize = 0;
    while (parent) |raw| : (hops += 1) {
        if (hops >= ast.nodes.items.len or raw >= ast.nodes.items.len) return false;
        const ancestor = ast.nodes.items[raw];
        if (ancestor.tag == .variable_declaration)
            return ast.variableDeclarationKind(ancestor) == .@"var";
        switch (ancestor.tag) {
            .function_declaration,
            .function_expression,
            .function,
            .arrow_function_expression,
            .class_declaration,
            .class_expression,
            .catch_clause,
            => return false,
            else => {},
        }
        child = raw;
        parent = parent_by_node.get(child);
    }
    return false;
}

fn staticBlockBodyOwner(ast: *const Ast, parents: *const Parents, block: u32) ?u32 {
    const owner = parents.get(block) orelse return null;
    if (owner >= ast.nodes.items.len or ast.nodes.items[block].tag != .block_statement) return null;
    const node = ast.nodes.items[owner];
    return if (node.tag == .static_block and @backingInt(node.data.unary.operand) == block) owner else null;
}

fn enumPreludeOwner(ast: *const Ast, parents: *const Parents, block: u32) ?u32 {
    const owner = parents.get(block) orelse return null;
    if (owner >= ast.nodes.items.len or ast.nodes.items[block].tag != .block_statement) return null;
    const node = ast.nodes.items[owner];
    if (node.tag != .ts_enum_declaration or node.data.extra + ast_mod.EnumExtra.runtime_prelude >= ast.extra_data.items.len) return null;
    return if (@backingInt(ast.readExtraNode(node.data.extra, ast_mod.EnumExtra.runtime_prelude)) == block) owner else null;
}

fn exactVisit(ctx: *ExactCtx, idx: NodeIndex, node: Node) ast_walk.WalkAction {
    switch (node.tag) {
        .static_member_expression => {
            ctx.markName(@fromBackingInt(@intCast(ctx.ast.extra_data.items[node.data.extra + 1])));
            return .descend;
        },
        .jsx_attribute => {
            ctx.markName(node.data.binary.left);
            return .descend;
        },
        .jsx_namespaced_name => {
            ctx.markName(node.data.binary.left);
            ctx.markName(node.data.binary.right);
            return .descend;
        },
        .jsx_member_expression => {
            ctx.markJsxMember(idx);
            return .descend;
        },
        .jsx_identifier => {
            const raw = @backingInt(idx);
            if (ctx.jsx_variable_roots.contains(raw)) {
                ctx.checkIdentifier(idx);
                return .descend;
            }
            const name = ctx.ast.getText(node.data.string_ref);
            if (name.len > 0 and !std.ascii.isLower(name[0])) ctx.checkIdentifier(idx);
            return .descend;
        },
        .object_property, .binding_property => {
            const key = node.data.binary.left;
            const value = node.data.binary.right;
            if (!value.isNone() and value != key) ctx.markName(key);
            return .descend;
        },
        .assignment_target_property_property => {
            if (node.data.binary.left != node.data.binary.right) ctx.markName(node.data.binary.left);
            return .descend;
        },
        .import_specifier => {
            // The imported side is a label; an unaliased specifier reuses the
            // local node and is classified as a declaration below.
            if (node.data.binary.left != node.data.binary.right) ctx.markName(node.data.binary.left);
            return .descend;
        },
        .method_definition, .property_definition, .accessor_property => {
            ctx.markName(@fromBackingInt(@intCast(ctx.ast.extra_data.items[node.data.extra])));
            return .descend;
        },
        .ts_enum_member, .flow_enum_member => {
            ctx.markName(node.data.binary.left);
            return .descend;
        },
        .export_named_declaration => {
            // Names in a sourced re-export are both module labels, not local
            // references. Source-less exports still resolve the local side.
            const extra = node.data.extra;
            if (extra + 3 < ctx.ast.extra_data.items.len and
                ctx.ast.extra_data.items[extra + 3] != @backingInt(NodeIndex.none))
            {
                const start = ctx.ast.extra_data.items[extra + 1];
                const len = ctx.ast.extra_data.items[extra + 2];
                if (start <= ctx.ast.extra_data.items.len and len <= ctx.ast.extra_data.items.len - start) {
                    for (ctx.ast.extra_data.items[start .. start + len]) |raw_spec| {
                        const spec = ctx.ast.getNode(@fromBackingInt(@intCast(raw_spec)));
                        if (spec.tag != .export_specifier) continue;
                        ctx.markName(spec.data.binary.left);
                        ctx.markName(spec.data.binary.right);
                    }
                }
            }
            return .descend;
        },
        .export_all_declaration => {
            // `export * as ns` stores its exported namespace label in an
            // identifier node, but the name is a module label, not a lexical
            // reference and therefore has no SymbolId or Reference row.
            const extra = node.data.extra;
            if (extra <= ctx.ast.extra_data.items.len and
                ctx.ast.extra_data.items.len - extra >= 4)
            {
                const exported_name: NodeIndex = @fromBackingInt(
                    @intCast(ctx.ast.extra_data.items[extra]),
                );
                if (!exported_name.isNone() and @backingInt(exported_name) < ctx.ast.nodes.items.len)
                    ctx.markName(exported_name);
            }
            return .descend;
        },
        .export_specifier => {
            // The exported name is a property label. When no alias is written,
            // the parser may reuse the same node for both sides; preserve that
            // node as the local binding reference in that case.
            if (node.data.binary.left != node.data.binary.right) ctx.markName(node.data.binary.right);
            return .descend;
        },
        .labeled_statement => {
            // Labels use identifier nodes in the same namespace as variable
            // references but do not denote SymbolIds.
            ctx.markName(node.data.binary.left);
            return .descend;
        },
        .break_statement, .continue_statement => {
            // Labels occupy the same AST identifier tag as variable reads, but
            // are resolved in the label namespace and never carry a SymbolId.
            ctx.markName(node.data.unary.operand);
            return .descend;
        },
        .identifier_reference, .binding_identifier, .assignment_target_identifier => ctx.checkIdentifier(idx),
        else => {},
    }
    return .descend;
}

const BindingScopeProofMap = std.AutoHashMapUnmanaged(u64, bool);

fn bindingScopeProofKey(node: u32, symbol_id: u32) u64 {
    return (@as(u64, node) << 32) | symbol_id;
}

const ExactCtx = struct {
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    // Parameters of one function normally arrive together. Even a simple
    // list needs a full scan to rule out defaults and destructuring.
    last_parameters: ?struct { node: u32, scope: ?u32 } = null,
    parser_node_count: u32,
    parent_by_node: *const Parents,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    symbol_ids: []const ?u32,
    declaration_nodes: *const NodeSet,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    /// Output-only lexical lookup; source maps above remain authoritative for
    /// declaration and binding identity checks.
    resolution_scope_maps: ?[]const std.StringHashMapUnmanaged(usize) = null,
    known_output_names: ?*const std.AutoHashMapUnmanaged(u32, []const u8) = null,
    namespace_member_owners: ?*const std.AutoHashMapUnmanaged(u32, u32) = null,
    namespace_scope_owners: ?*const std.AutoHashMapUnmanaged(u32, u32) = null,
    all_references: []const Reference = &.{},
    references_by_node: *const ast_walk.NodeMap(IndexedReference),
    helper_reference_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    dynamic_eval_units: *const std.AutoHashMapUnmanaged(u32, void),
    /// The subset whose direct eval did not come from the source.
    added_eval_units: ?*const std.AutoHashMapUnmanaged(u32, void) = null,
    with_body_roots: *const std.AutoHashMapUnmanaged(u32, void),
    declared_symbols: std.DynamicBitSetUnmanaged = .{},
    unresolved_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    origins: *const std.AutoHashMapUnmanaged(u32, u32),
    erased_const_enum_external_origins: ?*const std.AutoHashMapUnmanaged(u32, u32) = null,
    output_external_origins: ?*const @import("../semantic/node_scope_provenance.zig").Map = null,
    /// Output-normal-form admission records only StrictReport's delegated
    /// binding candidates whose storage ScopeIds pass this walk.
    binding_scope_proofs: ?*BindingScopeProofMap = null,
    reachable_nodes: *const NodeSet,
    /// Scopes some reachable node owns, one bit per ScopeId. Without it each question walks
    /// every reachable node.
    owned_scopes: ?*const std.DynamicBitSet = null,
    /// What `expectedReferenceScope` finds, for every reachable node. Without it each question
    /// climbs up the tree.
    scope_above: ?*const ast_walk.NodeMap(ExpectedScopeOwner) = null,
    frame_bindings: *const FrameBindings,
    report: *ExactReport,
    name_positions: NodeSet = .empty,
    jsx_variable_roots: std.AutoHashMapUnmanaged(u32, void) = .empty,
    oom: bool = false,
    emit_details: bool = true,

    fn expectedScope(ctx: *const ExactCtx, node: u32) ?ExpectedScopeOwner {
        if (ctx.scope_above) |known| return known.get(node);
        return expectedReferenceScope(ctx.ast, ctx.root, ctx.parent_by_node, ctx.scope_owner_map, node);
    }

    fn isWithinWithBody(ctx: *const ExactCtx, node: u32) bool {
        if (ctx.with_body_roots.count() == 0) return false;
        var current = node;
        var hops: usize = 0;
        while (hops <= ctx.ast.nodes.items.len) : (hops += 1) {
            if (ctx.with_body_roots.contains(current)) return true;
            if (current == @backingInt(ctx.root)) return false;
            current = ctx.parent_by_node.get(current) orelse return false;
        }
        return false;
    }

    fn isDirectEvalCallee(ctx: *const ExactCtx, node: u32) bool {
        const parent = ctx.parent_by_node.get(node) orelse return false;
        if (parent >= ctx.ast.nodes.items.len) return false;
        const call = ctx.ast.nodes.items[parent];
        return call.tag == .call_expression and call.data.extra < ctx.ast.extra_data.items.len and
            ctx.ast.extra_data.items[call.data.extra] == node;
    }

    fn sharesUnitWithAddedEval(ctx: *const ExactCtx, scope: u32) bool {
        const units = ctx.added_eval_units orelse return false;
        if (units.count() == 0) return false;
        const unit = exactExecutionUnit(ctx.scopes, @fromBackingInt(@intCast(scope))) orelse return true;
        return units.contains(unit);
    }

    fn hasDynamicNameEnvironment(ctx: *const ExactCtx, node: u32, scope: ?u32) bool {
        if (ctx.isWithinWithBody(node)) return true;
        if (scope) |scope_id| {
            const unit = exactExecutionUnit(ctx.scopes, @fromBackingInt(@intCast(scope_id))) orelse
                return ctx.dynamic_eval_units.count() > 0;
            return ctx.dynamic_eval_units.contains(unit);
        }
        // A broken or absent owner path cannot establish whether an eval shares
        // this reference's execution environment; preserve the uncertainty.
        return ctx.dynamic_eval_units.count() > 0;
    }

    fn markName(ctx: *ExactCtx, idx: NodeIndex) void {
        if (idx.isNone() or ctx.ast.getNode(idx).tag == .computed_property_key) return;
        ctx.name_positions.put(ctx.allocator, @backingInt(idx), {}) catch {
            ctx.oom = true;
        };
    }

    fn markJsxMember(ctx: *ExactCtx, idx: NodeIndex) void {
        var current = idx;
        while (!current.isNone()) {
            const member = ctx.ast.getNode(current);
            if (member.tag != .jsx_member_expression) break;
            ctx.markName(member.data.binary.right);
            current = member.data.binary.left;
        }
        if (!current.isNone() and ctx.ast.getNode(current).tag == .jsx_identifier) {
            ctx.jsx_variable_roots.put(ctx.allocator, @backingInt(current), {}) catch {
                ctx.oom = true;
            };
        }
    }

    fn classifyExternalReference(ctx: *const ExactCtx, node: u32, name: []const u8) ExternalReferenceClassification {
        const expected = ctx.expectedScope(node) orelse {
            // A copied unresolved name remains external only when no lexical
            // or isolated helper binding anywhere could shadow it. Dynamic
            // eval/with scopes make that proof impossible, so keep it visible
            // as unclassified instead of guessing.
            if (ctx.hasDynamicNameEnvironment(node, null) or
                resolveInAnyScope(ctx.scope_maps, ctx.helper_scope_map, name) or
                hasNamespaceMemberNamed(ctx, name)) return .unknown_scope;
            return .external;
        };
        // The `eval` reference that triggers direct eval is resolved before
        // the eval environment exists. Keep an unresolved intrinsic eval
        // external while still treating other references in that execution
        // unit as dynamic.
        // A global read minted by a lowering names the host binding itself,
        // like a helper read, so it needs no proof about a source name. That
        // holds only for an eval the source contains: nothing protected the
        // names around one that a plugin added.
        const minted = ctx.explicit_global_nodes.contains(node) and !ctx.sharesUnitWithAddedEval(expected.scope);
        if (!ctx.isDirectEvalCallee(node) and !minted and
            ctx.hasDynamicNameEnvironment(node, expected.scope)) return .unknown_scope;
        if (resolveInExactScopes(ctx, name, @fromBackingInt(@intCast(expected.scope)))) |symbol_id| {
            if (!ctx.isErasedTypeOnlyImportBinding(name, symbol_id) and
                !ctx.isErasedConstEnumExternalReference(node, name, symbol_id)) return .shadowed;
        }
        if (ctx.helper_scope_map.get(name) != null) return .shadowed;
        return .external;
    }

    /// A minified standalone lenient-JS transform can leave an unsupported
    /// runtime read after erasing its local const enum. Treat the retained
    /// source scope-map entry as stale only when the transform carries the
    /// exact output-reference -> source-enum-binding proof and the declaration
    /// is a single local const enum that is absent from the output graph.
    fn isErasedConstEnumExternalReference(ctx: *const ExactCtx, node: u32, name: []const u8, symbol_id: u32) bool {
        const origins = ctx.erased_const_enum_external_origins orelse return false;
        const binding_raw = origins.get(node) orelse return false;
        if (!ctx.explicit_global_nodes.contains(node) or binding_raw >= ctx.parser_node_count or
            binding_raw >= ctx.ast.nodes.items.len or binding_raw >= ctx.symbol_ids.len or
            ctx.ast.nodes.items[binding_raw].tag != .binding_identifier or
            ctx.symbol_ids[binding_raw] != symbol_id or symbol_id >= ctx.symbols.len or
            hasReachableBindingForSymbol(ctx, symbol_id)) return false;
        const binding = ctx.ast.nodes.items[binding_raw];
        const symbol = ctx.symbols[symbol_id];
        if (symbol.scope_id.isNone() or symbol.name.start != binding.span.start or
            symbol.name.end != binding.span.end or symbol.isExported() or symbol.isSynthetic() or
            symbol.synthetic_name.len != 0 or symbol.synthetic_owner_id != null or
            symbol.output_name_hint.len != 0 or
            (symbol.kind != .variable_let and symbol.kind != .variable_var)) return false;
        const source_name = ctx.ast.getText(binding.span);
        if (!Scanner.identifierValueEquals(source_name, name)) return false;

        var reachable_bindings = ctx.reachable_nodes.keyIterator();
        while (reachable_bindings.next()) |raw_ptr| {
            const raw = raw_ptr.*;
            if (raw >= ctx.ast.nodes.items.len) return false;
            const output_binding = ctx.ast.nodes.items[raw];
            if (output_binding.tag == .binding_identifier and
                Scanner.identifierValueEquals(ctx.ast.getText(output_binding.span), source_name)) return false;
        }

        var declaration_matches: usize = 0;
        for (ctx.ast.nodes.items[0..ctx.parser_node_count], 0..) |declaration, raw| {
            if (declaration.tag != .ts_enum_declaration) continue;
            const extra = declaration.data.extra;
            if (extra >= ctx.ast.extra_data.items.len or ctx.ast.extra_data.items.len - extra <= 3 or
                ctx.ast.extra_data.items[extra] != binding_raw or ctx.ast.extra_data.items[extra + 3] != 1)
                continue;
            declaration_matches += 1;
            if (ctx.reachable_nodes.contains(@intCast(raw))) return false;
        }
        return declaration_matches == 1;
    }

    /// TypeScript metadata intentionally emits a guarded reference for an
    /// `import type`, even though the import binding itself is erased. Such a
    /// reference is external in the output lexical environment, so the stale
    /// source scope-map entry must not make it look shadowed.
    fn isErasedTypeOnlyImportBinding(ctx: *const ExactCtx, name: []const u8, symbol_id: u32) bool {
        if (symbol_id >= ctx.symbols.len or ctx.symbols[symbol_id].kind != .import_binding or
            hasReachableBindingForSymbol(ctx, symbol_id)) return false;

        for (ctx.ast.nodes.items) |node| {
            if (node.tag != .import_declaration) continue;
            const import_start = node.data.extra;
            if (import_start > ctx.ast.extra_data.items.len or
                ctx.ast.extra_data.items.len - import_start < 6) continue;
            const import = module_parser.readImportDeclExtras(ctx.ast, import_start);
            if (import.specs_start > ctx.ast.extra_data.items.len or
                import.specs_len > ctx.ast.extra_data.items.len - import.specs_start) continue;
            var i: u32 = 0;
            while (i < import.specs_len) : (i += 1) {
                const spec_idx: NodeIndex = @fromBackingInt(@intCast(ctx.ast.extra_data.items[import.specs_start + i]));
                if (spec_idx.isNone() or @backingInt(spec_idx) >= ctx.ast.nodes.items.len) continue;
                const spec = ctx.ast.getNode(spec_idx);
                const local_idx = switch (spec.tag) {
                    .import_default_specifier, .import_namespace_specifier => spec_idx,
                    .import_specifier => spec.data.binary.right,
                    else => continue,
                };
                if (local_idx.isNone() or @backingInt(local_idx) >= ctx.ast.nodes.items.len or
                    @backingInt(local_idx) >= ctx.symbol_ids.len or
                    ctx.symbol_ids[@backingInt(local_idx)] != symbol_id) continue;
                const local_name = ctx.ast.getText(ctx.ast.getNode(local_idx).span);
                if (!std.mem.eql(u8, local_name, name)) continue;
                const inline_type_only = spec.tag == .import_specifier and
                    (spec.data.binary.flags & module_parser.SPEC_FLAG_TYPE_ONLY) != 0;
                if (import.is_type_only or inline_type_only) return true;
            }
        }
        return false;
    }

    fn isEnumObjectBase(ctx: *const ExactCtx, node_raw: u32) bool {
        var child = node_raw;
        var hops: usize = 0;
        while (ctx.parent_by_node.get(child)) |parent_raw| : (hops += 1) {
            if (hops >= ctx.ast.nodes.items.len or parent_raw >= ctx.ast.nodes.items.len) return false;
            const parent = ctx.ast.nodes.items[parent_raw];
            if (ast_mod.Node.Tag.isTransparentTypeWrapper(parent.tag) and
                parent.data.unary.operand == @as(NodeIndex, @fromBackingInt(@intCast(child))))
            {
                child = parent_raw;
                continue;
            }
            if (parent.tag == .static_member_expression) {
                return ctx.ast.readExtraNode(parent.data.extra, 0) == @as(NodeIndex, @fromBackingInt(@intCast(child)));
            }
            return false;
        }
        return false;
    }

    fn isEnumMemberReference(ctx: *ExactCtx, node_raw: u32, name: []const u8, symbol_id: u32, use_scope: ScopeId) bool {
        if (symbol_id >= ctx.symbols.len) return false;
        const symbol = ctx.symbols[symbol_id];
        if (symbol.synthetic_kind != .enum_iife_member or !Scanner.identifierValueEquals(name, symbol.synthetic_name)) return false;
        // The known proxy supplies StringValue; spelling never selects an SID.
        const value_name = symbol.synthetic_name;
        const owner_id = symbol.synthetic_owner_id orelse return false;
        const parameter_raw = @backingInt(owner_id);
        if (parameter_raw >= ctx.symbols.len or ctx.symbols[parameter_raw].synthetic_kind != .enum_iife_parameter or
            ctx.symbols[parameter_raw].scope_id != symbol.scope_id) return false;
        if (isEnumObjectBase(ctx, node_raw)) return false;
        if (!exactVisibleFrom(ctx.scopes, ctx.symbols, @fromBackingInt(@intCast(symbol_id)), use_scope)) return false;

        var owner_raw: ?u32 = null;
        var member_raw: ?u32 = null;
        var current_member: ?u32 = null;
        var current = node_raw;
        var hops: usize = 0;
        while (ctx.parent_by_node.get(current)) |parent| : (hops += 1) {
            if (hops >= ctx.ast.nodes.items.len or parent >= ctx.ast.nodes.items.len) return false;
            const ancestor = ctx.ast.nodes.items[parent];
            if (ancestor.tag == .ts_enum_member and current_member == null) current_member = parent;
            if (ancestor.tag == .ts_enum_declaration) {
                if (current_member) |member| {
                    if (ctx.scope_owner_map.get(parent) == @as(?u32, @intCast(@backingInt(symbol.scope_id)))) {
                        owner_raw = parent;
                        member_raw = member;
                        break;
                    }
                    // An earlier same-name member in a nested enum owns the
                    // bare reference. Only keep tracing when this enum has no
                    // visible member with that name; later members do not
                    // shadow a reference from an earlier initializer.
                    if (enumHasPrecedingMemberNamed(ctx, parent, member, value_name)) return false;
                    current_member = null;
                }
            }
            current = parent;
        }
        const enum_owner_raw = owner_raw orelse return false;
        const owner_member_raw = member_raw orelse return false;

        const declaration = ctx.ast.nodes.items[enum_owner_raw];
        const extra = declaration.data.extra;
        if (extra + 2 >= ctx.ast.extra_data.items.len) return false;
        const members_start = ctx.ast.extra_data.items[extra + 1];
        const members_len = ctx.ast.extra_data.items[extra + 2];
        if (members_start > ctx.ast.extra_data.items.len or members_len > ctx.ast.extra_data.items.len - members_start) return false;

        var current_position: ?u32 = null;
        var target_position: ?u32 = null;
        for (ctx.ast.extra_data.items[members_start .. members_start + members_len], 0..) |raw_member, position| {
            const listed_member: NodeIndex = @fromBackingInt(@intCast(raw_member));
            if (raw_member == owner_member_raw) current_position = @intCast(position);
            if (listed_member.isNone() or @backingInt(listed_member) >= ctx.ast.nodes.items.len) continue;
            const member_node = ctx.ast.getNode(listed_member);
            if (member_node.tag != .ts_enum_member or member_node.data.binary.left.isNone()) continue;
            const key_idx = member_node.data.binary.left;
            if (@backingInt(key_idx) >= ctx.ast.nodes.items.len) continue;
            const key = ctx.ast.getNode(key_idx);
            if (key.span.start != symbol.name.start or key.span.end != symbol.name.end) continue;
            if (enumMemberKeyMatches(ctx, key_idx, value_name) orelse false) target_position = @intCast(position);
        }
        const use_position = current_position orelse return false;
        const declaration_position = target_position orelse return false;
        if (declaration_position >= use_position) return false;

        // Initializer-local bindings win over a virtual member. The generated
        // enum-object parameter shares the source enum name, so permit that one
        // binding in the owner scope; object-base references were rejected above.
        var scope = use_scope;
        var scope_hops: usize = 0;
        while (scope_hops <= ctx.scopes.len) : (scope_hops += 1) {
            if (!exactValidScope(ctx.scopes, scope)) return false;
            if (scope.toIndex() < ctx.scope_maps.len) {
                if (ctx.scope_maps[scope.toIndex()].get(value_name)) |mapped| {
                    const is_owner_enum_parameter = scope == symbol.scope_id and mapped < ctx.symbols.len and
                        ctx.symbols[mapped].synthetic_kind == .enum_iife_parameter;
                    if (!is_owner_enum_parameter) return false;
                }
            }
            if (scope == symbol.scope_id) return true;
            scope = ctx.scopes[scope.toIndex()].parent;
        }
        return false;
    }

    fn enumMemberKeyMatches(ctx: *ExactCtx, key_idx: NodeIndex, name: []const u8) ?bool {
        if (key_idx.isNone() or @backingInt(key_idx) >= ctx.ast.nodes.items.len) return null;
        const key = ctx.ast.getNode(key_idx);
        return switch (key.tag) {
            .identifier_reference, .binding_identifier => blk: {
                const raw = ctx.ast.identifierNameText(key);
                const decoded = Scanner.decodeIdentifierEscapesAlloc(ctx.allocator, raw) catch {
                    ctx.oom = true;
                    break :blk null;
                };
                defer if (decoded.ptr != raw.ptr) ctx.allocator.free(decoded);
                if (!Scanner.identifierValueEquals(raw, decoded)) break :blk null;
                break :blk std.mem.eql(u8, decoded, name);
            },
            .string_literal => blk: {
                const stripped = Ast.stripStringQuotes(ctx.ast.getText(key.span));
                if (std.mem.indexOfScalar(u8, stripped, '\\') == null)
                    break :blk std.mem.eql(u8, stripped, name);
                const decoded = (ctx.ast.staticKeyName(ctx.allocator, key_idx) catch {
                    ctx.oom = true;
                    break :blk false;
                }) orelse break :blk false;
                defer ctx.allocator.free(decoded);
                break :blk std.mem.eql(u8, decoded, name);
            },
            else => null,
        };
    }

    fn enumHasPrecedingMemberNamed(ctx: *ExactCtx, enum_raw: u32, current_member_raw: u32, name: []const u8) bool {
        if (enum_raw >= ctx.ast.nodes.items.len or current_member_raw >= ctx.ast.nodes.items.len or
            ctx.ast.nodes.items[enum_raw].tag != .ts_enum_declaration or
            ctx.ast.nodes.items[current_member_raw].tag != .ts_enum_member) return true;
        const extra = ctx.ast.nodes.items[enum_raw].data.extra;
        if (extra > ctx.ast.extra_data.items.len or ctx.ast.extra_data.items.len - extra < 3) return true;
        const members_start = ctx.ast.extra_data.items[extra + 1];
        const members_len = ctx.ast.extra_data.items[extra + 2];
        if (members_start > ctx.ast.extra_data.items.len or members_len > ctx.ast.extra_data.items.len - members_start) return true;
        const members = ctx.ast.extra_data.items[members_start .. members_start + members_len];
        var current_position: ?usize = null;
        for (members, 0..) |raw_member, position| {
            if (raw_member == current_member_raw) {
                if (current_position != null) return true;
                current_position = position;
            }
        }
        const limit = current_position orelse return true;
        for (members[0..limit]) |raw_member| {
            if (raw_member >= ctx.ast.nodes.items.len or ctx.ast.nodes.items[raw_member].tag != .ts_enum_member) return true;
            const member = ctx.ast.nodes.items[raw_member];
            const key_idx = member.data.binary.left;
            if (key_idx.isNone() or @backingInt(key_idx) >= ctx.ast.nodes.items.len) return true;
            if (enumMemberKeyMatches(ctx, key_idx, name) orelse true) return true;
            if (ctx.oom) return true;
        }
        return false;
    }

    fn checkIdentifier(ctx: *ExactCtx, idx: NodeIndex) void {
        const raw = @backingInt(idx);
        if (ctx.name_positions.contains(raw)) return;
        const node = ctx.ast.getNode(idx);
        if (!ctx.reachable_nodes.contains(raw)) if (ctx.emit_details) ctx.ast.emitDiagnostic(
            .raw,
            "zntc: symbol-identity-traversal-mismatch node={d} name={s} root={d}\n",
            .{ raw, ctx.ast.getText(node.data.string_ref), @backingInt(ctx.root) },
        );
        const name = ctx.ast.getText(node.data.string_ref);
        const generated = raw >= ctx.parser_node_count;
        const finding: ExactFinding = .{
            .name = name,
            .tag = node.tag,
            .node_index = raw,
            .span_start = node.span.start,
        };
        const is_binding = node.tag == .binding_identifier or
            ctx.declaration_nodes.contains(raw);
        if (generated) {
            if (is_binding) {
                ctx.report.generated_bindings += 1;
            } else {
                ctx.report.generated_references += 1;
            }
        }
        const maybe_id = if (raw < ctx.symbol_ids.len) ctx.symbol_ids[raw] else null;
        if (maybe_id == null) {
            if (is_binding) {
                ctx.report.missing_binding += 1;
                if (generated) {
                    recordLegacyDebt(ctx.report, "missing_binding", finding);
                    if (ctx.emit_details) ctx.ast.emitDiagnostic(.raw, "zntc: symbol-debt-node kind=missing_binding node={d} name={s} tag={s} span={d}\n", .{ raw, name, @tagName(node.tag), node.span.start });
                }
                if (ctx.report.first_missing_binding == null) ctx.report.first_missing_binding = finding;
            } else {
                const external_evidence = hasExactExternalEvidence(
                    ctx.ast,
                    raw,
                    ctx.parser_node_count,
                    ctx.unresolved_nodes,
                    ctx.explicit_global_nodes,
                    ctx.origins,
                );
                const erased_origin = if (ctx.output_external_origins) |map| if (map.get(@fromBackingInt(raw))) |entry| entry.external_import != null or entry.source_external != null else false else false;
                const external_classification = if (erased_origin) erased: {
                    // This is an ordinary post-erasure lookup, including a
                    // dynamic environment. It has no intrinsic-global power.
                    const expected = ctx.expectedScope(raw) orelse break :erased ExternalReferenceClassification.unknown_scope;
                    if (resolveInExactScopes(ctx, name, @fromBackingInt(@as(u32, @intCast(expected.scope))))) |_| break :erased ExternalReferenceClassification.shadowed;
                    break :erased ExternalReferenceClassification.external;
                } else if (external_evidence)
                    ctx.classifyExternalReference(raw, name)
                else
                    .unknown_scope;
                switch (external_classification) {
                    .external => ctx.report.external_references += 1,
                    .shadowed => {
                        ctx.report.shadowed_external_reference += 1;
                        if (ctx.report.first_shadowed_external_reference == null)
                            ctx.report.first_shadowed_external_reference = finding;
                        if (ctx.emit_details) ctx.ast.emitDiagnostic(
                            .raw,
                            "zntc: symbol-shadowed-external node={d} name={s}\n",
                            .{ raw, name },
                        );
                    },
                    .unknown_scope => {
                        ctx.report.unclassified_reference += 1;
                        if (generated) {
                            recordLegacyDebt(ctx.report, "unclassified_reference", finding);
                            if (ctx.emit_details) ctx.ast.emitDiagnostic(.raw, "zntc: symbol-debt-node kind=unclassified_reference node={d} name={s} tag={s} span={d}\n", .{ raw, name, @tagName(node.tag), node.span.start });
                        }
                        if (ctx.report.first_unclassified_reference == null) ctx.report.first_unclassified_reference = finding;
                    },
                }
            }
            return;
        }
        const raw_id = maybe_id.?;
        if (raw_id >= ctx.symbols.len) {
            ctx.report.invalid_id += 1;
            return;
        }
        const id: SymbolId = @fromBackingInt(@intCast(raw_id));
        const symbol = ctx.symbols[raw_id];
        if (!exactValidScope(ctx.scopes, symbol.scope_id)) {
            ctx.report.invalid_scope += 1;
        }
        if (is_binding) {
            const symbol_name = exactSymbolName(ctx.ast, &symbol);
            // `\u0078` 와 `x` 는 같은 이름 — escape 를 풀어 비교한다 (#5667).
            if (!Scanner.identifierNamesEqual(baseName(name), baseName(symbol_name))) ctx.report.identity_mismatch += 1;
            if (node.tag == .binding_identifier) {
                const parameter_scope = if (symbol.kind == .parameter) nonSimpleParameterScope(ctx, raw) else null;
                const expected_scope = parameter_scope orelse expectedBindingScope(ctx, raw, symbol.kind);
                if (expected_scope) |expected| {
                    const lexical_scope = functionExpressionNameBindingScope(ctx, raw, raw_id) orelse ctx.expectedScope(raw);
                    const resolved = resolveInScopes(ctx.scopes, ctx.scope_maps, symbol_name, @fromBackingInt(@intCast(expected)));
                    const owner_binding = if (expected < ctx.scope_maps.len)
                        ctx.scope_maps[expected].get(symbol_name)
                    else
                        null;
                    const lexical_binding = if (lexical_scope) |lexical|
                        if (lexical.scope < ctx.scope_maps.len) ctx.scope_maps[lexical.scope].get(symbol_name) else null
                    else
                        null;
                    const lexical_binding_matches = lexical_binding != null and lexical_binding.? == raw_id;
                    const separate_parameter_environment = if (parameter_scope) |scope|
                        scope == symbol.scope_id.toIndex()
                    else
                        false;
                    const shadowed_lexical_owner = lexical_binding != null and lexical_binding.? != raw_id and
                        !separate_parameter_environment;
                    const shadowed_storage_owner = owner_binding != null and owner_binding.? != raw_id and
                        !lexical_binding_matches;
                    const symbol_keeps_lexical_scope = if (lexical_scope) |lexical|
                        symbol.scope_id.toIndex() == lexical.scope
                    else
                        false;
                    const retained_source_scope = !hasReachableScopeOwner(ctx, @backingInt(symbol.scope_id)) and
                        (resolved == null or resolved.? == raw_id);
                    const annex_b_alias = lexical_binding_matches and
                        isAnnexBBlockFunctionAlias(ctx.scopes, &symbol, expected);
                    if (shadowed_lexical_owner or shadowed_storage_owner or
                        (symbol.scope_id.toIndex() != expected and
                            !symbol_keeps_lexical_scope and !annex_b_alias and
                            !retained_source_scope and !isRetainedCatchBinding(ctx, raw, raw_id, symbol.scope_id)))
                    {
                        ctx.report.binding_scope_mismatch += 1;
                    } else if (ctx.binding_scope_proofs) |proofs| {
                        if (proofs.getPtr(bindingScopeProofKey(raw, raw_id))) |proven| proven.* = true;
                    }
                } else {
                    ctx.report.binding_scope_unknown += 1;
                }
            }
            if (symbol.scope_id.toIndex() < ctx.scope_maps.len) {
                const mapped = ctx.scope_maps[symbol.scope_id.toIndex()].get(symbol_name);
                const isolated_helper_binding = symbol.kind == .import_binding and
                    ctx.helper_scope_map.get(symbol_name) == raw_id and
                    if (mapped) |mapped_id|
                        mapped_id != raw_id and mapped_id < ctx.symbols.len and
                            ctx.symbols[mapped_id].scope_id == symbol.scope_id and
                            std.mem.eql(u8, exactSymbolName(ctx.ast, &ctx.symbols[mapped_id]), symbol_name)
                    else
                        false;
                if ((mapped == null or mapped.? != raw_id) and !isolated_helper_binding) recordScopeMapMismatch(
                    ctx.report,
                    "binding-not-in-scope-map",
                    @backingInt(symbol.scope_id),
                    raw_id,
                    symbol_name,
                );
            } else {
                recordScopeMapMismatch(ctx.report, "binding-scope-map-out-of-range", @backingInt(symbol.scope_id), raw_id, symbol_name);
            }
            if (symbol.synthetic_name.len > 0 and
                (raw_id >= ctx.declared_symbols.bit_length or !ctx.declared_symbols.isSet(raw_id)))
            {
                ctx.report.missing_reference += 1;
                recordLegacyDebt(ctx.report, "missing_reference", finding);
                if (ctx.emit_details) ctx.ast.emitDiagnostic(.raw, "zntc: symbol-debt-node kind=missing_reference node={d} name={s} tag={s} span={d}\n", .{ raw, name, @tagName(node.tag), node.span.start });
                if (ctx.report.first_missing_reference == null) ctx.report.first_missing_reference = finding;
            }
            return;
        }

        const indexed = ctx.references_by_node.get(raw) orelse {
            ctx.report.missing_reference += 1;
            if (generated) recordLegacyDebt(ctx.report, "missing_reference", finding);
            const origin = ctx.origins.get(raw) orelse std.math.maxInt(u32);
            if (origin < ctx.ast.nodes.items.len and ctx.ast.nodes.items[origin].tag == .identifier_reference) {
                const origin_node = ctx.ast.getNode(@fromBackingInt(@intCast(origin)));
                if (ctx.emit_details) ctx.ast.emitDiagnostic(.raw, "zntc: symbol-debt-node kind=missing_reference node={d} name={s} tag={s} span={d} id={d} origin={d}:{s}@{d}\n", .{ raw, name, @tagName(node.tag), node.span.start, raw_id, origin, ctx.ast.getText(origin_node.data.string_ref), origin_node.span.start });
            } else {
                if (ctx.emit_details) ctx.ast.emitDiagnostic(.raw, "zntc: symbol-debt-node kind=missing_reference node={d} name={s} tag={s} span={d} id={d} origin={d}\n", .{ raw, name, @tagName(node.tag), node.span.start, raw_id, origin });
            }
            if (ctx.report.first_missing_reference == null) ctx.report.first_missing_reference = finding;
            return;
        };
        if (indexed.count != 1) ctx.report.duplicate_reference += indexed.count - 1;
        if (indexed.symbol_id != raw_id) ctx.report.identity_mismatch += 1;
        if (!exactValidScope(ctx.scopes, indexed.scope_id)) {
            ctx.report.invalid_scope += 1;
        } else if (!exactVisibleFrom(ctx.scopes, ctx.symbols, id, indexed.scope_id)) {
            ctx.report.invisible_reference += 1;
        }
        if (ctx.expectedScope(raw)) |expected_scope| {
            if (@backingInt(indexed.scope_id) != expected_scope.scope) {
                const retained_source_scope = !ctx.helper_reference_nodes.contains(raw) and
                    isRetainedSourceScopeReference(
                        ctx,
                        raw,
                        name,
                        id,
                        indexed.scope_id,
                        @fromBackingInt(@intCast(expected_scope.scope)),
                    );
                if (!retained_source_scope) {
                    ctx.report.reference_scope_mismatch += 1;
                    const actual_owner = scopeOwnerNode(ctx.scope_owner_map, @backingInt(indexed.scope_id));
                    const actual_owner_tag = if (actual_owner) |owner|
                        if (owner < ctx.ast.nodes.items.len) @tagName(ctx.ast.nodes.items[owner].tag) else "out-of-range"
                    else
                        "none";
                    const indexed_id = indexed.symbol_id;
                    const indexed_symbol_scope = if (indexed_id < ctx.symbols.len)
                        @backingInt(ctx.symbols[indexed_id].scope_id)
                    else
                        std.math.maxInt(u32);
                    const indexed_symbol_kind = if (indexed_id < ctx.symbols.len)
                        @tagName(ctx.symbols[indexed_id].kind)
                    else
                        "out-of-range";
                    if (ctx.emit_details) ctx.ast.emitDiagnostic(
                        .raw,
                        "zntc: symbol-reference-scope node={d}:{s} name={s} symbol={d}@{d}:{s} actual={d} owner={s}@{d} expected={d} owner={s}@{d}\n",
                        .{
                            raw,
                            @tagName(node.tag),
                            name,
                            indexed_id,
                            indexed_symbol_scope,
                            indexed_symbol_kind,
                            @backingInt(indexed.scope_id),
                            actual_owner_tag,
                            actual_owner orelse std.math.maxInt(u32),
                            expected_scope.scope,
                            @tagName(ctx.ast.nodes.items[expected_scope.node].tag),
                            expected_scope.node,
                        },
                    );
                }
            }
        }
        if (ctx.symbols[raw_id].synthetic_kind == .implicit_arguments) {
            const native_owner = nativeArgumentsOwnerScope(ctx.ast, raw, ctx.scope_owner_map, ctx.parent_by_node, ctx.frame_bindings);
            if (native_owner == null or native_owner.? != @backingInt(ctx.symbols[raw_id].scope_id)) {
                ctx.report.scope_resolution_mismatch += 1;
                if (ctx.emit_details) ctx.ast.emitDiagnostic(.raw, "zntc: implicit-arguments-native-owner node={d} symbol={d} symbol_scope={d} actual_owner={any}\n", .{ raw, raw_id, @backingInt(ctx.symbols[raw_id].scope_id), native_owner });
            }
        }
        const expected: ?u32 = if (ctx.helper_reference_nodes.contains(raw)) blk: {
            if (ctx.helper_scope_map.get(name)) |sid| break :blk @intCast(sid);
            break :blk null;
        } else if (isEnumMemberReference(ctx, raw, name, raw_id, indexed.scope_id)) raw_id else resolveInExactScopesForSymbol(ctx, name, raw_id, indexed.scope_id);
        if (expected) |expected_id| {
            if (expected_id != raw_id) {
                ctx.report.scope_resolution_mismatch += 1;
                const expected_scope = if (expected_id < ctx.symbols.len) @backingInt(ctx.symbols[expected_id].scope_id) else std.math.maxInt(u32);
                const actual_scope = @backingInt(ctx.symbols[raw_id].scope_id);
                const expected_kind = if (expected_id < ctx.symbols.len) @tagName(ctx.symbols[expected_id].kind) else "invalid";
                if (ctx.emit_details) ctx.ast.emitDiagnostic(
                    .raw,
                    "zntc: symbol-identity-resolution node={d} name={s} actual={d}@{d}:{s} expected={d}@{d}:{s} ref_scope={d}\n",
                    .{ raw, name, raw_id, actual_scope, @tagName(ctx.symbols[raw_id].kind), expected_id, expected_scope, expected_kind, @backingInt(indexed.scope_id) },
                );
                for (ctx.symbol_ids, 0..) |binding_id, binding_node| {
                    if (binding_id == null or (binding_id.? != raw_id and binding_id.? != expected_id)) continue;
                    if (binding_node >= ctx.ast.nodes.items.len or ctx.ast.nodes.items[binding_node].tag != .binding_identifier) continue;
                    const binding = ctx.ast.getNode(@fromBackingInt(@intCast(@as(u32, @intCast(binding_node)))));
                    const binding_name = ctx.ast.getText(binding.data.string_ref);
                    if (ctx.emit_details) ctx.ast.emitDiagnostic(
                        .raw,
                        "  identity-binding id={d} node={d} name={s} span={d} tag={s}\n",
                        .{ binding_id.?, binding_node, binding_name, binding.span.start, @tagName(ctx.ast.nodes.items[binding_node].tag) },
                    );
                }
            }
        } else {
            ctx.report.scope_resolution_mismatch += 1;
        }
        if (ctx.origins.get(raw)) |origin| {
            if (origin < ctx.parser_node_count and origin < ctx.symbol_ids.len) {
                if (ctx.symbol_ids[origin]) |origin_id| {
                    if (origin_id != raw_id) ctx.report.identity_mismatch += 1;
                }
            }
        }
    }
};

/// Prove that each live, symbol-bound reference still resolves to the same
/// SymbolId and that an unbound reference is not shadowed by a live lexical
/// binding. The bundler's retained-graph gate uses this after syntax-only
/// mutations, where matching rows and counts alone cannot detect a reference
/// rewired to an outer binding or detached into the unresolved-name set.
pub fn hasExactReachableReferenceResolution(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    reachable: []const u32,
    live_reference_nodes: []const NodeIndex,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    namespace_member_owners: *const std.AutoHashMapUnmanaged(u32, u32),
    namespace_declaration_owners: *const std.AutoHashMapUnmanaged(u32, u32),
    helper_reference_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
) std.mem.Allocator.Error!bool {
    if (scope_maps.len != scopes.len) return false;
    const cjs_wrapper = exactCjsWrapperBindings(ast, root, symbols, scopes, scope_maps, scope_owner_map);
    for (scope_maps, 0..) |scope_map, scope_raw| {
        var bindings = scope_map.iterator();
        while (bindings.next()) |entry| {
            const symbol_raw = entry.value_ptr.*;
            if (symbol_raw >= symbols.len) return false;
            const symbol = symbols[symbol_raw];
            const scope_id: ScopeId = @fromBackingInt(@intCast(scope_raw));
            const is_cjs_root_alias = if (cjs_wrapper) |wrapper| blk: {
                if (scope_raw != 0) break :blk false;
                break :blk (std.mem.eql(u8, entry.key_ptr.*, "exports") and symbol_raw == wrapper.exports_symbol_id) or
                    (std.mem.eql(u8, entry.key_ptr.*, "module") and symbol_raw == wrapper.module_symbol_id);
            } else false;
            if (namespace_member_owners.contains(@intCast(symbol_raw)) or
                !exactScopeMapKeyMatchesSymbol(ast, &symbol, entry.key_ptr.*) or
                (symbol.scope_id != scope_id and !is_cjs_root_alias and
                    !isAnnexBBlockFunctionAlias(scopes, &symbol, @intCast(scope_raw)))) return false;
        }
    }
    var parent_by_node: Parents = .empty;
    defer parent_by_node.deinit(allocator);
    var reachable_nodes: NodeSet = .empty;
    defer reachable_nodes.deinit(allocator);
    try parent_by_node.ensureNodes(allocator, ast.nodes.items.len);
    try reachable_nodes.ensureNodes(allocator, ast.nodes.items.len);
    for (reachable) |raw| {
        if (raw >= ast.nodes.items.len) return false;
        try reachable_nodes.put(allocator, raw, {});
        var children = ast_walk.children(ast, ast.nodes.items[raw]);
        while (children.next()) |child| {
            if (child.isNone()) continue;
            const child_raw = @backingInt(child);
            if (child_raw >= ast.nodes.items.len) return false;
            const parent = try parent_by_node.getOrPut(allocator, child_raw);
            if (!parent.found_existing) parent.value_ptr.* = raw;
        }
    }

    // Check the reverse direction for declarations that remain in the live
    // AST. Dead declarations may leave stale Symbol entries after tree-shaker
    // mutation and must not prevent the rest of the retained graph from being
    // reused.
    for (references) |reference| {
        if (!reference.flags.declare or reference.declaration_node_index.isNone()) continue;
        const declaration_raw = @backingInt(reference.declaration_node_index);
        if (!reachable_nodes.contains(declaration_raw)) continue;
        const symbol_raw = @backingInt(reference.symbol_id);
        if (symbol_raw >= symbols.len) return false;
        const symbol = symbols[symbol_raw];
        if (!exactValidScope(scopes, symbol.scope_id)) continue;
        if (symbol.decl_flags.is_default_export and std.mem.eql(u8, symbol.synthetic_name, "_default")) continue;
        if (symbol.synthetic_kind == .enum_iife_member) continue;
        if (symbol_raw <= std.math.maxInt(u32) and namespace_member_owners.contains(@intCast(symbol_raw))) continue;

        const name = exactSymbolName(ast, &symbol);
        const owner_scope = scope_maps[symbol.scope_id.toIndex()];
        const normal = owner_scope.get(name);
        const helper = helper_scope_map.get(name);
        const isolated_helper_binding = symbol.kind == .import_binding and helper == symbol_raw and
            if (normal) |mapped_id|
                mapped_id != symbol_raw and mapped_id < symbols.len and
                    symbols[mapped_id].scope_id == symbol.scope_id and
                    std.mem.eql(u8, exactSymbolName(ast, &symbols[mapped_id]), name)
            else
                false;
        if ((normal == null or normal.? != symbol_raw) and !isolated_helper_binding) return false;
    }

    var namespace_scope_owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer namespace_scope_owners.deinit(allocator);
    for (reachable) |raw| {
        const declaration = ast.nodes.items[raw];
        if (declaration.tag != .ts_module_declaration or declaration.data.binary.flags == 1) continue;
        const scope_id = scope_owner_map.get(raw) orelse continue;
        const name = declaration.data.binary.left;
        if (name.isNone() or @backingInt(name) >= symbol_ids.len) return false;
        const declaration_id = symbol_ids[@backingInt(name)] orelse return false;
        if (declaration_id >= symbols.len) return false;
        const owner_id = namespace_declaration_owners.get(declaration_id) orelse declaration_id;
        if (scope_id >= scopes.len or owner_id >= symbols.len) return false;
        const owner = try namespace_scope_owners.getOrPut(allocator, scope_id);
        if (owner.found_existing and owner.value_ptr.* != owner_id) return false;
        owner.value_ptr.* = owner_id;
    }

    var helper_refs: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer helper_refs.deinit(allocator);
    for (helper_reference_nodes) |raw| try helper_refs.put(allocator, raw, {});

    const empty_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const empty_origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const empty_references: ast_walk.NodeMap(IndexedReference) = .empty;
    var frame_bindings = try FrameBindings.collect(allocator, ast, symbols);
    defer frame_bindings.deinit(allocator);
    var report: ExactReport = .{};
    var ctx: ExactCtx = .{
        .allocator = allocator,
        .ast = ast,
        .root = root,
        .frame_bindings = &frame_bindings,
        .parser_node_count = @intCast(ast.nodes.items.len),
        .parent_by_node = &parent_by_node,
        .scope_owner_map = scope_owner_map,
        .symbol_ids = symbol_ids,
        .declaration_nodes = &NodeSet.empty,
        .symbols = symbols,
        .scopes = scopes,
        .scope_maps = scope_maps,
        .namespace_member_owners = namespace_member_owners,
        .namespace_scope_owners = &namespace_scope_owners,
        .all_references = references,
        .references_by_node = &empty_references,
        .helper_reference_nodes = &helper_refs,
        .helper_scope_map = helper_scope_map,
        .dynamic_eval_units = &empty_nodes,
        .with_body_roots = &empty_nodes,
        .unresolved_nodes = &empty_nodes,
        .explicit_global_nodes = &empty_nodes,
        .origins = &empty_origins,
        .reachable_nodes = &reachable_nodes,
        .report = &report,
        .emit_details = false,
    };
    defer ctx.name_positions.deinit(allocator);
    defer ctx.jsx_variable_roots.deinit(allocator);

    for (helper_reference_nodes) |raw| {
        if (raw >= ast.nodes.items.len) return false;
        if (!reachable_nodes.contains(raw)) continue;
        if (parent_by_node.get(raw)) |parent_raw| {
            if (parent_raw < ast.nodes.items.len) {
                const parent = ast.nodes.items[parent_raw];
                if (parent.tag == .import_specifier) {
                    const is_imported_slot = @backingInt(parent.data.binary.left) == raw;
                    const is_local_slot = @backingInt(parent.data.binary.right) == raw;
                    if (is_imported_slot and !is_local_slot) continue;
                    if (!is_imported_slot and !is_local_slot) return false;
                }
            }
        }
        const node = ast.nodes.items[raw];
        if (node.tag != .identifier_reference and node.tag != .jsx_identifier and
            node.tag != .import_default_specifier) return false;
        if (raw >= symbol_ids.len or symbol_ids[raw] == null or symbol_ids[raw].? >= symbols.len) return false;
        const symbol_raw = symbol_ids[raw].?;
        const name = ast.getText(node.data.string_ref);
        const helper_id = helper_scope_map.get(name) orelse return false;
        const symbol = symbols[symbol_raw];
        if (helper_id != symbol_raw or symbol.kind != .import_binding or
            !std.mem.eql(u8, exactSymbolName(ast, &symbol), name)) return false;
    }

    for (references) |reference| {
        if (reference.flags.declare or reference.node_index.isNone()) continue;
        const raw = @backingInt(reference.node_index);
        const symbol_id = @backingInt(reference.symbol_id);
        if (!reachable_nodes.contains(raw) or raw >= ast.nodes.items.len or raw >= symbol_ids.len or
            symbol_id >= symbols.len or symbol_ids[raw] != symbol_id) return false;
        const node = ast.nodes.items[raw];
        if (node.tag != .identifier_reference and node.tag != .assignment_target_identifier) return false;
        const name = ast.getText(node.data.string_ref);
        const expected: ?u32 = if (helper_refs.contains(raw)) blk: {
            if (helper_scope_map.get(name)) |helper_id| break :blk @intCast(helper_id);
            break :blk null;
        } else if (ctx.isEnumMemberReference(raw, name, symbol_id, reference.scope_id)) symbol_id else resolveInExactScopes(&ctx, name, reference.scope_id);
        if (ctx.oom) return error.OutOfMemory;
        if (expected == null or expected.? != symbol_id) return false;
    }

    for (live_reference_nodes) |node_index| {
        if (node_index.isNone()) return false;
        const raw = @backingInt(node_index);
        if (!reachable_nodes.contains(raw) or raw >= ast.nodes.items.len or raw >= symbol_ids.len) return false;
        if (symbol_ids[raw] != null) continue;
        const expected_scope = expectedReferenceScope(ast, root, &parent_by_node, scope_owner_map, raw) orelse return false;
        const node = ast.nodes.items[raw];
        const name = ast.getText(node.data.string_ref);
        if (helper_refs.contains(raw)) return false;
        const use_scope: ScopeId = @fromBackingInt(@intCast(expected_scope.scope));
        if (resolveInExactScopes(&ctx, name, use_scope)) |expected_id| {
            if (expected_id >= symbols.len) return false;
            if (ctx.isErasedTypeOnlyImportBinding(name, expected_id)) continue;
            const symbol = symbols[expected_id];
            if (hasReachableBindingForSymbol(&ctx, expected_id) or namespace_member_owners.contains(expected_id) or
                symbol.kind == .import_binding or symbol.synthetic_kind != null) return false;
            continue;
        }
        for (symbols, 0..) |symbol, symbol_raw| {
            if (symbol.synthetic_kind != .enum_iife_member) continue;
            const is_enum_member = ctx.isEnumMemberReference(raw, name, @intCast(symbol_raw), use_scope);
            if (ctx.oom) return error.OutOfMemory;
            if (is_enum_member) return false;
        }
        if (ctx.oom) return error.OutOfMemory;
    }
    return true;
}

fn outputBindingIsVar(ctx: *const ExactCtx, node: u32) bool {
    var child = node;
    var parent = ctx.parent_by_node.get(child);
    var hops: usize = 0;
    while (parent) |raw| : (hops += 1) {
        if (hops >= ctx.ast.nodes.items.len or raw >= ctx.ast.nodes.items.len) return false;
        const ancestor = ctx.ast.nodes.items[raw];
        if (ancestor.tag == .variable_declaration)
            return ctx.ast.variableDeclarationKind(ancestor) == .@"var";
        switch (ancestor.tag) {
            .function_declaration,
            .function_expression,
            .function,
            .arrow_function_expression,
            .class_declaration,
            .class_expression,
            .catch_clause,
            => return false,
            else => {},
        }
        child = raw;
        parent = ctx.parent_by_node.get(child);
    }
    return false;
}

fn formalParametersAreNonSimple(ctx: *const ExactCtx, params: @import("../parser/ast.zig").NodeList) bool {
    if (params.start > ctx.ast.extra_data.items.len or
        params.len > ctx.ast.extra_data.items.len - params.start) return false;
    for (ctx.ast.extra_data.items[params.start .. params.start + params.len]) |param_raw| {
        if (param_raw >= ctx.ast.nodes.items.len) continue;
        const param = ctx.ast.nodes.items[param_raw];
        switch (param.tag) {
            .spread_element,
            .rest_element,
            .binding_rest_element,
            .object_pattern,
            .array_pattern,
            .assignment_pattern,
            => return true,
            .formal_parameter => {
                const extra: usize = param.data.extra;
                const extra_len = ctx.ast.extra_data.items.len;
                if (extra <= extra_len and extra_len - extra > 2 and
                    ctx.ast.extra_data.items[extra + 2] != @backingInt(NodeIndex.none)) return true;
                if (extra < extra_len) {
                    const pattern_raw = ctx.ast.extra_data.items[extra];
                    if (pattern_raw < ctx.ast.nodes.items.len) {
                        const pattern = ctx.ast.nodes.items[pattern_raw];
                        if (pattern.tag == .object_pattern or pattern.tag == .array_pattern) return true;
                    }
                }
            },
            else => {},
        }
    }
    return false;
}

test "non-simple parameter scope discovery tolerates malformed formal parameter extras" {
    const allocator = std.testing.allocator;
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const span = try ast.addString("x");
    const parameter = try ast.addNode(.{
        .tag = .formal_parameter,
        .span = span,
        .data = .{ .extra = std.math.maxInt(u32) },
    });
    const params = try ast.addNodeList(&.{parameter});

    var empty_u32_u32: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var empty_u32_void: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var empty_u32_reference: ast_walk.NodeMap(IndexedReference) = .empty;
    var empty_string_usize: std.StringHashMapUnmanaged(usize) = .empty;
    var report: ExactReport = .{};
    const ctx = ExactCtx{
        .allocator = allocator,
        .ast = &ast,
        .root = .none,
        .parser_node_count = 0,
        .parent_by_node = &Parents.empty,
        .scope_owner_map = &empty_u32_u32,
        .symbol_ids = &.{},
        .declaration_nodes = &NodeSet.empty,
        .symbols = &.{},
        .scopes = &.{},
        .scope_maps = &.{},
        .references_by_node = &empty_u32_reference,
        .helper_reference_nodes = &empty_u32_void,
        .helper_scope_map = &empty_string_usize,
        .dynamic_eval_units = &empty_u32_void,
        .with_body_roots = &empty_u32_void,
        .unresolved_nodes = &empty_u32_void,
        .explicit_global_nodes = &empty_u32_void,
        .origins = &empty_u32_u32,
        .reachable_nodes = &NodeSet.empty,
        .frame_bindings = &.{},
        .report = &report,
    };

    try std.testing.expect(!formalParametersAreNonSimple(&ctx, params));

    const argument = try ast.addListNode(.array_pattern, span, try ast.addNodeList(&.{}));
    const list = try ast.addNodeList(&.{ argument, parameter });
    const owner = try ast.addListNode(.formal_parameters, span, list);
    const copied = try ast.addListNode(.formal_parameters, span, list);
    const conflicting = try ast.addListNode(.formal_parameters, span, list);
    var owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer owners.deinit(allocator);
    try owners.put(allocator, @backingInt(owner), 5);
    try owners.put(allocator, std.math.maxInt(u32), 1);
    var parents: Parents = .empty;
    defer parents.deinit(allocator);
    try parents.put(allocator, @backingInt(argument), @backingInt(copied));
    try parents.put(allocator, @backingInt(parameter), @backingInt(copied));
    var audit = ctx;
    audit.parent_by_node = &parents;
    audit.scope_owner_map = &owners;
    try std.testing.expectEqual(@as(?u32, 5), nonSimpleParameterScope(&audit, @backingInt(argument)));
    try std.testing.expectEqual(@as(?u32, 5), nonSimpleParameterScope(&audit, @backingInt(parameter)));
    // A different audit must reconsider the same node in its new owner map.
    var next = ctx;
    next.parent_by_node = &parents;
    next.scope_owner_map = &owners;
    try owners.put(allocator, @backingInt(conflicting), 7);
    try std.testing.expectEqual(@as(?u32, null), nonSimpleParameterScope(&next, @backingInt(argument)));
    try std.testing.expectEqual(@as(?u32, null), nonSimpleParameterScope(&next, @backingInt(parameter)));
}

fn sameFormalParameterNodes(
    ctx: *const ExactCtx,
    left: @import("../parser/ast.zig").NodeList,
    right: @import("../parser/ast.zig").NodeList,
) bool {
    if (left.len != right.len or
        left.start > ctx.ast.extra_data.items.len or left.len > ctx.ast.extra_data.items.len - left.start or
        right.start > ctx.ast.extra_data.items.len or right.len > ctx.ast.extra_data.items.len - right.start) return false;
    for (0..left.len) |index| {
        if (ctx.ast.extra_data.items[left.start + index] != ctx.ast.extra_data.items[right.start + index]) return false;
    }
    return true;
}

/// A transform may copy the formal-parameters list container while retaining
/// the original parameter nodes. Resolve its parameter environment through the
/// exact source container that owns the same NodeIndex sequence.
fn nonSimpleParameterScope(ctx: *ExactCtx, node: u32) ?u32 {
    var parent = ctx.parent_by_node.get(node);
    var hops: usize = 0;
    while (parent) |raw| : (hops += 1) {
        if (hops >= ctx.ast.nodes.items.len or raw >= ctx.ast.nodes.items.len) return null;
        const ancestor = ctx.ast.nodes.items[raw];
        if (ancestor.tag == .formal_parameters) {
            if (ctx.last_parameters) |last| if (last.node == raw) return last.scope;
            const scope = parameterListScope(ctx, raw, ancestor.data.list);
            ctx.last_parameters = .{ .node = raw, .scope = scope };
            return scope;
        }
        switch (ancestor.tag) {
            .function_declaration, .function_expression, .function, .arrow_function_expression, .method_definition => return null,
            else => {},
        }
        parent = ctx.parent_by_node.get(raw);
    }
    return null;
}

fn parameterListScope(ctx: *const ExactCtx, raw: u32, params: ast_mod.NodeList) ?u32 {
    if (!formalParametersAreNonSimple(ctx, params)) return null;
    if (ctx.scope_owner_map.get(raw)) |scope| return scope;

    // Only a scope owner can supply the missing environment. Include detached
    // source lists, and keep rejecting conflicting matches in any order.
    var matching_scope: ?u32 = null;
    var owners = ctx.scope_owner_map.iterator();
    while (owners.next()) |entry| {
        if (entry.key_ptr.* >= ctx.ast.nodes.items.len) continue;
        const candidate = ctx.ast.nodes.items[entry.key_ptr.*];
        if (candidate.tag != .formal_parameters or
            !sameFormalParameterNodes(ctx, params, candidate.data.list)) continue;
        const scope = entry.value_ptr.*;
        if (matching_scope) |existing| {
            if (existing != scope) return null;
        } else {
            matching_scope = scope;
        }
    }
    return matching_scope;
}

/// A lowered class constructor keeps the class's own name as its function name.
/// That binding still lives in the retired class scope around the function, so
/// a parameter spelled like the class does not shadow it there.
fn loweredClassSelfNameScope(ctx: *const ExactCtx, sid: u32, name_scope: u32) bool {
    if (sid >= ctx.symbols.len or name_scope >= ctx.scopes.len or name_scope >= ctx.scope_maps.len) return false;
    const symbol = ctx.symbols[sid];
    return symbol.kind == .class_decl and ctx.scopes[name_scope].kind == .class_body and
        symbol.scope_id.toIndex() == name_scope and !hasReachableScopeOwner(ctx, name_scope) and
        ctx.scope_maps[name_scope].get(exactSymbolName(ctx.ast, &symbol)) == @as(?usize, sid);
}

fn functionExpressionNameBindingScope(ctx: *const ExactCtx, raw: u32, sid: u32) ?ExpectedScopeOwner {
    if (raw >= ctx.ast.nodes.items.len or ctx.ast.nodes.items[raw].tag != .binding_identifier or raw >= ctx.symbol_ids.len or ctx.symbol_ids[raw] != @as(?u32, sid)) return null;
    const owner = ctx.parent_by_node.get(raw) orelse return null;
    const name_scope = functionExpressionNameScope(ctx.ast, ctx.scope_owner_map, ctx.scopes, owner, raw) orelse return null;
    if (loweredClassSelfNameScope(ctx, sid, name_scope)) return .{ .node = owner, .scope = name_scope };
    if (name_scope >= ctx.scopes.len or !isFunctionExpressionNameScope(ctx.ast, owner, @fromBackingInt(name_scope), ctx.scopes[name_scope].parent, ctx.symbol_ids, ctx.symbols, ctx.scopes, ctx.scope_maps)) return null;
    var declarations: usize = 0;
    for (ctx.all_references) |row| {
        if (@backingInt(row.symbol_id) != sid or !row.flags.declare) continue;
        if (row.scope_id != @as(ScopeId, @fromBackingInt(name_scope)) or !row.node_index.isNone() or @backingInt(row.declaration_node_index) != raw or
            !std.meta.eql(row.flags, @as(@import("../semantic/symbol.zig").ReferenceFlags, .{ .declare = true }))) return null;
        declarations += 1;
    }
    if (declarations != 1) return null;
    return .{ .node = owner, .scope = name_scope };
}

fn expectedBindingScope(ctx: *const ExactCtx, node: u32, kind: @import("../semantic/symbol.zig").SymbolKind) ?u32 {
    if (node >= ctx.ast.nodes.items.len) return null;
    const binding_name = ctx.ast.nodes.items[node];
    if (binding_name.tag != .binding_identifier) return null;
    // A named function expression's self-binding lives in the synthetic block
    // scope immediately surrounding its function scope.
    if (ctx.parent_by_node.get(node)) |raw| {
        if (raw >= ctx.ast.nodes.items.len) return null;
        const parent = ctx.ast.nodes.items[raw];
        if (parent.tag == .function_expression and parent.data.extra < ctx.ast.extra_data.items.len and
            ctx.ast.extra_data.items[parent.data.extra] == node)
        {
            const function_scope = ctx.scope_owner_map.get(raw) orelse return null;
            if (function_scope >= ctx.scopes.len) return null;
            const name_scope = ctx.scopes[function_scope].parent;
            return if (exactValidScope(ctx.scopes, name_scope)) name_scope.toIndex() else null;
        }
    }

    const lexical = ctx.expectedScope(node) orelse return null;
    if (kind == .variable_var or outputBindingIsVar(ctx, node))
        return nearestVarScope(lexical.scope, ctx.scopes);
    return lexical.scope;
}

fn isRetainedCatchBinding(ctx: *const ExactCtx, node: u32, symbol_id: u32, scope: ScopeId) bool {
    if (symbol_id >= ctx.symbols.len or ctx.symbols[symbol_id].kind != .catch_binding) return false;
    return !hasReachableScopeOwner(ctx, @backingInt(scope)) and
        hasReachableBindingForSymbol(ctx, symbol_id) and
        node < ctx.symbol_ids.len and ctx.symbol_ids[node] == symbol_id;
}

/// Validate exact generated-node identities against the post-edit semantic graph.
/// Name equality is used only as an additional corruption check; it never binds a node.
pub fn checkExact(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    helper_reference_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    origins: *const std.AutoHashMapUnmanaged(u32, u32),
) std.mem.Allocator.Error!ExactReport {
    return checkExactImpl(
        allocator,
        ast,
        root,
        parser_node_count,
        symbol_ids,
        symbols,
        scopes,
        scope_maps,
        scope_owner_map,
        references,
        helper_reference_nodes,
        helper_scope_map,
        unresolved_nodes,
        explicit_global_nodes,
        origins,
        null,
        null,
        null,
        null,
        false,
        true,
        null,
        null,
        null,
        null,
        null,
    );
}

/// Exact source audit that additionally requires one declaration row anchored
/// to every reachable declaration node with a SymbolId.
pub fn checkExactWithDeclarationAnchors(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    helper_reference_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    origins: *const std.AutoHashMapUnmanaged(u32, u32),
) std.mem.Allocator.Error!ExactReport {
    return checkExactImpl(
        allocator,
        ast,
        root,
        parser_node_count,
        symbol_ids,
        symbols,
        scopes,
        scope_maps,
        scope_owner_map,
        references,
        helper_reference_nodes,
        helper_scope_map,
        unresolved_nodes,
        explicit_global_nodes,
        origins,
        null,
        null,
        null,
        null,
        true,
        true,
        null,
        null,
        null,
        null,
        null,
    );
}

/// Exact audit for an untransformed source graph. Every semantically live
/// ScopeId must have a reachable AST owner; unlike a transformed graph, there
/// are no pre-existing source scopes whose owners may have been lowered away.
pub fn checkExactWithCompleteSourceScopeOwners(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    helper_reference_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    origins: *const std.AutoHashMapUnmanaged(u32, u32),
) std.mem.Allocator.Error!ExactReport {
    return checkExactImpl(
        allocator,
        ast,
        root,
        parser_node_count,
        symbol_ids,
        symbols,
        scopes,
        scope_maps,
        scope_owner_map,
        references,
        helper_reference_nodes,
        helper_scope_map,
        unresolved_nodes,
        explicit_global_nodes,
        origins,
        null,
        null,
        null,
        0,
        true,
        true,
        null,
        null,
        null,
        null,
        null,
    );
}

/// Exact audit for a graph edited in-place by the transformer. Scopes below
/// `pre_transform_scope_count` came from source analysis and may remain after
/// their source AST owner is lowered away; every appended transform scope must
/// still have a reachable owner in the emitted AST.
pub fn checkExactWithScopeBoundary(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    helper_reference_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    origins: *const std.AutoHashMapUnmanaged(u32, u32),
    pre_transform_scope_count: usize,
) std.mem.Allocator.Error!ExactReport {
    return checkExactImpl(
        allocator,
        ast,
        root,
        parser_node_count,
        symbol_ids,
        symbols,
        scopes,
        scope_maps,
        scope_owner_map,
        references,
        helper_reference_nodes,
        helper_scope_map,
        unresolved_nodes,
        explicit_global_nodes,
        origins,
        null,
        null,
        null,
        pre_transform_scope_count,
        false,
        true,
        null,
        null,
        null,
        null,
        null,
    );
}

/// `pre_transform_scope_count` is valid only when the caller retained the
/// source ScopeId space; a full reanalysis builds a new scope index space.
pub fn checkExactWithNamespaceMetadata(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    helper_reference_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    origins: *const std.AutoHashMapUnmanaged(u32, u32),
    namespace_member_owners: *const std.AutoHashMapUnmanaged(u32, u32),
    namespace_declaration_owners: *const std.AutoHashMapUnmanaged(u32, u32),
    pre_transform_scope_count: ?usize,
) std.mem.Allocator.Error!ExactReport {
    return checkExactImpl(
        allocator,
        ast,
        root,
        parser_node_count,
        symbol_ids,
        symbols,
        scopes,
        scope_maps,
        scope_owner_map,
        references,
        helper_reference_nodes,
        helper_scope_map,
        unresolved_nodes,
        explicit_global_nodes,
        origins,
        null,
        namespace_member_owners,
        namespace_declaration_owners,
        pre_transform_scope_count,
        false,
        true,
        null,
        null,
        null,
        null,
        null,
    );
}

/// Exact post-transform audit used by the strict coverage gate. Callers must
/// enable analyzer declaration-anchor collection before transformation and
/// supply the source scope boundary (`0` for a freshly reanalyzed graph).
/// The source's symbol slots as they stand in the current graph. A slot with a
/// typed retirement is empty on purpose, so it is not reported as lost.
pub fn checkSourceSlots(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    helper_reference_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    origins: *const std.AutoHashMapUnmanaged(u32, u32),
    namespace_member_owners: *const std.AutoHashMapUnmanaged(u32, u32),
    namespace_declaration_owners: *const std.AutoHashMapUnmanaged(u32, u32),
    pre_transform_scope_count: usize,
    erased_const_enum_external_origins: ?*const std.AutoHashMapUnmanaged(u32, u32),
    retirements: *const @import("../semantic/source_owned_retirement.zig").Map,
) std.mem.Allocator.Error!ExactReport {
    return checkExactImpl(allocator, ast, root, parser_node_count, symbol_ids, symbols, scopes, scope_maps, scope_owner_map, references, helper_reference_nodes, helper_scope_map, unresolved_nodes, explicit_global_nodes, origins, erased_const_enum_external_origins, namespace_member_owners, namespace_declaration_owners, pre_transform_scope_count, true, true, retirements, null, null, null, null);
}

pub fn checkExactWithNamespaceMetadataAndDeclarationAnchors(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    helper_reference_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    origins: *const std.AutoHashMapUnmanaged(u32, u32),
    namespace_member_owners: *const std.AutoHashMapUnmanaged(u32, u32),
    namespace_declaration_owners: *const std.AutoHashMapUnmanaged(u32, u32),
    // Use the captured source scope count for a retained graph, or `0` when
    // the graph was freshly reanalyzed. A missing boundary would skip the
    // completeness audit for semantically live ScopeIds.
    pre_transform_scope_count: usize,
    erased_const_enum_external_origins: ?*const std.AutoHashMapUnmanaged(u32, u32),
) std.mem.Allocator.Error!ExactReport {
    return checkExactImpl(
        allocator,
        ast,
        root,
        parser_node_count,
        symbol_ids,
        symbols,
        scopes,
        scope_maps,
        scope_owner_map,
        references,
        helper_reference_nodes,
        helper_scope_map,
        unresolved_nodes,
        explicit_global_nodes,
        origins,
        erased_const_enum_external_origins,
        namespace_member_owners,
        namespace_declaration_owners,
        pre_transform_scope_count,
        true,
        true,
        null,
        null,
        null,
        null,
        null,
    );
}

/// Same exact walker and report as the diagnostic entries. Only incidental
/// stderr details are suppressed; no invariant or finding is filtered.
pub const ExactQuietOptions = struct {
    /// From the same output walk as reachable, before any further edits.
    output_program: ?*const reference_walk.Program = null,
    /// What the root contains, when the caller knows it already.
    reachable: ?*const std.DynamicBitSet = null,
    known_output_names: ?*const std.AutoHashMapUnmanaged(u32, []const u8) = null,
    erased_const_enum_external_origins: ?*const std.AutoHashMapUnmanaged(u32, u32) = null,
    namespace_member_owners: ?*const std.AutoHashMapUnmanaged(u32, u32) = null,
    namespace_declaration_owners: ?*const std.AutoHashMapUnmanaged(u32, u32) = null,
    /// Optional for low-level diagnostic audits. Output-normal-form admission
    /// requires this boundary so live generated ScopeIds cannot skip owner checks.
    pre_transform_scope_count: ?usize = null,
    /// History event count captured with `pre_transform_scope_count`. This
    /// authenticates retained prefixes that already contain earlier generated
    /// scopes without allowing the final post-transform scope length to be
    /// mistaken for the pre-transform boundary.
    pre_transform_scope_history_event_count: ?usize = null,
    require_declaration_anchors: bool = true,
    /// Syntax minification already ran on this graph. It removes unused locals
    /// together with their declaration rows, including ones a lowering renamed
    /// or created, so such a fully unused symbol is not a leaked identity.
    minified: bool = false,
};

/// Forget symbols that minification removed completely: no declaration or use
/// row, no live node and no published root still names them.
fn dropRemovedOrphans(
    allocator: std.mem.Allocator,
    strict: *StrictReport,
    symbols: []const Symbol,
    symbol_ids: []const ?u32,
    reachable: *const std.DynamicBitSet,
    references: []const Reference,
    root_symbols: []const u32,
) std.mem.Allocator.Error!void {
    var used: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer used.deinit(allocator);
    for (references) |reference| try used.put(allocator, @backingInt(reference.symbol_id), {});
    for (root_symbols) |raw| try used.put(allocator, raw, {});
    var nodes = reachable.iterator(.{});
    while (nodes.next()) |raw| {
        if (raw >= symbol_ids.len) break;
        if (symbol_ids[raw]) |id| try used.put(allocator, id, {});
    }
    var kept: usize = 0;
    for (strict.orphan_symbol_findings.items) |finding| {
        const symbol = symbols[finding.symbol_id];
        if (symbol.reference_count == 0 and symbol.write_count == 0 and !used.contains(finding.symbol_id)) continue;
        strict.orphan_symbol_findings.items[kept] = finding;
        kept += 1;
    }
    strict.orphan_symbol_findings.shrinkRetainingCapacity(kept);
    strict.orphan_symbols = kept;
}

fn scopeBoundaryMatchesHistory(
    source_scope_count: usize,
    history_event_count: ?usize,
    history: ?*const @import("../semantic/scope_frame_history.zig").History,
) bool {
    // Zero is the conservative fresh-analysis mode: it checks every live
    // ScopeId and does not rely on source ownership history.
    if (source_scope_count == 0) return true;
    const source_history = history orelse return false;
    const epoch = history_event_count orelse return false;
    if (epoch > source_history.events.len) return false;

    var expected_scope_count = source_history.source_scopes.len;
    for (source_history.events[0..epoch]) |event| {
        if (event.kind == .birth) expected_scope_count += 1;
    }
    return source_scope_count == expected_scope_count;
}

test "output scope boundary rejects ten malformed retained-prefix inputs" {
    const History = @import("../semantic/scope_frame_history.zig");
    const root_scope: ScopeId = @fromBackingInt(0);
    const generated_scope: ScopeId = @fromBackingInt(1);
    const source_scopes = [_]Scope{.{ .parent = .none, .kind = .global, .is_strict = false }};
    const generated_frame: Scope = .{ .parent = root_scope, .kind = .block, .is_strict = false };
    const events = [_]History.Event{
        .{ .kind = .birth, .scope = generated_scope, .before = null, .after = generated_frame },
        .{ .kind = .frame, .scope = root_scope, .before = source_scopes[0], .after = source_scopes[0] },
        .{ .kind = .owner, .scope = generated_scope, .before = generated_frame, .after = generated_frame },
    };
    const history: History.History = .{ .source_scopes = &source_scopes, .events = &events };
    const RejectedInput = struct {
        scope_count: usize,
        history_event_count: ?usize,
        history: ?*const History.History,
    };
    const rejected = [_]RejectedInput{
        .{ .scope_count = 1, .history_event_count = 0, .history = null },
        .{ .scope_count = 1, .history_event_count = null, .history = &history },
        .{ .scope_count = 2, .history_event_count = 4, .history = &history },
        .{ .scope_count = 2, .history_event_count = 0, .history = &history },
        .{ .scope_count = 1, .history_event_count = 1, .history = &history },
        .{ .scope_count = 3, .history_event_count = 1, .history = &history },
        .{ .scope_count = 1, .history_event_count = 2, .history = &history },
        .{ .scope_count = 3, .history_event_count = 2, .history = &history },
        .{ .scope_count = 1, .history_event_count = 3, .history = &history },
        .{ .scope_count = 3, .history_event_count = 3, .history = &history },
    };
    for (rejected) |input| {
        try std.testing.expect(!scopeBoundaryMatchesHistory(input.scope_count, input.history_event_count, input.history));
    }

    // An original-only prefix and one captured generated-scope birth are
    // valid even when later history contains frame and owner events.
    try std.testing.expect(scopeBoundaryMatchesHistory(1, 0, &history));
    try std.testing.expect(scopeBoundaryMatchesHistory(2, 1, &history));
    try std.testing.expect(scopeBoundaryMatchesHistory(2, 3, &history));
    // Fresh reanalysis uses zero and checks all scopes, with no history token.
    try std.testing.expect(scopeBoundaryMatchesHistory(0, null, null));
}

pub fn checkExactQuiet(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    helper_reference_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    origins: *const std.AutoHashMapUnmanaged(u32, u32),
    options: ExactQuietOptions,
) std.mem.Allocator.Error!ExactReport {
    return checkExactImpl(allocator, ast, root, parser_node_count, symbol_ids, symbols, scopes, scope_maps, scope_owner_map, references, helper_reference_nodes, helper_scope_map, unresolved_nodes, explicit_global_nodes, origins, options.erased_const_enum_external_origins, options.namespace_member_owners, options.namespace_declaration_owners, options.pre_transform_scope_count, options.require_declaration_anchors, false, null, null, null, null, null);
}

fn prepareBindingScopeProofs(
    allocator: std.mem.Allocator,
    strict: *const StrictReport,
) std.mem.Allocator.Error!BindingScopeProofMap {
    var proofs: BindingScopeProofMap = .empty;
    errdefer proofs.deinit(allocator);
    for (strict.findings.items) |finding| {
        if (finding.status != .scope_mismatch or !strictFindingIsBinding(finding)) continue;
        const symbol_id = finding.symbol_id orelse continue;
        try proofs.put(allocator, bindingScopeProofKey(finding.node, symbol_id), false);
    }
    return proofs;
}

fn countUnprovenBindingScopeDelegations(
    strict: *const StrictReport,
    exact_scope_proofs: *const BindingScopeProofMap,
) usize {
    var unproven: usize = 0;
    for (strict.findings.items) |finding| {
        if (finding.status != .scope_mismatch or !strictFindingIsBinding(finding)) continue;
        const symbol_id = finding.symbol_id orelse {
            unproven += 1;
            continue;
        };
        if (!(exact_scope_proofs.get(bindingScopeProofKey(finding.node, symbol_id)) orelse false)) unproven += 1;
    }
    return unproven;
}

pub const OutputNormalFormReport = struct {
    exact: ExactReport,
    strict: StrictReport,
    retirement_state_mismatch: usize = 0,
    scope_boundary_missing: usize = 0,
    scope_boundary_mismatch: usize = 0,
    /// Every strict binding-scope delegation must be corroborated by the exact
    /// output walker for the same node and SymbolId.
    unproven_binding_scope_delegations: usize = 0,
    pub fn deinit(self: *OutputNormalFormReport, allocator: std.mem.Allocator) void {
        self.strict.deinit(allocator);
    }
    pub fn hasCompleteOutputIdentityBeforeNames(self: OutputNormalFormReport) bool {
        return self.retirement_state_mismatch == 0 and self.scope_boundary_missing == 0 and self.scope_boundary_mismatch == 0 and
            self.unproven_binding_scope_delegations == 0 and
            self.exact.hasCompleteOutputIdentityBeforeNames() and self.strict.hasCompleteSymbolIdentity();
    }
};

test "output normal form gate rejects every aggregate invariant counter" {
    var healthy: OutputNormalFormReport = .{
        .exact = .{},
        .strict = .{},
    };
    defer healthy.deinit(std.testing.allocator);
    try std.testing.expect(healthy.exact.hasCompleteOutputIdentityBeforeNames());
    try std.testing.expect(healthy.strict.hasCompleteSymbolIdentity());
    try std.testing.expect(healthy.hasCompleteOutputIdentityBeforeNames());

    var invariant_counters: usize = 0;
    const info = @typeInfo(OutputNormalFormReport).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        if (comptime field_type == usize) {
            invariant_counters += 1;
            var report: OutputNormalFormReport = .{ .exact = .{}, .strict = .{} };
            defer report.deinit(std.testing.allocator);
            @field(report, name) = 1;
            try std.testing.expect(!report.hasCompleteOutputIdentityBeforeNames());
        } else if (comptime field_type != ExactReport and field_type != StrictReport) {
            @compileError("unclassified OutputNormalFormReport field");
        }
    }
    try std.testing.expectEqual(@as(usize, 4), invariant_counters);

    const exact_info = @typeInfo(ExactReport).@"struct";
    inline for (exact_info.field_names, exact_info.field_types) |name, field_type| {
        if (comptime ExactReport.isObservationField(name) or ExactReport.isDiagnosticField(name)) continue;
        if (comptime field_type != usize) @compileError("unclassified ExactReport invariant field");
        var incomplete_exact: OutputNormalFormReport = .{ .exact = .{}, .strict = .{} };
        defer incomplete_exact.deinit(std.testing.allocator);
        @field(incomplete_exact.exact, name) = 1;
        try std.testing.expect(!incomplete_exact.exact.hasCompleteOutputIdentityBeforeNames());
        try std.testing.expect(incomplete_exact.strict.hasCompleteSymbolIdentity());
        try std.testing.expect(!incomplete_exact.hasCompleteOutputIdentityBeforeNames());
    }

    for (std.meta.tags(StrictStatus)) |status| {
        if (strictStatusPolicy(status) != .must_be_zero) continue;
        var incomplete_strict: OutputNormalFormReport = .{ .exact = .{}, .strict = .{} };
        defer incomplete_strict.deinit(std.testing.allocator);
        incomplete_strict.strict.counts[@intCast(@backingInt(status))] = 1;
        try incomplete_strict.strict.findings.append(std.testing.allocator, .{
            .node = 1,
            .name = "x",
            .tag = .identifier_reference,
            .status = status,
            .marked_synthetic = false,
        });
        try std.testing.expect(incomplete_strict.strict.isConsistent());
        try std.testing.expect(!incomplete_strict.strict.hasCompleteSymbolIdentity());
        try std.testing.expect(incomplete_strict.exact.hasCompleteOutputIdentityBeforeNames());
        try std.testing.expect(!incomplete_strict.hasCompleteOutputIdentityBeforeNames());
    }

    const shadowed_external: ExactFinding = .{
        .name = "externalName",
        .tag = .identifier_reference,
        .node_index = 1,
        .span_start = 0,
    };
    var allowed_shadowed_external: OutputNormalFormReport = .{
        .exact = .{
            .shadowed_external_reference = 1,
            .first_shadowed_external_reference = shadowed_external,
        },
        .strict = .{},
    };
    defer allowed_shadowed_external.deinit(std.testing.allocator);
    try std.testing.expect(!allowed_shadowed_external.exact.isClean());
    try std.testing.expect(allowed_shadowed_external.exact.hasCompleteOutputIdentityBeforeNames());
    try std.testing.expect(allowed_shadowed_external.hasCompleteOutputIdentityBeforeNames());

    var binding_scope_delegation: OutputNormalFormReport = .{ .exact = .{}, .strict = .{} };
    defer binding_scope_delegation.deinit(std.testing.allocator);
    binding_scope_delegation.strict.counts[@intCast(@backingInt(StrictStatus.scope_mismatch))] = 1;
    binding_scope_delegation.strict.counts[@intCast(@backingInt(StrictStatus.bound))] = 1;
    try binding_scope_delegation.strict.findings.append(std.testing.allocator, .{
        .node = 2,
        .name = "generated",
        .tag = .identifier_reference,
        .status = .scope_mismatch,
        .marked_synthetic = false,
        .is_binding = true,
        .symbol_id = 1,
        .expected_scope_id = 0,
        .binding_required_scope_id = 0,
        .symbol_scope_id = 1,
        .symbol_origin_scope_id = 0,
    });
    try binding_scope_delegation.strict.findings.append(std.testing.allocator, .{
        .node = 4,
        .name = "ordinary",
        .tag = .binding_identifier,
        .status = .bound,
        .marked_synthetic = false,
        .is_binding = true,
        .symbol_id = 2,
        .expected_scope_id = 0,
        .binding_required_scope_id = 0,
        .symbol_scope_id = 0,
        .symbol_origin_scope_id = 0,
    });
    try std.testing.expect(binding_scope_delegation.strict.isConsistent());
    try std.testing.expect(!binding_scope_delegation.strict.hasCompleteExactCoverage());
    try std.testing.expect(binding_scope_delegation.strict.hasCompleteSymbolIdentity());

    var exact_scope_proofs = try prepareBindingScopeProofs(std.testing.allocator, &binding_scope_delegation.strict);
    defer exact_scope_proofs.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), exact_scope_proofs.count());
    try std.testing.expectEqual(@as(usize, 1), countUnprovenBindingScopeDelegations(&binding_scope_delegation.strict, &exact_scope_proofs));
    binding_scope_delegation.unproven_binding_scope_delegations = countUnprovenBindingScopeDelegations(&binding_scope_delegation.strict, &exact_scope_proofs);
    try std.testing.expect(!binding_scope_delegation.hasCompleteOutputIdentityBeforeNames());

    try exact_scope_proofs.put(std.testing.allocator, bindingScopeProofKey(3, 1), true);
    try std.testing.expectEqual(@as(usize, 1), countUnprovenBindingScopeDelegations(&binding_scope_delegation.strict, &exact_scope_proofs));
    exact_scope_proofs.clearRetainingCapacity();
    try exact_scope_proofs.put(std.testing.allocator, bindingScopeProofKey(2, 2), true);
    try std.testing.expectEqual(@as(usize, 1), countUnprovenBindingScopeDelegations(&binding_scope_delegation.strict, &exact_scope_proofs));
    exact_scope_proofs.clearRetainingCapacity();
    try exact_scope_proofs.put(std.testing.allocator, bindingScopeProofKey(2, 1), true);
    try std.testing.expectEqual(@as(usize, 0), countUnprovenBindingScopeDelegations(&binding_scope_delegation.strict, &exact_scope_proofs));
    binding_scope_delegation.unproven_binding_scope_delegations = countUnprovenBindingScopeDelegations(&binding_scope_delegation.strict, &exact_scope_proofs);
    try std.testing.expect(binding_scope_delegation.hasCompleteOutputIdentityBeforeNames());
}

test "output binding-scope delegation requires exact proof from the same node and SymbolId" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const none = @backingInt(NodeIndex.none);
    const declarator_extra = try ast.addExtras(&.{ @backingInt(binding), none, none });
    const declarator = try ast.addNode(.{ .tag = .variable_declarator, .span = name, .data = .{ .extra = declarator_extra } });
    const declarators = try ast.addNodeList(&.{declarator});
    const declaration_extra = try ast.addExtras(&.{
        @backingInt(ast_mod.VariableDeclarationKind.let),
        declarators.start,
        declarators.len,
    });
    const declaration = try ast.addNode(.{ .tag = .variable_declaration, .span = name, .data = .{ .extra = declaration_extra } });
    const root = try ast.addListNode(.program, name, try ast.addNodeList(&.{declaration}));

    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
    };
    var global_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer global_names.deinit(allocator);
    var retained_source_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer retained_source_names.deinit(allocator);
    try retained_source_names.put(allocator, "x", 0);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ global_names, retained_source_names };
    const symbols = [_]Symbol{
        .{
            .name = name,
            .scope_id = @fromBackingInt(@intCast(1)),
            .origin_scope = @fromBackingInt(@intCast(1)),
            .kind = .variable_let,
            .declaration_span = name,
        },
    };
    var symbol_ids = try allocator.alloc(?u32, ast.nodes.items.len);
    @memset(symbol_ids, null);
    symbol_ids[@backingInt(binding)] = 0;
    const references = [_]Reference{
        .{
            .node_index = .none,
            .scope_id = @fromBackingInt(@intCast(1)),
            .symbol_id = @fromBackingInt(@intCast(0)),
            .flags = .{ .declare = true },
            .declaration_node_index = binding,
        },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 0);
    const helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    var reachable = try ast_walk.reachableSet(allocator, &ast, root);
    defer reachable.deinit(allocator);
    var declarations: OutputDeclarations = .{ .reachable = &reachable.present };
    defer declarations.deinit(allocator);
    var strict = try checkStrictImpl(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        symbol_ids,
        &symbols,
        &scopes,
        &scope_owner_map,
        &references,
        null,
        .{
            .unresolved_reference_nodes = &unresolved,
            .explicit_global_reference_nodes = &explicit_globals,
            .reference_origin_map = &origins,
        },
        true,
        null,
        null,
        null,
        .{ .identifiers = null, .declarations = &declarations },
    );
    defer strict.deinit(allocator);
    const collected = declarations.forReachable(&reachable).?;
    try std.testing.expectEqual(@as(usize, 1), collected.count());
    try std.testing.expect(collected.contains(@backingInt(binding)));
    try std.testing.expect(strict.isConsistent());
    try std.testing.expectEqual(@as(usize, 1), strict.counts[@intCast(@backingInt(StrictStatus.scope_mismatch))]);

    var exact_scope_proofs = try prepareBindingScopeProofs(allocator, &strict);
    defer exact_scope_proofs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), exact_scope_proofs.count());

    const exact = try checkExactImpl(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &helper_scope_map,
        &unresolved,
        &explicit_globals,
        &origins,
        null,
        null,
        null,
        scopes.len,
        false,
        false,
        null,
        null,
        null,
        null,
        .{ .binding_scope_proofs = &exact_scope_proofs, .declarations = &declarations },
    );
    try std.testing.expect(exact.isClean());
    try std.testing.expect(exact_scope_proofs.get(bindingScopeProofKey(@backingInt(binding), 0)) orelse false);
    try std.testing.expectEqual(@as(usize, 0), countUnprovenBindingScopeDelegations(&strict, &exact_scope_proofs));

    exact_scope_proofs.clearRetainingCapacity();
    try exact_scope_proofs.put(allocator, bindingScopeProofKey(@backingInt(binding) + 1, 0), true);
    try std.testing.expectEqual(@as(usize, 1), countUnprovenBindingScopeDelegations(&strict, &exact_scope_proofs));
    exact_scope_proofs.clearRetainingCapacity();
    try exact_scope_proofs.put(allocator, bindingScopeProofKey(@backingInt(binding), 1), true);
    try std.testing.expectEqual(@as(usize, 1), countUnprovenBindingScopeDelegations(&strict, &exact_scope_proofs));
}

test "output binding-scope delegation rejects ten neighboring node-SymbolId proofs" {
    const Case = struct {
        node: u32,
        symbol_id: u32,
        tag: Node.Tag,
        is_binding: bool,
    };
    const cases = [_]Case{
        .{ .node = 100, .symbol_id = 200, .tag = .binding_identifier, .is_binding = false },
        .{ .node = 107, .symbol_id = 205, .tag = .identifier_reference, .is_binding = true },
        .{ .node = 114, .symbol_id = 210, .tag = .assignment_target_identifier, .is_binding = true },
        .{ .node = 121, .symbol_id = 215, .tag = .identifier_reference, .is_binding = true },
        .{ .node = 128, .symbol_id = 220, .tag = .binding_identifier, .is_binding = true },
        .{ .node = 135, .symbol_id = 225, .tag = .identifier_reference, .is_binding = true },
        .{ .node = 142, .symbol_id = 230, .tag = .assignment_target_identifier, .is_binding = true },
        .{ .node = 149, .symbol_id = 235, .tag = .identifier_reference, .is_binding = true },
        .{ .node = 156, .symbol_id = 240, .tag = .binding_identifier, .is_binding = false },
        .{ .node = 163, .symbol_id = 245, .tag = .identifier_reference, .is_binding = true },
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var strict: StrictReport = .{};
    defer strict.deinit(allocator);
    strict.counts[@intCast(@backingInt(StrictStatus.scope_mismatch))] = cases.len + 1;
    strict.counts[@intCast(@backingInt(StrictStatus.bound))] = 1;
    for (cases, 0..) |case, index| {
        const name = try std.fmt.allocPrint(allocator, "candidate_{d}", .{index});
        try strict.findings.append(allocator, .{
            .node = case.node,
            .name = name,
            .tag = case.tag,
            .status = .scope_mismatch,
            .marked_synthetic = false,
            .is_binding = case.is_binding,
            .symbol_id = case.symbol_id,
            .expected_scope_id = 0,
            .binding_required_scope_id = 0,
            .symbol_scope_id = 1,
            .symbol_origin_scope_id = 1,
        });
    }
    try strict.findings.append(allocator, .{
        .node = 998,
        .name = "nonbinding_reference",
        .tag = .identifier_reference,
        .status = .scope_mismatch,
        .marked_synthetic = false,
        .is_binding = false,
        .symbol_id = 600,
        .reference_symbol_id = 600,
        .expected_scope_id = 0,
        .symbol_scope_id = 0,
        .reference_scope_id = 1,
    });
    try strict.findings.append(allocator, .{
        .node = 999,
        .name = "ordinary",
        .tag = .binding_identifier,
        .status = .bound,
        .marked_synthetic = false,
        .is_binding = true,
        .symbol_id = 500,
        .expected_scope_id = 0,
        .binding_required_scope_id = 0,
        .symbol_scope_id = 0,
        .symbol_origin_scope_id = 0,
    });
    try std.testing.expect(strict.isConsistent());
    try std.testing.expect(!strict.hasCompleteSymbolIdentity());

    var proofs = try prepareBindingScopeProofs(allocator, &strict);
    defer proofs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, cases.len), proofs.count());
    try std.testing.expectEqual(@as(usize, cases.len), countUnprovenBindingScopeDelegations(&strict, &proofs));
    for (cases) |candidate| {
        try proofs.put(allocator, bindingScopeProofKey(candidate.node, candidate.symbol_id), true);
    }
    try std.testing.expectEqual(@as(usize, 0), countUnprovenBindingScopeDelegations(&strict, &proofs));

    for (cases, 0..) |missing, missing_index| {
        for (cases, 0..) |candidate, proof_index| {
            try proofs.put(allocator, bindingScopeProofKey(candidate.node, candidate.symbol_id), proof_index != missing_index);
        }
        try std.testing.expectEqual(@as(usize, 1), countUnprovenBindingScopeDelegations(&strict, &proofs));

        const wrong_node_key = bindingScopeProofKey(missing.node + 1, missing.symbol_id);
        try proofs.put(allocator, wrong_node_key, true);
        try std.testing.expectEqual(@as(usize, 1), countUnprovenBindingScopeDelegations(&strict, &proofs));
        try std.testing.expect(proofs.remove(wrong_node_key));

        const wrong_symbol_key = bindingScopeProofKey(missing.node, missing.symbol_id + 1);
        try proofs.put(allocator, wrong_symbol_key, true);
        try std.testing.expectEqual(@as(usize, 1), countUnprovenBindingScopeDelegations(&strict, &proofs));
        try std.testing.expect(proofs.remove(wrong_symbol_key));
    }

    var missing_symbol: StrictReport = .{};
    defer missing_symbol.deinit(allocator);
    missing_symbol.counts[@intCast(@backingInt(StrictStatus.scope_mismatch))] = 1;
    try missing_symbol.findings.append(allocator, .{
        .node = 900,
        .name = "missing_sid",
        .tag = .identifier_reference,
        .status = .scope_mismatch,
        .marked_synthetic = false,
        .is_binding = true,
        .expected_scope_id = 0,
        .binding_required_scope_id = 0,
        .symbol_scope_id = 1,
        .symbol_origin_scope_id = 1,
    });
    try std.testing.expect(!missing_symbol.isConsistent());
    var missing_symbol_proofs = try prepareBindingScopeProofs(allocator, &missing_symbol);
    defer missing_symbol_proofs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), missing_symbol_proofs.count());
    try std.testing.expectEqual(@as(usize, 1), countUnprovenBindingScopeDelegations(&missing_symbol, &missing_symbol_proofs));
}

test "output binding-scope proof aliases sharing one SymbolId require separate node proofs" {
    const allocator = std.testing.allocator;
    const shared_symbol_id: u32 = 700;
    const first_node: u32 = 41;
    const second_node: u32 = 43;

    var strict: StrictReport = .{};
    defer strict.deinit(allocator);
    strict.counts[@intCast(@backingInt(StrictStatus.scope_mismatch))] = 4;
    strict.counts[@intCast(@backingInt(StrictStatus.bound))] = 1;
    try strict.findings.append(allocator, .{
        .node = first_node,
        .name = "shared_alias",
        .tag = .binding_identifier,
        .status = .scope_mismatch,
        .marked_synthetic = false,
        .symbol_id = shared_symbol_id,
        .expected_scope_id = 0,
        .binding_required_scope_id = 0,
        .symbol_scope_id = 1,
        .symbol_origin_scope_id = 1,
    });
    try strict.findings.append(allocator, .{
        .node = second_node,
        .name = "shared_alias",
        .tag = .identifier_reference,
        .status = .scope_mismatch,
        .marked_synthetic = false,
        .is_binding = true,
        .symbol_id = shared_symbol_id,
        .expected_scope_id = 0,
        .binding_required_scope_id = 0,
        .symbol_scope_id = 1,
        .symbol_origin_scope_id = 1,
    });
    // Ordinary references, bindings without a SID, and non-mismatching
    // bindings must not inflate the proof map for the aliased SymbolId.
    try strict.findings.append(allocator, .{
        .node = 47,
        .name = "shared_alias_reference",
        .tag = .identifier_reference,
        .status = .scope_mismatch,
        .marked_synthetic = false,
        .symbol_id = shared_symbol_id,
        .reference_symbol_id = shared_symbol_id,
        .expected_scope_id = 0,
        .symbol_scope_id = 0,
        .reference_scope_id = 1,
    });
    try strict.findings.append(allocator, .{
        .node = 49,
        .name = "missing_sid_alias",
        .tag = .identifier_reference,
        .status = .scope_mismatch,
        .marked_synthetic = true,
        .is_binding = true,
        .expected_scope_id = 0,
        .binding_required_scope_id = 0,
        .symbol_scope_id = 1,
        .symbol_origin_scope_id = 1,
    });
    try strict.findings.append(allocator, .{
        .node = 51,
        .name = "ordinary_binding",
        .tag = .binding_identifier,
        .status = .bound,
        .marked_synthetic = false,
        .is_binding = true,
        .symbol_id = 701,
        .expected_scope_id = 0,
        .binding_required_scope_id = 0,
        .symbol_scope_id = 0,
        .symbol_origin_scope_id = 0,
    });

    var no_proofs: BindingScopeProofMap = .empty;
    defer no_proofs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), countUnprovenBindingScopeDelegations(&strict, &no_proofs));

    var proofs = try prepareBindingScopeProofs(allocator, &strict);
    defer proofs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), proofs.count());
    try std.testing.expectEqual(@as(?bool, false), proofs.get(bindingScopeProofKey(first_node, shared_symbol_id)));
    try std.testing.expectEqual(@as(?bool, false), proofs.get(bindingScopeProofKey(second_node, shared_symbol_id)));
    try std.testing.expectEqual(@as(?bool, null), proofs.get(bindingScopeProofKey(47, shared_symbol_id)));
    try std.testing.expectEqual(@as(?bool, null), proofs.get(bindingScopeProofKey(49, 0)));
    try std.testing.expectEqual(@as(?bool, null), proofs.get(bindingScopeProofKey(51, 701)));
    try std.testing.expectEqual(@as(usize, 3), countUnprovenBindingScopeDelegations(&strict, &proofs));

    proofs.clearRetainingCapacity();
    try proofs.put(allocator, bindingScopeProofKey(first_node, shared_symbol_id), true);
    try std.testing.expectEqual(@as(usize, 2), countUnprovenBindingScopeDelegations(&strict, &proofs));

    proofs.clearRetainingCapacity();
    try proofs.put(allocator, bindingScopeProofKey(second_node, shared_symbol_id), true);
    try std.testing.expectEqual(@as(usize, 2), countUnprovenBindingScopeDelegations(&strict, &proofs));

    proofs.clearRetainingCapacity();
    try proofs.put(allocator, bindingScopeProofKey(first_node + 1, shared_symbol_id), true);
    try std.testing.expectEqual(@as(usize, 3), countUnprovenBindingScopeDelegations(&strict, &proofs));

    proofs.clearRetainingCapacity();
    try proofs.put(allocator, bindingScopeProofKey(first_node, shared_symbol_id + 1), true);
    try std.testing.expectEqual(@as(usize, 3), countUnprovenBindingScopeDelegations(&strict, &proofs));

    proofs.clearRetainingCapacity();
    try proofs.put(allocator, bindingScopeProofKey(first_node, shared_symbol_id), true);
    try proofs.put(allocator, bindingScopeProofKey(second_node, shared_symbol_id), true);
    try std.testing.expectEqual(@as(usize, 1), countUnprovenBindingScopeDelegations(&strict, &proofs));
}

test "output binding-scope proof preparation propagates allocation OOM and releases partial maps" {
    const candidate_count = 128;
    var strict: StrictReport = .{};
    defer strict.deinit(std.testing.allocator);
    strict.counts[@intCast(@backingInt(StrictStatus.scope_mismatch))] = candidate_count + 2;
    strict.counts[@intCast(@backingInt(StrictStatus.bound))] = 1;

    for (0..candidate_count) |index| {
        try strict.findings.append(std.testing.allocator, .{
            .node = @intCast(index * 3 + 10),
            .name = "generated_binding",
            .tag = .identifier_reference,
            .status = .scope_mismatch,
            .marked_synthetic = false,
            .is_binding = true,
            .symbol_id = @intCast(index + 100),
            .expected_scope_id = 0,
            .binding_required_scope_id = 0,
            .symbol_scope_id = 1,
            .symbol_origin_scope_id = 1,
        });
    }
    // Neither an ordinary reference mismatch nor a binding with no SID is a
    // candidate for delegated proof. A healthy bound declaration is ignored too.
    try strict.findings.append(std.testing.allocator, .{
        .node = 700,
        .name = "ordinary_reference",
        .tag = .identifier_reference,
        .status = .scope_mismatch,
        .marked_synthetic = false,
        .is_binding = false,
        .symbol_id = 900,
        .reference_symbol_id = 900,
        .expected_scope_id = 0,
        .symbol_scope_id = 0,
        .reference_scope_id = 1,
    });
    try strict.findings.append(std.testing.allocator, .{
        .node = 701,
        .name = "missing_sid_binding",
        .tag = .identifier_reference,
        .status = .scope_mismatch,
        .marked_synthetic = true,
        .is_binding = true,
        .expected_scope_id = 0,
        .binding_required_scope_id = 0,
        .symbol_scope_id = 1,
        .symbol_origin_scope_id = 1,
    });
    try strict.findings.append(std.testing.allocator, .{
        .node = 702,
        .name = "ordinary_binding",
        .tag = .binding_identifier,
        .status = .bound,
        .marked_synthetic = false,
        .is_binding = true,
        .symbol_id = 901,
        .expected_scope_id = 0,
        .binding_required_scope_id = 0,
        .symbol_scope_id = 0,
        .symbol_origin_scope_id = 0,
    });

    // First measure the helper's successful allocation path. The large proof
    // set forces map growth so the sweep includes failures after partial work.
    var measured = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const measured_allocator = measured.allocator();
    var complete = try prepareBindingScopeProofs(measured_allocator, &strict);
    try std.testing.expectEqual(@as(usize, candidate_count), complete.count());
    for (0..candidate_count) |index| {
        const node: u32 = @intCast(index * 3 + 10);
        const symbol_id: u32 = @intCast(index + 100);
        try std.testing.expectEqual(@as(?bool, false), complete.get(bindingScopeProofKey(node, symbol_id)));
    }
    try std.testing.expectEqual(@as(?bool, null), complete.get(bindingScopeProofKey(700, 900)));
    try std.testing.expectEqual(@as(?bool, null), complete.get(bindingScopeProofKey(701, 0)));
    try std.testing.expectEqual(@as(?bool, null), complete.get(bindingScopeProofKey(702, 901)));
    const allocation_count = measured.alloc_index;
    complete.deinit(measured_allocator);
    try std.testing.expect(allocation_count >= 2);
    try std.testing.expectEqual(measured.allocated_bytes, measured.freed_bytes);
    try std.testing.expectEqual(measured.allocations, measured.deallocations);

    var injected_failures: usize = 0;
    for (0..allocation_count) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const failing_allocator = failing.allocator();
        if (prepareBindingScopeProofs(failing_allocator, &strict)) |value| {
            var partial = value;
            partial.deinit(failing_allocator);
            try std.testing.expect(false);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expectEqual(failing.allocations, failing.deallocations);
        injected_failures += 1;
    }
    try std.testing.expectEqual(allocation_count, injected_failures);
}

test "output normal-form report counts a binding delegation the exact walker rejects" {
    const History = @import("../semantic/scope_frame_history.zig");
    const Retirement = @import("../semantic/source_owned_retirement.zig");
    const Provenance = @import("../semantic/node_scope_provenance.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const none = @backingInt(NodeIndex.none);
    const declarator_extra = try ast.addExtras(&.{ @backingInt(binding), none, none });
    const declarator = try ast.addNode(.{ .tag = .variable_declarator, .span = name, .data = .{ .extra = declarator_extra } });
    const declarators = try ast.addNodeList(&.{declarator});
    const declaration_extra = try ast.addExtras(&.{
        @backingInt(ast_mod.VariableDeclarationKind.let),
        declarators.start,
        declarators.len,
    });
    const declaration = try ast.addNode(.{ .tag = .variable_declaration, .span = name, .data = .{ .extra = declaration_extra } });
    const root = try ast.addListNode(.program, name, try ast.addNodeList(&.{declaration}));

    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
    };
    var global_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer global_names.deinit(allocator);
    var retained_source_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer retained_source_names.deinit(allocator);
    try retained_source_names.put(allocator, "x", 0);
    var scope_maps = [_]std.StringHashMapUnmanaged(usize){ global_names, retained_source_names };
    const symbols = [_]Symbol{
        .{
            .name = name,
            .scope_id = @fromBackingInt(@intCast(1)),
            .origin_scope = @fromBackingInt(@intCast(1)),
            .kind = .variable_let,
            .declaration_span = name,
        },
        .{
            .name = name,
            .scope_id = @fromBackingInt(@intCast(0)),
            .origin_scope = @fromBackingInt(@intCast(0)),
            .kind = .variable_let,
            .declaration_span = name,
        },
    };
    var symbol_ids = try allocator.alloc(?u32, ast.nodes.items.len);
    @memset(symbol_ids, null);
    symbol_ids[@backingInt(binding)] = 0;
    const references = [_]Reference{
        .{
            .node_index = .none,
            .scope_id = @fromBackingInt(@intCast(1)),
            .symbol_id = @fromBackingInt(@intCast(0)),
            .flags = .{ .declare = true },
            .declaration_node_index = binding,
        },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 0);
    const helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const history: History.History = .{ .source_scopes = &scopes };
    var provenance: Provenance.Map = .empty;
    defer provenance.deinit(allocator);
    var retirements: Retirement.Map = .empty;
    defer retirements.deinit(allocator);
    const class_self_symbols: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const namespace_member_owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const namespace_declaration_owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const options: ExactQuietOptions = .{
        .pre_transform_scope_count = scopes.len,
        .pre_transform_scope_history_event_count = 0,
    };
    const roots: Retirement.Roots = .{
        .node_scope_provenance = &provenance,
        .scope_history = &history,
        .class_self_symbols = &class_self_symbols,
        .namespace_member_owners = &namespace_member_owners,
        .namespace_declaration_owners = &namespace_declaration_owners,
    };

    var valid = try checkOutputNormalFormQuiet(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &helper_scope_map,
        &unresolved,
        &explicit_globals,
        &origins,
        options,
        &retirements,
        roots,
    );
    defer valid.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), valid.strict.counts[@intCast(@backingInt(StrictStatus.scope_mismatch))]);
    try std.testing.expectEqual(@as(usize, 0), valid.exact.binding_scope_mismatch);
    try std.testing.expectEqual(@as(usize, 0), valid.unproven_binding_scope_delegations);

    try global_names.put(allocator, "x", 1);
    scope_maps[0] = global_names;
    var rejected = try checkOutputNormalFormQuiet(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &helper_scope_map,
        &unresolved,
        &explicit_globals,
        &origins,
        options,
        &retirements,
        roots,
    );
    defer rejected.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), rejected.strict.counts[@intCast(@backingInt(StrictStatus.scope_mismatch))]);
    try std.testing.expect(rejected.exact.binding_scope_mismatch > 0);
    try std.testing.expectEqual(@as(usize, 1), rejected.unproven_binding_scope_delegations);
    try std.testing.expect(!rejected.hasCompleteOutputIdentityBeforeNames());
}

/// Private to one strict/exact pair over the same immutable AST. Before sharing
/// declarations, confirm that the reachable sets match. In particular, exact can
/// stop at a malformed layout where strict still followed child edges.
const OutputDeclarations = struct {
    reachable: *const std.DynamicBitSetUnmanaged,
    nodes: ?NodeSet = null,

    fn deinit(self: *OutputDeclarations, allocator: std.mem.Allocator) void {
        if (self.nodes) |*nodes| nodes.deinit(allocator);
    }

    fn forReachable(self: *const OutputDeclarations, reachable: *const NodeSet) ?*const NodeSet {
        if (self.nodes) |*nodes| {
            if (self.reachable.eql(reachable.present)) return nodes;
        }
        return null;
    }
};

const StrictOutput = struct {
    identifiers: ?[]const NodeIndex,
    declarations: *OutputDeclarations,
    structure: ?*const OutputStructure = null,
};

const ExactOutput = struct {
    binding_scope_proofs: *BindingScopeProofMap,
    declarations: *const OutputDeclarations,
    structure: ?*const OutputStructure = null,
};

pub fn checkOutputNormalFormQuiet(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    helper_reference_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    origins: *const std.AutoHashMapUnmanaged(u32, u32),
    options: ExactQuietOptions,
    retirements: *const @import("../semantic/source_owned_retirement.zig").Map,
    retirement_roots: @import("../semantic/source_owned_retirement.zig").Roots,
) std.mem.Allocator.Error!OutputNormalFormReport {
    var own: ast_walk.NodeMap(void) = if (options.reachable == null) try ast_walk.reachableSet(allocator, ast, root) else .empty;
    defer own.deinit(allocator);
    const reachable: std.DynamicBitSet = if (options.reachable) |known| known.* else .{ .allocator = allocator, .unmanaged = own.present };
    // A runtime role is admitted only for this exact query's actual target
    // backings. It never authorizes an AST leaf or a reference row.
    const runtime_proof: ?@import("../semantic/output_runtime_coverage.zig").Proof = runtime: {
        const supplied = retirement_roots.runtime_output_proof orelse break :runtime null;
        break :runtime @import("../semantic/output_runtime_coverage.zig").prepare(supplied.target, .{
            .ast = ast,
            .symbols = symbols,
            .symbol_ids = symbol_ids,
            .scopes = scopes,
            .scope_maps = scope_maps,
            .scope_owners = scope_owner_map,
            .references = references,
            .helper_scope_map = helper_scope_map,
            .helper_reference_nodes = helper_reference_nodes,
            .retirements = retirements,
            .scope_history = retirement_roots.scope_history orelse break :runtime null,
            .provenance = retirement_roots.node_scope_provenance,
            .class_self_symbols = retirement_roots.class_self_symbols orelse break :runtime null,
            .namespace_member_owners = retirement_roots.namespace_member_owners orelse break :runtime null,
            .namespace_declaration_owners = retirement_roots.namespace_declaration_owners orelse break :runtime null,
        });
    };
    const runtime_valid = retirement_roots.runtime_output_proof == null or runtime_proof != null;
    const runtime_permission: ?@import("../semantic/scope_frame_history.zig").RuntimePermission = permission: {
        const proof = runtime_proof orelse break :permission null;
        const wrapper = proof.wrapper() orelse break :permission null;
        const program_scope = scope_owner_map.get(@backingInt(wrapper.program)) orelse break :permission null;
        break :permission .{ .module_index = @backingInt(proof.moduleIndex() orelse break :permission null), .wrapper_scope = wrapper.scope, .program_scope = @fromBackingInt(program_scope) };
    };
    const empty_history: @import("../semantic/scope_frame_history.zig").History = .{};
    const history = retirement_roots.scope_history orelse &empty_history;
    // A nonzero boundary is meaningful only for a retained graph. It must
    // match the immutable scope history at the caller's captured event epoch;
    // accepting a later in-range length could hide generated scopes. Zero
    // audits every scope after fresh reanalysis.
    const scope_boundary_mismatch = if (options.pre_transform_scope_count) |source_scope_count|
        !scopeBoundaryMatchesHistory(source_scope_count, options.pre_transform_scope_history_event_count, retirement_roots.scope_history)
    else
        false;
    const exact_scope_boundary: ?usize = if (scope_boundary_mismatch) 0 else options.pre_transform_scope_count;
    var frame_index = try @import("../semantic/scope_frame_history.zig").validateAndIndex(allocator, ast, scopes, scope_owner_map, history, runtime_permission);
    defer frame_index.deinit(allocator);
    const empty_class_symbols: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var lowered_proof = try @import("../semantic/lowered_worklet_class.zig").prepare(allocator, ast, &frame_index, history.lowered_worklet_classes, .{
        .ast_owner = ast,
        .symbols = symbols,
        .scopes = scopes,
        .scope_maps = scope_maps,
        .owners = scope_owner_map,
        .ids = symbol_ids,
        .references = references,
        .class_self_symbols = retirement_roots.class_self_symbols orelse &empty_class_symbols,
        .root = root,
        .history_identity = @ptrCast(history),
    });
    defer if (lowered_proof) |*proof| proof.deinit(allocator);
    const valid = runtime_valid and frame_index.valid and lowered_proof != null and try @import("../semantic/source_owned_retirement.zig").validateWithIndex(allocator, ast, retirements, &reachable, symbols, symbol_ids, scopes, scope_maps, scope_owner_map, references, helper_scope_map, retirement_roots, &frame_index) and
        try validateNodeScopeProvenance(allocator, ast, root, scope_owner_map, retirement_roots.node_scope_provenance, &reachable.unmanaged) and
        @import("../semantic/source_external_origin.zig").validate(ast, parser_node_count, symbol_ids, scopes, unresolved_nodes, retirement_roots.node_scope_provenance, &frame_index);
    const identifiers = if (options.output_program) |program| blk: {
        if (program.root != root or program.reachable.values.len != ast.nodes.items.len or
            program.reachable.present.masks != reachable.unmanaged.masks) break :blk null;
        break :blk program.identifiers;
    } else null;
    var structure: OutputStructure = .{};
    defer structure.deinit(allocator);
    try collectOutputStructure(allocator, ast, root, scope_owner_map, &structure);
    var declarations: OutputDeclarations = .{ .reachable = &reachable.unmanaged };
    defer declarations.deinit(allocator);
    var strict = try checkStrictImpl(allocator, ast, root, parser_node_count, symbol_ids, symbols, scopes, scope_owner_map, references, null, .{ .unresolved_reference_nodes = unresolved_nodes, .explicit_global_reference_nodes = explicit_global_nodes, .reference_origin_map = origins, .output_external_origins = if (valid) retirement_roots.node_scope_provenance else null }, true, options.known_output_names, if (valid) retirements else null, if (valid) runtime_proof else null, .{ .identifiers = identifiers, .declarations = &declarations, .structure = if (structure.share_traces) &structure else null });
    errdefer strict.deinit(allocator);
    if (options.minified and strict.orphan_symbols != 0)
        try dropRemovedOrphans(allocator, &strict, symbols, symbol_ids, &reachable, references, retirement_roots.symbol_ids);
    var binding_scope_proofs = try prepareBindingScopeProofs(allocator, &strict);
    defer binding_scope_proofs.deinit(allocator);
    const exact = try checkExactImpl(allocator, ast, root, parser_node_count, symbol_ids, symbols, scopes, scope_maps, scope_owner_map, references, helper_reference_nodes, helper_scope_map, unresolved_nodes, explicit_global_nodes, origins, options.erased_const_enum_external_origins, options.namespace_member_owners, options.namespace_declaration_owners, exact_scope_boundary, options.require_declaration_anchors, false, if (valid) retirements else null, if (valid) retirement_roots.node_scope_provenance else null, if (valid) if (lowered_proof) |*proof| proof else null else null, options.known_output_names, .{ .binding_scope_proofs = &binding_scope_proofs, .declarations = &declarations, .structure = &structure });
    return .{
        .retirement_state_mismatch = @intFromBool(!valid),
        .scope_boundary_missing = @intFromBool(options.pre_transform_scope_count == null),
        .scope_boundary_mismatch = @intFromBool(scope_boundary_mismatch),
        .unproven_binding_scope_delegations = countUnprovenBindingScopeDelegations(&strict, &binding_scope_proofs),
        .strict = strict,
        .exact = exact,
    };
}

/// The exact walk checks layouts and records every incoming edge. On an
/// unambiguous tree its parent and lexical owner maps also answer the strict
/// checker's queries. Strict and exact still classify identifiers independently.
const OutputStructure = struct {
    const AliasedStatementParents = struct {
        first_parent: u32,
        additional_parent: u32,
        first_stmt_idx: u32,
        additional_stmt_idx: u32,
    };
    const AliasedScopeStatementParents = struct {
        first_parent: u32,
        additional_parent: u32,
        first_owner: u32,
        additional_owner: u32,
        first_stmt_idx: u32,
        additional_stmt_idx: u32,
    };
    const ReferenceNodeUseEdges = struct {
        first_parent: u32,
        additional_parent: u32,
        count: usize,
    };

    report: ExactReport = .{},
    share_traces: bool = false,
    has_types: bool = false,
    reachable_nodes: NodeSet = .empty,
    parent_by_node: Parents = .empty,
    aliased_statement_parents: std.AutoHashMapUnmanaged(u32, AliasedStatementParents) = .empty,
    aliased_scope_statement_parents: std.AutoHashMapUnmanaged(u32, AliasedScopeStatementParents) = .empty,
    // Only shared leaves need more than the first parent.
    reference_node_use_edges: std.AutoHashMapUnmanaged(u32, ReferenceNodeUseEdges) = .empty,
    statement_of: ast_walk.NodeMap(u32) = .empty,
    scope_above: ast_walk.NodeMap(ExpectedScopeOwner) = .empty,
    scope_owners: NodeSet = .empty,
    owner_nodes: std.ArrayList(u32) = .empty,
    boundary_nodes: std.ArrayList(u32) = .empty,
    typescript_nodes: std.ArrayList(u32) = .empty,
    dynamic_nodes: std.ArrayList(u32) = .empty,

    // The lexical map contains the incoming scope. Strict records the
    // effective one, which changes only at nodes introducing a scope.
    fn traceAt(self: *const OutputStructure, raw: u32, owners: *const std.AutoHashMapUnmanaged(u32, u32), scopes: []const Scope) ?ScopeTrace {
        if (!self.reachable_nodes.contains(raw)) return null;
        const scope = if (self.scope_owners.contains(raw)) owners.get(raw).? else (self.scope_above.get(raw) orelse return null).scope;
        const path = ScopePath.entering(scope, scopes);
        return .{ .scope_id = path.scope_id, .valid = path.valid };
    }

    fn deinit(self: *OutputStructure, allocator: std.mem.Allocator) void {
        self.reachable_nodes.deinit(allocator);
        self.parent_by_node.deinit(allocator);
        self.aliased_statement_parents.deinit(allocator);
        self.aliased_scope_statement_parents.deinit(allocator);
        self.reference_node_use_edges.deinit(allocator);
        self.statement_of.deinit(allocator);
        self.scope_above.deinit(allocator);
        self.scope_owners.deinit(allocator);
        self.owner_nodes.deinit(allocator);
        self.boundary_nodes.deinit(allocator);
        self.typescript_nodes.deinit(allocator);
        self.dynamic_nodes.deinit(allocator);
    }
};

fn collectOutputStructure(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    shape: *OutputStructure,
) std.mem.Allocator.Error!void {
    const report = &shape.report;
    shape.scope_owners = try collectScopeOwnerNodes(allocator, ast, scope_owner_map);
    var reachable_stack: std.ArrayList(NodeIndex) = .empty;
    defer reachable_stack.deinit(allocator);
    if (root.isNone() or @backingInt(root) >= ast.nodes.items.len) {
        report.invalid_ast_root += 1;
        report.first_invalid_ast_root = @backingInt(root);
        return;
    }
    inline for (.{ &shape.reachable_nodes, &shape.parent_by_node, &shape.statement_of, &shape.scope_above }) |map| try map.ensureNodes(allocator, ast.nodes.items.len);
    try reachable_stack.append(allocator, root);
    if (scope_owner_map.get(@backingInt(root))) |scope| try shape.scope_above.put(allocator, @backingInt(root), .{ .node = @backingInt(root), .scope = scope });
    const root_is_program = ast.getNode(root).tag == .program;
    // Strict starts in the unique outermost scope, but a program's own
    // scope replaces it on entry. No program child skips that owner.
    shape.share_traces = root_is_program and shape.scope_above.contains(@backingInt(root));
    var has_shared_parent = false;
    while (reachable_stack.pop()) |node_idx| {
        if (node_idx.isNone() or @backingInt(node_idx) >= ast.nodes.items.len) continue;
        const raw = @backingInt(node_idx);
        if ((try shape.reachable_nodes.getOrPut(allocator, raw)).found_existing) {
            has_shared_parent = has_shared_parent or ast.nodes.items[raw].tag.dataKind() != .leaf;
            continue;
        }
        if (shape.scope_owners.contains(raw)) try shape.owner_nodes.append(allocator, raw);
        switch (ast.nodes.items[raw].tag) {
            .program, .block_statement, .for_statement, .for_in_statement, .for_of_statement, .for_await_of_statement, .switch_statement, .catch_clause, .class_declaration, .class_expression, .static_block, .function_declaration, .function_expression, .function, .arrow_function_expression, .method_definition => try shape.boundary_nodes.append(allocator, raw),
            .ts_module_declaration, .ts_enum_declaration => try shape.typescript_nodes.append(allocator, raw),
            .with_statement, .call_expression => try shape.dynamic_nodes.append(allocator, raw),
            else => {},
        }
        if (invalidExactAstLayout(ast, raw)) |finding| {
            report.invalid_ast_layout += 1;
            if (report.first_invalid_ast_layout == null) report.first_invalid_ast_layout = finding;
            continue;
        }
        const parent = ast.nodes.items[raw];
        if (isOutsideOfProgram(parent)) shape.has_types = true;
        if (parent.tag.dataKind() == .leaf) continue;
        // Strict has separate rules for a function expression's name and
        // for static destructuring keys. Retain its original walk there.
        if ((parent.tag == .function_expression and !ast.readExtraNode(parent.data.extra, ast_mod.FunctionExtra.name).isNone()) or
            (hasStaticPatternKey(ast, parent) and !parent.data.binary.right.isNone())) shape.share_traces = false;
        const owned_scope = if (shape.scope_owners.contains(raw)) scope_owner_map.get(raw) else null;
        const above = shape.scope_above.get(raw);
        const statement = shape.statement_of.get(raw);
        // Record incoming edges left to right, then visit the last child
        // first. No child is expanded until all its siblings have a parent.
        const first = reachable_stack.items.len;
        try ast_walk.appendChildren(allocator, ast, ast.getNode(node_idx), &reachable_stack);
        for (reachable_stack.items[first..], 0..) |child, offset| {
            const position: u32 = @intCast(offset);
            if (child.isNone()) continue;
            const child_raw = @backingInt(child);
            if (child_raw >= ast.nodes.items.len) {
                report.invalid_ast_edge += 1;
                if (report.first_invalid_ast_edge == null) report.first_invalid_ast_edge = .{
                    .parent_node_index = raw,
                    .parent_tag = ast.nodes.items[raw].tag,
                    .child_node_index = child_raw,
                };
                continue;
            }
            if (child_raw == @backingInt(root)) {
                shape.share_traces = false;
                report.ambiguous_ast_parent += 1;
                if (report.first_ambiguous_ast_parent == null) report.first_ambiguous_ast_parent = .{
                    .node_index = child_raw,
                    .first_parent = null,
                    .additional_parent = raw,
                };
            } else {
                const parent_gop = try shape.parent_by_node.getOrPut(allocator, child_raw);
                if (parent_gop.found_existing) {
                    // Each binary specifier is expanded once. When both
                    // children share a leaf, position 1 repeats the external
                    // name of the same lexical use, even across shared parents.
                    if (isExactReferenceNodeTag(ast.nodes.items[child_raw].tag) and
                        !(position == 1 and isAliasedImportExportNamePair(ast.nodes.items[raw], child)))
                    {
                        const use_gop = try shape.reference_node_use_edges.getOrPut(allocator, child_raw);
                        if (use_gop.found_existing) {
                            use_gop.value_ptr.count += 1;
                        } else {
                            use_gop.value_ptr.* = .{
                                .first_parent = parent_gop.value_ptr.*,
                                .additional_parent = raw,
                                .count = 2,
                            };
                        }
                    }
                    if (parent_gop.value_ptr.* != raw) {
                        shape.share_traces = false;
                        const first_scope_position = scopeStatementPosition(
                            ast,
                            root,
                            &shape.parent_by_node,
                            child_raw,
                            parent_gop.value_ptr.*,
                        );
                        const additional_scope_position = scopeStatementPosition(
                            ast,
                            root,
                            &shape.parent_by_node,
                            child_raw,
                            raw,
                        );
                        if (first_scope_position) |first_position| {
                            if (additional_scope_position) |additional_position| {
                                if ((first_position.owner_node_index != additional_position.owner_node_index or
                                    first_position.statement_index != additional_position.statement_index) and
                                    !shape.aliased_scope_statement_parents.contains(child_raw))
                                {
                                    try shape.aliased_scope_statement_parents.put(allocator, child_raw, .{
                                        .first_parent = parent_gop.value_ptr.*,
                                        .additional_parent = raw,
                                        .first_owner = first_position.owner_node_index,
                                        .additional_owner = additional_position.owner_node_index,
                                        .first_stmt_idx = first_position.statement_index,
                                        .additional_stmt_idx = additional_position.statement_index,
                                    });
                                }
                            }
                        }
                        const first_stmt_idx = topLevelStatementIndex(
                            ast,
                            root,
                            &shape.parent_by_node,
                            child_raw,
                            parent_gop.value_ptr.*,
                        );
                        const additional_stmt_idx = topLevelStatementIndex(
                            ast,
                            root,
                            &shape.parent_by_node,
                            child_raw,
                            raw,
                        );
                        if (first_stmt_idx) |first_index| {
                            if (additional_stmt_idx) |additional_index| {
                                if (first_index != additional_index and
                                    !shape.aliased_statement_parents.contains(child_raw))
                                {
                                    try shape.aliased_statement_parents.put(allocator, child_raw, .{
                                        .first_parent = parent_gop.value_ptr.*,
                                        .additional_parent = raw,
                                        .first_stmt_idx = first_index,
                                        .additional_stmt_idx = additional_index,
                                    });
                                }
                            }
                        }
                    }
                    if (parent_gop.value_ptr.* != raw) {
                        shape.share_traces = false;
                        const first_scope = expectedReferenceScopeFromParent(
                            ast,
                            root,
                            &shape.parent_by_node,
                            scope_owner_map,
                            child_raw,
                            parent_gop.value_ptr.*,
                        );
                        const additional_scope = expectedReferenceScopeFromParent(
                            ast,
                            root,
                            &shape.parent_by_node,
                            scope_owner_map,
                            child_raw,
                            raw,
                        );
                        // AST nodes can legitimately be aliased by more
                        // than one structural parent inside one lexical
                        // scope. Only a conflicting or unprovable scope
                        // path is ambiguous for identifier identity.
                        if (first_scope == null or additional_scope == null or
                            first_scope.?.scope != additional_scope.?.scope)
                        {
                            report.ambiguous_ast_parent += 1;
                            if (report.first_ambiguous_ast_parent == null) report.first_ambiguous_ast_parent = .{
                                .node_index = child_raw,
                                .first_parent = parent_gop.value_ptr.*,
                                .additional_parent = raw,
                            };
                        }
                    }
                } else {
                    parent_gop.value_ptr.* = raw;
                    const lexical = if (owned_scope) |scope|
                        if (childSkipsScopeOwner(ast, raw, child_raw)) above else ExpectedScopeOwner{ .node = raw, .scope = scope }
                    else
                        above;
                    if (lexical) |owner| try shape.scope_above.put(allocator, child_raw, owner);
                    const place = if (raw == @backingInt(root) and root_is_program) position else statement;
                    if (place) |index| try shape.statement_of.put(allocator, child_raw, index);
                }
            }
        }
    }
    // Only a node that is not a leaf and has several parents can close a cycle.
    if (has_shared_parent) report.cyclic_ast_edges = try countCyclicAstEdges(allocator, ast, root);

    if (report.invalid_ast_edge != 0 or report.invalid_ast_layout != 0 or report.cyclic_ast_edges != 0)
        shape.share_traces = false;
}

fn checkExactImpl(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    helper_reference_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    origins: *const std.AutoHashMapUnmanaged(u32, u32),
    erased_const_enum_external_origins: ?*const std.AutoHashMapUnmanaged(u32, u32),
    namespace_member_owners: ?*const std.AutoHashMapUnmanaged(u32, u32),
    namespace_declaration_owners: ?*const std.AutoHashMapUnmanaged(u32, u32),
    pre_transform_scope_count: ?usize,
    require_declaration_anchors: bool,
    emit_details: bool,
    retired_symbols: ?*const @import("../semantic/source_owned_retirement.zig").Map,
    output_external_origins: ?*const @import("../semantic/node_scope_provenance.zig").Map,
    lowered_classes: ?*const @import("../semantic/lowered_worklet_class.zig").Proof,
    known_output_names: ?*const std.AutoHashMapUnmanaged(u32, []const u8),
    output: ?ExactOutput,
) std.mem.Allocator.Error!ExactReport {
    var own: OutputStructure = .{};
    defer own.deinit(allocator);
    const structure = (if (output) |paired| paired.structure else null) orelse blk: {
        try collectOutputStructure(allocator, ast, root, scope_owner_map, &own);
        break :blk &own;
    };
    var report = structure.report;
    var output_scope_maps_storage: ?[]std.StringHashMapUnmanaged(usize) = null;
    defer if (output_scope_maps_storage) |maps| {
        for (maps) |*scope_map| scope_map.deinit(allocator);
        allocator.free(maps);
    };
    if (known_output_names) |names| if (names.count() != 0) {
        var collisions: usize = 0;
        output_scope_maps_storage = try buildExactOutputScopeMaps(allocator, scope_maps, names, &collisions);
        report.scope_resolution_mismatch += collisions;
    };
    if (report.invalid_ast_root != 0) return report;
    const reachable_nodes = structure.reachable_nodes;
    const parent_by_node = structure.parent_by_node;
    const aliased_statement_parents = structure.aliased_statement_parents;
    const aliased_scope_statement_parents = structure.aliased_scope_statement_parents;
    const reference_node_use_edges = structure.reference_node_use_edges;
    const statement_of = structure.statement_of;
    const scope_above = structure.scope_above;
    const owner_nodes = structure.owner_nodes;
    const boundary_nodes = structure.boundary_nodes;
    const typescript_nodes = structure.typescript_nodes;
    const dynamic_nodes = structure.dynamic_nodes;
    // A ScopeId represents one lexical boundary. Check the reverse mapping
    // for reachable, kind-compatible owners: stale owners left behind by
    // lowering are allowed, but two live owners cannot share that identity.
    const first_owner_by_scope = try allocator.alloc(NodeIndex, scopes.len);
    defer allocator.free(first_owner_by_scope);
    @memset(first_owner_by_scope, .none);
    for (owner_nodes.items) |raw| {
        const scope_id = scope_owner_map.get(raw) orelse continue;
        if (scope_id >= scopes.len) continue;
        const tag = ast.nodes.items[raw].tag;
        if (!scopeOwnerKindMatches(tag, scopes[scope_id].kind)) continue;
        if (isCanonicalScopeOwnerAlias(ast, &parent_by_node, scope_owner_map, scopes, raw, scope_id)) continue;
        const first = first_owner_by_scope[scope_id];
        if (first.isNone()) {
            first_owner_by_scope[scope_id] = @fromBackingInt(raw);
        } else if (@backingInt(first) != raw) {
            recordDuplicateScopeOwner(&report, raw, tag, scope_id, @backingInt(first));
        }
    }
    // Rebuild namespace IIFE-scope ownership from the transformed reachable
    // declarations. The analyzer keeps this map while resolving references,
    // but ModuleSemanticData stores the declaration-to-proxy relation instead.
    // Deriving it here keeps erased namespaces out and lets exact validation
    // resolve merged namespace members through their canonical proxy owner.
    var namespace_scope_owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer namespace_scope_owners.deinit(allocator);
    if (namespace_declaration_owners) |declaration_owners| {
        for (typescript_nodes.items) |raw| {
            const declaration = ast.nodes.items[raw];
            if (declaration.tag != .ts_module_declaration or declaration.data.binary.flags == 1) continue;
            const scope_id = scope_owner_map.get(raw) orelse continue;
            const name_idx = declaration.data.binary.left;
            if (name_idx.isNone() or @backingInt(name_idx) >= symbol_ids.len) continue;
            const declaration_id = symbol_ids[@backingInt(name_idx)] orelse continue;
            if (declaration_id >= symbols.len) continue;
            const owner_id = declaration_owners.get(declaration_id) orelse declaration_id;
            if (scope_id >= scopes.len or owner_id >= symbols.len) {
                recordScopeMapMismatch(&report, "namespace-scope-owner-out-of-range", scope_id, owner_id, null);
                continue;
            }
            const owner = try namespace_scope_owners.getOrPut(allocator, scope_id);
            if (owner.found_existing and owner.value_ptr.* != owner_id) {
                recordScopeMapMismatch(&report, "namespace-scope-owner-conflict", scope_id, owner_id, exactSymbolName(ast, &symbols[owner_id]));
            } else {
                owner.value_ptr.* = owner_id;
            }
        }
    }
    var dynamic_eval_units: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer dynamic_eval_units.deinit(allocator);
    var added_eval_units: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer added_eval_units.deinit(allocator);
    var with_body_roots: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer with_body_roots.deinit(allocator);
    for (dynamic_nodes.items) |raw| {
        const node = ast.nodes.items[raw];
        if (node.tag == .with_statement and !node.data.binary.right.isNone()) {
            try with_body_roots.put(allocator, @backingInt(node.data.binary.right), {});
        }
        if (node.tag != .call_expression or node.data.extra + 2 >= ast.extra_data.items.len) continue;
        const callee: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[node.data.extra]));
        if (callee.isNone() or @backingInt(callee) >= ast.nodes.items.len) continue;
        const callee_node = ast.getNode(callee);
        if (callee_node.tag != .identifier_reference or
            !std.mem.eql(u8, ast.getText(callee_node.data.string_ref), "eval")) continue;
        const eval_scope = scope_above.get(@backingInt(callee)) orelse continue;
        if (exactExecutionUnit(scopes, @fromBackingInt(@intCast(eval_scope.scope)))) |unit| {
            try dynamic_eval_units.put(allocator, unit, {});
            const raw_callee = @backingInt(callee);
            if (!unresolved_nodes.contains(raw_callee) and !unresolved_nodes.contains(origins.get(raw_callee) orelse raw_callee))
                try added_eval_units.put(allocator, unit, {});
        }
    }
    const shared = if (output) |paired| paired.declarations.forReachable(&reachable_nodes) else null;
    var own_declarations = if (shared == null) try collectDeclarationNodes(allocator, ast, &reachable_nodes) else NodeSet.empty;
    defer own_declarations.deinit(allocator);
    const declaration_nodes = shared orelse &own_declarations;
    var anchors = try std.DynamicBitSetUnmanaged.initEmpty(allocator, if (require_declaration_anchors) ast.nodes.items.len else 0);
    defer anchors.deinit(allocator);
    var duplicate_anchors: std.DynamicBitSetUnmanaged = .{};
    defer duplicate_anchors.deinit(allocator);
    var declaration_anchor_symbols = try std.DynamicBitSet.initEmpty(allocator, symbols.len);
    defer declaration_anchor_symbols.deinit();
    var references_by_node: ast_walk.NodeMap(IndexedReference) = .empty;
    defer references_by_node.deinit(allocator);
    // A large module usually has references right up to its last statement.
    // Avoid copying an exponentially growing dense table into the scratch arena.
    if (references.len > 0) try references_by_node.ensureNodes(allocator, ast.nodes.items.len);
    var helper_refs: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer helper_refs.deinit(allocator);
    for (helper_reference_nodes) |node| try helper_refs.put(allocator, node, {});
    // Runtime helper markers include local call/import nodes, including a
    // default-import specifier used as its own binding node, and for defensive
    // coverage import_specifier.left (the imported export name). The export-name
    // slot is not a local binding unless it aliases the local slot itself;
    // every reachable local/call node must resolve through the exact helper
    // map entry and carry that SymbolId.
    for (helper_reference_nodes) |raw| {
        if (raw >= ast.nodes.items.len) {
            report.helper_symbol_mismatch += 1;
            continue;
        }
        if (!reachable_nodes.contains(raw)) continue;
        if (parent_by_node.get(raw)) |parent_raw| {
            if (parent_raw < ast.nodes.items.len) {
                const parent = ast.nodes.items[parent_raw];
                if (parent.tag == .import_specifier) {
                    const is_imported_slot = @backingInt(parent.data.binary.left) == raw;
                    const is_local_slot = @backingInt(parent.data.binary.right) == raw;
                    if (is_imported_slot and !is_local_slot) continue;
                    if (!is_imported_slot and !is_local_slot) {
                        report.helper_symbol_mismatch += 1;
                        continue;
                    }
                }
            }
        }
        const node = ast.nodes.items[raw];
        if (node.tag != .identifier_reference and node.tag != .jsx_identifier and
            node.tag != .import_default_specifier)
        {
            report.helper_symbol_mismatch += 1;
            continue;
        }
        if (raw >= symbol_ids.len or symbol_ids[raw] == null or symbol_ids[raw].? >= symbols.len) {
            report.helper_symbol_mismatch += 1;
            continue;
        }
        const sid = symbol_ids[raw].?;
        const name = ast.getText(node.data.string_ref);
        const helper_id = helper_scope_map.get(name) orelse {
            report.helper_symbol_mismatch += 1;
            continue;
        };
        const symbol = symbols[sid];
        if (helper_id != sid or symbol.kind != .import_binding or
            !std.mem.eql(u8, exactSymbolName(ast, &symbol), name))
        {
            report.helper_symbol_mismatch += 1;
        }
    }
    // Only declaration presence is queried. Reads and writes still require
    // exact counts, and duplicate declaration anchors are keyed by node.
    var declared_symbols = try std.DynamicBitSetUnmanaged.initEmpty(allocator, symbols.len);
    defer declared_symbols.deinit(allocator);
    var ast_declared_symbols = try std.DynamicBitSetUnmanaged.initEmpty(allocator, symbols.len);
    defer ast_declared_symbols.deinit(allocator);
    var value_counts = try allocator.alloc(usize, symbols.len);
    defer allocator.free(value_counts);
    var write_counts = try allocator.alloc(usize, symbols.len);
    defer allocator.free(write_counts);
    @memset(value_counts, 0);
    @memset(write_counts, 0);

    var ast_declarations = declaration_nodes.iterator();
    while (ast_declarations.next()) |entry| {
        const raw = entry.key_ptr.*;
        if (raw >= symbol_ids.len) continue;
        const sid = symbol_ids[raw] orelse continue;
        if (sid < symbols.len) ast_declared_symbols.set(sid);
    }
    // Shared Annex B block-function bindings: their block declarations all
    // anchor one var-scope symbol, so its declaration rows stay unanchored.
    var annex_b_alias_symbols: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer annex_b_alias_symbols.deinit(allocator);
    for (scope_maps, 0..) |scope_map, scope_i| {
        if (scope_i >= scopes.len) break;
        var aliases = scope_map.iterator();
        while (aliases.next()) |entry| {
            if (entry.value_ptr.* >= symbols.len) continue;
            if (isAnnexBBlockFunctionAlias(scopes, &symbols[entry.value_ptr.*], @intCast(scope_i)))
                try annex_b_alias_symbols.put(allocator, @intCast(entry.value_ptr.*), {});
        }
    }

    const cjs_wrapper = exactCjsWrapperBindings(ast, root, symbols, scopes, scope_maps, scope_owner_map);
    if (scope_maps.len != scopes.len) recordScopeMapMismatch(&report, "scope-map-count", null, null, null);
    for (scopes, 0..) |scope, scope_i| {
        const inherits_parent_strictness = switch (scope.kind) {
            .block, .switch_block, .catch_clause => true,
            else => false,
        };
        const strictness_issue: ?[]const u8 = if (scope.kind == .class_body and !scope.is_strict)
            "class-body-must-be-strict"
        else if (scope.kind == .class_static_block and !scope.is_strict)
            "class-static-block-must-be-strict"
        else if (scope.kind == .module and !scope.is_strict)
            "module-must-be-strict"
        else if (!scope.parent.isNone() and exactValidScope(scopes, scope.parent) and
            scopes[scope.parent.toIndex()].is_strict and !scope.is_strict)
            "strict-parent-inheritance"
        else if (inherits_parent_strictness and !scope.parent.isNone() and
            exactValidScope(scopes, scope.parent) and
            scope.is_strict != scopes[scope.parent.toIndex()].is_strict)
            "lexical-scope-must-match-parent-strictness"
        else
            null;
        if (strictness_issue) |issue| {
            recordScopeStrictnessMismatch(
                &report,
                @intCast(scope_i),
                if (scope.parent.isNone() or !exactValidScope(scopes, scope.parent)) null else @backingInt(scope.parent),
                issue,
            );
        }
        if (scope_i == 0) {
            const is_cjs_wrapper_parent = if (cjs_wrapper) |wrapper|
                scope.parent == @as(ScopeId, @fromBackingInt(@intCast(wrapper.scope_id)))
            else
                false;
            if (!scope.parent.isNone() and !is_cjs_wrapper_parent) report.invalid_scope += 1;
        } else {
            const is_cjs_wrapper_scope = if (cjs_wrapper) |wrapper| scope_i == wrapper.scope_id else false;
            if (scope.parent.isNone()) {
                if (!is_cjs_wrapper_scope) report.invalid_scope += 1;
            } else if (!exactValidScope(scopes, scope.parent) or scope.parent.toIndex() == scope_i) {
                report.invalid_scope += 1;
            }
        }
        var ancestor: ScopeId = @fromBackingInt(@intCast(@as(u32, @intCast(scope_i))));
        var hops: usize = 0;
        while (!ancestor.isNone() and hops <= scopes.len) : (hops += 1) {
            if (!exactValidScope(scopes, ancestor)) {
                report.invalid_scope += 1;
                break;
            }
            ancestor = scopes[ancestor.toIndex()].parent;
        }
        if (!ancestor.isNone()) report.invalid_scope += 1;
        if (scope_i >= scope_maps.len) continue;
        var bindings = scope_maps[scope_i].iterator();
        while (bindings.next()) |entry| {
            if (entry.value_ptr.* >= symbols.len) {
                recordScopeMapMismatch(&report, "entry-symbol-out-of-range", @intCast(scope_i), @intCast(entry.value_ptr.*), entry.key_ptr.*);
                continue;
            }
            const mapped_symbol = symbols[entry.value_ptr.*];
            const mapped_scope: ScopeId = @fromBackingInt(@intCast(@as(u32, @intCast(scope_i))));
            const is_cjs_root_alias = if (cjs_wrapper) |wrapper| blk: {
                if (scope_i != 0) break :blk false;
                break :blk (std.mem.eql(u8, entry.key_ptr.*, "exports") and entry.value_ptr.* == wrapper.exports_symbol_id) or
                    (std.mem.eql(u8, entry.key_ptr.*, "module") and entry.value_ptr.* == wrapper.module_symbol_id);
            } else false;
            if (!exactScopeMapKeyMatchesSymbol(ast, &mapped_symbol, entry.key_ptr.*) or
                (mapped_symbol.scope_id != mapped_scope and !is_cjs_root_alias and
                    !isAnnexBBlockFunctionAlias(scopes, &mapped_symbol, @intCast(scope_i))))
            {
                recordScopeMapMismatch(&report, "entry-name-or-owner", @intCast(scope_i), @intCast(entry.value_ptr.*), entry.key_ptr.*);
            }
        }
    }
    for (symbols, 0..) |symbol, sid| {
        const id: u32 = @intCast(sid);
        const valid_detached_output = symbol.scope_id.isNone() and symbol.origin_scope.isNone() and
            exactDetachedOutputSymbolShape(&symbol) and
            exactDetachedOutputSymbolHasNoLexicalEdges(id, symbol_ids, references, scope_maps);
        // `origin_scope` is semantic provenance used by var redeclaration
        // checks. It may be a detached source scope after lowering, but it
        // must still name a real scope in this graph. Only the explicitly
        // detached graph-output identities have no lexical origin.
        if ((!exactValidScope(scopes, symbol.scope_id) or !exactValidScope(scopes, symbol.origin_scope)) and
            !valid_detached_output)
        {
            report.invalid_scope += 1;
        }
    }

    if (pre_transform_scope_count) |source_scope_count| {
        if (source_scope_count > scopes.len) {
            recordScopeOwnerMismatch(&report, @backingInt(root), ast.getNode(root).tag, "source-scope-count-out-of-range", null, null, null);
        } else {
            var reachable_scope_owners = try std.DynamicBitSet.initEmpty(allocator, scopes.len);
            defer reachable_scope_owners.deinit();
            var live_scope_ids = try std.DynamicBitSet.initEmpty(allocator, scopes.len);
            defer live_scope_ids.deinit();
            for (symbols, 0..) |symbol, sid| {
                if (retired_symbols) |state| if (state.contains(@intCast(sid))) continue;
                markScopeAndAncestors(&live_scope_ids, scopes, @backingInt(symbol.scope_id));
                // origin_scope is semantic provenance used by redeclaration
                // checks; a generated origin scope is live even when storage,
                // references, and scope maps point elsewhere.
                const historical_arguments_origin = if (retired_symbols) |state|
                    @import("../semantic/source_owned_retirement.zig").hasHistoricalArgumentsOrigin(state, @intCast(sid), symbol)
                else
                    false;
                if (!historical_arguments_origin)
                    markScopeAndAncestors(&live_scope_ids, scopes, @backingInt(symbol.origin_scope));
            }
            for (references) |reference| markScopeAndAncestors(&live_scope_ids, scopes, @backingInt(reference.scope_id));
            for (scope_maps, 0..) |scope_map, scope_index| {
                if (scope_map.count() > 0) markScopeAndAncestors(&live_scope_ids, scopes, @intCast(scope_index));
            }
            for (owner_nodes.items) |raw| {
                if (scope_owner_map.get(raw)) |scope| {
                    if (scope < scopes.len and scopeOwnerKindMatches(ast.nodes.items[raw].tag, scopes[scope].kind)) {
                        reachable_scope_owners.set(scope);
                    }
                }
            }
            // A named function expression's self-name scope is ownerless by
            // construction (the analyzer's own too): the function node owns
            // the function scope. Accept a generated one only in that exact
            // shape (generatedFunctionExpressionNameScope).
            var referenced_scopes = try std.DynamicBitSet.initEmpty(allocator, scopes.len);
            defer referenced_scopes.deinit();
            for (references) |reference| {
                // Declaration rows anchor a binding in its own scope; only an
                // evaluated read or write would sit in the self-name scope.
                if (reference.flags.declare) continue;
                if (@backingInt(reference.scope_id) < scopes.len) referenced_scopes.set(@backingInt(reference.scope_id));
            }
            for (boundary_nodes.items) |raw| {
                if (generatedFunctionExpressionNameScope(ast, scope_owner_map, scopes, scope_maps, symbol_ids, symbols, &referenced_scopes, raw)) |name_scope|
                    reachable_scope_owners.set(name_scope);
            }
            for (source_scope_count..scopes.len) |scope_index| {
                const scope_id: u32 = @intCast(scope_index);
                // Empty dead scopes left by a lowering are inert: no symbol,
                // reference, or descendant scope depends on them. Gate every
                // semantically live transform scope and its ancestor chain.
                if (!live_scope_ids.isSet(scope_id)) continue;
                const has_lowered_class_owner = if (lowered_classes) |proof| proof.bridge(@fromBackingInt(scope_id)) != null else false;
                const has_retained_lowered_parameter_owner = try retainedLoweredParameterScopeOwner(
                    allocator,
                    ast,
                    &reachable_nodes,
                    symbol_ids,
                    symbols,
                    scopes,
                    scope_maps,
                    scope_owner_map,
                    references,
                    scope_id,
                );
                if (reachable_scope_owners.isSet(scope_id) or has_lowered_class_owner or has_retained_lowered_parameter_owner) {
                    report.generated_scope_owners_checked += 1;
                    continue;
                }
                const mapped_owner = scopeOwnerNode(scope_owner_map, scope_id);
                const owner_node = if (mapped_owner) |raw|
                    if (raw < ast.nodes.items.len) ast.nodes.items[raw].tag else .program
                else
                    .program;
                recordScopeOwnerMismatch(
                    &report,
                    mapped_owner orelse std.math.maxInt(u32),
                    owner_node,
                    "generated-scope-owner-unreachable",
                    scope_id,
                    null,
                    scopes[scope_index].kind,
                );
            }
        }
    }
    var namespace_owners_iter = namespace_scope_owners.iterator();
    while (namespace_owners_iter.next()) |entry| {
        const namespace_scope = entry.key_ptr.*;
        const owner_id = entry.value_ptr.*;
        if (namespace_scope >= scopes.len or owner_id >= symbols.len) {
            recordScopeMapMismatch(&report, "namespace-scope-owner-out-of-range", namespace_scope, owner_id, null);
            continue;
        }
        var has_declaration = false;
        var nodes = reachable_nodes.iterator();
        while (nodes.next()) |node_entry| {
            const raw = node_entry.key_ptr.*;
            if (raw >= ast.nodes.items.len or ast.nodes.items[raw].tag != .ts_module_declaration or
                ast.nodes.items[raw].data.binary.flags == 1) continue;
            if (scope_owner_map.get(raw) == namespace_scope) {
                has_declaration = true;
                break;
            }
        }
        if (!has_declaration) {
            recordScopeMapMismatch(&report, "namespace-scope-owner-unreachable", namespace_scope, owner_id, exactSymbolName(ast, &symbols[owner_id]));
        }
    }
    if (namespace_member_owners) |member_owners| {
        var members = member_owners.iterator();
        while (members.next()) |entry| {
            const member_id = entry.key_ptr.*;
            const owner_id = entry.value_ptr.*;
            if (member_id >= symbols.len or owner_id >= symbols.len) {
                recordScopeMapMismatch(&report, "namespace-member-owner-out-of-range", null, member_id, null);
                continue;
            }
            var owner_has_scope = false;
            var owner_scopes = namespace_scope_owners.iterator();
            while (owner_scopes.next()) |owner_scope| {
                if (owner_scope.key_ptr.* < scopes.len and owner_scope.value_ptr.* == owner_id) {
                    owner_has_scope = true;
                    break;
                }
            }
            // A namespace whose blocks hold only types and inlined enums is
            // erased. Its members may stay in the table while nothing reads them.
            const member_is_read = !owner_has_scope and for (references) |reference| {
                if (@backingInt(reference.symbol_id) == member_id and !reference.flags.declare and
                    !reference.node_index.isNone() and reachable_nodes.contains(@backingInt(reference.node_index))) break true;
            } else false;
            if (member_is_read) {
                recordScopeMapMismatch(&report, "namespace-member-owner-unreachable", null, member_id, exactSymbolName(ast, &symbols[member_id]));
            }
            var member_in_lexical_map = false;
            for (scope_maps) |map| {
                var bindings = map.iterator();
                while (bindings.next()) |binding| {
                    if (binding.value_ptr.* == member_id) {
                        member_in_lexical_map = true;
                        break;
                    }
                }
                if (member_in_lexical_map) break;
            }
            if (member_in_lexical_map) {
                recordScopeMapMismatch(&report, "namespace-member-in-lexical-map", @backingInt(symbols[member_id].scope_id), member_id, exactSymbolName(ast, &symbols[member_id]));
            }
        }
    }
    // Validate both directions: a scope-map entry must point to a same-named
    // symbol in that scope, and every symbol must be reachable through its
    // scope map or the isolated runtime-helper map.
    for (symbols, 0..) |symbol, sid| {
        if (retired_symbols) |state| if (state.contains(@intCast(sid))) continue;
        if (!exactValidScope(scopes, symbol.scope_id)) continue;
        // Expression `export default` has a synthetic reachability facade
        // without an emitted local binding when no using transform runs.
        // Its scope-map alias is optional because a user `_default` may own
        // that lexical name.
        if (symbol.decl_flags.is_default_export and std.mem.eql(u8, symbol.synthetic_name, "_default")) continue;
        // Enum members are semantic properties of the generated IIFE object,
        // not lexical bindings, so they intentionally have no scope-map entry.
        if (symbol.synthetic_kind == .enum_iife_member) continue;
        if (namespace_member_owners) |member_owners| {
            if (sid <= std.math.maxInt(u32) and member_owners.contains(@intCast(sid))) continue;
        }
        const name = exactSymbolName(ast, &symbol);
        const normal = if (symbol.scope_id.toIndex() < scope_maps.len)
            scope_maps[symbol.scope_id.toIndex()].get(name)
        else
            null;
        const helper = helper_scope_map.get(name);
        if ((normal == null or normal.? != sid) and (helper == null or helper.? != sid))
            recordScopeMapMismatch(&report, "symbol-not-in-either-map", @backingInt(symbol.scope_id), @intCast(sid), name);
    }
    for (boundary_nodes.items) |raw| {
        const tag = ast.nodes.items[raw].tag;
        const is_generated = raw >= parser_node_count;
        const expected_kind: ?ScopeKind = switch (tag) {
            .program => null, // global vs module depends on parser mode
            .block_statement, .for_statement, .for_in_statement, .for_of_statement, .for_await_of_statement => .block,
            .switch_statement => .switch_block,
            // The source analyzer enters catch and body-block scopes on the
            // same owner node; the latter may be the recorded owner.
            .catch_clause => null,
            .class_declaration, .class_expression => .class_body,
            .static_block => .class_static_block,
            .function_declaration, .function_expression, .function, .arrow_function_expression, .method_definition => .function,
            else => continue,
        };
        if (tag == .block_statement) {
            const parent_raw = parent_by_node.get(raw);
            // Namespace analysis enters the namespace's function scope, then
            // visits this block's statement list directly. The block is a
            // syntax container, not a second lexical ScopeId owner.
            if (isNamespaceBodyBlock(ast, &parent_by_node, raw)) continue;
            if (parent_raw) |parent| {
                const owner = ast.nodes.items[parent];
                if (owner.tag == .static_block and @backingInt(owner.data.unary.operand) == raw) {
                    const primary_scope = scope_owner_map.get(parent);
                    const body_scope = scope_owner_map.get(raw);
                    if (primary_scope == null or body_scope == null or primary_scope.? != body_scope.? or
                        body_scope.? >= scopes.len or scopes[body_scope.?].kind != .class_static_block)
                        recordScopeOwnerMismatch(&report, raw, tag, "static-body-owner", body_scope, .class_static_block, if (body_scope != null and body_scope.? < scopes.len) scopes[body_scope.?].kind else null);
                    continue;
                }
            }
            if (enumPreludeOwner(ast, &parent_by_node, raw)) |owner| {
                const enum_scope = scope_owner_map.get(owner);
                const body_scope = scope_owner_map.get(raw);
                if (enum_scope == null or body_scope == null or enum_scope.? != body_scope.? or
                    body_scope.? >= scopes.len or scopes[body_scope.?].kind != .function)
                    recordScopeOwnerMismatch(&report, raw, tag, "enum-prelude-owner", body_scope, .function, if (body_scope != null and body_scope.? < scopes.len) scopes[body_scope.?].kind else null);
                continue;
            }
            const is_function_body = if (parent_raw) |parent| blk: {
                const parent_node = ast.nodes.items[parent];
                break :blk ast.functionBodyBlock(parent_node) != null and
                    @backingInt(ast.functionBodyBlock(parent_node).?) == raw;
            } else false;
            const is_aliased_catch_body = if (parent_raw) |parent| blk: {
                const parent_node = ast.nodes.items[parent];
                if (parent_node.tag != .catch_clause or scope_owner_map.get(parent) == null) break :blk false;
                const parent_scope = scope_owner_map.get(parent).?;
                break :blk parent_scope < scopes.len and scopes[parent_scope].kind == .block;
            } else false;
            if (is_function_body or is_aliased_catch_body) continue;
        }
        const raw_scope = scope_owner_map.get(raw) orelse {
            // Rebuilt Programs and generated blocks/loops may be structural
            // wrappers with no fresh semantic scope. Class, switch, catch, and
            // function nodes always establish a semantic boundary.
            if (is_generated and (tag == .program or tag == .block_statement or tag == .for_statement or
                tag == .for_in_statement or tag == .for_of_statement or tag == .for_await_of_statement))
            {
                if (generatedOwnerlessScopeRequiresOwner(ast, raw, tag)) {
                    recordScopeOwnerMismatch(
                        &report,
                        raw,
                        tag,
                        "missing-owner-for-lexical-declaration",
                        null,
                        expected_kind,
                        null,
                    );
                }
                continue;
            }
            recordScopeOwnerMismatch(&report, raw, tag, "missing-owner", null, expected_kind, null);
            continue;
        };
        if (raw_scope >= scopes.len) {
            recordScopeOwnerMismatch(&report, raw, tag, "owner-out-of-range", raw_scope, expected_kind, null);
            continue;
        }
        const actual_kind = scopes[raw_scope].kind;
        if (expected_kind) |expected| {
            if (actual_kind != expected) recordScopeOwnerMismatch(&report, raw, tag, "owner-kind", raw_scope, expected, actual_kind);
        } else switch (tag) {
            .program => {
                if (actual_kind != .global and actual_kind != .module)
                    recordScopeOwnerMismatch(&report, raw, tag, "program-owner-kind", raw_scope, null, actual_kind);
            },
            .catch_clause => {
                if (actual_kind != .catch_clause and actual_kind != .block)
                    recordScopeOwnerMismatch(&report, raw, tag, "catch-owner-kind", raw_scope, null, actual_kind);
            },
            else => unreachable,
        }
    }
    // The owner kind and each scope's internal parent chain can both be valid
    // while a source owner is attached to an unrelated scope subtree. Check
    // this only against the original analyzed AST: lowering can move source
    // owners into wrappers while preserving their lexical ScopeIds, so the
    // emitted AST ancestry is not a reliable parent oracle after transformation.
    for (owner_nodes.items) |raw| {
        const scope_raw = scope_owner_map.get(raw) orelse continue;
        // Source scopes are checked against the original AST before lowering;
        // their emitted owners may have moved under generated wrappers. A
        // transform-created scope has no such source owner, so validate its
        // parent against the final emitted AST here as well.
        if (pre_transform_scope_count) |source_scope_count| {
            if (scope_raw < source_scope_count) continue;
        }
        if (scope_raw >= scopes.len) continue;
        const owner_scope = scopes[scope_raw];
        if (enumPreludeOwner(ast, &parent_by_node, raw)) |owner| {
            if (scope_owner_map.get(owner) == scope_raw and owner_scope.kind == .function) continue;
        }
        if (staticBlockBodyOwner(ast, &parent_by_node, raw)) |owner| {
            if (scope_owner_map.get(owner) == scope_raw and owner_scope.kind == .class_static_block) continue;
        }
        if (raw == @backingInt(root)) {
            // A non-Program root can be a fragment nested inside an implicit
            // outer scope, so only a Program owner is required to be parentless.
            const is_cjs_wrapper_parent = if (cjs_wrapper) |wrapper|
                scope_raw == 0 and owner_scope.parent == @as(ScopeId, @fromBackingInt(@intCast(wrapper.scope_id)))
            else
                false;
            if (ast.nodes.items[raw].tag == .program and !owner_scope.parent.isNone() and !is_cjs_wrapper_parent)
                recordScopeOwnerParentMismatch(
                    &report,
                    raw,
                    ast.nodes.items[raw].tag,
                    scope_raw,
                    null,
                    if (exactValidScope(scopes, owner_scope.parent)) @backingInt(owner_scope.parent) else null,
                );
            continue;
        }
        if (parameterScopeFunctionOwner(ast, &parent_by_node, raw)) |function_raw| {
            const function_scope = scope_owner_map.get(function_raw) orelse {
                recordScopeOwnerParentMismatch(
                    &report,
                    raw,
                    ast.nodes.items[raw].tag,
                    scope_raw,
                    null,
                    if (exactValidScope(scopes, owner_scope.parent)) @backingInt(owner_scope.parent) else null,
                );
                continue;
            };
            if (function_scope >= scopes.len or
                scopes[function_scope].parent != @as(ScopeId, @fromBackingInt(@intCast(scope_raw))))
            {
                recordScopeOwnerParentMismatch(
                    &report,
                    function_raw,
                    ast.nodes.items[function_raw].tag,
                    function_scope,
                    scope_raw,
                    if (function_scope < scopes.len and exactValidScope(scopes, scopes[function_scope].parent))
                        @backingInt(scopes[function_scope].parent)
                    else
                        null,
                );
                continue;
            }
            const expected_parent = scope_above.get(function_raw) orelse {
                recordScopeOwnerParentMismatch(
                    &report,
                    raw,
                    ast.nodes.items[raw].tag,
                    scope_raw,
                    null,
                    if (exactValidScope(scopes, owner_scope.parent)) @backingInt(owner_scope.parent) else null,
                );
                continue;
            };
            if (try ownerParentMatchesAst(
                allocator,
                ast,
                &parent_by_node,
                &reachable_nodes,
                symbol_ids,
                symbols,
                scopes,
                scope_maps,
                scope_owner_map,
                references,
                function_raw,
                scope_raw,
                expected_parent.scope,
                pre_transform_scope_count,
                lowered_classes,
            )) continue;
            recordScopeOwnerParentMismatch(
                &report,
                raw,
                ast.nodes.items[raw].tag,
                scope_raw,
                expected_parent.scope,
                if (exactValidScope(scopes, owner_scope.parent)) @backingInt(owner_scope.parent) else null,
            );
            continue;
        }
        const expected_parent = scope_above.get(raw) orelse {
            recordScopeOwnerParentMismatch(
                &report,
                raw,
                ast.nodes.items[raw].tag,
                scope_raw,
                null,
                if (exactValidScope(scopes, owner_scope.parent)) @backingInt(owner_scope.parent) else null,
            );
            continue;
        };
        if (try ownerParentMatchesAst(
            allocator,
            ast,
            &parent_by_node,
            &reachable_nodes,
            symbol_ids,
            symbols,
            scopes,
            scope_maps,
            scope_owner_map,
            references,
            raw,
            scope_raw,
            expected_parent.scope,
            pre_transform_scope_count,
            lowered_classes,
        )) continue;
        recordScopeOwnerParentMismatch(
            &report,
            raw,
            ast.nodes.items[raw].tag,
            scope_raw,
            expected_parent.scope,
            if (exactValidScope(scopes, owner_scope.parent)) @backingInt(owner_scope.parent) else null,
        );
    }

    var owners = scope_owner_map.iterator();
    while (owners.next()) |entry| {
        if (entry.key_ptr.* >= ast.nodes.items.len or entry.value_ptr.* >= scopes.len) {
            recordScopeOwnerMismatch(&report, entry.key_ptr.*, .program, "map-entry-out-of-range", entry.value_ptr.*, null, null);
        } else if (reachable_nodes.contains(entry.key_ptr.*) and
            !scopeOwnerKindMatches(ast.nodes.items[entry.key_ptr.*].tag, scopes[entry.value_ptr.*].kind))
        {
            recordScopeOwnerMismatch(
                &report,
                entry.key_ptr.*,
                ast.nodes.items[entry.key_ptr.*].tag,
                "owner-node-kind",
                entry.value_ptr.*,
                null,
                scopes[entry.value_ptr.*].kind,
            );
        }
    }

    // Namespace codegen emits an IIFE parameter that has no AST binding node.
    // Require its identity to exist in the namespace declaration's function
    // scope, and keep it distinct from the source namespace-object binding.
    var matched_namespace_params: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer matched_namespace_params.deinit(allocator);
    for (typescript_nodes.items) |raw| {
        const declaration = ast.nodes.items[raw];
        if (declaration.tag != .ts_module_declaration or declaration.data.binary.flags == 1) continue;
        const scope_raw = scope_owner_map.get(raw) orelse {
            report.namespace_iife_param_mismatch += 1;
            continue;
        };
        if (scope_raw >= scopes.len or scopes[scope_raw].kind != .function) {
            report.namespace_iife_param_mismatch += 1;
            continue;
        }
        var parameter_id: ?u32 = null;
        var parameter_count: usize = 0;
        for (symbols, 0..) |symbol, sid| {
            if (symbol.synthetic_kind != .namespace_iife_parameter or @backingInt(symbol.scope_id) != scope_raw) continue;
            parameter_id = @intCast(sid);
            parameter_count += 1;
        }
        if (parameter_count != 1 or parameter_id == null) {
            report.namespace_iife_param_mismatch += 1;
            continue;
        }
        const sid = parameter_id.?;
        report.namespace_iife_params += 1;
        const parameter = symbols[sid];
        if (parameter.kind != .parameter or !parameter.decl_flags.is_parameter or parameter.synthetic_name.len == 0 or
            scope_raw >= scope_maps.len or scope_maps[scope_raw].get(parameter.synthetic_name) != @as(?usize, @intCast(sid)))
        {
            report.namespace_iife_param_mismatch += 1;
        }
        const source_name = declaration.data.binary.left;
        if (source_name.isNone() or @backingInt(source_name) >= ast.nodes.items.len or @backingInt(source_name) >= symbol_ids.len or
            symbol_ids[@backingInt(source_name)] == null or symbol_ids[@backingInt(source_name)].? == sid)
        {
            report.namespace_iife_param_mismatch += 1;
        }
        try matched_namespace_params.put(allocator, sid, {});
    }
    for (symbols, 0..) |symbol, sid| {
        if (symbol.synthetic_kind != .namespace_iife_parameter or sid > std.math.maxInt(u32)) continue;
        const id: u32 = @intCast(sid);
        if (matched_namespace_params.contains(id)) continue;
        var owner_is_reachable = false;
        var reachable_owner_scan = reachable_nodes.iterator();
        while (reachable_owner_scan.next()) |reachable| {
            if (scope_owner_map.get(reachable.key_ptr.*) == @as(?u32, @backingInt(symbol.scope_id))) {
                owner_is_reachable = true;
                break;
            }
        }
        if (owner_is_reachable) report.namespace_iife_param_mismatch += 1;
    }

    // Enum codegen emits a parameter for every non-const, non-ambient runtime
    // enum. Its initializer references must resolve through this exact function
    // scope; a textual match with the outer enum name is not identity evidence.
    var matched_enum_params: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer matched_enum_params.deinit(allocator);
    for (typescript_nodes.items) |raw| {
        const declaration = ast.nodes.items[raw];
        if (declaration.tag != .ts_enum_declaration) continue;
        const enum_extra = declaration.data.extra;
        if (enum_extra + 3 >= ast.extra_data.items.len or ast.extra_data.items[enum_extra + 3] != 0) continue;
        const scope_raw = scope_owner_map.get(raw) orelse {
            report.enum_iife_param_mismatch += 1;
            continue;
        };
        if (scope_raw >= scopes.len or scopes[scope_raw].kind != .function) {
            report.enum_iife_param_mismatch += 1;
            continue;
        }
        var parameter_id: ?u32 = null;
        var parameter_count: usize = 0;
        for (symbols, 0..) |symbol, sid| {
            if (symbol.synthetic_kind != .enum_iife_parameter or @backingInt(symbol.scope_id) != scope_raw) continue;
            parameter_id = @intCast(sid);
            parameter_count += 1;
        }
        if (parameter_count != 1 or parameter_id == null) {
            report.enum_iife_param_mismatch += 1;
            continue;
        }
        const sid = parameter_id.?;
        report.enum_iife_params += 1;
        const parameter = symbols[sid];
        const name_idx: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[enum_extra]));
        const source_name = if (!name_idx.isNone() and @backingInt(name_idx) < ast.nodes.items.len)
            ast.getText(ast.getNode(name_idx).span)
        else
            "";
        if (parameter.kind != .parameter or !parameter.decl_flags.is_parameter or parameter.synthetic_name.len == 0 or
            source_name.len == 0 or scope_raw >= scope_maps.len or
            scope_maps[scope_raw].get(source_name) != @as(?usize, @intCast(sid)))
        {
            report.enum_iife_param_mismatch += 1;
        }
        if (name_idx.isNone() or @backingInt(name_idx) >= ast.nodes.items.len or @backingInt(name_idx) >= symbol_ids.len or
            symbol_ids[@backingInt(name_idx)] == null or symbol_ids[@backingInt(name_idx)].? == sid)
        {
            report.enum_iife_param_mismatch += 1;
        }
        try matched_enum_params.put(allocator, sid, {});
    }
    for (symbols, 0..) |symbol, sid| {
        if (symbol.synthetic_kind != .enum_iife_parameter or sid > std.math.maxInt(u32)) continue;
        const id: u32 = @intCast(sid);
        if (matched_enum_params.contains(id)) continue;
        var owner_is_reachable = false;
        var reachable_owner_scan = reachable_nodes.iterator();
        while (reachable_owner_scan.next()) |reachable| {
            const owner_idx = reachable.key_ptr.*;
            if (ast.nodes.items[owner_idx].tag == .ts_enum_declaration and
                scope_owner_map.get(owner_idx) == @as(?u32, @intCast(@backingInt(symbol.scope_id))))
            {
                owner_is_reachable = true;
                break;
            }
        }
        if (owner_is_reachable) report.enum_iife_param_mismatch += 1;
    }

    for (references) |reference| {
        const sid = @backingInt(reference.symbol_id);
        if (sid >= symbols.len) {
            report.invalid_id += 1;
            continue;
        }
        if (reference.flags.declare) {
            declared_symbols.set(sid);
            if (reference.declaration_node_index.isNone()) {
                if (ast_declared_symbols.isSet(sid) and !annex_b_alias_symbols.contains(@intCast(sid))) {
                    report.declaration_identity_mismatch += 1;
                }
            } else {
                const declaration_raw = @backingInt(reference.declaration_node_index);
                if (declaration_raw >= ast.nodes.items.len or
                    !reachable_nodes.contains(declaration_raw) or
                    !declaration_nodes.contains(declaration_raw) or
                    declaration_raw >= symbol_ids.len or symbol_ids[declaration_raw] != sid)
                {
                    report.declaration_identity_mismatch += 1;
                }
                if (declaration_raw < symbol_ids.len and symbol_ids[declaration_raw] == sid and
                    declaration_nodes.contains(declaration_raw))
                {
                    declaration_anchor_symbols.set(sid);
                    if (require_declaration_anchors) {
                        if (!anchors.isSet(declaration_raw)) {
                            anchors.set(declaration_raw);
                        } else {
                            // Count an offending node once, even with three or more rows.
                            if (duplicate_anchors.bit_length == 0) try duplicate_anchors.resize(allocator, ast.nodes.items.len, false);
                            duplicate_anchors.set(declaration_raw);
                        }
                    }
                }
            }
            // A declaration row records the target storage scope, unlike a
            // value reference which records the scope where the read/write
            // occurs. Visibility from a descendant scope is not enough to
            // prove that declaration ownership is correct.
            if (reference.scope_id != symbols[sid].scope_id) report.declaration_scope_mismatch += 1;
        } else if (!reference.flags.type_context and !reference.flags.value_as_type and
            (reference.flags.read or reference.flags.write))
        {
            value_counts[sid] += 1;
            if (reference.flags.write) write_counts[sid] += 1;
        }
        if (!exactValidScope(scopes, reference.scope_id)) {
            report.invalid_scope += 1;
        } else if (!exactVisibleFrom(scopes, symbols, reference.symbol_id, reference.scope_id)) {
            report.invisible_reference += 1;
        }
        if (reference.node_index.isNone()) {
            if (!reference.flags.declare) report.invalid_reference_node += 1;
            continue;
        }
        const key = @backingInt(reference.node_index);
        if (key >= ast.nodes.items.len or reference.flags.declare) {
            report.invalid_reference_node += 1;
            continue;
        }
        if (!reachable_nodes.contains(key)) {
            report.unreachable_reference += 1;
            continue;
        }
        switch (ast.nodes.items[key].tag) {
            .identifier_reference, .assignment_target_identifier, .jsx_identifier => {},
            else => {
                report.invalid_reference_node += 1;
                continue;
            },
        }
        if (ast.nodes.items[@backingInt(root)].tag == .program and
            reference.stmt_idx != Reference.NO_STMT)
        {
            const expected_stmt_idx = statement_of.get(key);
            if (expected_stmt_idx == null or expected_stmt_idx.? != reference.stmt_idx) {
                recordReferenceStatementMismatch(
                    &report,
                    key,
                    reference.stmt_idx,
                    expected_stmt_idx,
                    parent_by_node.get(key),
                    null,
                );
            }
        }
        if (references_by_node.getPtr(key)) |existing| {
            existing.count += 1;
            if (existing.symbol_id != sid) report.identity_mismatch += 1;
        } else {
            try references_by_node.put(allocator, key, .{
                .symbol_id = sid,
                .scope_id = reference.scope_id,
            });
        }
    }
    if (require_declaration_anchors) {
        // The set still contains every valid declaration symbol. Consume
        // its bit on the first declaration in the original diagnostic order.
        var declaration_iter = declaration_nodes.iterator();
        while (declaration_iter.next()) |entry| {
            const raw = entry.key_ptr.*;
            if (raw >= symbol_ids.len) continue;
            const maybe_id = symbol_ids[raw] orelse continue;
            if (maybe_id >= symbols.len) continue;
            if (!ast_declared_symbols.isSet(maybe_id)) continue;
            ast_declared_symbols.unset(maybe_id);
            report.declaration_anchors_checked += 1;
            if (!declaration_anchor_symbols.isSet(maybe_id) and !annex_b_alias_symbols.contains(maybe_id)) {
                report.declaration_anchor_mismatch += 1;
                if (report.first_declaration_anchor_mismatch == null) {
                    const node = ast.nodes.items[raw];
                    report.first_declaration_anchor_mismatch = .{
                        .name = ast.getText(node.data.string_ref),
                        .tag = node.tag,
                        .node_index = raw,
                        .span_start = node.span.start,
                    };
                }
            }
        }
        report.declaration_anchor_mismatch += duplicate_anchors.count();
    }
    if (ast.nodes.items[@backingInt(root)].tag == .program) {
        var aliased_nodes = aliased_statement_parents.iterator();
        while (aliased_nodes.next()) |entry| {
            const node = entry.key_ptr.*;
            if (!references_by_node.contains(node)) continue;
            const parents = entry.value_ptr.*;
            recordReferenceStatementMismatch(
                &report,
                node,
                null,
                parents.first_stmt_idx,
                parents.first_parent,
                parents.additional_parent,
            );
        }
    }
    var aliased_scope_nodes = aliased_scope_statement_parents.iterator();
    while (aliased_scope_nodes.next()) |entry| {
        const node = entry.key_ptr.*;
        if (!references_by_node.contains(node)) continue;
        const parents = entry.value_ptr.*;
        recordReferenceScopeStatementAlias(&report, node, parents);
    }
    var aliased_reference_uses = reference_node_use_edges.iterator();
    while (aliased_reference_uses.next()) |entry| {
        const node = entry.key_ptr.*;
        if (!references_by_node.contains(node)) continue;
        report.reference_node_use_alias += entry.value_ptr.count - 1;
        // Preserve the old ordered NodeMap's first diagnostic regardless of hash order.
        if (report.first_reference_node_use_alias == null or node < report.first_reference_node_use_alias.?.node_index) {
            report.first_reference_node_use_alias = .{
                .node_index = node,
                .name = ast.getText(ast.nodes.items[node].span),
                .tag = ast.nodes.items[node].tag,
                .span_start = ast.nodes.items[node].span.start,
                .first_parent = entry.value_ptr.first_parent,
                .first_parent_tag = ast.nodes.items[entry.value_ptr.first_parent].tag,
                .additional_parent = entry.value_ptr.additional_parent,
                .additional_parent_tag = ast.nodes.items[entry.value_ptr.additional_parent].tag,
                .additional_uses = entry.value_ptr.count - 1,
            };
        }
    }
    try accountNativeAnnexBAssignments(allocator, ast, &reachable_nodes, symbol_ids, symbols, scopes, value_counts, write_counts, &report);
    for (symbols, 0..) |symbol, sid| {
        if (symbol.reference_count != value_counts[sid]) {
            report.reference_count_mismatch += 1;
        }
        if (symbol.write_count != write_counts[sid]) {
            report.write_count_mismatch += 1;
        }
    }
    var helper_scopes = helper_scope_map.iterator();
    while (helper_scopes.next()) |entry| {
        if (entry.value_ptr.* >= symbols.len) {
            recordScopeMapMismatch(&report, "helper-entry-symbol-out-of-range", null, @intCast(entry.value_ptr.*), entry.key_ptr.*);
            continue;
        }
        const symbol = symbols[entry.value_ptr.*];
        if (symbol.kind != .import_binding or !std.mem.eql(u8, entry.key_ptr.*, exactSymbolName(ast, &symbol))) {
            recordScopeMapMismatch(&report, "helper-entry-kind-or-name", @backingInt(symbol.scope_id), @intCast(entry.value_ptr.*), entry.key_ptr.*);
        }
    }

    var owned_scopes = try collectOwnedScopes(allocator, scopes.len, &reachable_nodes, scope_owner_map);
    defer owned_scopes.deinit();
    var frame_bindings = try FrameBindings.collect(allocator, ast, symbols);
    defer frame_bindings.deinit(allocator);
    var ctx: ExactCtx = .{
        .owned_scopes = &owned_scopes,
        .scope_above = &scope_above,
        .frame_bindings = &frame_bindings,
        .all_references = references,
        .allocator = allocator,
        .ast = ast,
        .root = root,
        .parser_node_count = parser_node_count,
        .parent_by_node = &parent_by_node,
        .scope_owner_map = scope_owner_map,
        .symbol_ids = symbol_ids,
        .declaration_nodes = declaration_nodes,
        .symbols = symbols,
        .scopes = scopes,
        .scope_maps = scope_maps,
        .resolution_scope_maps = output_scope_maps_storage,
        .known_output_names = known_output_names,
        .namespace_member_owners = namespace_member_owners,
        .namespace_scope_owners = &namespace_scope_owners,
        .dynamic_eval_units = &dynamic_eval_units,
        .added_eval_units = &added_eval_units,
        .with_body_roots = &with_body_roots,
        .references_by_node = &references_by_node,
        .helper_reference_nodes = &helper_refs,
        .helper_scope_map = helper_scope_map,
        .declared_symbols = declared_symbols,
        .unresolved_nodes = unresolved_nodes,
        .explicit_global_nodes = explicit_global_nodes,
        .origins = origins,
        .erased_const_enum_external_origins = erased_const_enum_external_origins,
        .output_external_origins = output_external_origins,
        .binding_scope_proofs = if (output) |paired| paired.binding_scope_proofs else null,
        .reachable_nodes = &reachable_nodes,
        .report = &report,
        .emit_details = emit_details,
    };
    defer ctx.name_positions.deinit(allocator);
    defer ctx.jsx_variable_roots.deinit(allocator);
    // The generic walker assumes an AST tree and has no visited set. A cyclic
    // graph has already failed the exact report, so stop before that walk can
    // loop forever or grow its stack without bound.
    if (report.cyclic_ast_edges == 0 and report.invalid_ast_root == 0 and
        report.invalid_ast_edge == 0 and report.invalid_ast_layout == 0)
        try ast_walk.walkPreorderIterative(allocator, ast, root, &ctx, exactVisit);
    if (ctx.oom) return error.OutOfMemory;
    return report;
}

/// Both callers already found a repeated non-leaf on the walk that
/// collected parents. Count actual back edges before any tree-only walk.
fn countCyclicAstEdges(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
) std.mem.Allocator.Error!usize {
    const VisitState = enum { visiting, visited };
    const VisitFrame = struct {
        node_index: NodeIndex,
        exit: bool = false,
    };

    var states: ast_walk.NodeMap(VisitState) = .empty;
    defer states.deinit(allocator);
    var stack: std.ArrayList(VisitFrame) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, .{ .node_index = root });

    var cyclic_edges: usize = 0;
    while (stack.pop()) |frame| {
        const node_index = frame.node_index;
        if (node_index.isNone() or @backingInt(node_index) >= ast.nodes.items.len) continue;
        const raw = @backingInt(node_index);
        if (frame.exit) {
            try states.put(allocator, raw, .visited);
            continue;
        }
        if (states.get(raw)) |state| {
            if (state == .visiting) cyclic_edges += 1;
            continue;
        }

        try states.put(allocator, raw, .visiting);
        try stack.append(allocator, .{ .node_index = node_index, .exit = true });
        var children = ast_walk.children(ast, ast.getNode(node_index));
        while (children.next()) |child| {
            if (!child.isNone() and @backingInt(child) < ast.nodes.items.len)
                try stack.append(allocator, .{ .node_index = child });
        }
    }
    return cyclic_edges;
}

/// Some lowerings retain the source lexical ScopeId for a user binding even
/// after its source owner node is removed (for example an extracted generator
/// loop argument). Accept that reference scope only when it remains visible
/// for the same source symbol and no reachable output AST node owns it.
fn isRetainedSourceScopeReference(
    ctx: *ExactCtx,
    node: u32,
    name: []const u8,
    symbol_id: SymbolId,
    use_scope: ScopeId,
    output_scope: ScopeId,
) bool {
    const raw_id = @backingInt(symbol_id);
    if (raw_id >= ctx.symbols.len or !exactValidScope(ctx.scopes, use_scope) or
        !exactValidScope(ctx.scopes, output_scope)) return false;
    // Historical scope evidence is valid only after its actual AST owner
    // disappears, not when another live branch still owns that ScopeId.
    if (hasReachableScopeOwner(ctx, @backingInt(use_scope))) return false;
    const symbol = ctx.symbols[raw_id];
    if (symbol.synthetic_kind != null or symbol.synthetic_name.len > 0) {
        // A generator state machine can replace a generated catch clause with
        // `binding = _state.sent()` and hoist that binding into its wrapper.
        // Keep the exact catch SymbolId only when the catch owner disappeared
        // from the output tree and a binding with that ID still exists there.
        if (symbol.kind != .catch_binding or
            hasReachableScopeOwner(ctx, @backingInt(symbol.scope_id)) or
            !hasReachableBindingForSymbol(ctx, raw_id)) return false;
    }
    if (!exactVisibleFrom(ctx.scopes, ctx.symbols, symbol_id, use_scope)) return false;
    // A retained source ScopeId is historical evidence for the moved binding,
    // not evidence that the emitted reference still resolves to it. Confirm
    // lexical lookup from the actual output AST scope too, or a same-name
    // binding introduced below the removed source owner can silently capture
    // this reference while the stale source scope continues to resolve cleanly.
    const output_resolution = resolveInExactScopesForSymbol(ctx, name, raw_id, output_scope);
    if (output_resolution != raw_id and
        !ctx.isEnumMemberReference(node, name, raw_id, output_scope)) return false;
    var child = node;
    var hops: usize = 0;
    while (ctx.parent_by_node.get(child)) |parent| : (hops += 1) {
        if (hops >= ctx.ast.nodes.items.len or parent >= ctx.ast.nodes.items.len) return false;
        if (!childSkipsScopeOwner(ctx.ast, parent, child)) {
            if (ctx.scope_owner_map.get(parent)) |scope| {
                if (scope == @backingInt(use_scope)) return false;
            }
        }
        child = parent;
        if (child == @backingInt(ctx.root)) {
            if (ctx.scope_owner_map.get(child)) |scope| {
                if (scope == @backingInt(use_scope)) return false;
            }
            break;
        }
    }
    return true;
}

fn collectOwnedScopes(allocator: std.mem.Allocator, scope_count: usize, reachable: *const NodeSet, scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32)) std.mem.Allocator.Error!std.DynamicBitSet {
    var owned = try std.DynamicBitSet.initEmpty(allocator, scope_count);
    var owners = scope_owner_map.iterator();
    while (owners.next()) |entry| {
        if (entry.value_ptr.* < scope_count and reachable.contains(entry.key_ptr.*)) owned.set(entry.value_ptr.*);
    }
    return owned;
}

fn hasReachableScopeOwner(ctx: *const ExactCtx, scope: u32) bool {
    if (ctx.owned_scopes) |owned| if (scope < owned.capacity()) return owned.isSet(scope);
    var nodes = ctx.reachable_nodes.iterator();
    while (nodes.next()) |entry| {
        if (ctx.scope_owner_map.get(entry.key_ptr.*)) |owner_scope| {
            if (owner_scope == scope) return true;
        }
    }
    return false;
}

fn hasReachableBindingForSymbol(ctx: *const ExactCtx, symbol_id: u32) bool {
    for (ctx.symbol_ids, 0..) |maybe_id, raw| {
        if (maybe_id == null or maybe_id.? != symbol_id or raw >= ctx.ast.nodes.items.len) continue;
        const node = @as(u32, @intCast(raw));
        if (ctx.reachable_nodes.contains(node) and ctx.ast.nodes.items[raw].tag == .binding_identifier) return true;
    }
    return false;
}

/// Compare the mutable SymbolIds used by minification/codegen with a fresh
/// semantic resolution of the final reachable AST. The pre-minify reference
/// table only preserves a transform-owned lexical reference when reanalysis
/// cannot see the generated scope; it never maps a rewritten alias reference.
pub const PostMinifyReport = struct {
    bindings_checked: usize = 0,
    references_checked: usize = 0,
    external_references: usize = 0,
    helper_references: usize = 0,
    preserved_transform_references: usize = 0,
    invalid_binding_id: usize = 0,
    invalid_reference_id: usize = 0,
    missing_binding_id: usize = 0,
    missing_reference_id: usize = 0,
    dangling_reference_id: usize = 0,
    wrong_reference_target: usize = 0,
    shadowed_external_reference: usize = 0,
    unproven_external_reference: usize = 0,

    fn isObservationField(comptime name: []const u8) bool {
        return std.mem.eql(u8, name, "bindings_checked") or
            std.mem.eql(u8, name, "references_checked") or
            std.mem.eql(u8, name, "external_references") or
            std.mem.eql(u8, name, "helper_references") or
            std.mem.eql(u8, name, "preserved_transform_references");
    }

    /// The checked counts are observations. Every other numeric field is an
    /// invariant counter and participates automatically so a new failure
    /// counter cannot be omitted from the post-minify gate.
    pub fn isClean(self: PostMinifyReport) bool {
        const info = @typeInfo(PostMinifyReport).@"struct";
        inline for (info.field_names, info.field_types) |name, field_type| {
            if (comptime isObservationField(name)) continue;
            if (comptime field_type != usize) @compileError("unclassified PostMinifyReport field; classify it as an observation or usize invariant counter");
            if (@field(self, name) != 0) return false;
        }
        return true;
    }
};

/// Scope and owner evidence belongs to one semantic graph over this exact AST.
pub const PostMinifyNativeOwners = struct {
    scopes: []const Scope,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
};

const PostMinifyNativeOwnerPair = struct {
    actual: PostMinifyNativeOwners,
    resolved: PostMinifyNativeOwners,
};

/// Select only the native binding supplied by this graph's current AST frame.
/// The map key is the actual function or IIFE node;
/// numeric ScopeIds and SymbolIds are never compared between graphs.
fn collectPostMinifyNativeBindings(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    reachable: []const u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    graph: PostMinifyNativeOwners,
) !std.AutoHashMapUnmanaged(u32, u32) {
    var result: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    errdefer result.deinit(allocator);
    var engines: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer engines.deinit(allocator);
    var invalid_scopes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer invalid_scopes.deinit(allocator);
    for (symbols, 0..) |symbol, sid| {
        if (symbol.synthetic_kind != .implicit_arguments) continue;
        const scope = @backingInt(symbol.scope_id);
        if (scope >= graph.scopes.len) continue;
        if ((symbol.kind != .parameter and symbol.kind != .variable_var) or graph.scopes[scope].kind != .function or
            sid > std.math.maxInt(u32))
        {
            try invalid_scopes.put(allocator, scope, {});
            continue;
        }
        const engine = try engines.getOrPut(allocator, scope);
        if (engine.found_existing) try invalid_scopes.put(allocator, scope, {});
        engine.value_ptr.* = @intCast(sid);
    }
    var parameter_frames: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer parameter_frames.deinit(allocator);
    var ambiguous_parameters: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer ambiguous_parameters.deinit(allocator);
    for (reachable) |raw| {
        if (raw >= ast.nodes.items.len) continue;
        const node = ast.nodes.items[raw];
        if (node.tag == .binding_identifier and raw < symbol_ids.len) {
            if (symbol_ids[raw]) |sid| {
                if (sid < symbols.len and symbols[sid].kind == .parameter and
                    symbols[sid].synthetic_kind == .implicit_arguments)
                    try invalid_scopes.put(allocator, @backingInt(symbols[sid].scope_id), {});
            }
        }
        switch (node.tag) {
            .function_declaration, .function_expression, .function, .method_definition => {},
            else => continue,
        }
        if (!ast.hasExtra(node.data.extra, 1)) continue;
        const params = ast.readExtraNode(node.data.extra, 1);
        if (params.isNone()) continue;
        const entry = try parameter_frames.getOrPut(allocator, @backingInt(params));
        if (entry.found_existing and entry.value_ptr.* != raw)
            try ambiguous_parameters.put(allocator, @backingInt(params), {});
        entry.value_ptr.* = raw;
    }
    var owned_scopes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer owned_scopes.deinit(allocator);
    var owner_values = graph.scope_owner_map.valueIterator();
    while (owner_values.next()) |scope| try owned_scopes.put(allocator, scope.*, {});
    var scope_frames: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_frames.deinit(allocator);
    for (reachable) |raw| {
        if (raw >= ast.nodes.items.len) continue;
        const node = ast.nodes.items[raw];
        const body_scope = graph.scope_owner_map.get(raw) orelse continue;
        if (body_scope >= graph.scopes.len or graph.scopes[body_scope].kind != .function) continue;
        var scope = body_scope;
        switch (node.tag) {
            .function_declaration, .function_expression, .function, .method_definition => {
                if (!ast.hasExtra(node.data.extra, 1)) continue;
                const params = ast.readExtraNode(node.data.extra, 1);
                if (!params.isNone()) {
                    if (@backingInt(params) >= ast.nodes.items.len or ast.getNode(params).tag != .formal_parameters or
                        ambiguous_parameters.contains(@backingInt(params))) continue;
                    // An unowned function scope between the body and its surroundings is a
                    // parameter environment that lost its list, not a missing one.
                    const outer = graph.scopes[body_scope].parent;
                    if (!graph.scope_owner_map.contains(@backingInt(params)) and !outer.isNone() and
                        outer.toIndex() < graph.scopes.len and graph.scopes[outer.toIndex()].kind == .function and
                        !owned_scopes.contains(@backingInt(outer))) continue;
                    if (graph.scope_owner_map.get(@backingInt(params))) |parameter_scope| {
                        if (parameter_scope >= graph.scopes.len or parameter_scope == body_scope or
                            graph.scopes[parameter_scope].kind != .function or
                            @backingInt(graph.scopes[body_scope].parent) != parameter_scope) continue;
                        // Lowering can leave this environment around a list that
                        // no longer needs one; fresh analysis then puts the same
                        // engine on the function. Both belong to this function.
                        scope = parameter_scope;
                    }
                }
            },
            .ts_enum_declaration, .ts_module_declaration => {
                if (node.tag == .ts_module_declaration and node.data.binary.flags != 0) continue;
                if (node.tag == .ts_enum_declaration and
                    (!ast.hasExtra(node.data.extra, 3) or ast.readExtra(node.data.extra, 3) & 2 != 0)) continue;
                const role: SyntheticKind = if (node.tag == .ts_enum_declaration) .enum_iife_parameter else .namespace_iife_parameter;
                var parameters: usize = 0;
                var invalid = false;
                for (symbols) |symbol| {
                    if (symbol.synthetic_kind != role or @backingInt(symbol.scope_id) != scope) continue;
                    parameters += 1;
                    if (symbol.kind != .parameter) invalid = true;
                }
                if (invalid or parameters != 1) continue;
            },
            else => continue,
        }
        const frame = try scope_frames.getOrPut(allocator, scope);
        if (frame.found_existing and frame.value_ptr.* != raw)
            try invalid_scopes.put(allocator, scope, {});
        frame.value_ptr.* = raw;
    }
    var frames = scope_frames.iterator();
    while (frames.next()) |entry| {
        const scope = entry.key_ptr.*;
        if (invalid_scopes.contains(scope)) continue;
        const engine = engines.get(scope) orelse continue;
        try result.put(allocator, entry.value_ptr.*, engine);
    }
    return result;
}

pub fn checkPostMinify(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    actual_symbol_ids: []const ?u32,
    resolved_symbol_ids: []const ?u32,
    actual_symbols: []const Symbol,
    resolved_symbols: []const Symbol,
    pre_minify_references: []const Reference,
    helper_ref_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_reference_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_reference_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    actual_class_self_symbols: *const std.AutoHashMapUnmanaged(u32, u32),
    resolved_class_self_symbols: *const std.AutoHashMapUnmanaged(u32, u32),
) !PostMinifyReport {
    return checkPostMinifyImpl(
        allocator,
        ast,
        root,
        actual_symbol_ids,
        resolved_symbol_ids,
        actual_symbols,
        resolved_symbols,
        pre_minify_references,
        helper_ref_nodes,
        helper_scope_map,
        unresolved_reference_nodes,
        explicit_global_reference_nodes,
        actual_class_self_symbols,
        resolved_class_self_symbols,
        null,
    );
}

pub fn checkPostMinifyWithNativeOwners(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    actual_symbol_ids: []const ?u32,
    resolved_symbol_ids: []const ?u32,
    actual_symbols: []const Symbol,
    resolved_symbols: []const Symbol,
    pre_minify_references: []const Reference,
    helper_ref_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_reference_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_reference_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    actual_class_self_symbols: *const std.AutoHashMapUnmanaged(u32, u32),
    resolved_class_self_symbols: *const std.AutoHashMapUnmanaged(u32, u32),
    actual_native_owners: PostMinifyNativeOwners,
    resolved_native_owners: PostMinifyNativeOwners,
) !PostMinifyReport {
    return checkPostMinifyImpl(
        allocator,
        ast,
        root,
        actual_symbol_ids,
        resolved_symbol_ids,
        actual_symbols,
        resolved_symbols,
        pre_minify_references,
        helper_ref_nodes,
        helper_scope_map,
        unresolved_reference_nodes,
        explicit_global_reference_nodes,
        actual_class_self_symbols,
        resolved_class_self_symbols,
        .{ .actual = actual_native_owners, .resolved = resolved_native_owners },
    );
}

fn checkPostMinifyImpl(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    actual_symbol_ids: []const ?u32,
    resolved_symbol_ids: []const ?u32,
    actual_symbols: []const Symbol,
    resolved_symbols: []const Symbol,
    pre_minify_references: []const Reference,
    helper_ref_nodes: []const u32,
    helper_scope_map: *const std.StringHashMapUnmanaged(usize),
    unresolved_reference_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_reference_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    actual_class_self_symbols: *const std.AutoHashMapUnmanaged(u32, u32),
    resolved_class_self_symbols: *const std.AutoHashMapUnmanaged(u32, u32),
    native_owners: ?PostMinifyNativeOwnerPair,
) !PostMinifyReport {
    const reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, ast, root);
    defer allocator.free(reachable);
    const reference_nodes = try reference_walk.collectIdentifierReferences(allocator, ast, root);
    defer allocator.free(reference_nodes);
    var reachable_set: NodeSet = .empty;
    defer reachable_set.deinit(allocator);
    for (reachable) |raw| try reachable_set.put(allocator, raw, {});
    var declaration_nodes = try collectDeclarationNodes(allocator, ast, &reachable_set);
    defer declaration_nodes.deinit(allocator);

    // One source/transform SymbolId can correspond to one or more surviving
    // output bindings after lowering. Keep the full relation so cloned scopes
    // remain valid while still rejecting a reference that resolves elsewhere.
    var binding_pairs: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer binding_pairs.deinit(allocator);
    var bound_actual_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer bound_actual_ids.deinit(allocator);
    var helper_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer helper_nodes.deinit(allocator);
    for (helper_ref_nodes) |raw| try helper_nodes.put(allocator, raw, {});
    var pre_reference_ids: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer pre_reference_ids.deinit(allocator);
    for (pre_minify_references) |reference| {
        if (!reference.node_index.isNone()) try pre_reference_ids.put(allocator, @backingInt(reference.node_index), @backingInt(reference.symbol_id));
    }
    var report: PostMinifyReport = .{};

    for (reachable) |raw| {
        if (raw >= ast.nodes.items.len) continue;
        if (ast.nodes.items[raw].tag != .binding_identifier and !declaration_nodes.contains(raw)) continue;
        report.bindings_checked += 1;
        const actual = if (raw < actual_symbol_ids.len) actual_symbol_ids[raw] else null;
        const resolved = if (raw < resolved_symbol_ids.len) resolved_symbol_ids[raw] else null;
        if (actual == null or resolved == null) {
            report.missing_binding_id += 1;
            continue;
        }
        if (actual.? >= actual_symbols.len or resolved.? >= resolved_symbols.len) {
            report.invalid_binding_id += 1;
            continue;
        }
        try bound_actual_ids.put(allocator, actual.?, {});
        try binding_pairs.put(allocator, (@as(u64, actual.?) << 32) | resolved.?, {});
    }

    // Named classes have a separate inner self-binding used by references in
    // the class body. It is attached to the class owner, not an AST binding node.
    for (reachable) |owner| {
        if (owner >= ast.nodes.items.len) continue;
        const owner_node = ast.nodes.items[owner];
        switch (owner_node.tag) {
            .class_declaration, .class_expression => {},
            else => continue,
        }
        const has_name = ast.hasExtra(owner_node.data.extra, ast_mod.ClassExtra.name) and
            !(@as(NodeIndex, @fromBackingInt(@intCast(ast.extra_data.items[owner_node.data.extra + ast_mod.ClassExtra.name])))).isNone();
        const owner_key = spanKey(owner_node.span);
        var actual: ?u32 = null;
        var actual_it = actual_class_self_symbols.iterator();
        while (actual_it.next()) |entry| {
            if (entry.key_ptr.* >= ast.nodes.items.len) continue;
            const actual_owner = ast.nodes.items[entry.key_ptr.*];
            if (actual_owner.tag != .class_declaration and actual_owner.tag != .class_expression) continue;
            if (spanKey(actual_owner.span) != owner_key) continue;
            actual = entry.value_ptr.*;
            break;
        }
        const resolved = resolved_class_self_symbols.get(owner);
        if ((actual != null and actual.? >= actual_symbols.len) or
            (resolved != null and resolved.? >= resolved_symbols.len))
        {
            report.invalid_binding_id += 1;
            continue;
        }
        if (actual == null or resolved == null) {
            // Named classes have an inner immutable self-binding even though
            // the class name AST node represents the declaration binding.
            // Without both owner maps, the generic span/name matcher below
            // can pair that inner binding with the outer declaration and hide
            // a reference that resolves to the wrong one.
            // Some transforms deliberately move the class-self identity to a
            // concrete wrapper binding and make the emitted class anonymous.
            // Accept that only when the AST binding pass above already proved
            // an exact actual-to-resolved pair; span/name fallback is not proof.
            const relocated_to_output_binding = if (actual) |actual_id|
                bound_actual_ids.contains(actual_id)
            else
                false;
            if (!relocated_to_output_binding and (has_name or actual != null or resolved != null))
                report.missing_binding_id += 1;
            continue;
        }
        const actual_id = actual.?;
        if (actual_id >= actual_symbols.len or resolved.? >= resolved_symbols.len) {
            report.invalid_binding_id += 1;
            continue;
        }
        report.bindings_checked += 1;
        try bound_actual_ids.put(allocator, actual_id, {});
        try binding_pairs.put(allocator, (@as(u64, actual_id) << 32) | resolved.?, {});
    }

    if (native_owners) |owners| {
        var actual_native = try collectPostMinifyNativeBindings(allocator, ast, reachable, actual_symbol_ids, actual_symbols, owners.actual);
        defer actual_native.deinit(allocator);
        var resolved_native = try collectPostMinifyNativeBindings(allocator, ast, reachable, resolved_symbol_ids, resolved_symbols, owners.resolved);
        defer resolved_native.deinit(allocator);
        var native = actual_native.iterator();
        while (native.next()) |entry| {
            const resolved = resolved_native.get(entry.key_ptr.*) orelse continue;
            const actual = entry.value_ptr.*;
            // A source var may share native arguments storage. Its real AST
            // declaration pair already owns the binding and takes precedence.
            if (bound_actual_ids.contains(actual)) continue;
            report.bindings_checked += 1;
            try bound_actual_ids.put(allocator, actual, {});
            try binding_pairs.put(allocator, (@as(u64, actual) << 32) | resolved, {});
        }
    }

    // Namespace and enum emitters synthesize an IIFE parameter in codegen;
    // its semantic SymbolId has no binding node in the transformed AST.
    for (actual_symbols, 0..) |actual_symbol, actual_raw| {
        const kind = actual_symbol.synthetic_kind orelse continue;
        if (kind != .namespace_iife_parameter and kind != .enum_iife_parameter) continue;
        if (actual_raw > std.math.maxInt(u32)) continue;
        for (resolved_symbols, 0..) |resolved_symbol, resolved_raw| {
            if (resolved_raw > std.math.maxInt(u32) or resolved_symbol.synthetic_kind != kind) continue;
            if (actual_symbol.declaration_span.start != resolved_symbol.declaration_span.start or
                actual_symbol.declaration_span.end != resolved_symbol.declaration_span.end or
                !std.mem.eql(u8, actual_symbol.synthetic_name, resolved_symbol.synthetic_name)) continue;
            const actual_id: u32 = @intCast(actual_raw);
            const resolved_id: u32 = @intCast(resolved_raw);
            try bound_actual_ids.put(allocator, actual_id, {});
            try binding_pairs.put(allocator, (@as(u64, actual_id) << 32) | resolved_id, {});
            break;
        }
    }

    // Some TypeScript namespace exports and transformed declarations have a
    // semantic declaration row but no identifier binding node in the output
    // AST. Match those rows by their declaration span, kind, and effective
    // name. This does not rescue erased aliases: the fresh analysis has no row
    // at the removed declaration span.
    for (actual_symbols, 0..) |actual_symbol, actual_raw| {
        if (actual_raw > std.math.maxInt(u32) or bound_actual_ids.contains(@intCast(actual_raw))) continue;
        if (actual_symbol.synthetic_kind == .implicit_arguments) continue;
        const actual_name = if (actual_symbol.synthetic_name.len > 0)
            actual_symbol.synthetic_name
        else
            ast.getText(actual_symbol.name);
        const actual_id: u32 = @intCast(actual_raw);
        for (resolved_symbols, 0..) |resolved_symbol, resolved_raw| {
            if (resolved_raw > std.math.maxInt(u32) or actual_symbol.kind != resolved_symbol.kind or
                actual_symbol.synthetic_kind != resolved_symbol.synthetic_kind or
                actual_symbol.declaration_span.start != resolved_symbol.declaration_span.start or
                actual_symbol.declaration_span.end != resolved_symbol.declaration_span.end) continue;
            const resolved_name = if (resolved_symbol.synthetic_name.len > 0)
                resolved_symbol.synthetic_name
            else
                ast.getText(resolved_symbol.name);
            if (!Scanner.identifierNamesEqual(actual_name, resolved_name)) continue;
            const resolved_id: u32 = @intCast(resolved_raw);
            try bound_actual_ids.put(allocator, actual_id, {});
            try binding_pairs.put(allocator, (@as(u64, actual_id) << 32) | resolved_id, {});
        }
    }

    // Reachable identifier-shaped nodes are not all runtime references: after
    // ES5 shorthand lowering, the copied static property key still carries
    // source SymbolId lineage, but fresh semantic analysis correctly ignores
    // that key position. Use the shared edge-aware reference walk so the audit
    // compares only actual references.
    for (reference_nodes) |reference_node| {
        const raw = @backingInt(reference_node);
        if (raw >= ast.nodes.items.len) continue;
        if (ast.nodes.items[raw].tag == .binding_identifier or declaration_nodes.contains(raw)) continue;
        report.references_checked += 1;
        const actual = if (raw < actual_symbol_ids.len) actual_symbol_ids[raw] else null;
        const resolved = if (raw < resolved_symbol_ids.len) resolved_symbol_ids[raw] else null;
        const name = ast.getText(ast.nodes.items[raw].data.string_ref);
        if ((actual != null and actual.? >= actual_symbols.len) or
            (resolved != null and resolved.? >= resolved_symbols.len))
        {
            report.invalid_reference_id += 1;
            continue;
        }
        const expected_helper = helper_scope_map.get(name);
        if (expected_helper != null and expected_helper.? >= actual_symbols.len) {
            report.invalid_reference_id += 1;
            continue;
        }
        const mapped_helper = actual != null and expected_helper != null and
            actual.? == @as(u32, @intCast(expected_helper.?));
        if (helper_nodes.contains(raw) or mapped_helper) {
            report.helper_references += 1;
            if (actual == null or expected_helper == null) {
                report.missing_reference_id += 1;
            } else {
                const helper_id: u32 = @intCast(expected_helper.?);
                if (actual.? != helper_id) report.wrong_reference_target += 1;

                // A generated helper reference can share its final spelling
                // with a source binding. The helper marker proves the
                // transform-side target, but only the fresh resolution tells
                // us which binding the emitted identifier actually reaches.
                // When output resolution found a lexical binding, require the
                // exact helper-to-output binding pair just like other refs;
                // otherwise a shadowing source local could make this gate
                // report clean while runtime resolves the wrong symbol.
                if (resolved) |resolved_id| {
                    const pair = (@as(u64, helper_id) << 32) | resolved_id;
                    if (!binding_pairs.contains(pair)) report.wrong_reference_target += 1;
                }
            }
            continue;
        }
        if (explicit_global_reference_nodes.contains(raw)) {
            if (actual != null or resolved != null) {
                report.shadowed_external_reference += 1;
                continue;
            }
            report.external_references += 1;
            continue;
        }
        if (actual == null and resolved == null) {
            if (unresolved_reference_nodes.contains(raw)) {
                report.external_references += 1;
            } else {
                report.unproven_external_reference += 1;
            }
            continue;
        }
        if (actual == null or resolved == null) {
            if (actual) |actual_id| {
                if (resolved == null and pre_reference_ids.get(raw) == actual_id and actual_id < actual_symbols.len) {
                    const actual_symbol = actual_symbols[actual_id];
                    const expected_name = if (actual_symbol.synthetic_name.len > 0)
                        actual_symbol.synthetic_name
                    else
                        ast.getText(actual_symbol.name);
                    const current_name = ast.getText(ast.nodes.items[raw].data.string_ref);
                    if (Scanner.identifierNamesEqual(baseName(expected_name), baseName(current_name))) {
                        report.preserved_transform_references += 1;
                        continue;
                    }
                }
            }
            report.missing_reference_id += 1;
            if (report.missing_reference_id <= 8) ast.emitDiagnostic(.raw, "zntc: post-minify-symbol-detail kind=missing-reference node={d} name={s} actual={d} resolved={d}\n", .{ raw, ast.getText(ast.nodes.items[raw].data.string_ref), actual orelse std.math.maxInt(u32), resolved orelse std.math.maxInt(u32) });
            continue;
        }
        if (!bound_actual_ids.contains(actual.?)) {
            report.dangling_reference_id += 1;
            if (report.dangling_reference_id <= 8) {
                ast.emitDiagnostic(.raw, "zntc: post-minify-symbol-detail kind=dangling-reference node={d} name={s} actual={d} resolved={d}\n", .{ raw, ast.getText(ast.nodes.items[raw].data.string_ref), actual.?, resolved.? });
            }
            continue;
        }
        const pair = (@as(u64, actual.?) << 32) | resolved.?;
        if (!binding_pairs.contains(pair)) {
            report.wrong_reference_target += 1;
            if (report.wrong_reference_target <= 8) ast.emitDiagnostic(.raw, "zntc: post-minify-symbol-detail kind=wrong-reference-target node={d} name={s} actual={d} resolved={d}\n", .{ raw, ast.getText(ast.nodes.items[raw].data.string_ref), actual.?, resolved.? });
        }
    }
    return report;
}

/// References that reach another variable when every variable has its name of the output.
/// `names` has that name for each symbol, null when it is not known.
pub fn countHiddenReferences(
    references: []const Reference,
    scopes: []const Scope,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    symbols: []const Symbol,
    names: []const ?[]const u8,
) usize {
    var hidden: usize = 0;
    for (references) |reference| {
        const target: usize = @backingInt(reference.symbol_id);
        if (reference.flags.declare or target >= symbols.len) continue;
        const name = names[target] orelse continue;
        var scope = reference.scope_id;
        search: while (!scope.isNone() and scope != symbols[target].scope_id and scope.toIndex() < scopes.len) : (scope = scopes[scope.toIndex()].parent) {
            if (scope.toIndex() >= scope_maps.len) continue;
            var found = false;
            var bindings = scope_maps[scope.toIndex()].valueIterator();
            while (bindings.next()) |binding| {
                if (binding.* == target) break :search;
                if (binding.* < names.len) if (names[binding.*]) |other| {
                    if (std.mem.eql(u8, name, other)) found = true;
                };
            }
            if (found) {
                hidden += 1;
                break;
            }
        }
    }
    return hidden;
}

test "a variable of a function hides the one outside that has the same name in the output" {
    const a = std.testing.allocator;
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .module, .is_strict = true },
        .{ .parent = @fromBackingInt(@as(u32, 0)), .kind = .function, .is_strict = true },
    };
    var symbols: [2]Symbol = undefined;
    for (&symbols, 0..) |*symbol, i| symbol.* = .{
        .name = .{ .start = 0, .end = 0 },
        .scope_id = @fromBackingInt(@as(u32, @intCast(i))),
        .origin_scope = @fromBackingInt(@as(u32, @intCast(i))),
        .kind = .variable_const,
        .declaration_span = .{ .start = 0, .end = 0 },
    };
    var maps = [_]std.StringHashMapUnmanaged(usize){ .empty, .empty };
    defer for (&maps) |*map| map.deinit(a);
    try maps[0].put(a, "outer", 0);
    try maps[1].put(a, "inner", 1);
    const references = [_]Reference{.{ .node_index = .none, .scope_id = @fromBackingInt(@as(u32, 1)), .symbol_id = @fromBackingInt(@as(u32, 0)), .flags = .{ .read = true } }};
    try std.testing.expectEqual(0, countHiddenReferences(&references, &scopes, &maps, &symbols, &.{ "e", "t" }));
    try std.testing.expectEqual(1, countHiddenReferences(&references, &scopes, &maps, &symbols, &.{ "e", "e" }));
}

const NativePostMutation = enum {
    none,
    foreign_reference,
    same_number_foreign_reference,
    missing_actual_owner,
    missing_resolved_owner,
    different_parameter_carrier,
    wrong_scope,
    wrong_scope_kind,
    wrong_kind,
    wrong_role,
    explicit_formal_engine,
    duplicate_actual_engine,
    duplicate_resolved_engine,
    wrong_iife_parameter_kind,
    duplicate_iife_parameter,
    wrong_iife_parameter_role,
};

fn checkNativePostPair(source: []const u8, typescript: bool, mutation: NativePostMutation) !void {
    return checkNativePostPairMode(source, typescript, false, mutation);
}

fn checkNativePostPairMode(source: []const u8, typescript: bool, sloppy: bool, mutation: NativePostMutation) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, source);
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(if (typescript) ".ts" else if (sloppy) ".cjs" else ".mjs");
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    const Analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    var actual = Analyzer.init(a, &parser.ast);
    actual.is_module = !sloppy;
    actual.is_ts = typescript;
    actual.enable_stmt_info = true;
    actual.collect_unresolved_reference_nodes = true;
    try actual.analyze();
    var resolved = Analyzer.init(a, &parser.ast);
    resolved.is_module = !sloppy;
    resolved.is_ts = typescript;
    resolved.collect_unresolved_reference_nodes = true;
    try resolved.analyze();
    try std.testing.expectEqual(@as(usize, 0), actual.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), resolved.errors.items.len);
    var actual_symbols: std.ArrayList(Symbol) = .empty;
    try actual_symbols.appendSlice(a, actual.symbols.items);
    const actual_ids = try a.dupe(?u32, actual.symbol_ids.items);
    const actual_scopes = try a.dupe(Scope, actual.scopes.items);
    var actual_owners = try actual.scope_owner_map.clone(a);
    var resolved_owners = try resolved.scope_owner_map.clone(a);
    // Give the independently analyzed graph a different SID numbering. Only
    // the columns consumed by this oracle are projected; owner ScopeIds stay
    // local to that graph, and no numeric equality is identity evidence.
    var resolved_symbols: std.ArrayList(Symbol) = .empty;
    for (0..resolved.symbols.items.len) |i|
        try resolved_symbols.append(a, resolved.symbols.items[resolved.symbols.items.len - 1 - i]);
    const resolved_ids = try a.dupe(?u32, resolved.symbol_ids.items);
    for (resolved_ids) |*id| if (id.*) |old| {
        id.* = @intCast(resolved.symbols.items.len - 1 - old);
    };
    var resolved_classes = try resolved.class_self_symbol_map.clone(a);
    var class_ids = resolved_classes.valueIterator();
    while (class_ids.next()) |id| id.* = @intCast(resolved.symbols.items.len - 1 - id.*);

    var selected: ?u32 = null;
    var foreign: ?u32 = null;
    for (actual_symbols.items, 0..) |symbol, sid| {
        if (symbol.synthetic_kind != .implicit_arguments) continue;
        if (selected == null) selected = @intCast(sid) else if (foreign == null) foreign = @intCast(sid);
    }
    const engine = selected orelse return error.MissingNativeEngine;
    const scope = @backingInt(actual_symbols.items[engine].scope_id);
    var engine_read: ?u32 = null;
    for (actual_ids, 0..) |id, raw| {
        if (id == engine and parser.ast.nodes.items[raw].tag == .identifier_reference) {
            engine_read = @intCast(raw);
            break;
        }
    }
    const read = engine_read orelse return error.MissingNativeEngineRead;
    var carrier: ?u32 = null;
    var owner_iter = actual_owners.iterator();
    while (owner_iter.next()) |entry| {
        if (entry.value_ptr.* == scope) carrier = entry.key_ptr.*;
    }
    const owner = carrier orelse return error.MissingNativeEngineOwner;
    switch (mutation) {
        .none => {},
        .foreign_reference => actual_ids[read] = foreign orelse return error.MissingForeignEngine,
        .same_number_foreign_reference => {
            const decoy = foreign orelse return error.MissingForeignEngine;
            const expected = resolved_ids[read].?;
            std.mem.swap(Symbol, &resolved_symbols.items[expected], &resolved_symbols.items[decoy]);
            for (resolved_ids) |*id| {
                if (id.* == expected) id.* = decoy else if (id.* == decoy) id.* = expected;
            }
            var classes = resolved_classes.valueIterator();
            while (classes.next()) |id| {
                if (id.* == expected) id.* = decoy else if (id.* == decoy) id.* = expected;
            }
            actual_ids[read] = decoy;
            try std.testing.expectEqual(actual_ids[read], resolved_ids[read]);
        },
        .missing_actual_owner => _ = actual_owners.remove(owner),
        .missing_resolved_owner => _ = resolved_owners.remove(owner),
        .different_parameter_carrier => {
            try std.testing.expectEqual(Node.Tag.formal_parameters, parser.ast.nodes.items[owner].tag);
            var body_scope: ?u32 = null;
            for (actual_scopes, 0..) |candidate, sid| {
                if (@backingInt(candidate.parent) == scope and candidate.kind == .function) {
                    body_scope = @intCast(sid);
                    break;
                }
            }
            _ = actual_owners.remove(owner);
            actual_symbols.items[engine].scope_id = @fromBackingInt(body_scope orelse return error.MissingNativeBodyScope);
        },
        .wrong_scope => actual_symbols.items[engine].scope_id = @fromBackingInt(@as(u32, 0)),
        .wrong_scope_kind => actual_scopes[scope].kind = .block,
        .wrong_kind => actual_symbols.items[engine].kind = .variable_let,
        .wrong_role => actual_symbols.items[engine].synthetic_kind = null,
        .explicit_formal_engine => {
            var formal: ?u32 = null;
            for (actual_ids, 0..) |id, raw| {
                const sid = id orelse continue;
                if (parser.ast.nodes.items[raw].tag == .binding_identifier and
                    actual_symbols.items[sid].kind == .parameter and
                    @backingInt(actual_symbols.items[sid].scope_id) == scope and sid != engine)
                {
                    formal = sid;
                    break;
                }
            }
            const forged = formal orelse return error.MissingExplicitFormal;
            actual_symbols.items[engine].synthetic_kind = null;
            actual_symbols.items[forged].synthetic_kind = .implicit_arguments;
            actual_ids[read] = forged;
        },
        .duplicate_actual_engine => try actual_symbols.append(a, actual_symbols.items[engine]),
        .duplicate_resolved_engine => try resolved_symbols.append(a, resolved_symbols.items[resolved_ids[read].?]),
        .wrong_iife_parameter_kind, .duplicate_iife_parameter, .wrong_iife_parameter_role => {
            var parameter: ?usize = null;
            for (actual_symbols.items, 0..) |symbol, sid| {
                if (@backingInt(symbol.scope_id) == scope and
                    (symbol.synthetic_kind == .namespace_iife_parameter or symbol.synthetic_kind == .enum_iife_parameter)) parameter = sid;
            }
            const sid = parameter orelse return error.MissingIifeParameter;
            switch (mutation) {
                .wrong_iife_parameter_kind => actual_symbols.items[sid].kind = .variable_var,
                .duplicate_iife_parameter => try actual_symbols.append(a, actual_symbols.items[sid]),
                .wrong_iife_parameter_role => actual_symbols.items[sid].synthetic_kind = .bundler_runtime_helper,
                else => unreachable,
            }
        },
    }
    const report = try checkPostMinifyWithNativeOwners(
        a,
        &parser.ast,
        root,
        actual_ids,
        resolved_ids,
        actual_symbols.items,
        resolved_symbols.items,
        actual.references.items,
        &.{},
        &actual.helper_scope_map,
        &resolved.unresolved_reference_nodes,
        &std.AutoHashMapUnmanaged(u32, void).empty,
        &actual.class_self_symbol_map,
        &resolved_classes,
        .{ .scopes = actual_scopes, .scope_owner_map = &actual_owners },
        .{ .scopes = resolved.scopes.items, .scope_owner_map = &resolved_owners },
    );
    if (mutation == .none) {
        try std.testing.expect(report.isClean());
        const conservative = try checkPostMinify(
            a,
            &parser.ast,
            root,
            actual_ids,
            resolved_ids,
            actual_symbols.items,
            resolved_symbols.items,
            actual.references.items,
            &.{},
            &actual.helper_scope_map,
            &resolved.unresolved_reference_nodes,
            &std.AutoHashMapUnmanaged(u32, void).empty,
            &actual.class_self_symbol_map,
            &resolved_classes,
        );
        if (actual_symbols.items[engine].kind == .variable_var) {
            try std.testing.expect(conservative.isClean());
            try std.testing.expectEqual(conservative.bindings_checked, report.bindings_checked);
        } else try std.testing.expect(conservative.dangling_reference_id > 0);
    } else {
        try std.testing.expect(!report.isClean());
        if (mutation == .foreign_reference or mutation == .same_number_foreign_reference or mutation == .explicit_formal_engine)
            try std.testing.expect(report.wrong_reference_target > 0);
    }
}

test "post-minify native arguments pairs ten current AST owner forms with independently numbered SIDs" {
    const sources = [_]struct { source: []const u8, ts: bool = false }{
        .{ .source = "function read(value){return arguments[0]}" },
        .{ .source = "function read(value=1){return arguments[0]}" },
        .{ .source = "function read(...values){return arguments.length+values.length}" },
        .{ .source = "function read({value}){return arguments[0]+value}" },
        .{ .source = "const object={read(value=1){return arguments[0]}}" },
        .{ .source = "class Read{read(value=1){return arguments[0]}}" },
        .{ .source = "function read(value){return(()=>arguments[0])()}" },
        .{ .source = "async function* read(value=1){yield arguments[0]}" },
        .{ .source = "namespace N{export const value=arguments.length}", .ts = true },
        .{ .source = "enum E{A=arguments.length}", .ts = true },
    };
    for (sources) |source| try checkNativePostPair(source.source, source.ts, .none);
}

test "post-minify native arguments rejects foreign owners numeric decoys and forged engine roles" {
    for (std.meta.tags(NativePostMutation)) |mutation| {
        if (mutation == .none) continue;
        const iife = mutation == .wrong_iife_parameter_kind or mutation == .duplicate_iife_parameter or mutation == .wrong_iife_parameter_role;
        try checkNativePostPair(if (iife)
            "namespace N{export const value=arguments.length}"
        else
            "function left(value=1){return arguments[0]}function right(value=2){return arguments[0]}", iife, mutation);
    }
}

test "post-minify native arguments source var keeps its existing AST binding authority" {
    // A source var called arguments is valid in this sloppy CJS function;
    // strict ESM rejects that source binding before this oracle can run.
    try checkNativePostPairMode("function read(value){var arguments;return arguments[0]}", false, true, .none);
}

/// Diagnostic inventory of emitted identifiers. An unbound generated read may
/// be a new global, so only bindings are definite missing-symbol findings.
/// This never infers or assigns a SymbolId from identifier text.
pub const StrictStatus = enum {
    bound,
    external,
    missing_binding,
    unclassified,
    invalid_id,
    name_mismatch,
    missing_reference,
    identity_mismatch,
    invalid_scope,
    scope_unknown,
    scope_ambiguous,
    scope_mismatch,
    invisible_reference,
    duplicate_reference,
};

const strict_status_count = @typeInfo(StrictStatus).@"enum".field_names.len;

const StrictStatusPolicy = enum {
    accepted_bound,
    accepted_external,
    binding_scope_delegated,
    must_be_zero,
};

fn hasStrictScopeEvidence(scope_id: ?u32) bool {
    const raw = scope_id orelse return false;
    return raw != @backingInt(ScopeId.none);
}

fn strictFindingIsBinding(finding: StrictFinding) bool {
    // Output declaration discovery can prove a binding even when lowering has
    // changed the node's parser tag to an identifier reference.
    return finding.is_binding or finding.tag == .binding_identifier;
}

/// Accepted finding statuses are only useful as a gate when their detail row
/// still carries the identity evidence that justified the classification.
/// The exact graph report checks range and lexical ownership; this check keeps
/// missing or contradictory SymbolId/ScopeId fields from being hidden behind
/// a `.bound`, `.external`, or delegated binding-scope status.
fn strictFindingEvidenceIsConsistent(finding: StrictFinding) bool {
    const is_binding = strictFindingIsBinding(finding);
    switch (finding.status) {
        .bound => {
            const symbol_id = finding.symbol_id orelse return false;
            if (!hasStrictScopeEvidence(finding.expected_scope_id) or
                !hasStrictScopeEvidence(finding.symbol_scope_id)) return false;
            if (is_binding) {
                return hasStrictScopeEvidence(finding.symbol_origin_scope_id) and
                    finding.binding_required_scope_id == finding.symbol_scope_id and
                    finding.reference_symbol_id == null and finding.reference_scope_id == null;
            }
            const reference_symbol_id = finding.reference_symbol_id orelse return false;
            return reference_symbol_id == symbol_id and
                finding.binding_required_scope_id == null and
                hasStrictScopeEvidence(finding.reference_scope_id) and
                finding.reference_scope_id == finding.expected_scope_id;
        },
        .external => return !is_binding and
            finding.symbol_id == null and
            finding.reference_symbol_id == null and
            finding.binding_required_scope_id == null and
            finding.symbol_scope_id == null and
            finding.symbol_origin_scope_id == null and
            finding.reference_scope_id == null,
        .scope_mismatch => {
            if (is_binding) {
                // Delegation only covers a real trace/storage-scope disagreement.
                return finding.symbol_id != null and
                    hasStrictScopeEvidence(finding.expected_scope_id) and
                    hasStrictScopeEvidence(finding.binding_required_scope_id) and
                    hasStrictScopeEvidence(finding.symbol_scope_id) and
                    hasStrictScopeEvidence(finding.symbol_origin_scope_id) and
                    finding.binding_required_scope_id != finding.symbol_scope_id and
                    finding.reference_symbol_id == null and finding.reference_scope_id == null;
            }
            const symbol_id = finding.symbol_id orelse return false;
            const reference_symbol_id = finding.reference_symbol_id orelse return false;
            if (reference_symbol_id != symbol_id or finding.binding_required_scope_id != null or
                !hasStrictScopeEvidence(finding.expected_scope_id) or
                !hasStrictScopeEvidence(finding.symbol_scope_id) or
                !hasStrictScopeEvidence(finding.reference_scope_id)) return false;
            return finding.reference_scope_id != finding.expected_scope_id;
        },
        else => return true,
    }
}

fn strictStatusPolicy(status: StrictStatus) StrictStatusPolicy {
    return switch (status) {
        .bound => .accepted_bound,
        .external => .accepted_external,
        .scope_mismatch => .binding_scope_delegated,
        .missing_binding,
        .unclassified,
        .invalid_id,
        .name_mismatch,
        .missing_reference,
        .identity_mismatch,
        .invalid_scope,
        .scope_unknown,
        .scope_ambiguous,
        .invisible_reference,
        .duplicate_reference,
        => .must_be_zero,
    };
}

pub const StrictFinding = struct {
    node: u32,
    name: []const u8,
    tag: Node.Tag,
    status: StrictStatus,
    marked_synthetic: bool,
    is_binding: bool = false,
    symbol_id: ?u32 = null,
    reference_symbol_id: ?u32 = null,
    expected_scope_id: ?u32 = null,
    binding_required_scope_id: ?u32 = null,
    symbol_scope_id: ?u32 = null,
    symbol_origin_scope_id: ?u32 = null,
    reference_scope_id: ?u32 = null,
};
/// Node-index provenance used to prove that a generated unbound reference is
/// intentionally external. A name-only unresolved-global set is not enough:
/// another generated identifier with the same spelling may need a SymbolId.
pub const StrictExternalEvidence = struct {
    unresolved_reference_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    explicit_global_reference_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    reference_origin_map: *const std.AutoHashMapUnmanaged(u32, u32),
    output_external_origins: ?*const @import("../semantic/node_scope_provenance.zig").Map = null,
};

pub const OrphanSyntheticSymbol = struct {
    symbol_id: u32,
    name: []const u8,
    kind: SymbolKind,
    scope_id: ScopeId,
};
pub const StrictReport = struct {
    counts: [strict_status_count]usize = @splat(0),
    marked_synthetic: usize = 0,
    orphan_symbols: usize = 0,
    cyclic_ast_edges: usize = 0,
    findings: std.ArrayList(StrictFinding) = .empty,
    /// Accepted findings that are only counted, after their evidence was looked at.
    unlisted: [strict_status_count]usize = @splat(0),
    unlisted_synthetic: usize = 0,
    orphan_symbol_findings: std.ArrayList(OrphanSyntheticSymbol) = .empty,

    pub fn statusCount() usize {
        return strict_status_count;
    }

    /// Pin the enum-backed counter schema independently of the hand-written
    /// diagnostic line. Adding or renaming a status must update the fixture
    /// gate instead of silently leaving the new counter unreported.
    pub fn statusSchemaFingerprint() u64 {
        var hash: u64 = 0xcbf29ce484222325;
        feedSchemaFingerprint(&hash, "zntc.StrictStatus/v2\x00");
        inline for (std.meta.tags(StrictStatus)) |status| {
            feedSchemaFingerprint(&hash, @tagName(status));
            feedSchemaFingerprint(&hash, "\x00");
            feedSchemaFingerprint(&hash, @tagName(strictStatusPolicy(status)));
            feedSchemaFingerprint(&hash, "\n");
        }
        return hash;
    }

    pub fn deinit(self: *StrictReport, allocator: std.mem.Allocator) void {
        self.findings.deinit(allocator);
        self.orphan_symbol_findings.deinit(allocator);
    }

    /// Keep aggregate counters and emitted diagnostic details tied together.
    /// The checker updates both while walking the AST; a drift here would let
    /// a zeroed counter hide a failing finding (or hide a dropped finding).
    pub fn isConsistent(self: *const StrictReport) bool {
        for (self.unlisted, 0..) |count, status| {
            switch (strictStatusPolicy(@fromBackingInt(@intCast(status)))) {
                .accepted_bound, .accepted_external => {},
                .binding_scope_delegated, .must_be_zero => if (count != 0) return false,
            }
        }
        var observed_counts = self.unlisted;
        var observed_marked_synthetic = self.unlisted_synthetic;
        for (self.findings.items) |finding| {
            if (!strictFindingEvidenceIsConsistent(finding)) return false;
            observed_counts[@backingInt(finding.status)] += 1;
            if (finding.marked_synthetic) observed_marked_synthetic += 1;
        }
        for (observed_counts, self.counts) |observed, reported| {
            if (observed != reported) return false;
        }
        return self.cyclic_ast_edges == 0 and
            observed_marked_synthetic == self.marked_synthetic and
            self.orphan_symbols == self.orphan_symbol_findings.items.len;
    }

    /// True only when every generated runtime identifier has exact SymbolId
    /// and ScopeId evidence, or exact node-index evidence that an unbound
    /// reference remains external.
    pub fn hasCompleteExactCoverage(self: *const StrictReport) bool {
        if (!self.isConsistent()) return false;
        if (self.orphan_symbols != 0) return false;
        for (self.counts, 0..) |count, status| {
            switch (strictStatusPolicy(@fromBackingInt(@intCast(status)))) {
                .accepted_bound, .accepted_external => {},
                .binding_scope_delegated, .must_be_zero => if (count != 0) return false,
            }
        }
        return true;
    }

    /// Identity completeness is gated separately from raw emitted-scope traces.
    /// Lowering can make a binding's raw AST trace disagree with its semantic
    /// scope; ExactReport owns those transform-aware binding ScopeId
    /// invariants. A reference scope mismatch has no such exception: it means
    /// the reference was recorded under a different output owner and fails
    /// closed. Unknown/new statuses still fail closed.
    pub fn hasCompleteSymbolIdentity(self: *const StrictReport) bool {
        if (!self.isConsistent()) return false;
        if (self.orphan_symbols != 0) return false;
        for (self.findings.items) |finding| {
            if (finding.status == .scope_mismatch and !strictFindingIsBinding(finding)) return false;
        }
        for (self.counts, 0..) |count, status| {
            switch (strictStatusPolicy(@fromBackingInt(@intCast(status)))) {
                .accepted_bound, .accepted_external, .binding_scope_delegated => {},
                .must_be_zero => if (count != 0) return false,
            }
        }
        return true;
    }
};

const StrictCtx = struct {
    allocator: std.mem.Allocator,
    ast: *const Ast,
    parser_node_count: u32,
    include_source_identifiers: bool = false,
    output_binding_nodes: ?*const NodeSet = null,
    output_names: ?*const std.AutoHashMapUnmanaged(u32, []const u8) = null,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    node_scopes: *const ScopeTraces,
    structure: ?*const OutputStructure,
    parent_traces: *const ParentTraces,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    frame_bindings: *const FrameBindings,
    references: *const ast_walk.NodeMap(ReferenceEvidence),
    synthetic: ?*const std.AutoHashMapUnmanaged(u32, void),
    external_evidence: ?StrictExternalEvidence,
    reachable_binding_symbols: *std.DynamicBitSetUnmanaged,
    report: *StrictReport,
    seen: NodeSet = .empty,
    /// The gate before publication only asks about findings that need another proof.
    list_accepted: bool = true,
    oom: bool = false,

    fn traceAt(self: *const StrictCtx, raw: u32) ?ScopeTrace {
        const shape = self.structure orelse return self.node_scopes.get(raw);
        return shape.traceAt(raw, self.scope_owner_map, self.scopes);
    }

    fn add(self: *StrictCtx, idx: NodeIndex, node: Node) void {
        const raw = @backingInt(idx);
        if ((!self.include_source_identifiers and raw < self.parser_node_count) or self.seen.contains(raw)) return;
        self.seen.put(self.allocator, raw, {}) catch {
            self.oom = true;
            return;
        };
        const name = self.ast.getText(node.data.string_ref);
        const sid = if (raw < self.symbol_ids.len) self.symbol_ids[raw] else null;
        const marked = if (self.synthetic) |set| set.contains(raw) else false;
        const trace = self.traceAt(raw);
        const reference = self.references.get(raw);
        const is_binding = node.tag == .binding_identifier or if (self.output_binding_nodes) |bindings| bindings.contains(raw) else false;
        const status = self.classify(raw, name, sid, trace, reference, is_binding);
        self.report.counts[@backingInt(status)] += 1;
        if (marked) self.report.marked_synthetic += 1;
        const finding: StrictFinding = .{
            .node = raw,
            .name = name,
            .tag = node.tag,
            .status = status,
            .marked_synthetic = marked,
            .is_binding = is_binding,
            .symbol_id = sid,
            .reference_symbol_id = if (reference) |e| @backingInt(e.symbol_id) else null,
            .expected_scope_id = if (trace) |s| s.scope_id else null,
            .binding_required_scope_id = if (is_binding) self.bindingRequiredScope(sid, trace) else null,
            .symbol_scope_id = if (sid) |id| if (id < self.symbols.len) @backingInt(self.symbols[id].scope_id) else null else null,
            .symbol_origin_scope_id = if (sid) |id| if (id < self.symbols.len) @backingInt(self.symbols[id].origin_scope) else null else null,
            .reference_scope_id = if (reference) |e| @backingInt(e.scope_id) else null,
        };
        if (!self.list_accepted and (status == .bound or status == .external) and strictFindingEvidenceIsConsistent(finding)) {
            self.report.unlisted[@backingInt(status)] += 1;
            if (marked) self.report.unlisted_synthetic += 1;
            return;
        }
        self.report.findings.append(self.allocator, finding) catch {
            self.oom = true;
        };
    }

    /// Return the output storage scope that binding classification compares
    /// against the Symbol's ScopeId. This can differ from the raw AST trace
    /// for generated `_using` vars, which are stored in the nearest var scope.
    fn bindingRequiredScope(self: *const StrictCtx, sid: ?u32, trace: ?ScopeTrace) ?u32 {
        const id = sid orelse return null;
        if (id >= self.symbols.len) return null;
        const expected = trace orelse return null;
        if (!expected.valid or expected.ambiguous) return null;
        const lexical_scope = expected.scope_id orelse return null;
        if (!validScope(@fromBackingInt(@intCast(lexical_scope)), self.scopes)) return null;
        const symbol = self.symbols[id];
        const is_output_var = symbol.kind == .variable_var or
            (symbol.kind == .variable_const and std.mem.startsWith(u8, symbol.synthetic_name, "_using"));
        return if (is_output_var)
            nearestVarScope(lexical_scope, self.scopes)
        else
            lexical_scope;
    }

    fn classify(
        self: *const StrictCtx,
        raw: u32,
        name: []const u8,
        sid: ?u32,
        trace: ?ScopeTrace,
        reference: ?ReferenceEvidence,
        is_binding: bool,
    ) StrictStatus {
        const id = sid orelse {
            if (is_binding) return .missing_binding;
            if (self.external_evidence) |evidence| {
                if (evidence.output_external_origins) |origins| if (origins.get(@fromBackingInt(raw))) |entry| if (entry.external_import != null or entry.source_external != null) return .external;
                if (hasExactExternalEvidence(
                    self.ast,
                    raw,
                    self.parser_node_count,
                    evidence.unresolved_reference_nodes,
                    evidence.explicit_global_reference_nodes,
                    evidence.reference_origin_map,
                )) return .external;
            }
            // No exact source/global provenance: spelling alone cannot prove
            // that this generated reference intentionally denotes a global.
            return .unclassified;
        };
        if (id >= self.symbols.len) return .invalid_id;
        const symbol = self.symbols[id];
        const output_override = if (self.output_names) |names| names.get(id) else null;
        const symbol_name = if (self.include_source_identifiers)
            exactSymbolName(self.ast, &symbol)
        else if (symbol.synthetic_name.len > 0)
            symbol.synthetic_name
        else
            self.ast.getText(symbol.name);
        if (self.include_source_identifiers) {
            // Escaped and plain spellings denote one name wherever they are stored:
            // `\u0042ox` and `Box` bind and resolve identically in the output.
            const matches = Scanner.identifierNamesEqual(name, symbol_name) or
                if (output_override) |alias| Scanner.identifierNamesEqual(name, alias) else false;
            if (!matches) return .name_mismatch;
        } else if (!std.mem.eql(u8, baseName(name), baseName(symbol_name))) return .name_mismatch;

        if (is_binding) {
            if (!validScope(symbol.scope_id, self.scopes) or !validScope(symbol.origin_scope, self.scopes)) return .invalid_scope;
            const expected = trace orelse return .scope_unknown;
            if (expected.ambiguous) return .scope_ambiguous;
            // The shared structure only admits a single parent for each node.
            if (self.structure == null) {
                if (self.parent_traces.get(raw)) |parents| {
                    if (parents.ambiguous) return .scope_ambiguous;
                }
            }
            if (!expected.valid) return .invalid_scope;
            const lexical_scope = expected.scope_id orelse return .scope_unknown;
            if (!validScope(@fromBackingInt(@intCast(lexical_scope)), self.scopes)) return .invalid_scope;
            // Lowered output bindings can use a derived storage scope. Keep
            // that scope explicit in the finding instead of treating the raw
            // AST trace as the classifier's comparison target.
            const declaration_scope = self.bindingRequiredScope(sid, trace) orelse return .invalid_scope;
            if (@backingInt(symbol.scope_id) != declaration_scope) return .scope_mismatch;
            // scope_id is the binding's current output storage scope.
            // origin_scope is source provenance and may name a detached
            // source scope after lowering moves the binding into generated
            // output. It must remain valid, but is not the output AST scope.
            return .bound;
        }

        const evidence = reference orelse return .missing_reference;
        if (evidence.count != 1) return .duplicate_reference;
        if (@backingInt(evidence.symbol_id) != id) return .identity_mismatch;
        if (!validScope(evidence.scope_id, self.scopes) or !validScope(symbol.scope_id, self.scopes)) return .invalid_scope;
        const expected = trace orelse return .scope_unknown;
        if (expected.ambiguous) return .scope_ambiguous;
        if (!expected.valid) return .invalid_scope;
        const expected_scope = expected.scope_id orelse return .scope_unknown;
        if (@backingInt(evidence.scope_id) != expected_scope) return .scope_mismatch;
        if (!visibleFrom(symbol.scope_id, evidence.scope_id, self.scopes)) return .invisible_reference;
        if (symbol.synthetic_kind == .implicit_arguments) {
            const native_owner = (if (self.structure) |shape|
                nativeArgumentsOwnerScope(self.ast, raw, self.scope_owner_map, &shape.parent_by_node, self.frame_bindings)
            else
                nativeArgumentsOwnerScope(self.ast, raw, self.scope_owner_map, self.parent_traces, self.frame_bindings)) orelse return .scope_unknown;
            if (native_owner != @backingInt(symbol.scope_id)) return .invisible_reference;
        }
        return .bound;
    }
};

pub const ScopeTrace = struct {
    scope_id: ?u32 = null,
    valid: bool = true,
    ambiguous: bool = false,
};

pub const ParentTrace = struct {
    parent: u32,
    ambiguous: bool = false,
};

pub const ScopeTraces = ast_walk.NodeMap(ScopeTrace);
pub const ParentTraces = ast_walk.NodeMap(ParentTrace);

// Strict classification reads only these two fields of the first reference.
const ReferenceEvidence = struct {
    symbol_id: SymbolId,
    scope_id: ScopeId,
    count: u8 = 1,
};

const ParentVisit = struct {
    node: NodeIndex,
    parent: ?u32 = null,
};

/// A static pattern key is a property protocol name, not another
/// binding parent. Parser shorthand defaults may share that leaf with
/// the assignment-pattern target. Computed keys remain evaluated edges.
fn hasStaticPatternKey(ast: *const Ast, node: Node) bool {
    return node.tag == .binding_property and
        !node.data.binary.left.isNone() and @backingInt(node.data.binary.left) < ast.nodes.items.len and
        ast.getNode(node.data.binary.left).tag != .computed_property_key;
}

pub fn collectParentTraces(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
) std.mem.Allocator.Error!ParentTraces {
    var traces: ParentTraces = .empty;
    errdefer traces.deinit(allocator);
    try traces.ensureNodes(allocator, ast.nodes.items.len);
    var visited: NodeSet = .empty;
    defer visited.deinit(allocator);
    try visited.ensureNodes(allocator, ast.nodes.items.len);
    var stack: std.ArrayList(ParentVisit) = .empty;
    defer stack.deinit(allocator);
    var children: std.ArrayList(NodeIndex) = .empty;
    defer children.deinit(allocator);
    try stack.append(allocator, .{ .node = root });
    while (stack.pop()) |parent_visit| {
        if (parent_visit.node.isNone() or @as(usize, @backingInt(parent_visit.node)) >= ast.nodes.items.len) continue;
        const raw = @backingInt(parent_visit.node);
        if (parent_visit.parent) |parent| {
            const gop = try traces.getOrPut(allocator, raw);
            if (gop.found_existing) {
                if (gop.value_ptr.parent != parent) gop.value_ptr.ambiguous = true;
            } else {
                gop.value_ptr.* = .{ .parent = parent };
            }
        }
        const visited_result = try visited.getOrPut(allocator, raw);
        if (visited_result.found_existing) continue;
        const parent = ast.getNode(parent_visit.node);
        if (hasStaticPatternKey(ast, parent)) {
            children.clearRetainingCapacity();
            const value = if (parent.data.binary.right.isNone()) parent.data.binary.left else parent.data.binary.right;
            if (!value.isNone()) try children.append(allocator, value);
        } else try ast_walk.collectChildrenInto(ast, parent, &children, allocator);
        for (children.items) |child| try stack.append(allocator, .{ .node = child, .parent = raw });
    }
    return traces;
}

pub const ScopePath = struct {
    scope_id: ?u32 = null,
    valid: bool = true,

    /// The scope inside of a node that has a scope of its own.
    pub fn entering(owner_scope: u32, scopes: []const Scope) ScopePath {
        if (@as(usize, owner_scope) >= scopes.len) return .{ .valid = false };
        return .{ .scope_id = owner_scope };
    }
};

/// The scope that the root of a program is in.
pub fn outermostScope(scopes: []const Scope) ScopePath {
    var root_scope: ?u32 = null;
    for (scopes, 0..) |scope, index| {
        if (!scope.parent.isNone()) continue;
        if (root_scope != null) return .{ .valid = false };
        root_scope = @intCast(index);
    }
    return if (root_scope) |scope| .{ .scope_id = scope } else .{ .valid = false };
}

/// The scope of `child` in `raw`, which stands in the scope `incoming` and has `effective` inside.
pub fn childScope(
    ast: *const Ast,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    raw: u32,
    child: NodeIndex,
    incoming: ScopePath,
    effective: ScopePath,
) ScopePath {
    // Some owner nodes enter their body scope after evaluating
    // selected children: switch discriminants, method keys and
    // decorators, and declaration names all belong to the enclosing
    // scope. Keep strict traces aligned with the analyzer's order.
    if (ast.nodes.items[raw].tag == .function_expression and
        ast.nodes.items[raw].data.extra < ast.extra_data.items.len and
        ast.extra_data.items[ast.nodes.items[raw].data.extra] == @backingInt(child))
    {
        if (functionExpressionNameScopeFromNameBinding(ast, scope_owner_map, scopes, symbol_ids, symbols, raw)) |name_scope|
            return .{ .scope_id = name_scope };
    }
    if (functionExpressionNameScope(ast, scope_owner_map, scopes, raw, @backingInt(child))) |name_scope|
        return .{ .scope_id = name_scope };
    return if (childSkipsScopeOwner(ast, raw, @backingInt(child))) incoming else effective;
}

const ScopeVisit = struct {
    node: NodeIndex,
    incoming: ScopePath,
};

const ScopeVisitKey = struct {
    node: u32,
    scope_id: ?u32,
    valid: bool,
};

fn validScope(scope: ScopeId, scopes: []const Scope) bool {
    return !scope.isNone() and @as(usize, scope.toIndex()) < scopes.len;
}

/// Sloppy Annex B (B.3.3): a function declared in a block is also assigned to
/// the enclosing function's var binding each time the block runs. The analyzer
/// models that as one binding — the block's scope map aliases the var-scope
/// function symbol — and output keeps that single shared identity (#5773), as
/// esbuild and SWC do. Such a block entry/declaration is not a scope mismatch.
fn isAnnexBBlockFunctionAlias(scopes: []const Scope, symbol: *const Symbol, block_scope: u32) bool {
    // A same-named `var` and its block functions are one binding as well (#5803).
    if (!(symbol.kind.isFunctionLike() or symbol.kind == .variable_var)) return false;
    if (!validScope(symbol.scope_id, scopes) or block_scope >= scopes.len) return false;
    if (!scopes[symbol.scope_id.toIndex()].kind.isVarScope()) return false;
    const block = scopes[block_scope];
    if (block.kind.isVarScope() or block.is_strict) return false;
    return nearestVarScope(block_scope, scopes) == @as(?u32, symbol.scope_id.toIndex());
}

// Native Annex B declarations execute V=L at each actual declaration. The
// analyzer records those operations in symbol counts without identifier rows.
fn accountNativeAnnexBAssignments(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    reachable_nodes: *const NodeSet,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    value_counts: []usize,
    write_counts: []usize,
    report: *ExactReport,
) !void {
    var has_roles = false;
    for (symbols) |symbol| {
        if (symbol.binding_instantiation.annex_b or !symbol.annex_b_alias.variable.isNone() or symbol.annex_b_alias.source_assignment_count != 0) {
            has_roles = true;
            break;
        }
    }
    if (!has_roles) return;
    const annex = @import("../semantic/annex_b_function.zig");
    const observed = try allocator.alloc(usize, symbols.len);
    defer allocator.free(observed);
    @memset(observed, 0);
    var declarations = reachable_nodes.iterator();
    while (declarations.next()) |entry| {
        const index: NodeIndex = @fromBackingInt(entry.key_ptr.*);
        const declaration = ast.getNode(index);
        if (declaration.tag != .function_declaration) continue;
        if (ast.readExtraNode(declaration.data.extra, ast_mod.FunctionExtra.name).isNone()) continue;
        const role = (annex.forDeclaration(ast, symbol_ids, symbols, index) catch {
            report.declaration_identity_mismatch += 1;
            continue;
        }) orelse continue;
        if (role.state != .native) continue;
        const lexical = @backingInt(role.lexical);
        const variable = @backingInt(role.variable);
        const lexical_scope = symbols[lexical].scope_id;
        const variable_scope = symbols[variable].scope_id;
        if (!exactValidScope(scopes, lexical_scope) or !exactValidScope(scopes, variable_scope) or
            scopes[lexical_scope.toIndex()].is_strict or
            nearestVarScope(lexical_scope.toIndex(), scopes) != variable_scope.toIndex())
        {
            report.declaration_scope_mismatch += 1;
            continue;
        }
        // The pair is selected only by its typed source role. Spelling equality
        // checks that role's consistency; it never selects a replacement SID.
        const lexical_name = try Scanner.decodeIdentifierEscapesAlloc(allocator, exactSymbolName(ast, &symbols[lexical]));
        defer if (lexical_name.ptr != exactSymbolName(ast, &symbols[lexical]).ptr) allocator.free(lexical_name);
        const variable_name = try Scanner.decodeIdentifierEscapesAlloc(allocator, exactSymbolName(ast, &symbols[variable]));
        defer if (variable_name.ptr != exactSymbolName(ast, &symbols[variable]).ptr) allocator.free(variable_name);
        if (!std.mem.eql(u8, lexical_name, variable_name)) {
            report.declaration_identity_mismatch += 1;
            continue;
        }
        observed[lexical] += 1;
        value_counts[lexical] += 1;
        value_counts[variable] += 1;
        write_counts[variable] += 1;
    }
    for (symbols, 0..) |symbol, sid| {
        const alias = symbol.annex_b_alias;
        if (alias.variable.isNone() or alias.state != .native) continue;
        if (observed[sid] != alias.source_assignment_count) report.declaration_identity_mismatch += 1;
    }
}

fn nearestVarScope(start: u32, scopes: []const Scope) ?u32 {
    var current: ScopeId = @fromBackingInt(@intCast(start));
    var hops: usize = 0;
    while (!current.isNone() and hops < scopes.len) : (hops += 1) {
        const index = current.toIndex();
        if (@as(usize, index) >= scopes.len) return null;
        if (scopes[index].kind.isVarScope()) return index;
        current = scopes[index].parent;
    }
    return null;
}

fn visibleFrom(binding: ScopeId, reference: ScopeId, scopes: []const Scope) bool {
    if (!validScope(binding, scopes) or !validScope(reference, scopes)) return false;
    var current = reference;
    var hops: usize = 0;
    while (hops < scopes.len) : (hops += 1) {
        if (current == binding) return true;
        const index = current.toIndex();
        if (@as(usize, index) >= scopes.len) return false;
        current = scopes[index].parent;
        if (current.isNone()) return false;
    }
    return false;
}

pub fn collectScopeTraces(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
) std.mem.Allocator.Error!ScopeTraces {
    var seen: TraceFacts = .{};
    return collectTraces(allocator, ast, root, symbol_ids, symbols, scopes, scope_owner_map, null, &seen);
}

/// What the walk came across, so that others need not walk for it.
const TraceFacts = struct {
    /// A node with children has several ways to it. Only such a node can close a cycle.
    shares_parents: bool = false,
    /// A subtree that is not part of the program that runs.
    has_types: bool = false,
};

/// `parents` gets what `collectParentTraces` finds, in the same walk.
fn collectTraces(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    parents: ?*ParentTraces,
    seen: *TraceFacts,
) std.mem.Allocator.Error!ScopeTraces {
    var scope_owners = try collectScopeOwnerNodes(allocator, ast, scope_owner_map);
    defer scope_owners.deinit(allocator);
    var traces: ScopeTraces = .empty;
    errdefer traces.deinit(allocator);
    try traces.ensureNodes(allocator, ast.nodes.items.len);
    // The first way to a node is in `traces`. Few nodes have another one.
    var other_ways: std.AutoHashMapUnmanaged(ScopeVisitKey, void) = .empty;
    defer other_ways.deinit(allocator);
    var stack: std.ArrayList(ScopeVisit) = .empty;
    defer stack.deinit(allocator);
    var children: std.ArrayList(NodeIndex) = .empty;
    defer children.deinit(allocator);
    try stack.append(allocator, .{ .node = root, .incoming = outermostScope(scopes) });
    while (stack.pop()) |scope_visit| {
        if (scope_visit.node.isNone() or @as(usize, @backingInt(scope_visit.node)) >= ast.nodes.items.len) continue;
        const raw = @backingInt(scope_visit.node);
        var effective = scope_visit.incoming;
        if (if (scope_owners.contains(raw)) scope_owner_map.get(raw) else null) |owner_scope| {
            effective = .entering(owner_scope, scopes);
        }
        const known = try traces.getOrPut(allocator, raw);
        const parent = ast.nodes.items[raw];
        if (known.found_existing) {
            if (parent.tag.dataKind() != .leaf) seen.shares_parents = true;
            const trace = known.value_ptr;
            if (trace.scope_id == effective.scope_id and trace.valid == effective.valid) continue;
            const key: ScopeVisitKey = .{ .node = raw, .scope_id = effective.scope_id, .valid = effective.valid };
            if ((try other_ways.getOrPut(allocator, key)).found_existing) continue;
            trace.ambiguous = true;
        } else known.value_ptr.* = .{ .scope_id = effective.scope_id, .valid = effective.valid };
        if (isOutsideOfProgram(parent)) seen.has_types = true;
        if (parent.tag.dataKind() == .leaf) continue;
        children.clearRetainingCapacity();
        // pushChildren lists the same edges as children() in reverse order.
        // Parent ambiguity only depends on distinct parent IDs, so record it
        // in that order too, keeping the scope stack's traversal unchanged.
        try ast_walk.pushChildren(allocator, ast, parent, &children);
        const record_parent = parents != null and !known.found_existing;
        const key: NodeIndex = if (record_parent and hasStaticPatternKey(ast, parent) and !parent.data.binary.right.isNone()) parent.data.binary.left else .none;
        for (children.items) |child| {
            if (record_parent and !child.isNone() and child != key and @backingInt(child) < ast.nodes.items.len) {
                const edge = try parents.?.getOrPut(allocator, @backingInt(child));
                if (!edge.found_existing) edge.value_ptr.* = .{ .parent = raw } else if (edge.value_ptr.parent != raw) edge.value_ptr.ambiguous = true;
            }
            const child_scope = childScope(ast, symbol_ids, symbols, scopes, scope_owner_map, raw, child, scope_visit.incoming, effective);
            try stack.append(allocator, .{ .node = child, .incoming = child_scope });
        }
    }
    return traces;
}

fn collectReferenceEvidence(
    allocator: std.mem.Allocator,
    node_count: usize,
    references: []const Reference,
) std.mem.Allocator.Error!ast_walk.NodeMap(ReferenceEvidence) {
    var result: ast_walk.NodeMap(ReferenceEvidence) = .empty;
    errdefer result.deinit(allocator);
    try result.ensureNodes(allocator, node_count);
    for (references) |reference| {
        if (reference.node_index.isNone() or reference.flags.declare) continue;
        const raw = @backingInt(reference.node_index);
        if (raw >= node_count) continue;
        if (result.getPtr(raw)) |evidence| {
            evidence.count = if (evidence.count == std.math.maxInt(u8)) evidence.count else evidence.count + 1;
        } else {
            try result.put(allocator, raw, .{ .symbol_id = reference.symbol_id, .scope_id = reference.scope_id });
        }
    }
    return result;
}

fn isOutsideOfProgram(node: Node) bool {
    return reference_walk.isTypeOnly(node.tag) or (node.tag == .ts_module_declaration and node.data.binary.flags == 1);
}

fn strictBindingVisit(ctx: *StrictCtx, idx: NodeIndex, node: Node) ast_walk.WalkAction {
    if (isOutsideOfProgram(node)) return .skip_children;
    if (node.tag == .binding_identifier or if (ctx.output_binding_nodes) |bindings| bindings.contains(@backingInt(idx)) else false) {
        const raw = @backingInt(idx);
        if (raw < ctx.symbol_ids.len) {
            if (ctx.symbol_ids[raw]) |id| {
                if (id < ctx.symbols.len) ctx.reachable_binding_symbols.set(id);
            }
        }
        ctx.add(idx, node);
    }
    return .descend;
}

/// The bindings that decide which scope supplies native `arguments`, by
/// ScopeId. Without it each question walks every symbol of the module.
const FrameBindings = struct {
    /// `native`: the one IIFE parameter leaves `arguments` to the engine.
    const Iife = enum { native, other };

    engine_arguments: std.AutoHashMapUnmanaged(u32, void) = .empty,
    enums: std.AutoHashMapUnmanaged(u32, Iife) = .empty,
    namespaces: std.AutoHashMapUnmanaged(u32, Iife) = .empty,

    fn collect(allocator: std.mem.Allocator, ast: *const Ast, symbols: []const Symbol) std.mem.Allocator.Error!FrameBindings {
        var result: FrameBindings = .{};
        errdefer result.deinit(allocator);
        for (symbols) |symbol| {
            const scope = @backingInt(symbol.scope_id);
            const frames = switch (symbol.synthetic_kind orelse continue) {
                .implicit_arguments => {
                    try result.engine_arguments.put(allocator, scope, {});
                    continue;
                },
                .enum_iife_parameter => &result.enums,
                .namespace_iife_parameter => &result.namespaces,
                else => continue,
            };
            const frame = try frames.getOrPut(allocator, scope);
            const name = if (symbol.synthetic_name.len > 0) symbol.synthetic_name else ast.getText(symbol.name);
            frame.value_ptr.* = if (frame.found_existing or symbol.kind != .parameter or
                @import("../lexer/scanner.zig").Scanner.identifierNamesEqual(name, "arguments")) .other else .native;
        }
        return result;
    }

    fn deinit(self: *FrameBindings, allocator: std.mem.Allocator) void {
        self.engine_arguments.deinit(allocator);
        self.enums.deinit(allocator);
        self.namespaces.deinit(allocator);
    }
};

/// Enum/namespace IIFEs are emitted by their TypeScript creators. Their one
/// real IIFE parameter role independently witnesses the ordinary native frame.
fn nativeArgumentsFrameScope(
    ast: *const Ast,
    raw: u32,
    owners: *const std.AutoHashMapUnmanaged(u32, u32),
    frames: *const FrameBindings,
) ?u32 {
    if (raw >= ast.nodes.items.len) return null;
    const node = ast.nodes.items[raw];
    switch (node.tag) {
        .function_declaration, .function_expression, .function, .method_definition, .ts_enum_declaration, .ts_module_declaration => {},
        else => return null,
    }
    const body_scope = owners.get(raw) orelse return null;
    switch (node.tag) {
        .function_declaration, .function_expression, .function, .method_definition => {
            if (!ast.hasExtra(node.data.extra, 1)) return null;
            const params = ast.readExtraNode(node.data.extra, 1);
            if (!params.isNone()) if (owners.get(@backingInt(params))) |parameter_scope| {
                // Lowered parameters can consume the source parameter engine
                // into the emitted body while retaining parameter-scope
                // provenance. The output carrier is native only when its
                // exact implicit-arguments identity still lives there.
                if (frames.engine_arguments.contains(parameter_scope)) return parameter_scope;
            };
            return body_scope;
        },
        .ts_enum_declaration, .ts_module_declaration => {
            const frame = (if (node.tag == .ts_enum_declaration) frames.enums else frames.namespaces).get(body_scope) orelse return null;
            return if (frame == .native) body_scope else null;
        },
        else => return null,
    }
}

/// Select native arguments storage from actual AST evaluation boundaries.
/// Arrows inherit it; method keys/decorators evaluate outside the method.
fn nativeArgumentsOwnerScope(
    ast: *const Ast,
    raw: u32,
    owners: *const std.AutoHashMapUnmanaged(u32, u32),
    parents: anytype,
    frames: *const FrameBindings,
) ?u32 {
    var child = raw;
    var decorator = false;
    var hops: usize = 0;
    while (hops <= ast.nodes.items.len) : (hops += 1) {
        const entry = parents.get(child) orelse return null;
        const parent: u32 = if (@TypeOf(entry) == u32) entry else blk: {
            if (entry.ambiguous) return null;
            break :blk entry.parent;
        };
        if (parent >= ast.nodes.items.len) return null;
        const node = ast.nodes.items[parent];
        if (node.tag == .decorator) decorator = true;
        if (node.tag == .static_block) return null;
        if (node.tag == .property_definition or node.tag == .accessor_property) {
            if (!ast.hasExtra(node.data.extra, ast_mod.PropertyExtra.init)) return null;
            if (child == @backingInt(ast.readExtraNode(node.data.extra, ast_mod.PropertyExtra.init))) return null;
            decorator = false;
        }
        switch (node.tag) {
            .ts_enum_declaration, .ts_module_declaration => return nativeArgumentsFrameScope(ast, parent, owners, frames),
            .function_declaration, .function_expression, .function, .method_definition => {
                if (!ast.hasExtra(node.data.extra, 2)) return null;
                const params = ast.readExtraNode(node.data.extra, 1);
                if (node.tag == .method_definition) {
                    const body = ast.readExtraNode(node.data.extra, 2);
                    if (decorator or (child != @backingInt(params) and child != @backingInt(body))) {
                        decorator = false;
                        child = parent;
                        continue;
                    }
                }
                return nativeArgumentsFrameScope(ast, parent, owners, frames);
            },
            else => {},
        }
        child = parent;
    }
    return null;
}

/// Native ordinary functions supply this binding without an AST formal.
/// Validate its actual function/parameter owner instead of accepting a marker
/// alone; an arrow or a sibling/global scope cannot supply native arguments.
fn isNativeArgumentsBinding(ast: *const Ast, symbol: *const Symbol, scopes: []const Scope) bool {
    return symbol.synthetic_kind == .implicit_arguments and
        (symbol.kind == .parameter or symbol.kind == .variable_var) and
        !symbol.scope_id.isNone() and symbol.scope_id.toIndex() < scopes.len and
        scopes[symbol.scope_id.toIndex()].kind == .function and
        exactScopeMapKeyMatchesSymbol(ast, symbol, "arguments");
}

fn collectNativeArgumentsScopes(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    reachable: *const std.DynamicBitSetUnmanaged,
    frames: *const FrameBindings,
) std.mem.Allocator.Error!std.AutoHashMapUnmanaged(u32, void) {
    var result: std.AutoHashMapUnmanaged(u32, void) = .empty;
    errdefer result.deinit(allocator);
    var nodes = reachable.iterator(.{});
    while (nodes.next()) |raw| {
        const scope = nativeArgumentsFrameScope(ast, @intCast(raw), scope_owner_map, frames) orelse continue;
        try result.put(allocator, scope, {});
    }
    return result;
}

pub fn checkStrict(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    synthetic: ?*const std.AutoHashMapUnmanaged(u32, void),
    // Kept as a diagnostic hint input for callers; name-only global sets are
    // intentionally not sufficient to classify a generated reference.
    _unresolved_globals: *const std.StringHashMapUnmanaged(void),
) std.mem.Allocator.Error!StrictReport {
    // Kept for caller compatibility; its name-only entries are not exact
    // evidence for a particular generated reference NodeIndex.
    _ = _unresolved_globals;
    return checkStrictImpl(
        allocator,
        ast,
        root,
        parser_node_count,
        symbol_ids,
        symbols,
        scopes,
        scope_owner_map,
        references,
        synthetic,
        null,
        false,
        null,
        null,
        null,
        null,
    );
}

pub fn checkStrictWithExactExternalEvidence(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    synthetic: ?*const std.AutoHashMapUnmanaged(u32, void),
    external_evidence: StrictExternalEvidence,
) std.mem.Allocator.Error!StrictReport {
    return checkStrictImpl(
        allocator,
        ast,
        root,
        parser_node_count,
        symbol_ids,
        symbols,
        scopes,
        scope_owner_map,
        references,
        synthetic,
        external_evidence,
        false,
        null,
        null,
        null,
        null,
    );
}

/// Validate every reachable output identifier in the edited graph, including
/// surviving source nodes. The real parser boundary remains intact: it is
/// authority for exact external-source provenance, not a selection shortcut.
/// This adds an output consumer proof without changing generated-only reports.
pub fn checkOutputSymbolIdentity(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    external_evidence: StrictExternalEvidence,
    output_names: ?*const std.AutoHashMapUnmanaged(u32, []const u8),
) std.mem.Allocator.Error!StrictReport {
    return checkStrictImpl(allocator, ast, root, parser_node_count, symbol_ids, symbols, scopes, scope_owner_map, references, null, external_evidence, true, output_names, null, null, null);
}

fn checkStrictImpl(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    parser_node_count: u32,
    symbol_ids: []const ?u32,
    symbols: []const Symbol,
    scopes: []const Scope,
    scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    references: []const Reference,
    synthetic: ?*const std.AutoHashMapUnmanaged(u32, void),
    external_evidence: ?StrictExternalEvidence,
    include_source_identifiers: bool,
    output_names: ?*const std.AutoHashMapUnmanaged(u32, []const u8),
    retired_symbols: ?*const @import("../semantic/source_owned_retirement.zig").Map,
    runtime_proof: ?@import("../semantic/output_runtime_coverage.zig").Proof,
    output: ?StrictOutput,
) std.mem.Allocator.Error!StrictReport {
    var report: StrictReport = .{};
    errdefer report.deinit(allocator);
    var parent_traces: ParentTraces = .empty;
    defer parent_traces.deinit(allocator);
    const structure = if (output) |paired| paired.structure else null;
    var seen: TraceFacts = .{};
    var node_scopes: ScopeTraces = .empty;
    defer node_scopes.deinit(allocator);
    if (structure) |shape| {
        std.debug.assert(shape.share_traces and include_source_identifiers);
        seen.has_types = shape.has_types;
    } else {
        try parent_traces.ensureNodes(allocator, ast.nodes.items.len);
        node_scopes = try collectTraces(allocator, ast, root, symbol_ids, symbols, scopes, scope_owner_map, &parent_traces, &seen);
        if (seen.shares_parents) report.cyclic_ast_edges = try countCyclicAstEdges(allocator, ast, root);
    }
    const reachable = if (structure) |shape| &shape.reachable_nodes.present else &node_scopes.present;
    var reference_evidence = try collectReferenceEvidence(allocator, ast.nodes.items.len, references);
    defer reference_evidence.deinit(allocator);
    var reachable_binding_symbols = try std.DynamicBitSetUnmanaged.initEmpty(allocator, symbols.len);
    defer reachable_binding_symbols.deinit(allocator);
    var output_bindings: NodeSet = .empty;
    defer output_bindings.deinit(allocator);
    // A standalone binding leaf needs strict checking but is not proof of a
    // declaration. Keep it out of the set shared with exact. The union below
    // preserves the strict walk's node order even for shared leaves.
    var strict_leaves: std.DynamicBitSetUnmanaged = .{};
    defer strict_leaves.deinit(allocator);
    if (include_source_identifiers and report.cyclic_ast_edges == 0) {
        if (!seen.has_types) try strict_leaves.resize(allocator, ast.nodes.items.len, false);
        const leaves = if (seen.has_types) null else &strict_leaves;
        output_bindings = if (structure) |shape|
            try collectDeclarationNodesImpl(allocator, ast, &shape.reachable_nodes, leaves)
        else
            try collectDeclarationNodesImpl(allocator, ast, &node_scopes, leaves);
    }
    var frame_bindings = try FrameBindings.collect(allocator, ast, symbols);
    defer frame_bindings.deinit(allocator);
    // Scopes the reachable functions give `arguments` to, found once a symbol asks.
    var arguments_scopes: ?std.AutoHashMapUnmanaged(u32, void) = null;
    defer if (arguments_scopes) |*known| known.deinit(allocator);
    var ctx: StrictCtx = .{
        .frame_bindings = &frame_bindings,
        .allocator = allocator,
        .ast = ast,
        .parser_node_count = parser_node_count,
        .include_source_identifiers = include_source_identifiers,
        .output_binding_nodes = if (include_source_identifiers) &output_bindings else null,
        .output_names = output_names,
        .symbol_ids = symbol_ids,
        .symbols = symbols,
        .scopes = scopes,
        .node_scopes = &node_scopes,
        .structure = structure,
        .parent_traces = &parent_traces,
        .scope_owner_map = scope_owner_map,
        .references = &reference_evidence,
        .synthetic = synthetic,
        .external_evidence = external_evidence,
        .reachable_binding_symbols = &reachable_binding_symbols,
        .report = &report,
        .list_accepted = retired_symbols == null,
    };
    defer ctx.seen.deinit(allocator);
    try ctx.seen.ensureNodes(allocator, ast.nodes.items.len);
    if (report.cyclic_ast_edges == 0) {
        if (seen.has_types) {
            try ast_walk.walkPreorderIterative(allocator, ast, root, &ctx, strictBindingVisit);
        } else if (include_source_identifiers) {
            strict_leaves.setUnion(output_bindings.present);
            var nodes = strict_leaves.iterator(.{});
            while (nodes.next()) |index| {
                const raw: u32 = @intCast(index);
                if (reachable.isSet(raw)) _ = strictBindingVisit(&ctx, @fromBackingInt(raw), ast.nodes.items[raw]);
            }
        } else {
            var nodes = node_scopes.keyIterator();
            while (nodes.next()) |raw| _ = strictBindingVisit(&ctx, @fromBackingInt(raw.*), ast.nodes.items[raw.*]);
        }
        const known_identifiers = if (output) |paired| paired.identifiers else null;
        const refs = known_identifiers orelse try reference_walk.collectIdentifierReferences(allocator, ast, root);
        defer if (known_identifiers == null) allocator.free(refs);
        if (std.debug.runtime_safety and known_identifiers != null) {
            const fresh = try reference_walk.collectIdentifierReferences(allocator, ast, root);
            defer allocator.free(fresh);
            std.debug.assert(std.mem.eql(NodeIndex, fresh, refs));
        }
        for (refs) |idx| ctx.add(idx, ast.getNode(idx));
    }
    if (ctx.oom) return error.OutOfMemory;

    // Identifier coverage alone misses generated Symbol rows whose owner
    // node was discarded before output. Count these independently: such rows
    // can still poison scope maps and later name allocation even though every
    // reachable identifier has exact identity.
    for (symbols, 0..) |symbol, raw_id| {
        if (retired_symbols) |state| if (state.contains(@intCast(raw_id))) continue;
        const has_generated_name_provenance = symbol.synthetic_name.len > 0 or
            symbol.synthetic_kind != null or
            symbol.name.start & Ast.STRING_TABLE_BIT != 0;
        if (!has_generated_name_provenance or raw_id > std.math.maxInt(u32)) continue;
        if (isNativeArgumentsBinding(ast, &symbol, scopes)) {
            if (arguments_scopes == null) arguments_scopes = try collectNativeArgumentsScopes(allocator, ast, scope_owner_map, reachable, &frame_bindings);
            if (arguments_scopes.?.contains(@backingInt(symbol.scope_id))) continue;
        }
        // Virtual namespace/enum IIFE parameters have no emitted AST binding
        // node; checkExact validates them against reachable owner scopes.
        if (symbol.synthetic_kind == .namespace_iife_parameter or symbol.synthetic_kind == .enum_iife_parameter or
            symbol.synthetic_kind == .enum_iife_member or symbol.synthetic_kind == .runtime_helper_preamble) continue;
        // Expression `export default` keeps a synthetic reachability facade
        // even when it has no emitted local binding.
        if (symbol.decl_flags.is_default_export and std.mem.eql(u8, exactSymbolName(ast, &symbol), "_default")) continue;
        const id: u32 = @intCast(raw_id);
        if (reachable_binding_symbols.isSet(id)) continue;
        if (runtime_proof) |proof| if (proof.hasOutputBinding(id)) continue;
        report.orphan_symbols += 1;
        try report.orphan_symbol_findings.append(allocator, .{
            .symbol_id = id,
            .name = symbol.synthetic_name,
            .kind = symbol.kind,
            .scope_id = symbol.scope_id,
        });
    }
    if (output) |paired| {
        if (include_source_identifiers and report.cyclic_ast_edges == 0 and paired.declarations.reachable.eql(reachable.*)) {
            paired.declarations.nodes = output_bindings;
            output_bindings = .empty;
        }
    }
    return report;
}

test "baseName strips rename suffix" {
    try std.testing.expectEqualStrings("x", baseName("x$12"));
    try std.testing.expectEqualStrings("x$", baseName("x$"));
    try std.testing.expectEqualStrings("$x", baseName("$x"));
    try std.testing.expectEqualStrings("a$b", baseName("a$b"));
}

test "strict status schema pins the complete SymbolId and ScopeId counter set" {
    try std.testing.expectEqual(@as(usize, 14), StrictReport.statusCount());
    try std.testing.expectEqual(@as(u64, 0x37fd7382c204a61b), StrictReport.statusSchemaFingerprint());
}

test "exact coverage is not clean when a generated binding scope is unknown" {
    var report: ExactReport = .{};
    try std.testing.expect(report.isClean());
    report.binding_scope_unknown = 1;
    try std.testing.expect(!report.isClean());
}

test "exact coverage cleanliness fails closed for every invariant counter" {
    const exact_info = @typeInfo(ExactReport).@"struct";
    inline for (exact_info.field_names) |name| {
        if (comptime ExactReport.isObservationField(name) or ExactReport.isDiagnosticField(name)) continue;
        var report: ExactReport = .{};
        @field(report, name) = 1;
        try std.testing.expect(!report.isClean());
    }

    const observations: ExactReport = .{
        .generated_bindings = 1,
        .generated_references = 1,
        .external_references = 1,
        .namespace_iife_params = 1,
        .enum_iife_params = 1,
    };
    try std.testing.expect(observations.isClean());
}

test "output identity gate fails closed for every invariant counter" {
    const exact_info = @typeInfo(ExactReport).@"struct";
    inline for (exact_info.field_names) |name| {
        if (comptime ExactReport.isObservationField(name) or ExactReport.isDiagnosticField(name) or
            std.mem.eql(u8, name, "shadowed_external_reference")) continue;
        var report: ExactReport = .{};
        @field(report, name) = 1;
        try std.testing.expect(!report.hasCompleteOutputIdentityBeforeNames());
    }

    const observations: ExactReport = .{
        .generated_bindings = 1,
        .generated_references = 2,
        .generated_scope_owners_checked = 3,
        .external_references = 4,
        .declaration_anchors_checked = 5,
        .namespace_iife_params = 6,
        .enum_iife_params = 7,
    };
    try std.testing.expect(observations.hasCompleteOutputIdentityBeforeNames());
}

test "output identity gate rejects legacy debt fingerprints" {
    var report: ExactReport = .{};
    try std.testing.expect(report.hasCompleteOutputIdentityBeforeNames());
    report.legacy_debt_fingerprint = 0x1234;
    try std.testing.expect(!report.hasCompleteOutputIdentityBeforeNames());
    try std.testing.expect(!report.isClean());
}

test "output identity gate requires a paired shadowed external finding" {
    const finding: ExactFinding = .{
        .name = "externalName",
        .tag = .identifier_reference,
        .node_index = 1,
        .span_start = 0,
    };

    var unpaired_count: ExactReport = .{};
    unpaired_count.shadowed_external_reference = 1;
    try std.testing.expect(!unpaired_count.hasCompleteOutputIdentityBeforeNames());

    var unpaired_finding: ExactReport = .{};
    unpaired_finding.first_shadowed_external_reference = finding;
    try std.testing.expect(!unpaired_finding.hasCompleteOutputIdentityBeforeNames());

    var paired: ExactReport = .{};
    paired.shadowed_external_reference = 1;
    paired.first_shadowed_external_reference = finding;
    try std.testing.expect(paired.hasCompleteOutputIdentityBeforeNames());
}

test "exact coverage diagnostic findings cannot disagree with a clean report" {
    const identifier_reference_tag: Node.Tag = .identifier_reference;
    const finding: ExactFinding = .{
        .name = "x",
        .tag = identifier_reference_tag,
        .node_index = 1,
        .span_start = 0,
    };
    const reports = [_]ExactReport{
        .{ .first_missing_binding = finding },
        .{ .first_missing_reference = finding },
        .{ .first_declaration_anchor_mismatch = finding },
        .{ .first_unclassified_reference = finding },
        .{ .first_scope_owner_mismatch = .{ .node_index = 1, .tag = .block_statement, .issue = "test" } },
        .{ .first_scope_owner_parent_mismatch = .{ .node_index = 1, .tag = .block_statement, .issue = "test" } },
        .{ .first_duplicate_scope_owner = .{ .node_index = 2, .tag = .block_statement, .issue = "test", .first_owner_node_index = 1 } },
        .{ .first_scope_strictness_mismatch = .{ .scope_id = 2, .parent_scope_id = 1, .issue = "test" } },
        .{ .first_scope_map_mismatch = .{ .issue = "test" } },
        .{ .first_ambiguous_ast_parent = .{ .node_index = 1, .first_parent = 2, .additional_parent = 3 } },
        .{ .first_invalid_ast_root = 9 },
        .{ .first_invalid_ast_edge = .{ .parent_node_index = 1, .parent_tag = .program, .child_node_index = 9 } },
        .{ .first_invalid_ast_layout = .{ .node_index = 1, .tag = .program, .issue = .list_range, .data_index = 9 } },
        .{ .first_reference_statement_mismatch = .{ .node_index = 1, .reference_stmt_idx = 2, .expected_stmt_idx = 3 } },
        .{ .first_reference_scope_statement_alias = .{
            .node_index = 1,
            .first_parent = 2,
            .additional_parent = 3,
            .first_owner = 4,
            .additional_owner = 5,
            .first_statement_index = 6,
            .additional_statement_index = 7,
        } },
        .{ .first_reference_node_use_alias = .{
            .node_index = 1,
            .name = "x",
            .tag = .identifier_reference,
            .span_start = 0,
            .first_parent = 2,
            .first_parent_tag = .call_expression,
            .additional_parent = 3,
            .additional_parent_tag = .binary_expression,
            .additional_uses = 1,
        } },
        .{ .first_shadowed_external_reference = finding },
    };
    try std.testing.expectEqual(@as(usize, reports.len), ExactReport.schemaCounts().diagnostic_fields);
    for (reports) |report| {
        try std.testing.expect(!report.isClean());
        try std.testing.expect(!report.hasCompleteOutputIdentityBeforeNames());
    }
}

test "post-minify coverage cleanliness includes every invariant counter" {
    const post_info = @typeInfo(PostMinifyReport).@"struct";
    inline for (post_info.field_names) |name| {
        if (comptime PostMinifyReport.isObservationField(name)) continue;
        var report: PostMinifyReport = .{};
        @field(report, name) = 1;
        try std.testing.expect(!report.isClean());
    }

    const observations: PostMinifyReport = .{
        .bindings_checked = 1,
        .references_checked = 1,
        .external_references = 1,
        .helper_references = 1,
        .preserved_transform_references = 1,
    };
    try std.testing.expect(observations.isClean());
}

test "exact helper coverage rejects an unbound generated helper reference" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("__helper");
    const helper_ref = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = .EMPTY,
        .data = .{ .list = try ast.addNodeList(&.{helper_ref}) },
    });
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .block, .is_strict = false },
    };
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){.empty};
    const symbol_ids = [_]?u32{null};
    const helper_refs = [_]u32{@backingInt(helper_ref)};
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 0);
    const helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &symbol_ids,
        &.{},
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &.{},
        &helper_refs,
        &helper_scope_map,
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.helper_symbol_mismatch);
    try std.testing.expect(!report.isClean());
}

test "exact helper coverage rejects an ancestor scope on a nested helper reference" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("__helper");
    const helper_ref = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const block = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{helper_ref}) },
    });
    const root = try ast.addNode(.{
        .tag = .program,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{block}) },
    });

    const global_scope: ScopeId = @fromBackingInt(@intCast(0));
    const block_scope: ScopeId = @fromBackingInt(@intCast(1));
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = global_scope, .kind = .block, .is_strict = false },
    };
    var global_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer global_scope_map.deinit(allocator);
    try global_scope_map.put(allocator, "__helper", 0);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ global_scope_map, .empty };
    const symbols = [_]Symbol{.{
        .name = name,
        .scope_id = global_scope,
        .origin_scope = global_scope,
        .kind = .import_binding,
        .declaration_span = name,
        .reference_count = 1,
    }};
    const symbol_ids = [_]?u32{0};
    // The helper is visible from the block, so storing its use at the
    // ancestor scope passes visibility and helper identity checks. Its exact
    // use scope must still be the block that owns the reference node.
    var references = [_]Reference{.{
        .node_index = helper_ref,
        .scope_id = block_scope,
        .symbol_id = @fromBackingInt(@intCast(0)),
        .flags = .{ .read = true },
    }};
    const helper_refs = [_]u32{@backingInt(helper_ref)};
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), @backingInt(global_scope));
    try scope_owner_map.put(allocator, @backingInt(block), @backingInt(block_scope));
    var helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer helper_scope_map.deinit(allocator);
    try helper_scope_map.put(allocator, "__helper", 0);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const valid = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &helper_refs,
        &helper_scope_map,
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expect(valid.isClean());

    references[0].scope_id = global_scope;
    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &helper_refs,
        &helper_scope_map,
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.reference_scope_mismatch);
    try std.testing.expectEqual(@as(usize, 0), report.invisible_reference);
    try std.testing.expectEqual(@as(usize, 0), report.helper_symbol_mismatch);
    try std.testing.expect(!report.isClean());
}

/// Inline white-box tests need raw identifier AST nodes; production transforms
/// must use the classified symbol-aware constructors.
fn makeTestIdentifierNode(ast: *Ast, tag: Node.Tag, span: Span) !NodeIndex {
    return ast.addNode(.{ .tag = tag, .span = span, .data = .{ .string_ref = span } });
}

fn makePostMinifyTestSymbolTable(comptime count: usize, span: Span) [count]Symbol {
    const filler: Symbol = .{
        .name = span,
        .scope_id = @fromBackingInt(@intCast(0)),
        .kind = .variable_const,
        .declaration_span = span,
    };
    return @splat(filler);
}

test "exact identity audit catches a same-name reference bound to the wrong scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const ref_node = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const list = try ast.addNodeList(&.{ref_node});
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = list },
    });

    const outer_scope: ScopeId = @fromBackingInt(@intCast(0));
    const inner_scope: ScopeId = @fromBackingInt(@intCast(1));
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = outer_scope, .kind = .block, .is_strict = false },
    };
    var outer_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer outer_names.deinit(allocator);
    var inner_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer inner_names.deinit(allocator);
    try outer_names.put(allocator, "x", 0);
    try inner_names.put(allocator, "x", 1);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ outer_names, inner_names };
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = outer_scope, .kind = .variable_let, .declaration_span = name, .reference_count = 1 },
        .{ .name = name, .scope_id = inner_scope, .kind = .variable_let, .declaration_span = name },
    };
    const symbol_ids = [_]?u32{ 0, null };
    const references = [_]Reference{
        .{ .node_index = ref_node, .scope_id = inner_scope, .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true } },
    };
    const scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const helper_refs: []const u32 = &.{};
    const helper_scopes: std.StringHashMapUnmanaged(usize) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        helper_refs,
        &helper_scopes,
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.scope_resolution_mismatch);
    try std.testing.expectEqual(@as(usize, 0), report.invalid_reference_node);
    try std.testing.expectEqual(@as(usize, 0), report.identity_mismatch);
    try std.testing.expect(!report.isClean());
}

test "exact identity audit rejects a shadowed binding carrying the outer SymbolId" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const outer_binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const inner_binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const inner = try ast.addListNode(.block_statement, name, try ast.addNodeList(&.{inner_binding}));
    const root = try ast.addListNode(.program, name, try ast.addNodeList(&.{ outer_binding, inner }));

    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
    };
    var outer_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer outer_names.deinit(allocator);
    var inner_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer inner_names.deinit(allocator);
    try outer_names.put(allocator, "x", 0);
    try inner_names.put(allocator, "x", 1);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ outer_names, inner_names };
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(0)), .kind = .variable_let, .declaration_span = name },
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(1)), .kind = .variable_let, .declaration_span = name },
    };
    var symbol_ids = [_]?u32{ null, null, null, null };
    symbol_ids[@backingInt(outer_binding)] = 0;
    // Adversarial corruption: the inner declaration uses the outer identity.
    symbol_ids[@backingInt(inner_binding)] = 0;
    const references = [_]Reference{
        .{ .node_index = .none, .scope_id = @fromBackingInt(@intCast(0)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .declare = true } },
        .{ .node_index = .none, .scope_id = @fromBackingInt(@intCast(1)), .symbol_id = @fromBackingInt(@intCast(1)), .flags = .{ .declare = true } },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 0);
    try scope_owner_map.put(allocator, @backingInt(inner), 1);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.binding_scope_mismatch);
    try std.testing.expect(!report.isClean());
}

test "exact identity audit resolves relocated symbols by their emitted scope-map names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const source_name = try ast.addString("_err3");
    const left_name = try ast.addString("_err3$4");
    const right_name = try ast.addString("_err3$6");
    const left_binding = try makeTestIdentifierNode(&ast, .binding_identifier, left_name);
    const right_binding = try makeTestIdentifierNode(&ast, .binding_identifier, right_name);
    const root = try ast.addListNode(.program, source_name, try ast.addNodeList(&.{ left_binding, right_binding }));
    const scopes = [_]Scope{.{ .parent = .none, .kind = .global, .is_strict = false }};
    var output_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer output_names.deinit(allocator);
    try output_names.put(allocator, "_err3$4", 0);
    try output_names.put(allocator, "_err3$6", 1);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){output_names};
    const symbols = [_]Symbol{
        .{ .name = source_name, .scope_id = @fromBackingInt(@intCast(0)), .origin_scope = @fromBackingInt(@intCast(0)), .kind = .variable_let, .declaration_span = source_name, .synthetic_name = "_err3$4" },
        .{ .name = source_name, .scope_id = @fromBackingInt(@intCast(0)), .origin_scope = @fromBackingInt(@intCast(0)), .kind = .variable_let, .declaration_span = source_name, .synthetic_name = "_err3$6" },
    };
    const symbol_ids = [_]?u32{ 0, 1, null };
    const references = [_]Reference{
        .{ .node_index = .none, .scope_id = @fromBackingInt(@intCast(0)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .declare = true } },
        .{ .node_index = .none, .scope_id = @fromBackingInt(@intCast(0)), .symbol_id = @fromBackingInt(@intCast(1)), .flags = .{ .declare = true } },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 0);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 0), report.scope_map_mismatch);
    try std.testing.expectEqual(@as(usize, 0), report.identity_mismatch);
    try std.testing.expect(report.isClean());
}

test "exact identity audit rejects non-declaration references without an AST node" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const list = try ast.addNodeList(&.{binding});
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = list },
    });
    const scope: ScopeId = @fromBackingInt(@intCast(0));
    var names: std.StringHashMapUnmanaged(usize) = .empty;
    defer names.deinit(allocator);
    try names.put(allocator, "x", 0);
    const scopes = [_]Scope{.{ .parent = .none, .kind = .global, .is_strict = false }};
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){names};
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = scope, .kind = .variable_let, .declaration_span = name, .reference_count = 2 },
    };
    const symbol_ids = [_]?u32{ 0, null };
    const references = [_]Reference{
        .{ .node_index = .none, .scope_id = scope, .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true } },
        .{ .node_index = root, .scope_id = scope, .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true } },
    };
    const scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 2), report.invalid_reference_node);
    try std.testing.expect(!report.isClean());
}

test "exact identity audit checks parser-owned SymbolIds against their references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const x_name = try ast.addString("x");
    const y_name = try ast.addString("y");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, x_name);
    const ref = try makeTestIdentifierNode(&ast, .identifier_reference, x_name);
    const list = try ast.addNodeList(&.{ binding, ref });
    const root = try ast.addListNode(.array_expression, x_name, list);
    const scope: ScopeId = @fromBackingInt(@intCast(0));
    var names: std.StringHashMapUnmanaged(usize) = .empty;
    defer names.deinit(allocator);
    try names.put(allocator, "x", 0);
    try names.put(allocator, "y", 1);
    const scopes = [_]Scope{.{ .parent = .none, .kind = .global, .is_strict = false }};
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){names};
    const symbols = [_]Symbol{
        .{ .name = x_name, .scope_id = scope, .kind = .variable_let, .declaration_span = x_name, .reference_count = 1 },
        .{ .name = y_name, .scope_id = scope, .kind = .variable_let, .declaration_span = y_name },
    };
    const symbol_ids = [_]?u32{ 0, 1, null };
    const references = [_]Reference{
        .{ .node_index = ref, .scope_id = scope, .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true } },
    };
    const scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        2,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.identity_mismatch);
    try std.testing.expectEqual(@as(usize, 1), report.scope_resolution_mismatch);
    try std.testing.expect(!report.isClean());
}

test "exact identity audit rejects references to nodes removed from the final AST" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const x_name = try ast.addString("x");
    const orphan = try makeTestIdentifierNode(&ast, .identifier_reference, x_name);
    const zero = try ast.addString("0");
    const root = try ast.addNode(.{ .tag = .numeric_literal, .span = zero, .data = .{ .none = 0 } });
    const scope: ScopeId = @fromBackingInt(@intCast(0));
    var names: std.StringHashMapUnmanaged(usize) = .empty;
    defer names.deinit(allocator);
    try names.put(allocator, "x", 0);
    const scopes = [_]Scope{.{ .parent = .none, .kind = .global, .is_strict = false }};
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){names};
    const symbols = [_]Symbol{
        .{ .name = x_name, .scope_id = scope, .kind = .variable_let, .declaration_span = x_name, .reference_count = 1 },
    };
    const symbol_ids = [_]?u32{ 0, null };
    const references = [_]Reference{
        .{ .node_index = orphan, .scope_id = scope, .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true } },
    };
    const scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.unreachable_reference);
    try std.testing.expect(!report.isClean());
}

test "exact identity audit rejects an identifier node shared by different lexical parents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const shared_ref = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const left = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{shared_ref}) },
    });
    const right = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{shared_ref}) },
    });
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{ binding, left, right }) },
    });
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(1)), .kind = .block, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(1)), .kind = .block, .is_strict = false },
    };
    var root_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer root_names.deinit(allocator);
    try root_names.put(allocator, "x", 0);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ .empty, root_names, .empty, .empty };
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(1)), .kind = .variable_let, .declaration_span = name, .reference_count = 1 },
    };
    const symbol_ids = [_]?u32{ 0, 0, null, null, null };
    const references = [_]Reference{
        .{ .node_index = .none, .scope_id = @fromBackingInt(@intCast(1)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .declare = true } },
        .{ .node_index = shared_ref, .scope_id = @fromBackingInt(@intCast(3)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true } },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 1);
    try scope_owner_map.put(allocator, @backingInt(left), 2);
    try scope_owner_map.put(allocator, @backingInt(right), 3);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.ambiguous_ast_parent);
    try std.testing.expectEqual(@as(usize, 0), report.reference_scope_mismatch);
    try std.testing.expect(!report.isClean());
}

test "exact identity audit rejects a shared reference node across top-level statements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const shared_ref = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const unshared_ref = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const left_parent = try ast.addNode(.{
        .tag = .expression_statement,
        .span = name,
        .data = .{ .unary = .{ .operand = shared_ref, .flags = 0 } },
    });
    const right_parent = try ast.addNode(.{
        .tag = .expression_statement,
        .span = name,
        .data = .{ .unary = .{ .operand = shared_ref, .flags = 0 } },
    });
    const unshared_parent = try ast.addNode(.{
        .tag = .expression_statement,
        .span = name,
        .data = .{ .unary = .{ .operand = unshared_ref, .flags = 0 } },
    });
    const root = try ast.addNode(.{
        .tag = .program,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{ binding, left_parent, right_parent, unshared_parent }) },
    });
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
    };
    var local_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer local_names.deinit(allocator);
    try local_names.put(allocator, "x", 0);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){local_names};
    var symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(0)), .kind = .variable_let, .declaration_span = name, .reference_count = 2 },
    };
    const symbol_ids = [_]?u32{ 0, 0, 0, null, null, null, null };
    var references = [_]Reference{
        .{ .node_index = .none, .scope_id = @fromBackingInt(@intCast(0)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .declare = true } },
        .{ .node_index = shared_ref, .scope_id = @fromBackingInt(@intCast(0)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true } },
        .{ .node_index = unshared_ref, .scope_id = @fromBackingInt(@intCast(0)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true }, .stmt_idx = 3 },
        .{ .node_index = unshared_ref, .scope_id = @fromBackingInt(@intCast(0)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true }, .stmt_idx = 99 },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 0);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        references[0..3],
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 0), report.ambiguous_ast_parent);
    try std.testing.expectEqual(@as(usize, 1), report.reference_statement_mismatch);
    try std.testing.expect(!report.isClean());

    // The second metadata row for one node is checked too; validation must
    // not stop after the first row keyed by that NodeIndex.
    symbols[0].reference_count = 3;
    const duplicate_stmt = try checkExact(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 2), duplicate_stmt.reference_statement_mismatch);

    // A single reference row with a wrong statement index is also rejected.
    references[1].stmt_idx = 99;
    const wrong_stmt = try checkExact(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expect(wrong_stmt.reference_statement_mismatch > 0);
}

test "exact identity audit rejects a reference node shared by block statements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const reference_node = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const first_value = try ast.addNode(.{
        .tag = .boolean_literal,
        .span = name,
        .data = .{ .none = 0 },
    });
    const first_statement = try ast.addNode(.{
        .tag = .expression_statement,
        .span = name,
        .data = .{ .unary = .{ .operand = first_value, .flags = 0 } },
    });
    const second_statement = try ast.addNode(.{
        .tag = .expression_statement,
        .span = name,
        .data = .{ .unary = .{ .operand = reference_node, .flags = 0 } },
    });
    const block = try ast.addListNode(.block_statement, name, try ast.addNodeList(&.{ first_statement, second_statement }));
    const root = try ast.addListNode(.program, name, try ast.addNodeList(&.{ binding, block }));
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
    };
    var global_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer global_names.deinit(allocator);
    try global_names.put(allocator, "x", 0);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ global_names, .empty };
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(0)), .kind = .variable_let, .declaration_span = name, .reference_count = 1 },
    };
    const symbol_ids = [_]?u32{ 0, 0, null, null, null, null, null };
    var references = [_]Reference{
        .{ .node_index = .none, .scope_id = @fromBackingInt(@intCast(0)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .declare = true }, .stmt_idx = 0, .scope_stmt_idx = 0 },
        .{ .node_index = reference_node, .scope_id = @fromBackingInt(@intCast(1)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true }, .stmt_idx = 1, .scope_stmt_idx = 1 },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 0);
    try scope_owner_map.put(allocator, @backingInt(block), 1);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const clean = try checkExact(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 0), clean.reference_scope_statement_alias);

    ast.nodes.items[@backingInt(first_statement)].data.unary.operand = reference_node;
    const aliased = try checkExact(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expect(aliased.reference_scope_statement_alias > 0);
    try std.testing.expect(!aliased.isClean());
}

test "exact identity audit keeps standalone strict binding leaves and duplicate reference evidence" {
    const a = std.testing.allocator;
    var ast = Ast.init(a, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const leaf = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const read = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const root = try ast.addListNode(.program, name, try ast.addNodeList(&.{ leaf, read }));
    var owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer owners.deinit(a);
    try owners.put(a, @backingInt(root), 0);
    const scopes = [_]Scope{.{ .parent = .none, .kind = .global, .is_strict = false }};
    const symbols = [_]Symbol{.{ .name = name, .scope_id = @fromBackingInt(0), .kind = .variable_let, .declaration_span = name }};
    const references = [_]Reference{
        .{ .node_index = read, .scope_id = @fromBackingInt(0), .symbol_id = @fromBackingInt(0), .flags = .{ .read = true } },
        .{ .node_index = read, .scope_id = @fromBackingInt(1), .symbol_id = @fromBackingInt(1), .flags = .{ .read = true } },
    };
    var reachable = try ast_walk.reachableSet(a, &ast, root);
    defer reachable.deinit(a);
    var declarations: OutputDeclarations = .{ .reachable = &reachable.present };
    defer declarations.deinit(a);
    var strict = try checkStrictImpl(a, &ast, root, 3, &.{ null, 0, null }, &symbols, &scopes, &owners, &references, null, null, true, null, null, null, .{ .identifiers = null, .declarations = &declarations });
    defer strict.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), declarations.forReachable(&reachable).?.count());
    var pruned = try ast_walk.reachableSet(a, &ast, root);
    defer pruned.deinit(a);
    try std.testing.expect(pruned.remove(@backingInt(leaf)));
    try std.testing.expect(declarations.forReachable(&pruned) == null);
    try std.testing.expectEqual(@as(usize, 2), strict.findings.items.len);
    try std.testing.expectEqual(StrictStatus.missing_binding, strict.findings.items[0].status);
    const finding = strict.findings.items[1];
    try std.testing.expectEqual(StrictStatus.duplicate_reference, finding.status);
    try std.testing.expectEqual(@as(?u32, 0), finding.reference_scope_id);
    try std.testing.expectEqual(@as(?u32, 0), finding.reference_symbol_id);
}

test "exact identity audit rejects one reference node used twice in one statement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const reference_node = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const binary = try ast.addNode(.{
        .tag = .binary_expression,
        .span = name,
        .data = .{ .binary = .{ .left = reference_node, .right = reference_node, .flags = 0 } },
    });
    const statement = try ast.addNode(.{
        .tag = .expression_statement,
        .span = name,
        .data = .{ .unary = .{ .operand = binary, .flags = 0 } },
    });
    const root = try ast.addListNode(.program, name, try ast.addNodeList(&.{ binding, statement }));
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
    };
    var global_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer global_names.deinit(allocator);
    try global_names.put(allocator, "x", 0);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){global_names};
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(0)), .kind = .variable_let, .declaration_span = name, .reference_count = 1 },
    };
    const symbol_ids = [_]?u32{ 0, 0, null, null, null };
    const references = [_]Reference{
        .{ .node_index = .none, .scope_id = @fromBackingInt(@intCast(0)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .declare = true }, .stmt_idx = 0 },
        .{ .node_index = reference_node, .scope_id = @fromBackingInt(@intCast(0)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true }, .stmt_idx = 1 },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 0);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.reference_node_use_alias);
    try std.testing.expect(!report.isClean());
    const alias = report.first_reference_node_use_alias orelse return error.MissingAlias;
    try std.testing.expectEqual(@backingInt(binary), alias.first_parent);
    try std.testing.expectEqual(@backingInt(binary), alias.additional_parent);

    // A shorthand export uses a single node for its two names. Each
    // additional specifier using the same leaf counts once.
    ast.nodes.items[@backingInt(binary)].tag = .export_specifier;
    const second = try ast.addNode(ast.getNode(binary));
    const third = try ast.addNode(ast.getNode(binary));
    const shared = try ast.addListNode(.program, name, try ast.addNodeList(&.{ binding, binary, second, third }));
    try scope_owner_map.put(allocator, @backingInt(shared), 0);
    const shared_ids = [_]?u32{ 0, 0, null, null, null, null, null, null };
    const aliases = try checkExact(
        allocator,
        &ast,
        shared,
        @intCast(ast.nodes.items.len),
        &shared_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 2), aliases.reference_node_use_alias);
    const shared_alias = aliases.first_reference_node_use_alias orelse return error.MissingAlias;
    try std.testing.expectEqual(@as(usize, 2), shared_alias.additional_uses);
    try std.testing.expectEqual(@backingInt(third), shared_alias.first_parent);
    try std.testing.expectEqual(@backingInt(second), shared_alias.additional_parent);
}

test "exact identity audit rejects a copied external reference shadowed in its output scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("Object");
    const source_global = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const copied_global = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{ binding, copied_global }) },
    });
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
    };
    var local_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer local_names.deinit(allocator);
    try local_names.put(allocator, "Object", 0);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ .empty, local_names };
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(1)), .kind = .variable_let, .declaration_span = name },
    };
    const symbol_ids = [_]?u32{ null, 0, null, null };
    const references = [_]Reference{
        .{ .node_index = .none, .scope_id = @fromBackingInt(@intCast(1)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .declare = true } },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 1);
    var unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer unresolved.deinit(allocator);
    try unresolved.put(allocator, @backingInt(source_global), {});
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer origins.deinit(allocator);
    try origins.put(allocator, @backingInt(copied_global), @backingInt(source_global));

    const report = try checkExact(
        allocator,
        &ast,
        root,
        1,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 0), report.external_references);
    try std.testing.expectEqual(@as(usize, 1), report.shadowed_external_reference);
    try std.testing.expect(!report.isClean());
    const quiet = try checkExactQuiet(allocator, &ast, root, 1, &symbol_ids, &symbols, &scopes, &scope_maps, &scope_owner_map, &references, &.{}, &.{}, &unresolved, &explicit_globals, &origins, .{ .require_declaration_anchors = false });
    try std.testing.expectEqualDeep(report, quiet);
    try std.testing.expect(!quiet.isClean());
    // This original negative fixture also lacks a declaration anchor. Quiet
    // mode must preserve that independent rejection, not forgive it as naming.
    try std.testing.expect(!quiet.hasCompleteOutputIdentityBeforeNames());
}

test "exact identity audit accepts a provenance-backed external at a known ordinary scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("Object");
    const external_ref = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const root = try ast.addListNode(.program, name, try ast.addNodeList(&.{external_ref}));
    const scopes = [_]Scope{.{ .parent = .none, .kind = .global, .is_strict = false }};
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){.empty};
    var owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer owners.deinit(allocator);
    try owners.put(allocator, @backingInt(root), 0);
    var unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer unresolved.deinit(allocator);
    try unresolved.put(allocator, @backingInt(external_ref), {});
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        &.{},
        &.{},
        &scopes,
        &scope_maps,
        &owners,
        &.{},
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.external_references);
    try std.testing.expectEqual(@as(usize, 0), report.unclassified_reference);
    try std.testing.expect(report.isClean());
}

test "exact identity audit treats an export-all namespace label as a module name" {
    const Parser = @import("../parser/parser.zig").Parser;
    const SemanticAnalyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "export * as ns from './dep';");
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    defer parser.deinit();
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_ts = true;
    analyzer.collect_unresolved_reference_nodes = true;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    const empty_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const empty_origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const report = try checkExact(
        allocator,
        &parser.ast,
        root,
        @intCast(parser.ast.nodes.items.len),
        analyzer.symbol_ids.items,
        analyzer.symbols.items,
        analyzer.scopes.items,
        analyzer.scope_maps.items,
        &analyzer.scope_owner_map,
        analyzer.references.items,
        &.{},
        &analyzer.helper_scope_map,
        &analyzer.unresolved_reference_nodes,
        &empty_nodes,
        &empty_origins,
    );
    try std.testing.expectEqual(@as(usize, 0), report.unclassified_reference);
    try std.testing.expect(report.isClean());
}

test "exact identity audit keeps a copied external unclassified inside with at a known scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("Object");
    const source_ref = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const copied_ref = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const parser_node_count = @backingInt(copied_ref);
    const object_span = try ast.addString("'scope'");
    const object = try ast.addNode(.{
        .tag = .string_literal,
        .span = object_span,
        .data = .{ .string_ref = object_span },
    });
    const body_statement = try ast.addNode(.{
        .tag = .expression_statement,
        .span = name,
        .data = .{ .unary = .{ .operand = copied_ref, .flags = 0 } },
    });
    const body = try ast.addListNode(.block_statement, name, try ast.addNodeList(&.{body_statement}));
    const with_statement = try ast.addNode(.{
        .tag = .with_statement,
        .span = name,
        .data = .{ .binary = .{ .left = object, .right = body, .flags = 0 } },
    });
    const root = try ast.addListNode(.program, name, try ast.addNodeList(&.{with_statement}));
    const scopes = [_]Scope{.{
        .parent = .none,
        .kind = .global,
        .is_strict = false,
        .subtree_has_with = true,
    }};
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){.empty};
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 0);
    var unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer unresolved.deinit(allocator);
    try unresolved.put(allocator, @backingInt(source_ref), {});
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer origins.deinit(allocator);
    try origins.put(allocator, @backingInt(copied_ref), @backingInt(source_ref));

    const report = try checkExact(
        allocator,
        &ast,
        root,
        parser_node_count,
        &.{},
        &.{},
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &.{},
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 0), report.external_references);
    try std.testing.expectEqual(@as(usize, 1), report.unclassified_reference);
    try std.testing.expectEqual(@backingInt(copied_ref), report.first_unclassified_reference.?.node_index);
}

test "exact identity audit keeps a copied external unclassified after direct eval" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const object_name = try ast.addString("Object");
    const source_ref = try makeTestIdentifierNode(&ast, .identifier_reference, object_name);
    const eval_name = try ast.addString("eval");
    const eval_ref = try makeTestIdentifierNode(&ast, .identifier_reference, eval_name);
    const eval_arg_span = try ast.addString("'var Object = 1'");
    const eval_arg = try ast.addNode(.{
        .tag = .string_literal,
        .span = eval_arg_span,
        .data = .{ .string_ref = eval_arg_span },
    });
    const eval_args = try ast.addNodeList(&.{eval_arg});
    const eval_extra = try ast.addExtras(&.{ @backingInt(eval_ref), eval_args.start, eval_args.len, 0 });
    const eval_call = try ast.addExtraNode(.call_expression, eval_name, eval_extra);
    const eval_statement = try ast.addNode(.{
        .tag = .expression_statement,
        .span = eval_name,
        .data = .{ .unary = .{ .operand = eval_call, .flags = 0 } },
    });
    const parser_node_count: u32 = @intCast(ast.nodes.items.len);
    const copied_ref = try makeTestIdentifierNode(&ast, .identifier_reference, object_name);
    const object_statement = try ast.addNode(.{
        .tag = .expression_statement,
        .span = object_name,
        .data = .{ .unary = .{ .operand = copied_ref, .flags = 0 } },
    });
    const root = try ast.addListNode(.program, object_name, try ast.addNodeList(&.{ eval_statement, object_statement }));
    const scopes = [_]Scope{.{
        .parent = .none,
        .kind = .global,
        .is_strict = false,
        .subtree_has_direct_eval = true,
    }};
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){.empty};
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 0);
    var unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer unresolved.deinit(allocator);
    try unresolved.put(allocator, @backingInt(source_ref), {});
    try unresolved.put(allocator, @backingInt(eval_ref), {});
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer origins.deinit(allocator);
    try origins.put(allocator, @backingInt(copied_ref), @backingInt(source_ref));

    const report = try checkExact(
        allocator,
        &ast,
        root,
        parser_node_count,
        &.{},
        &.{},
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &.{},
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.external_references);
    try std.testing.expectEqual(@as(usize, 1), report.unclassified_reference);
    try std.testing.expectEqual(@as(usize, 1), report.generated_references);
}

test "exact identity audit accepts an unresolved external when its scope path is absent but no binding can shadow it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("Object");
    const external_ref = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const scopes = [_]Scope{.{ .parent = .none, .kind = .global, .is_strict = false }};
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){.empty};
    const scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer unresolved.deinit(allocator);
    try unresolved.put(allocator, @backingInt(external_ref), {});
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        external_ref,
        @intCast(ast.nodes.items.len),
        &.{null},
        &.{},
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &.{},
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.external_references);
    try std.testing.expectEqual(@as(usize, 0), report.unclassified_reference);
    try std.testing.expect(report.isClean());
}

test "exact identity audit keeps an unknown-scope external unclassified if any lexical binding can shadow it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("Object");
    const external_ref = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    var nested_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer nested_names.deinit(allocator);
    try nested_names.put(allocator, "Object", 0);
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .function, .is_strict = false },
    };
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ .empty, nested_names };
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(1)), .kind = .variable_let, .declaration_span = name },
    };
    const symbol_ids = [_]?u32{null};
    const scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer unresolved.deinit(allocator);
    try unresolved.put(allocator, @backingInt(external_ref), {});
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        external_ref,
        @intCast(ast.nodes.items.len),
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &.{},
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 0), report.external_references);
    try std.testing.expectEqual(@as(usize, 1), report.unclassified_reference);
    try std.testing.expect(!report.isClean());
}

test "exact identity audit rejects a visible but non-innermost reference scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const ref_node = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const inner_list = try ast.addNodeList(&.{ref_node});
    const inner = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = inner_list },
    });
    const outer_list = try ast.addNodeList(&.{inner});
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = outer_list },
    });
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(1)), .kind = .block, .is_strict = false },
    };
    var outer_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer outer_names.deinit(allocator);
    try outer_names.put(allocator, "x", 0);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ .empty, outer_names, .empty };
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(1)), .kind = .variable_let, .declaration_span = name, .reference_count = 1 },
    };
    const symbol_ids = [_]?u32{ 0, null, null };
    // x는 outer_scope에서 보이고 여기서 이름 조회도 성공하지만, 실제
    // 참조 노드는 inner block 안에 있으므로 ScopeId는 2여야 한다.
    const references = [_]Reference{
        .{ .node_index = ref_node, .scope_id = @fromBackingInt(@intCast(1)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true } },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 1);
    try scope_owner_map.put(allocator, @backingInt(inner), 2);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.reference_scope_mismatch);
    try std.testing.expectEqual(@as(usize, 0), report.invisible_reference);
    try std.testing.expect(!report.isClean());
}

test "exact identity audit preserves a relocated source binding after its source scope owner is lowered away" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const ref_node = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const none = @backingInt(NodeIndex.none);
    const declarator_extra = try ast.addExtras(&.{ @backingInt(binding), none, none });
    const declarator = try ast.addNode(.{ .tag = .variable_declarator, .span = name, .data = .{ .extra = declarator_extra } });
    const declarators = try ast.addNodeList(&.{declarator});
    const declaration_extra = try ast.addExtras(&.{
        @backingInt(ast_mod.VariableDeclarationKind.@"var"),
        declarators.start,
        declarators.len,
    });
    const declaration = try ast.addNode(.{ .tag = .variable_declaration, .span = name, .data = .{ .extra = declaration_extra } });
    const root = try ast.addListNode(.block_statement, name, try ast.addNodeList(&.{ declaration, ref_node }));
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
    };
    var output_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer output_names.deinit(allocator);
    try output_names.put(allocator, "x", 0);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ output_names, .empty, .empty };
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(0)), .origin_scope = @fromBackingInt(@intCast(1)), .kind = .variable_let, .declaration_span = name, .reference_count = 1 },
    };
    var symbol_ids = try allocator.alloc(?u32, ast.nodes.items.len);
    @memset(symbol_ids, null);
    symbol_ids[@backingInt(binding)] = 0;
    symbol_ids[@backingInt(ref_node)] = 0;
    const references = [_]Reference{
        .{ .node_index = .none, .declaration_node_index = binding, .scope_id = @fromBackingInt(@intCast(0)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .declare = true } },
        .{ .node_index = ref_node, .scope_id = @fromBackingInt(@intCast(1)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true } },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 2);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 0), report.reference_scope_mismatch);
    try std.testing.expectEqual(@as(usize, 0), report.scope_resolution_mismatch);
    try std.testing.expectEqual(@as(usize, 0), report.invisible_reference);
    try std.testing.expect(report.isClean());
}

test "exact identity audit rejects retained source scope when output binding shadows it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const relocated_binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const shadow_binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const reference = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const none = @backingInt(NodeIndex.none);

    const relocated_declarator_extra = try ast.addExtras(&.{ @backingInt(relocated_binding), none, none });
    const relocated_declarator = try ast.addNode(.{
        .tag = .variable_declarator,
        .span = name,
        .data = .{ .extra = relocated_declarator_extra },
    });
    const relocated_declarators = try ast.addNodeList(&.{relocated_declarator});
    const relocated_declaration_extra = try ast.addExtras(&.{
        @backingInt(ast_mod.VariableDeclarationKind.@"var"),
        relocated_declarators.start,
        relocated_declarators.len,
    });
    const relocated_declaration = try ast.addNode(.{
        .tag = .variable_declaration,
        .span = name,
        .data = .{ .extra = relocated_declaration_extra },
    });

    const shadow_declarator_extra = try ast.addExtras(&.{ @backingInt(shadow_binding), none, none });
    const shadow_declarator = try ast.addNode(.{
        .tag = .variable_declarator,
        .span = name,
        .data = .{ .extra = shadow_declarator_extra },
    });
    const shadow_declarators = try ast.addNodeList(&.{shadow_declarator});
    const shadow_declaration_extra = try ast.addExtras(&.{
        @backingInt(ast_mod.VariableDeclarationKind.let),
        shadow_declarators.start,
        shadow_declarators.len,
    });
    const shadow_declaration = try ast.addNode(.{
        .tag = .variable_declaration,
        .span = name,
        .data = .{ .extra = shadow_declaration_extra },
    });
    const inner = try ast.addListNode(.block_statement, name, try ast.addNodeList(&.{ shadow_declaration, reference }));
    const root = try ast.addListNode(.block_statement, name, try ast.addNodeList(&.{ relocated_declaration, inner }));

    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(2)), .kind = .block, .is_strict = false },
    };
    var output_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer output_names.deinit(allocator);
    try output_names.put(allocator, "x", 0);
    var shadow_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer shadow_names.deinit(allocator);
    try shadow_names.put(allocator, "x", 1);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ output_names, .empty, .empty, shadow_names };
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(0)), .origin_scope = @fromBackingInt(@intCast(1)), .kind = .variable_let, .declaration_span = name, .reference_count = 1 },
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(3)), .kind = .variable_let, .declaration_span = name },
    };
    var symbol_ids = try allocator.alloc(?u32, ast.nodes.items.len);
    @memset(symbol_ids, null);
    symbol_ids[@backingInt(relocated_binding)] = 0;
    symbol_ids[@backingInt(shadow_binding)] = 1;
    symbol_ids[@backingInt(reference)] = 0;
    const references = [_]Reference{
        .{ .node_index = .none, .declaration_node_index = relocated_binding, .scope_id = @fromBackingInt(@intCast(0)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .declare = true } },
        .{ .node_index = .none, .declaration_node_index = shadow_binding, .scope_id = @fromBackingInt(@intCast(3)), .symbol_id = @fromBackingInt(@intCast(1)), .flags = .{ .declare = true } },
        .{ .node_index = reference, .scope_id = @fromBackingInt(@intCast(1)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true } },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 2);
    try scope_owner_map.put(allocator, @backingInt(inner), 3);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        @intCast(ast.nodes.items.len),
        symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.reference_scope_mismatch);
    try std.testing.expect(!report.isClean());
}

test "exact identity audit preserves generated catch symbols after state-machine lowering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("_caught");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const ref = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const none = @backingInt(NodeIndex.none);
    const declarator_extra = try ast.addExtras(&.{ @backingInt(binding), none, none });
    const declarator = try ast.addNode(.{ .tag = .variable_declarator, .span = name, .data = .{ .extra = declarator_extra } });
    const declarators = try ast.addNodeList(&.{declarator});
    const declaration_extra = try ast.addExtras(&.{
        @backingInt(ast_mod.VariableDeclarationKind.@"var"),
        declarators.start,
        declarators.len,
    });
    const declaration = try ast.addNode(.{ .tag = .variable_declaration, .span = name, .data = .{ .extra = declaration_extra } });
    const body = try ast.addNode(.{ .tag = .block_statement, .span = name, .data = .{ .list = try ast.addNodeList(&.{ declaration, ref }) } });
    const dead_catch = try ast.addNode(.{ .tag = .catch_clause, .span = name, .data = .{ .binary = .{ .left = .none, .right = .none, .flags = 0 } } });
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .catch_clause, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(1)), .kind = .block, .is_strict = false },
    };
    var catch_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer catch_names.deinit(allocator);
    try catch_names.put(allocator, "_caught", 0);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ .empty, catch_names, .empty };
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(1)), .kind = .catch_binding, .declaration_span = name, .reference_count = 1, .synthetic_name = "_caught" },
    };
    const symbol_ids = [_]?u32{ 0, 0, null, null, null };
    const references = [_]Reference{
        .{ .node_index = .none, .declaration_node_index = binding, .scope_id = @fromBackingInt(@intCast(1)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .declare = true } },
        .{ .node_index = ref, .scope_id = @fromBackingInt(@intCast(1)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true } },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(body), 2);
    try scope_owner_map.put(allocator, @backingInt(dead_catch), 1);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        body,
        0,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 0), report.reference_scope_mismatch);
    try std.testing.expectEqual(@as(usize, 0), report.missing_binding);
    try std.testing.expectEqual(@as(usize, 0), report.missing_reference);
}

test "exact identity audit rejects generated catch symbols while their owner remains" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("_caught");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const ref = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const body = try ast.addNode(.{ .tag = .block_statement, .span = name, .data = .{ .list = try ast.addNodeList(&.{ref}) } });
    const catch_clause = try ast.addNode(.{ .tag = .catch_clause, .span = name, .data = .{ .binary = .{ .left = binding, .right = body, .flags = 0 } } });
    const root = try ast.addListNode(.array_expression, name, try ast.addNodeList(&.{catch_clause}));
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .catch_clause, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(1)), .kind = .block, .is_strict = false },
    };
    var catch_names: std.StringHashMapUnmanaged(usize) = .empty;
    defer catch_names.deinit(allocator);
    try catch_names.put(allocator, "_caught", 0);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ .empty, catch_names, .empty };
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(1)), .kind = .catch_binding, .declaration_span = name, .reference_count = 1, .synthetic_name = "_caught" },
    };
    const symbol_ids = [_]?u32{ 0, 0, null, null };
    const references = [_]Reference{
        .{ .node_index = .none, .scope_id = @fromBackingInt(@intCast(1)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .declare = true } },
        .{ .node_index = ref, .scope_id = @fromBackingInt(@intCast(1)), .symbol_id = @fromBackingInt(@intCast(0)), .flags = .{ .read = true } },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(catch_clause), 1);
    try scope_owner_map.put(allocator, @backingInt(body), 2);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &symbol_ids,
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.reference_scope_mismatch);
    try std.testing.expectEqual(@as(usize, 0), report.invisible_reference);
}

test "exact identity audit requires generated class and switch scopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const span = try ast.addString("x");
    const discriminant = try ast.addNode(.{ .tag = .numeric_literal, .span = span, .data = .{ .none = 0 } });
    const no_cases = try ast.addNodeList(&.{});
    const switch_extra = try ast.addExtras(&.{ @backingInt(discriminant), no_cases.start, no_cases.len });
    const switch_node = try ast.addNode(.{
        .tag = .switch_statement,
        .span = span,
        .data = .{ .extra = switch_extra },
    });
    const class_extra = try ast.addExtras(&.{
        @backingInt(NodeIndex.none),
        @backingInt(NodeIndex.none),
        @backingInt(NodeIndex.none),
    });
    const class_node = try ast.addNode(.{
        .tag = .class_expression,
        .span = span,
        .data = .{ .extra = class_extra },
    });
    const list = try ast.addNodeList(&.{ switch_node, class_node });
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = span,
        .data = .{ .list = list },
    });
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
    };
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ .empty, .empty };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 1);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &.{},
        &.{},
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &.{},
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 2), report.scope_owner_mismatch);
    try std.testing.expect(!report.isClean());
}

test "exact identity audit rejects appended scopes without a reachable AST owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const empty_list = try ast.addNodeList(&.{});
    const statement = try ast.addNode(.{
        .tag = .empty_statement,
        .span = .EMPTY,
        .data = .{ .none = 0 },
    });
    const root_list = try ast.addNodeList(&.{statement});
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = .EMPTY,
        .data = .{ .list = root_list },
    });
    const stale_owner = try ast.addNode(.{
        .tag = .block_statement,
        .span = .EMPTY,
        .data = .{ .list = empty_list },
    });
    const generated_name = try ast.addString("generated");
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .block, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
    };
    var generated_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    try generated_scope_map.put(allocator, ast.getText(generated_name), 0);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ .empty, generated_scope_map };
    const symbols = [_]Symbol{
        .{ .name = generated_name, .scope_id = @fromBackingInt(@intCast(1)), .kind = .variable_let, .declaration_span = generated_name },
    };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 0);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const missing_owner = try checkExactWithScopeBoundary(
        allocator,
        &ast,
        root,
        3,
        &.{},
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &.{},
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
        1,
    );
    try std.testing.expectEqual(@as(usize, 1), missing_owner.scope_owner_mismatch);
    try std.testing.expectEqualStrings("generated-scope-owner-unreachable", missing_owner.first_scope_owner_mismatch.?.issue);
    try std.testing.expect(!missing_owner.isClean());

    // A stale mapping to an AST node removed from the root is not ownership
    // evidence for a transform-created scope.
    try scope_owner_map.put(allocator, @backingInt(stale_owner), 1);
    const stale_mapping = try checkExactWithScopeBoundary(
        allocator,
        &ast,
        root,
        3,
        &.{},
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &.{},
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
        1,
    );
    try std.testing.expectEqual(@as(usize, 1), stale_mapping.scope_owner_mismatch);
    try std.testing.expect(!stale_mapping.isClean());

    // A reachable non-scope AST node is not a valid owner either.
    try scope_owner_map.put(allocator, @backingInt(statement), 1);
    const wrong_owner_kind = try checkExactWithScopeBoundary(
        allocator,
        &ast,
        root,
        3,
        &.{},
        &symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &.{},
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
        1,
    );
    try std.testing.expect(wrong_owner_kind.scope_owner_mismatch >= 1);
    try std.testing.expect(!wrong_owner_kind.isClean());
}

test "exact identity audit rejects ownerless generated scopes that require lexical bindings" {
    const Case = struct {
        source: []const u8,
        owner_tag: Node.Tag,
        binding_name: []const u8,
    };
    const cases = [_]Case{
        .{ .source = "{ let value = 1; }", .owner_tag = .block_statement, .binding_name = "value" },
        .{ .source = "{ const value = 1; }", .owner_tag = .block_statement, .binding_name = "value" },
        .{ .source = "{ function value() {} }", .owner_tag = .block_statement, .binding_name = "value" },
        .{ .source = "{ class value {} }", .owner_tag = .block_statement, .binding_name = "value" },
        .{ .source = "{ a: b: c: d: e: f: g: h: i: j: function value() {} }", .owner_tag = .block_statement, .binding_name = "value" },
        .{ .source = "for (let value = 0;;) {}", .owner_tag = .for_statement, .binding_name = "value" },
        .{ .source = "for (let value of []) {}", .owner_tag = .for_of_statement, .binding_name = "value" },
        .{ .source = "for (const value in {}) {}", .owner_tag = .for_in_statement, .binding_name = "value" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var scanner = try Scanner.init(allocator, case.source);
        var parser = @import("../parser/parser.zig").Parser.init(allocator, &scanner);
        parser.configureFromExtension(".js");
        const root = try parser.parse();
        const Analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
        var sem = Analyzer.init(allocator, &parser.ast);
        try sem.analyze();
        try std.testing.expectEqual(@as(usize, 0), sem.errors.items.len);

        var owner_node: ?u32 = null;
        var owner_scope: ?u32 = null;
        var owners = sem.scope_owner_map.iterator();
        while (owners.next()) |entry| {
            if (entry.key_ptr.* >= parser.ast.nodes.items.len or entry.value_ptr.* >= sem.scope_maps.items.len) continue;
            if (parser.ast.nodes.items[entry.key_ptr.*].tag != case.owner_tag) continue;
            if (sem.scope_maps.items[entry.value_ptr.*].get(case.binding_name) == null) continue;
            owner_node = entry.key_ptr.*;
            owner_scope = entry.value_ptr.*;
            break;
        }
        const owner = owner_node orelse return error.MissingLexicalScopeOwner;
        const scope = owner_scope orelse return error.MissingLexicalScope;
        const parent_scope = sem.scopes.items[scope].parent.toIndex();
        const owner_map = &sem.scope_maps.items[scope];
        const binding_symbol = owner_map.get(case.binding_name) orelse return error.MissingLexicalSymbol;

        // Simulate a graph corruption where the AST retains a lexical owner
        // but the binding and any reads are incorrectly attached to its parent.
        _ = owner_map.remove(case.binding_name);
        try sem.scope_maps.items[parent_scope].put(allocator, case.binding_name, binding_symbol);
        sem.symbols.items[binding_symbol].scope_id = @fromBackingInt(parent_scope);
        sem.symbols.items[binding_symbol].origin_scope = @fromBackingInt(parent_scope);
        for (sem.references.items) |*reference| {
            if (@backingInt(reference.symbol_id) == binding_symbol) {
                reference.scope_id = @fromBackingInt(parent_scope);
            }
        }
        _ = sem.scope_owner_map.remove(owner);

        const empty_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
        const empty_origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        const report = try checkExactWithScopeBoundary(
            allocator,
            &parser.ast,
            root,
            0,
            sem.symbol_ids.items,
            sem.symbols.items,
            sem.scopes.items,
            sem.scope_maps.items,
            &sem.scope_owner_map,
            sem.references.items,
            &.{},
            &.{},
            &empty_nodes,
            &empty_nodes,
            &empty_origins,
            sem.scopes.items.len,
        );
        try std.testing.expectEqual(@as(usize, 1), report.scope_owner_mismatch);
        try std.testing.expectEqualStrings(
            "missing-owner-for-lexical-declaration",
            report.first_scope_owner_mismatch.?.issue,
        );
        try std.testing.expect(!report.isClean());
    }
}

test "exact identity audit permits ownerless generated wrappers without lexical bindings" {
    const cases = [_]struct { source: []const u8, owner_tag: Node.Tag }{
        .{ .source = "{ var value = 1; }", .owner_tag = .block_statement },
        .{ .source = "{}", .owner_tag = .block_statement },
        .{ .source = "for (;;) {}", .owner_tag = .for_statement },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var scanner = try Scanner.init(allocator, case.source);
        var parser = @import("../parser/parser.zig").Parser.init(allocator, &scanner);
        parser.configureFromExtension(".js");
        const root = try parser.parse();
        const Analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
        var sem = Analyzer.init(allocator, &parser.ast);
        try sem.analyze();
        try std.testing.expectEqual(@as(usize, 0), sem.errors.items.len);

        var owner: ?u32 = null;
        var owners = sem.scope_owner_map.iterator();
        while (owners.next()) |entry| {
            if (entry.key_ptr.* < parser.ast.nodes.items.len and
                parser.ast.nodes.items[entry.key_ptr.*].tag == case.owner_tag)
            {
                owner = entry.key_ptr.*;
                break;
            }
        }
        _ = sem.scope_owner_map.remove(owner orelse return error.MissingStructuralOwner);

        const empty_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
        const empty_origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        const report = try checkExactWithScopeBoundary(
            allocator,
            &parser.ast,
            root,
            0,
            sem.symbol_ids.items,
            sem.symbols.items,
            sem.scopes.items,
            sem.scope_maps.items,
            &sem.scope_owner_map,
            sem.references.items,
            &.{},
            &.{},
            &empty_nodes,
            &empty_nodes,
            &empty_origins,
            sem.scopes.items.len,
        );
        try std.testing.expectEqual(@as(usize, 0), report.scope_owner_mismatch);
        try std.testing.expect(report.isClean());
    }
}

test "generated lexical-scope detection fails closed on malformed declaration wrappers" {
    var ast = Ast.init(std.testing.allocator, "");
    defer ast.deinit();

    const malformed_wrapper = try ast.addNode(.{
        .tag = .flow_component_wrapper,
        .span = .EMPTY,
        .data = .{ .extra = std.math.maxInt(u32) },
    });
    try std.testing.expect(statementRequiresLexicalScopeOwner(&ast, @backingInt(malformed_wrapper)));

    const malformed_block = try ast.addNode(.{
        .tag = .block_statement,
        .span = .EMPTY,
        .data = .{ .list = .{ .start = std.math.maxInt(u32), .len = 1 } },
    });
    try std.testing.expect(generatedOwnerlessScopeRequiresOwner(&ast, @backingInt(malformed_block), .block_statement));
}

test "exact identity audit rejects over-strict lexical scopes at ten nesting depths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const nested_block_counts = [_]usize{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    for (nested_block_counts) |block_count| {
        var ast = Ast.init(allocator, "");
        const empty_statement = try ast.addNode(.{
            .tag = .empty_statement,
            .span = .EMPTY,
            .data = .{ .none = 0 },
        });
        const block_nodes = try allocator.alloc(NodeIndex, block_count);
        var child = empty_statement;
        var block_index = block_count;
        while (block_index > 0) {
            block_index -= 1;
            const list = try ast.addNodeList(&.{child});
            block_nodes[block_index] = try ast.addNode(.{
                .tag = .block_statement,
                .span = .EMPTY,
                .data = .{ .list = list },
            });
            child = block_nodes[block_index];
        }
        const root_list = try ast.addNodeList(&.{child});
        const root = try ast.addNode(.{
            .tag = .program,
            .span = .EMPTY,
            .data = .{ .list = root_list },
        });

        const scopes = try allocator.alloc(Scope, block_count + 1);
        scopes[0] = .{ .parent = .none, .kind = .global, .is_strict = false };
        for (block_nodes, 0..) |_, index| {
            scopes[index + 1] = .{
                .parent = @fromBackingInt(@intCast(index)),
                .kind = .block,
                .is_strict = false,
            };
        }
        const scope_maps = try allocator.alloc(std.StringHashMapUnmanaged(usize), scopes.len);
        for (scope_maps) |*scope_map| scope_map.* = .empty;
        const symbol_ids = try allocator.alloc(?u32, ast.nodes.items.len);
        @memset(symbol_ids, null);
        var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        try scope_owner_map.put(allocator, @backingInt(root), 0);
        for (block_nodes, 0..) |block, index| {
            try scope_owner_map.put(allocator, @backingInt(block), @intCast(index + 1));
        }
        const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
        const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
        const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

        const correct = try checkExactWithScopeBoundary(
            allocator,
            &ast,
            root,
            @intCast(ast.nodes.items.len),
            symbol_ids,
            &.{},
            scopes,
            scope_maps,
            &scope_owner_map,
            &.{},
            &.{},
            &.{},
            &unresolved,
            &explicit_globals,
            &origins,
            scopes.len - 1,
        );
        try std.testing.expectEqual(@as(usize, 0), correct.scope_strictness_mismatch);

        scopes[block_count].is_strict = true;
        const hostile = try checkExactWithScopeBoundary(
            allocator,
            &ast,
            root,
            @intCast(ast.nodes.items.len),
            symbol_ids,
            &.{},
            scopes,
            scope_maps,
            &scope_owner_map,
            &.{},
            &.{},
            &.{},
            &unresolved,
            &explicit_globals,
            &origins,
            scopes.len - 1,
        );
        try std.testing.expectEqual(@as(usize, 1), hostile.scope_strictness_mismatch);
        const finding = hostile.first_scope_strictness_mismatch.?;
        try std.testing.expectEqual(@as(u32, @intCast(block_count)), finding.scope_id);
        try std.testing.expectEqual(@as(?u32, @intCast(block_count - 1)), finding.parent_scope_id);
        try std.testing.expectEqualStrings(
            "lexical-scope-must-match-parent-strictness",
            finding.issue,
        );
    }

    for ([_]ScopeKind{ .switch_block, .catch_clause }) |kind| {
        var ast = Ast.init(allocator, "");
        const root_list = try ast.addNodeList(&.{});
        const root = try ast.addNode(.{
            .tag = .program,
            .span = .EMPTY,
            .data = .{ .list = root_list },
        });
        const scopes = [_]Scope{
            .{ .parent = .none, .kind = .global, .is_strict = false },
            .{ .parent = @fromBackingInt(@intCast(0)), .kind = kind, .is_strict = false },
        };
        const scope_maps = [_]std.StringHashMapUnmanaged(usize){ .empty, .empty };
        var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        try scope_owner_map.put(allocator, @backingInt(root), 0);
        const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
        const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
        const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        var hostile_scopes = scopes;
        hostile_scopes[1].is_strict = true;
        const hostile = try checkExactWithScopeBoundary(
            allocator,
            &ast,
            root,
            @intCast(ast.nodes.items.len),
            &.{},
            &.{},
            &hostile_scopes,
            &scope_maps,
            &scope_owner_map,
            &.{},
            &.{},
            &.{},
            &unresolved,
            &explicit_globals,
            &origins,
            1,
        );
        try std.testing.expectEqual(@as(usize, 1), hostile.scope_strictness_mismatch);
        const finding = hostile.first_scope_strictness_mismatch.?;
        try std.testing.expectEqual(@as(u32, 1), finding.scope_id);
        try std.testing.expectEqual(@as(?u32, 0), finding.parent_scope_id);
        try std.testing.expectEqualStrings(
            "lexical-scope-must-match-parent-strictness",
            finding.issue,
        );
    }
}

test "exact identity audit excludes statement labels from variable references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const label_span = try ast.addString("outer");
    const label = try makeTestIdentifierNode(&ast, .identifier_reference, label_span);
    const break_node = try ast.addNode(.{
        .tag = .break_statement,
        .span = label_span,
        .data = .{ .unary = .{ .operand = label, .flags = 0 } },
    });
    const continue_label = try makeTestIdentifierNode(&ast, .identifier_reference, label_span);
    const continue_node = try ast.addNode(.{
        .tag = .continue_statement,
        .span = label_span,
        .data = .{ .unary = .{ .operand = continue_label, .flags = 0 } },
    });
    const labeled_name = try makeTestIdentifierNode(&ast, .identifier_reference, label_span);
    const empty_statement = try ast.addNode(.{
        .tag = .empty_statement,
        .span = label_span,
        .data = .{ .none = 0 },
    });
    const labeled_statement = try ast.addNode(.{
        .tag = .labeled_statement,
        .span = label_span,
        .data = .{ .binary = .{ .left = labeled_name, .right = empty_statement, .flags = 0 } },
    });
    const list = try ast.addNodeList(&.{ break_node, continue_node, labeled_statement });
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = label_span,
        .data = .{ .list = list },
    });
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .block, .is_strict = false },
    };
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ .{}, .{} };
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 1);
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &.{},
        &.{},
        &scopes,
        &scope_maps,
        &scope_owner_map,
        &.{},
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 0), report.missing_binding);
    try std.testing.expectEqual(@as(usize, 0), report.unclassified_reference);
    try std.testing.expect(report.isClean());
}

test "exact identity audit checks JSX component roots and skips intrinsic, property, and attribute names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const lower_root_name = try ast.addString("component");
    const lower_root = try makeTestIdentifierNode(&ast, .jsx_identifier, lower_root_name);
    const member_name = try ast.addString("Panel");
    const member = try makeTestIdentifierNode(&ast, .jsx_identifier, member_name);
    const member_expr = try ast.addNode(.{
        .tag = .jsx_member_expression,
        .span = lower_root_name,
        .data = .{ .binary = .{ .left = lower_root, .right = member, .flags = 0 } },
    });
    const intrinsic_name = try ast.addString("div");
    const intrinsic = try makeTestIdentifierNode(&ast, .jsx_identifier, intrinsic_name);
    const attribute_name = try ast.addString("Component");
    const attribute = try makeTestIdentifierNode(&ast, .jsx_identifier, attribute_name);
    const attribute_node = try ast.addNode(.{
        .tag = .jsx_attribute,
        .span = attribute_name,
        .data = .{ .binary = .{ .left = attribute, .right = .none, .flags = 0 } },
    });
    const list = try ast.addNodeList(&.{ member_expr, intrinsic, attribute_node });
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = lower_root_name,
        .data = .{ .list = list },
    });
    const scopes = [_]Scope{.{ .parent = .none, .kind = .global, .is_strict = false }};
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){.empty};
    const symbols: []const Symbol = &.{};
    const references: []const Reference = &.{};
    const scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        0,
        &.{},
        symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        references,
        &.{},
        &.{},
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 1), report.generated_references);
    try std.testing.expectEqual(@as(usize, 1), report.unclassified_reference);
}

test "exact identity audit requires node provenance for external references and IDs for bindings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const global_name = try ast.addString("Object");
    const source_global = try makeTestIdentifierNode(&ast, .identifier_reference, global_name);
    const copied_global = try makeTestIdentifierNode(&ast, .identifier_reference, global_name);
    const explicit_global = try makeTestIdentifierNode(&ast, .identifier_reference, global_name);
    const unproven_global = try makeTestIdentifierNode(&ast, .identifier_reference, global_name);
    const synthetic_name = try ast.addString("_temp");
    const unbound_binding = try makeTestIdentifierNode(&ast, .binding_identifier, synthetic_name);
    const different_global_name = try ast.addString("DifferentGlobal");
    const different_global = try makeTestIdentifierNode(&ast, .identifier_reference, different_global_name);
    const list = try ast.addNodeList(&.{ source_global, copied_global, explicit_global, unproven_global, unbound_binding, different_global });
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = global_name,
        .data = .{ .list = list },
    });
    const symbols: []const Symbol = &.{};
    const symbol_ids = [_]?u32{ null, null, null, null, null, null };
    const scopes = [_]Scope{.{ .parent = .none, .kind = .block, .is_strict = false }};
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){.empty};
    const references: []const Reference = &.{};
    var unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    try unresolved.put(allocator, @backingInt(source_global), {});
    var explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    try explicit_globals.put(allocator, @backingInt(explicit_global), {});
    var origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    try origins.put(allocator, @backingInt(copied_global), @backingInt(source_global));
    try origins.put(allocator, @backingInt(different_global), @backingInt(source_global));
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer scope_owner_map.deinit(allocator);
    try scope_owner_map.put(allocator, @backingInt(root), 0);
    const helper_refs: []const u32 = &.{};
    const helper_scopes: std.StringHashMapUnmanaged(usize) = .empty;

    const report = try checkExact(
        allocator,
        &ast,
        root,
        1,
        &symbol_ids,
        symbols,
        &scopes,
        &scope_maps,
        &scope_owner_map,
        references,
        helper_refs,
        &helper_scopes,
        &unresolved,
        &explicit_globals,
        &origins,
    );
    try std.testing.expectEqual(@as(usize, 3), report.external_references);
    try std.testing.expectEqual(@as(usize, 2), report.unclassified_reference);
    try std.testing.expectEqual(@as(usize, 1), report.missing_binding);
    try std.testing.expect(!report.isClean());
}

test "post-minify audit rejects IDs outside their symbol tables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();

    const name = try ast.addString("value");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const reference = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{ binding, reference }) },
    });
    const actual = [_]?u32{ 7, 7, null };
    const resolved = [_]?u32{ 2, 2, null };
    const helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    const empty_markers: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const empty_class_symbols: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &.{},
        &.{},
        &.{},
        &.{},
        &helper_scope_map,
        &empty_markers,
        &empty_markers,
        &empty_class_symbols,
        &empty_class_symbols,
    );
    try std.testing.expectEqual(@as(usize, 1), report.invalid_binding_id);
    try std.testing.expectEqual(@as(usize, 1), report.invalid_reference_id);
    try std.testing.expect(!report.isClean());
}

test "post-minify audit rejects out-of-range class-self and helper IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();

    const name = try ast.addString("value");
    const reference = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const body = try ast.addNode(.{
        .tag = .class_body,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{}) },
    });
    const class_extra = try ast.addExtras(&.{
        @backingInt(NodeIndex.none),
        @backingInt(NodeIndex.none),
        @backingInt(body),
        @backingInt(NodeIndex.none),
        0,
        0,
        0,
        0,
    });
    const class = try ast.addNode(.{
        .tag = .class_expression,
        .span = name,
        .data = .{ .extra = class_extra },
    });
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{ reference, class }) },
    });

    const actual = [_]?u32{ null, null, null, null };
    const resolved = actual;
    var helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer helper_scope_map.deinit(allocator);
    try helper_scope_map.put(allocator, "value", 7);
    var actual_class_self: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer actual_class_self.deinit(allocator);
    try actual_class_self.put(allocator, @backingInt(class), 7);
    var resolved_class_self: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer resolved_class_self.deinit(allocator);
    try resolved_class_self.put(allocator, @backingInt(class), 2);
    const empty_markers: std.AutoHashMapUnmanaged(u32, void) = .empty;

    const report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &.{},
        &.{},
        &.{},
        &.{},
        &helper_scope_map,
        &empty_markers,
        &empty_markers,
        &actual_class_self,
        &resolved_class_self,
    );
    try std.testing.expectEqual(@as(usize, 1), report.invalid_binding_id);
    try std.testing.expectEqual(@as(usize, 1), report.invalid_reference_id);
    try std.testing.expect(!report.isClean());
}

test "post-minify audit accepts an alias read rebound to a surviving binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();

    const name = try ast.addString("parameter");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const reference = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const list = try ast.addNodeList(&.{ binding, reference });
    const root = try ast.addNode(.{ .tag = .block_statement, .span = name, .data = .{ .list = list } });
    var actual = [_]?u32{ 7, 7, null };
    var resolved = [_]?u32{ 2, 2, null };
    actual[@backingInt(binding)] = 7;
    actual[@backingInt(reference)] = 7;
    resolved[@backingInt(binding)] = 2;
    resolved[@backingInt(reference)] = 2;

    const actual_symbols = makePostMinifyTestSymbolTable(8, try ast.addString("__actual_filler"));
    const resolved_symbols = makePostMinifyTestSymbolTable(3, try ast.addString("__resolved_filler"));
    const empty_helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    const empty_markers: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const empty_class_symbols: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const report = try checkPostMinify(allocator, &ast, root, &actual, &resolved, &actual_symbols, &resolved_symbols, &.{}, &.{}, &empty_helper_scope_map, &empty_markers, &empty_markers, &empty_class_symbols, &empty_class_symbols);
    try std.testing.expect(report.isClean());
    try std.testing.expectEqual(@as(usize, 1), report.bindings_checked);
    try std.testing.expectEqual(@as(usize, 1), report.references_checked);
}

test "post-minify audit ignores symbol-bearing static keys but checks property values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();

    const name = try ast.addString("value");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const key = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const value = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const property = try ast.addNode(.{
        .tag = .object_property,
        .span = name,
        .data = .{ .binary = .{ .left = key, .right = value, .flags = 0 } },
    });
    const properties = try ast.addNodeList(&.{property});
    const object = try ast.addNode(.{
        .tag = .object_expression,
        .span = name,
        .data = .{ .list = properties },
    });
    const statements = try ast.addNodeList(&.{ binding, object });
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = statements },
    });

    const actual_symbols = makePostMinifyTestSymbolTable(8, try ast.addString("__actual_filler"));
    const resolved_symbols = makePostMinifyTestSymbolTable(4, try ast.addString("__resolved_filler"));
    var actual = [_]?u32{ 7, 7, 7, null, null, null };
    var resolved = [_]?u32{ 2, null, 2, null, null, null };
    const empty_helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    const empty_markers: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const empty_class_symbols: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &actual_symbols,
        &resolved_symbols,
        &.{},
        &.{},
        &empty_helper_scope_map,
        &empty_markers,
        &empty_markers,
        &empty_class_symbols,
        &empty_class_symbols,
    );
    try std.testing.expect(report.isClean());
    try std.testing.expectEqual(@as(usize, 1), report.references_checked);

    actual[@backingInt(value)] = null;
    report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &actual_symbols,
        &resolved_symbols,
        &.{},
        &.{},
        &empty_helper_scope_map,
        &empty_markers,
        &empty_markers,
        &empty_class_symbols,
        &empty_class_symbols,
    );
    try std.testing.expectEqual(@as(usize, 1), report.missing_reference_id);
    try std.testing.expect(!report.isClean());

    // A bad value identity must still fail; skipping the static key must not
    // make the real property-value reference invisible to the gate.
    actual[@backingInt(value)] = 7;
    resolved[@backingInt(value)] = 3;
    report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &actual_symbols,
        &resolved_symbols,
        &.{},
        &.{},
        &empty_helper_scope_map,
        &empty_markers,
        &empty_markers,
        &empty_class_symbols,
        &empty_class_symbols,
    );
    try std.testing.expectEqual(@as(usize, 1), report.wrong_reference_target);
    try std.testing.expect(!report.isClean());
}

test "post-minify audit rejects a reference to an erased alias symbol" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();

    const name = try ast.addString("parameter");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const reference = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const list = try ast.addNodeList(&.{ binding, reference });
    const root = try ast.addNode(.{ .tag = .block_statement, .span = name, .data = .{ .list = list } });
    var actual = [_]?u32{ 7, 9, null };
    var resolved = [_]?u32{ 2, 2, null };
    actual[@backingInt(binding)] = 7;
    actual[@backingInt(reference)] = 9;
    resolved[@backingInt(binding)] = 2;
    resolved[@backingInt(reference)] = 2;

    const actual_symbols = makePostMinifyTestSymbolTable(10, try ast.addString("__actual_filler"));
    const resolved_symbols = makePostMinifyTestSymbolTable(3, try ast.addString("__resolved_filler"));
    const empty_helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    const empty_markers: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const empty_class_symbols: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const report = try checkPostMinify(allocator, &ast, root, &actual, &resolved, &actual_symbols, &resolved_symbols, &.{}, &.{}, &empty_helper_scope_map, &empty_markers, &empty_markers, &empty_class_symbols, &empty_class_symbols);
    try std.testing.expectEqual(@as(usize, 1), report.dangling_reference_id);
    try std.testing.expect(!report.isClean());
}

test "post-minify audit rejects a reference mapped to the wrong shadowed binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();

    const name = try ast.addString("x");
    const outer = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const inner = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const reference = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const list = try ast.addNodeList(&.{ outer, inner, reference });
    const root = try ast.addNode(.{ .tag = .block_statement, .span = name, .data = .{ .list = list } });
    var actual = [_]?u32{ 3, 4, 3, null };
    var resolved = [_]?u32{ 10, 11, 11, null };
    actual[@backingInt(outer)] = 3;
    actual[@backingInt(inner)] = 4;
    actual[@backingInt(reference)] = 3;
    resolved[@backingInt(outer)] = 10;
    resolved[@backingInt(inner)] = 11;
    resolved[@backingInt(reference)] = 11;

    const actual_symbols = makePostMinifyTestSymbolTable(5, try ast.addString("__actual_filler"));
    const resolved_symbols = makePostMinifyTestSymbolTable(12, try ast.addString("__resolved_filler"));
    const empty_helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    const empty_markers: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const empty_class_symbols: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const report = try checkPostMinify(allocator, &ast, root, &actual, &resolved, &actual_symbols, &resolved_symbols, &.{}, &.{}, &empty_helper_scope_map, &empty_markers, &empty_markers, &empty_class_symbols, &empty_class_symbols);
    try std.testing.expectEqual(@as(usize, 1), report.wrong_reference_target);
    try std.testing.expect(!report.isClean());
}

test "post-minify audit rejects a helper reference shadowed by a source binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();

    const name = try ast.addString("helper");
    const local_binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const helper_reference = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{ local_binding, helper_reference }) },
    });

    // The transform graph says this reference targets the injected helper
    // (SID 0), while a fresh resolution of the emitted spelling targets the
    // same-name source binding (SID 1). The helper fast path must not hide the
    // changed lexical target.
    const actual = [_]?u32{ 1, 0, null };
    const resolved = [_]?u32{ 1, 1, null };
    const symbols = [_]Symbol{
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(0)), .kind = .import_binding, .declaration_span = name },
        .{ .name = name, .scope_id = @fromBackingInt(@intCast(0)), .kind = .variable_let, .declaration_span = name },
    };
    var helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer helper_scope_map.deinit(allocator);
    try helper_scope_map.put(allocator, "helper", 0);
    const helper_nodes = [_]u32{@backingInt(helper_reference)};
    const empty_markers: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const empty_class_symbols: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &symbols,
        &symbols,
        &.{},
        &helper_nodes,
        &helper_scope_map,
        &empty_markers,
        &empty_markers,
        &empty_class_symbols,
        &empty_class_symbols,
    );
    try std.testing.expectEqual(@as(usize, 1), report.wrong_reference_target);
    try std.testing.expect(!report.isClean());

    // The name-to-SID helper mapping also classifies an unmarked reference as
    // a helper. It must receive the same output-resolution check.
    const inferred_helper_report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &symbols,
        &symbols,
        &.{},
        &.{},
        &helper_scope_map,
        &empty_markers,
        &empty_markers,
        &empty_class_symbols,
        &empty_class_symbols,
    );
    try std.testing.expectEqual(@as(usize, 1), inferred_helper_report.wrong_reference_target);
    try std.testing.expect(!inferred_helper_report.isClean());
}

test "post-minify audit checks a helper reference under its exact output alias" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();

    const source_name = try ast.addString("sourceHelper");
    const helper_alias = try ast.addString("helperAlias");
    const local_binding = try makeTestIdentifierNode(&ast, .binding_identifier, source_name);
    const helper_reference = try makeTestIdentifierNode(&ast, .identifier_reference, helper_alias);
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = source_name,
        .data = .{ .list = try ast.addNodeList(&.{ local_binding, helper_reference }) },
    });

    const actual = [_]?u32{ 1, 0, null };
    const resolved = [_]?u32{ 1, null, null };
    const symbols = [_]Symbol{
        .{
            .name = helper_alias,
            .scope_id = @fromBackingInt(@intCast(0)),
            .kind = .import_binding,
            .declaration_span = helper_alias,
            .synthetic_kind = .runtime_helper_preamble,
            .synthetic_name = "helperAlias",
        },
        .{
            .name = source_name,
            .scope_id = @fromBackingInt(@intCast(0)),
            .kind = .variable_let,
            .declaration_span = source_name,
        },
    };
    var helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer helper_scope_map.deinit(allocator);
    try helper_scope_map.put(allocator, "helperAlias", 0);
    const helper_nodes = [_]u32{@backingInt(helper_reference)};
    const empty_markers: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const empty_class_symbols: std.AutoHashMapUnmanaged(u32, u32) = .empty;

    const clean_alias_report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &symbols,
        &symbols,
        &.{},
        &helper_nodes,
        &helper_scope_map,
        &empty_markers,
        &empty_markers,
        &empty_class_symbols,
        &empty_class_symbols,
    );
    try std.testing.expectEqual(@as(usize, 1), clean_alias_report.helper_references);
    try std.testing.expect(clean_alias_report.isClean());

    // If the selected output alias is mutated to a source binding's spelling,
    // fresh output resolution must catch that shadow even though the transform
    // graph still points at the exact helper SymbolId.
    var shadow_ast = Ast.init(allocator, "");
    defer shadow_ast.deinit();
    const shadow_name = try shadow_ast.addString("helperAlias");
    const shadow_binding = try makeTestIdentifierNode(&shadow_ast, .binding_identifier, shadow_name);
    const shadow_reference = try makeTestIdentifierNode(&shadow_ast, .identifier_reference, shadow_name);
    const shadow_root = try shadow_ast.addNode(.{
        .tag = .block_statement,
        .span = shadow_name,
        .data = .{ .list = try shadow_ast.addNodeList(&.{ shadow_binding, shadow_reference }) },
    });
    const shadow_actual = [_]?u32{ 1, 0, null };
    const shadow_resolved = [_]?u32{ 1, 1, null };
    const shadow_symbols = [_]Symbol{
        .{
            .name = shadow_name,
            .scope_id = @fromBackingInt(@intCast(0)),
            .kind = .import_binding,
            .declaration_span = shadow_name,
            .synthetic_kind = .runtime_helper_preamble,
            .synthetic_name = "helperAlias",
        },
        .{
            .name = shadow_name,
            .scope_id = @fromBackingInt(@intCast(0)),
            .kind = .variable_let,
            .declaration_span = shadow_name,
        },
    };
    var shadow_helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer shadow_helper_scope_map.deinit(allocator);
    try shadow_helper_scope_map.put(allocator, "helperAlias", 0);
    const shadow_helper_nodes = [_]u32{@backingInt(shadow_reference)};
    const shadow_report = try checkPostMinify(
        allocator,
        &shadow_ast,
        shadow_root,
        &shadow_actual,
        &shadow_resolved,
        &shadow_symbols,
        &shadow_symbols,
        &.{},
        &shadow_helper_nodes,
        &shadow_helper_scope_map,
        &empty_markers,
        &empty_markers,
        &empty_class_symbols,
        &empty_class_symbols,
    );
    try std.testing.expectEqual(@as(usize, 1), shadow_report.wrong_reference_target);
    try std.testing.expect(!shadow_report.isClean());
}

test "post-minify audit requires exact class self mapping before fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();

    const name = try ast.addString("C");
    const outer_binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const self_reference = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const body = try ast.addNode(.{
        .tag = .class_body,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{self_reference}) },
    });
    const class_extra = try ast.addExtras(&.{
        @backingInt(outer_binding),
        @backingInt(NodeIndex.none),
        @backingInt(body),
        @backingInt(NodeIndex.none),
        0,
        0,
        0,
        0,
    });
    const class = try ast.addNode(.{
        .tag = .class_declaration,
        .span = name,
        .data = .{ .extra = class_extra },
    });
    const root = try ast.addNode(.{
        .tag = .program,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{class}) },
    });

    const outer_symbol: Symbol = .{
        .name = name,
        .scope_id = @fromBackingInt(@intCast(0)),
        .kind = .class_decl,
        .declaration_span = name,
    };
    const inner_symbol = outer_symbol;
    const actual_symbols = [_]Symbol{ outer_symbol, inner_symbol };
    var resolved_symbols: [12]Symbol = undefined;
    const filler: Symbol = .{
        .name = name,
        .scope_id = @fromBackingInt(@intCast(0)),
        .kind = .variable_const,
        .declaration_span = name,
    };
    for (&resolved_symbols) |*symbol| symbol.* = filler;
    resolved_symbols[10] = outer_symbol;
    resolved_symbols[11] = inner_symbol;

    // The class self map is missing from the freshly resolved graph. Generic
    // declaration matching sees identical class name/span/kind for the outer
    // declaration and inner self-binding, so it must not make either mapping
    // ambiguous and accept a self reference resolved to the outer binding.
    const actual = [_]?u32{ 0, 1, null, null, null };
    const resolved = [_]?u32{ 10, 10, null, null, null };
    var actual_class_self: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer actual_class_self.deinit(allocator);
    try actual_class_self.put(allocator, @backingInt(class), 1);
    var resolved_class_self: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer resolved_class_self.deinit(allocator);
    try resolved_class_self.put(allocator, @backingInt(class), 11);
    const helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    const empty_markers: std.AutoHashMapUnmanaged(u32, void) = .empty;

    const wrong_target_report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &actual_symbols,
        &resolved_symbols,
        &.{},
        &.{},
        &helper_scope_map,
        &empty_markers,
        &empty_markers,
        &actual_class_self,
        &resolved_class_self,
    );
    try std.testing.expectEqual(@as(usize, 1), wrong_target_report.wrong_reference_target);
    try std.testing.expect(!wrong_target_report.isClean());

    // If the inner self owner mapping itself is absent, the generic
    // declaration matcher must not infer it from the duplicate outer-class
    // spelling/span and allow the wrong target above to pass.
    const missing_resolved_class_self: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &actual_symbols,
        &resolved_symbols,
        &.{},
        &.{},
        &helper_scope_map,
        &empty_markers,
        &empty_markers,
        &actual_class_self,
        &missing_resolved_class_self,
    );
    try std.testing.expectEqual(@as(usize, 1), report.missing_binding_id);
    try std.testing.expect(!report.isClean());
}

test "post-minify audit accepts class self relocated to an exact wrapper binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();

    const name = try ast.addString("C");
    const wrapper_binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const self_reference = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const body = try ast.addNode(.{
        .tag = .class_body,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{self_reference}) },
    });
    const class_extra = try ast.addExtras(&.{
        @backingInt(NodeIndex.none),
        @backingInt(NodeIndex.none),
        @backingInt(body),
        @backingInt(NodeIndex.none),
        0,
        0,
        0,
        0,
    });
    const class = try ast.addNode(.{
        .tag = .class_expression,
        .span = name,
        .data = .{ .extra = class_extra },
    });
    const root = try ast.addNode(.{
        .tag = .block_statement,
        .span = name,
        .data = .{ .list = try ast.addNodeList(&.{ wrapper_binding, class }) },
    });

    const actual = [_]?u32{ 1, 1, null, null, null };
    const resolved = [_]?u32{ 10, 10, null, null, null };
    const actual_symbols = makePostMinifyTestSymbolTable(2, name);
    const resolved_symbols = makePostMinifyTestSymbolTable(11, name);
    var actual_class_self: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer actual_class_self.deinit(allocator);
    try actual_class_self.put(allocator, @backingInt(class), 1);
    const missing_resolved_class_self: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    const empty_markers: std.AutoHashMapUnmanaged(u32, void) = .empty;

    const report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &actual_symbols,
        &resolved_symbols,
        &.{},
        &.{},
        &helper_scope_map,
        &empty_markers,
        &empty_markers,
        &actual_class_self,
        &missing_resolved_class_self,
    );
    try std.testing.expect(report.isClean());

    // Without the direct wrapper binding, the same missing owner map must
    // remain an error; the span/name fallback is insufficient evidence.
    var missing_wrapper_binding = actual;
    missing_wrapper_binding[@backingInt(wrapper_binding)] = null;
    var missing_wrapper_resolution = resolved;
    missing_wrapper_resolution[@backingInt(wrapper_binding)] = null;
    const unproven_report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &missing_wrapper_binding,
        &missing_wrapper_resolution,
        &actual_symbols,
        &resolved_symbols,
        &.{},
        &.{},
        &helper_scope_map,
        &empty_markers,
        &empty_markers,
        &actual_class_self,
        &missing_resolved_class_self,
    );
    try std.testing.expect(unproven_report.missing_binding_id > 0);
    try std.testing.expect(!unproven_report.isClean());
}

test "post-minify audit rejects shadowed globals and requires external provenance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();

    const name = try ast.addString("LocalName");
    const binding = try makeTestIdentifierNode(&ast, .binding_identifier, name);
    const reference = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const list = try ast.addNodeList(&.{ binding, reference });
    const root = try ast.addNode(.{ .tag = .block_statement, .span = name, .data = .{ .list = list } });
    var actual = [_]?u32{ 7, 7, null };
    var resolved = [_]?u32{ 2, 2, null };
    actual[@backingInt(binding)] = 7;
    actual[@backingInt(reference)] = 7;
    resolved[@backingInt(binding)] = 2;
    resolved[@backingInt(reference)] = 2;
    const actual_symbols = makePostMinifyTestSymbolTable(8, try ast.addString("__actual_filler"));
    const resolved_symbols = makePostMinifyTestSymbolTable(3, try ast.addString("__resolved_filler"));
    const empty_helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    const empty_class_symbols: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var unresolved_references: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer unresolved_references.deinit(allocator);
    var explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer explicit_globals.deinit(allocator);
    var report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &actual_symbols,
        &resolved_symbols,
        &.{},
        &.{},
        &empty_helper_scope_map,
        &unresolved_references,
        &explicit_globals,
        &empty_class_symbols,
        &empty_class_symbols,
    );
    try std.testing.expect(report.isClean());
    try std.testing.expectEqual(@as(usize, 0), report.external_references);

    // A global marker cannot override fresh lexical resolution. If the final
    // spelling resolves to the same-named local binding, emitted code would
    // read that local instead of the intended global.
    try explicit_globals.put(allocator, @backingInt(reference), {});
    actual[@backingInt(reference)] = null;
    report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &actual_symbols,
        &resolved_symbols,
        &.{},
        &.{},
        &empty_helper_scope_map,
        &unresolved_references,
        &explicit_globals,
        &empty_class_symbols,
        &empty_class_symbols,
    );
    try std.testing.expectEqual(@as(usize, 1), report.shadowed_external_reference);
    try std.testing.expect(!report.isClean());

    // After the emitted local is renamed away, the same identifier is truly
    // unresolved. The fresh analyzer's exact unresolved-node set proves that
    // it is an external reference.
    const global_name = try ast.addString("GlobalName");
    ast.nodes.items[@backingInt(reference)].data.string_ref = global_name;
    resolved[@backingInt(reference)] = null;
    try unresolved_references.put(allocator, @backingInt(reference), {});
    report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &actual_symbols,
        &resolved_symbols,
        &.{},
        &.{},
        &empty_helper_scope_map,
        &unresolved_references,
        &explicit_globals,
        &empty_class_symbols,
        &empty_class_symbols,
    );
    try std.testing.expect(report.isClean());
    try std.testing.expectEqual(@as(usize, 1), report.external_references);

    // If both forms of external evidence disappear, null IDs cannot silently
    // turn an unclassified identifier into a proven global.
    _ = explicit_globals.remove(@backingInt(reference));
    _ = unresolved_references.remove(@backingInt(reference));
    report = try checkPostMinify(
        allocator,
        &ast,
        root,
        &actual,
        &resolved,
        &actual_symbols,
        &resolved_symbols,
        &.{},
        &.{},
        &empty_helper_scope_map,
        &unresolved_references,
        &explicit_globals,
        &empty_class_symbols,
        &empty_class_symbols,
    );
    try std.testing.expectEqual(@as(usize, 1), report.unproven_external_reference);
    try std.testing.expect(!report.isClean());
}

test "exact identity audit admits only canonical namespace body aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "namespace N { { let local = 1; } } namespace M { 1; }");
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".ts");
    const root = try parser.parse();
    const Analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    var sem = Analyzer.init(a, &parser.ast);
    sem.is_ts = true;
    sem.collect_unresolved_reference_nodes = true;
    try sem.analyze();
    try std.testing.expectEqual(@as(usize, 0), sem.errors.items.len);
    var primary: ?u32 = null;
    var sibling: ?u32 = null;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .ts_module_declaration) continue;
        if (primary == null) primary = @intCast(raw) else sibling = @intCast(raw);
    }
    const p = primary.?;
    const body = @backingInt(parser.ast.nodes.items[p].data.binary.right);
    const scope = sem.scope_owner_map.get(p).?;
    const sibling_scope = sem.scope_owner_map.get(sibling.?).?;
    try std.testing.expect(scope != sibling_scope);
    const body_node = parser.ast.nodes.items[body];
    const nested = parser.ast.extra_data.items[body_node.data.list.start];
    var parents: Parents = .empty;
    try parents.put(a, body, p);
    try parents.put(a, nested, body);
    try sem.scope_owner_map.put(a, body, scope);
    try std.testing.expectEqual(p, canonicalNamespaceBodyOwner(&parser.ast, &parents, &sem.scope_owner_map, sem.scopes.items, body).?);
    const empty_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const canonical = try checkExact(a, &parser.ast, root, @intCast(parser.ast.nodes.items.len), sem.symbol_ids.items, sem.symbols.items, sem.scopes.items, sem.scope_maps.items, &sem.scope_owner_map, sem.references.items, &.{}, &.{}, &empty_nodes, &empty_nodes, &origins);
    try std.testing.expectEqual(@as(usize, 0), canonical.duplicate_scope_owner);
    // A live nested lexical block sharing the same number is still a second
    // owner, not the canonical namespace body edge.
    const nested_scope = sem.scope_owner_map.get(nested).?;
    try sem.scope_owner_map.put(a, nested, scope);
    try std.testing.expect(canonicalNamespaceBodyOwner(&parser.ast, &parents, &sem.scope_owner_map, sem.scopes.items, nested) == null);
    const duplicate = try checkExact(a, &parser.ast, root, @intCast(parser.ast.nodes.items.len), sem.symbol_ids.items, sem.symbols.items, sem.scopes.items, sem.scope_maps.items, &sem.scope_owner_map, sem.references.items, &.{}, &.{}, &empty_nodes, &empty_nodes, &origins);
    try std.testing.expectEqual(@as(usize, 1), duplicate.duplicate_scope_owner);
    try sem.scope_owner_map.put(a, nested, nested_scope);
    try sem.scope_owner_map.put(a, body, sibling_scope);
    try std.testing.expect(canonicalNamespaceBodyOwner(&parser.ast, &parents, &sem.scope_owner_map, sem.scopes.items, body) == null);
    try sem.scope_owner_map.put(a, body, scope);
    _ = sem.scope_owner_map.remove(p);
    try std.testing.expect(canonicalNamespaceBodyOwner(&parser.ast, &parents, &sem.scope_owner_map, sem.scopes.items, body) == null);
    try sem.scope_owner_map.put(a, p, scope);
    const original = parser.ast.nodes.items[p];
    parser.ast.nodes.items[p].data.binary.flags = 1;
    try std.testing.expect(canonicalNamespaceBodyOwner(&parser.ast, &parents, &sem.scope_owner_map, sem.scopes.items, body) == null);
    parser.ast.nodes.items[p] = original;
    try parents.put(a, body, sibling.?);
    try std.testing.expect(canonicalNamespaceBodyOwner(&parser.ast, &parents, &sem.scope_owner_map, sem.scopes.items, body) == null);
    try parents.put(a, body, p);
    const original_body = parser.ast.nodes.items[body];
    parser.ast.nodes.items[body].tag = .empty_statement;
    try std.testing.expect(canonicalNamespaceBodyOwner(&parser.ast, &parents, &sem.scope_owner_map, sem.scopes.items, body) == null);
    parser.ast.nodes.items[body] = original_body;
    _ = sem.scope_owner_map.remove(body);
    try std.testing.expect(canonicalNamespaceBodyOwner(&parser.ast, &parents, &sem.scope_owner_map, sem.scopes.items, body) == null);
    try sem.scope_owner_map.put(a, body, @intCast(sem.scopes.items.len));
    try sem.scope_owner_map.put(a, p, @intCast(sem.scopes.items.len));
    try std.testing.expect(canonicalNamespaceBodyOwner(&parser.ast, &parents, &sem.scope_owner_map, sem.scopes.items, body) == null);
    try sem.scope_owner_map.put(a, body, scope);
    try sem.scope_owner_map.put(a, p, scope);
    const scopes = try a.dupe(Scope, sem.scopes.items);
    scopes[scope].kind = .block;
    try std.testing.expect(canonicalNamespaceBodyOwner(&parser.ast, &parents, &sem.scope_owner_map, scopes, body) == null);
}

const NestedEnumAuditFixture = struct {
    transformer: *@import("transformer.zig").Transformer,
    edited: @import("../semantic/editor.zig").SemanticEditor.Result,
    root: NodeIndex,
    source_outer_scope: u32,
    source_inner_scope: ?u32,
    source_outer_parameter: u32,
    source_local_symbol: ?u32,
    source_second_initializer: NodeIndex,
    source_second_object_base: ?NodeIndex,
    parents: Parents = .empty,
    reachable: NodeSet = .empty,
    empty_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty,
    empty_refs: ast_walk.NodeMap(IndexedReference) = .empty,
    frame_bindings: FrameBindings = .{},
    report: ExactReport = .{},
    ctx: ExactCtx = undefined,
};

fn nestedEnumAuditFixture(a: std.mem.Allocator, source: []const u8) !*NestedEnumAuditFixture {
    const Parser = @import("../parser/parser.zig").Parser;
    const Analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const T = @import("transformer.zig");
    const scanner = try a.create(Scanner);
    scanner.* = try Scanner.init(a, source);
    const parser = try a.create(Parser);
    parser.* = Parser.init(a, scanner);
    parser.configureFromExtension(".ts");
    const input_root = try parser.parse();
    const analyzer = try a.create(Analyzer);
    analyzer.* = Analyzer.init(a, &parser.ast);
    analyzer.is_ts = true;
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.collect_unresolved_reference_nodes = true;
    try analyzer.analyze();
    var outer_node: ?u32 = null;
    const source_nodes = try ast_walk.collectReachableNodeIndicesFrom(a, &parser.ast, input_root);
    for (source_nodes) |raw| {
        if (parser.ast.nodes.items[raw].tag == .ts_enum_declaration) {
            outer_node = raw;
            break;
        }
    }
    const outer_raw = outer_node orelse return error.MissingSourceEnum;
    const outer_scope = analyzer.scope_owner_map.get(outer_raw) orelse return error.MissingOuterEnumScope;
    var inner_scope: ?u32 = null;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .ts_enum_declaration and raw != outer_raw) inner_scope = analyzer.scope_owner_map.get(@intCast(raw));
    }
    var source_outer_parameter: ?u32 = null;
    var source_local_symbol: ?u32 = null;
    for (analyzer.symbols.items, 0..) |symbol, sid| {
        if (symbol.synthetic_kind == .enum_iife_parameter and @backingInt(symbol.scope_id) == outer_scope) source_outer_parameter = @intCast(sid);
        if (symbol.synthetic_kind == null and symbol.kind == .variable_let) source_local_symbol = @intCast(sid);
    }
    const outer = parser.ast.nodes.items[outer_raw];
    const second_member = parser.ast.extra_data.items[parser.ast.readExtra(outer.data.extra, 1) + 1];
    const second_initializer = parser.ast.nodes.items[second_member].data.binary.right;
    const source_second_object_base: ?NodeIndex = if (parser.ast.getNode(second_initializer).tag == .static_member_expression)
        parser.ast.readExtraNode(parser.ast.getNode(second_initializer).data.extra, 0)
    else
        null;
    const transformer = try a.create(T.Transformer);
    transformer.* = try T.Transformer.init(a, &parser.ast, .{ .unsupported = T.TransformOptions.compat.fromESTarget(.es5) });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    const root = try transformer.transform();
    const f = try a.create(NestedEnumAuditFixture);
    f.* = .{ .transformer = transformer, .edited = (try transformer.finishSemanticEdit()).?, .root = root, .source_outer_scope = outer_scope, .source_inner_scope = inner_scope, .source_outer_parameter = source_outer_parameter orelse return error.MissingSourceEnumParameter, .source_local_symbol = source_local_symbol, .source_second_initializer = second_initializer, .source_second_object_base = source_second_object_base };
    const nodes = try ast_walk.collectReachableNodeIndicesFrom(a, transformer.ast, root);
    for (nodes) |raw| {
        try f.reachable.put(a, raw, {});
        var children = ast_walk.children(transformer.ast, transformer.ast.nodes.items[raw]);
        while (children.next()) |child| if (!child.isNone()) try f.parents.put(a, @backingInt(child), raw);
    }
    f.frame_bindings = try FrameBindings.collect(a, transformer.ast, f.edited.symbols.items);
    f.ctx = .{
        .allocator = a,
        .ast = transformer.ast,
        .root = root,
        .parser_node_count = transformer.parser_node_count,
        .parent_by_node = &f.parents,
        .scope_owner_map = &f.edited.scope_owner_map,
        .symbol_ids = f.edited.symbol_ids,
        .declaration_nodes = &NodeSet.empty,
        .symbols = f.edited.symbols.items,
        .scopes = f.edited.scopes,
        .scope_maps = f.edited.scope_maps,
        .references_by_node = &f.empty_refs,
        .helper_reference_nodes = &f.empty_nodes,
        .helper_scope_map = &f.edited.helper_scope_map,
        .dynamic_eval_units = &f.empty_nodes,
        .with_body_roots = &f.empty_nodes,
        .unresolved_nodes = &analyzer.unresolved_reference_nodes,
        .explicit_global_nodes = &transformer.explicit_global_reference_nodes,
        .origins = &transformer.reference_origin_map,
        .reachable_nodes = &f.reachable,
        .frame_bindings = &f.frame_bindings,
        .report = &f.report,
    };
    return f;
}

fn nestedEnumProxy(f: *const NestedEnumAuditFixture, scope: u32) !u32 {
    var selected: ?u32 = null;
    for (f.edited.symbols.items, 0..) |symbol, sid| {
        if (symbol.synthetic_kind != .enum_iife_member or @backingInt(symbol.scope_id) != scope) continue;
        if (selected != null) return error.AmbiguousActualMemberProxy;
        selected = @intCast(sid);
    }
    return selected orelse error.MissingActualMemberProxy;
}

fn nestedEnumRead(f: *const NestedEnumAuditFixture, sid: u32) !Reference {
    for (f.edited.references) |reference| {
        if (!reference.flags.declare and @backingInt(reference.symbol_id) == sid and f.reachable.contains(@backingInt(reference.node_index))) return reference;
    }
    return error.MissingActualMemberRead;
}

fn nestedEnumMemberPosition(f: *const NestedEnumAuditFixture, owner: u32, member: u32) !u32 {
    const node = f.transformer.ast.nodes.items[owner];
    const start = f.transformer.ast.readExtra(node.data.extra, 1);
    const len = f.transformer.ast.readExtra(node.data.extra, 2);
    for (f.transformer.ast.extra_data.items[start .. start + len], 0..) |raw, position| {
        if (raw == member) return @intCast(position);
    }
    return error.MemberNotInActualEnum;
}

fn nestedEnumOutputForSource(f: *const NestedEnumAuditFixture, source: NodeIndex) !u32 {
    var selected: ?u32 = null;
    var nodes = f.reachable.keyIterator();
    while (nodes.next()) |raw| {
        if (raw.* != @backingInt(source) and f.transformer.reference_origin_map.get(raw.*) != @as(?u32, @backingInt(source))) continue;
        if (f.transformer.ast.nodes.items[raw.*].tag != .identifier_reference) continue;
        if (selected != null) return error.AmbiguousKnownSourceRead;
        selected = raw.*;
    }
    return selected orelse error.MissingKnownSourceRead;
}

fn nestedEnumRecognizes(f: *NestedEnumAuditFixture, reference: Reference, sid: u32) bool {
    const raw = @backingInt(reference.node_index);
    const name = f.transformer.ast.identifierNameText(f.transformer.ast.getNode(reference.node_index));
    return ExactCtx.isEnumMemberReference(&f.ctx, raw, name, sid, reference.scope_id);
}

fn main39cbFullEnumAudit(f: *NestedEnumAuditFixture) !ExactReport {
    return checkExactWithDeclarationAnchors(f.ctx.allocator, f.transformer.ast, f.root, f.transformer.parser_node_count, f.edited.symbol_ids, f.edited.symbols.items, f.edited.scopes, f.edited.scope_maps, &f.edited.scope_owner_map, f.edited.references, f.transformer.helper_ref_nodes.items, &f.edited.helper_scope_map, f.ctx.unresolved_nodes, &f.transformer.explicit_global_reference_nodes, &f.transformer.reference_origin_map);
}

test "escaped enum audit uses known StringValues through actual source transforms" {
    const sources = [_][]const u8{
        "enum E{A=1,B=A+1} console.log(E.B)",
        "enum E{\\u0041=1,B=A+1} console.log(E.B)",
        "enum E{A=1,B=\\u0041+1} console.log(E.B)",
        "enum Outer{A=1,B=(()=>{enum Inner{C=A+1}return Inner.C})()} console.log(Outer.B)",
        "enum Outer{A=1,B=(()=>{enum Inner{\\u0041=9,C=A+1}return Inner.C})()} console.log(Outer.B)",
        "enum Outer{A=1,B=(()=>{enum Inner{C=A+1,A=9}return Inner.C})()} console.log(Outer.B)",
        "enum E{\\u{41}=1,B=\\u0041+1} console.log(E.B)",
        "enum Outer{A=1,B=(()=>{enum Inner{'\\u0041'=9,C=A+1}return Inner.C})()} console.log(Outer.B)",
        "enum Outer{A=1,B=(()=>{enum Inner{'\\u0041'=9,C=A+1}return Inner.C})()} console.log(Outer.B)",
        "enum Outer{A=1,B=(()=>{const \\u0041=9;enum Inner{C=A+1}return Inner.C})()} console.log(Outer.B)",
        "enum Outer{A=1,B=(()=>{enum Inner{Q=9,C=A+1}return Inner.C})()} console.log(Outer.B)",
    };
    for (sources) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const fixture = try nestedEnumAuditFixture(arena.allocator(), source);
        const report = try main39cbFullEnumAudit(fixture);
        try std.testing.expectEqual(@as(usize, 0), report.scope_resolution_mismatch);
        try std.testing.expect(report.isClean());
    }
}

test "escaped enum audit rejects unknown keys and forged proxy ownership" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const f = try nestedEnumAuditFixture(arena.allocator(), "enum Outer{A=1,B=(()=>{enum Inner{Q=9,C=A+1}return Inner.C})()}");
    const sid = try nestedEnumProxy(f, f.source_outer_scope);
    const reference = try nestedEnumRead(f, sid);
    try std.testing.expect(nestedEnumRecognizes(f, reference, sid));
    const saved = f.edited.symbols.items[sid];
    f.edited.symbols.items[sid].synthetic_owner_id = null;
    try std.testing.expect(!nestedEnumRecognizes(f, reference, sid));
    f.edited.symbols.items[sid] = saved;
    try std.testing.expect(nestedEnumRecognizes(f, reference, sid));
    try std.testing.expect((try main39cbFullEnumAudit(f)).isClean());
    try std.testing.expect(ExactCtx.enumMemberKeyMatches(&f.ctx, .none, "A") == null);
    const root_node = f.transformer.ast.getNode(f.root);
    const key = try f.transformer.ast.addNode(.{ .tag = .numeric_literal, .span = root_node.span, .data = .{ .none = 0 } });
    try std.testing.expect(ExactCtx.enumMemberKeyMatches(&f.ctx, key, "A") == null);
}

test "quiet output identity preserves actual class global producer findings" {
    const Parser = @import("../parser/parser.zig").Parser;
    const Analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const Transformer = @import("transformer.zig").Transformer;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "const Object=17;class C{static['re'+'ad'](){return 42}}console.log(C.read());";
    var scanner = try Scanner.init(a, source);
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".cjs");
    _ = try parser.parse();
    var analyzer = Analyzer.init(a, &parser.ast);
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    const source_scopes = analyzer.scopes.items.len;
    var t = try Transformer.initFromOwnedAst(a, &parser.ast, .{ .unsupported = @import("options.zig").TransformOptions.compat.fromESTarget(.es5) });
    try t.initSymbolIdsOwned(analyzer.ast, analyzer.symbol_ids.items);
    t.symbols = analyzer.symbols.items;
    t.references = analyzer.references.items;
    t.scopes = analyzer.scopes.items;
    t.scope_maps = analyzer.scope_maps.items;
    t.scope_owner_map = analyzer.scope_owner_map;
    t.node_scope_provenance = analyzer.node_scope_provenance;
    t.class_self_symbol_map = analyzer.class_self_symbol_map;
    t.helper_scope_map = analyzer.helper_scope_map;
    t.namespace_member_owners = &analyzer.namespace_member_owners;
    t.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    t.unresolved_references = &analyzer.unresolved_references;
    t.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    t.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
    t.record_explicit_global_references = true;
    t.semantic_edit_enabled = true;
    const root = try t.transform();
    analyzer.class_self_symbol_map = t.class_self_symbol_map;
    if (try t.finishSemanticEdit()) |edited| analyzer.applyEdit(edited);
    const original = try checkExactWithNamespaceMetadataAndDeclarationAnchors(a, t.ast, root, t.parser_node_count, analyzer.symbol_ids.items, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, &analyzer.scope_owner_map, analyzer.references.items, t.helper_ref_nodes.items, &analyzer.helper_scope_map, &analyzer.unresolved_reference_nodes, &t.explicit_global_reference_nodes, &t.reference_origin_map, &analyzer.namespace_member_owners, &analyzer.namespace_declaration_owners, source_scopes, &t.erased_const_enum_external_reference_origins);
    const quiet = try checkExactQuiet(a, t.ast, root, t.parser_node_count, analyzer.symbol_ids.items, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, &analyzer.scope_owner_map, analyzer.references.items, t.helper_ref_nodes.items, &analyzer.helper_scope_map, &analyzer.unresolved_reference_nodes, &t.explicit_global_reference_nodes, &t.reference_origin_map, .{
        .namespace_member_owners = &analyzer.namespace_member_owners,
        .namespace_declaration_owners = &analyzer.namespace_declaration_owners,
        .pre_transform_scope_count = source_scopes,
        .erased_const_enum_external_origins = &t.erased_const_enum_external_reference_origins,
    });
    try std.testing.expectEqualDeep(original, quiet);
    try std.testing.expectEqual(@as(usize, 1), quiet.shadowed_external_reference);
    try std.testing.expect(quiet.first_shadowed_external_reference != null);
    try std.testing.expect(!original.isClean() and !quiet.isClean());
    if (!quiet.hasCompleteOutputIdentityBeforeNames()) @import("../bundler/adapters/symbol_reports.zig").printExact("quiet-class-producer", quiet);
    try std.testing.expect(quiet.hasCompleteOutputIdentityBeforeNames());
}

test "exact NFE name declaration role preserves parameter shadow and rejects foreign identity roles" {
    for (0..7) |poison| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var scanner = try Scanner.init(a, "var value=function Inner(Inner){return Inner};var other=function Inner(x){return x};");
        var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
        const root = try parser.parse();
        var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
        analyzer.enable_exact_declaration_anchors = true;
        analyzer.collect_unresolved_reference_nodes = true;
        try analyzer.analyze();
        var functions: [2]u32 = undefined;
        var found: usize = 0;
        for (parser.ast.nodes.items, 0..) |node, raw| if (node.tag == .function_expression) {
            try std.testing.expect(found < functions.len);
            functions[found] = @intCast(raw);
            found += 1;
        };
        try std.testing.expectEqual(@as(usize, 2), found);
        const name = parser.ast.readExtraNode(parser.ast.nodes.items[functions[0]].data.extra, ast_mod.FunctionExtra.name);
        const other_name = parser.ast.readExtraNode(parser.ast.nodes.items[functions[1]].data.extra, ast_mod.FunctionExtra.name);
        const name_sid = analyzer.symbol_ids.items[@backingInt(name)].?;
        const other_sid = analyzer.symbol_ids.items[@backingInt(other_name)].?;
        const name_scope = analyzer.symbols.items[name_sid].scope_id;
        const body_scope = analyzer.scope_owner_map.get(functions[0]).?;
        var parameter: ?Reference = null;
        var name_declaration: ?Reference = null;
        var parameter_read: ?usize = null;
        for (analyzer.references.items, 0..) |row, offset| {
            if (@backingInt(row.symbol_id) == name_sid and row.flags.declare) name_declaration = row;
            if (!row.symbol_id.isNone() and @backingInt(row.symbol_id) < analyzer.symbols.items.len and analyzer.symbols.items[@backingInt(row.symbol_id)].kind == .parameter and @backingInt(row.scope_id) == body_scope) {
                if (row.flags.declare) parameter = row;
                if (row.flags.read) parameter_read = offset;
            }
        }
        try std.testing.expect(parameter != null and parameter_read != null and name_declaration != null);
        switch (poison) {
            0 => {},
            1 => analyzer.symbol_ids.items[@backingInt(name)] = other_sid,
            2 => analyzer.symbols.items[name_sid].scope_id = analyzer.symbols.items[other_sid].scope_id,
            3 => analyzer.symbol_ids.items[@backingInt(parameter.?.declaration_node_index)] = name_sid,
            4 => {
                const raw = @backingInt(analyzer.references.items[parameter_read.?].node_index);
                analyzer.symbol_ids.items[raw] = name_sid;
                analyzer.references.items[parameter_read.?].symbol_id = @fromBackingInt(name_sid);
            },
            5 => try analyzer.references.append(a, name_declaration.?),
            6 => analyzer.scope_maps.items[name_scope.toIndex()].clearRetainingCapacity(),
            else => unreachable,
        }
        const explicit_globals: std.AutoHashMapUnmanaged(u32, void) = .empty;
        const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        const report = try checkExactQuiet(a, &parser.ast, root, @intCast(parser.ast.nodes.items.len), analyzer.symbol_ids.items, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, &analyzer.scope_owner_map, analyzer.references.items, &.{}, &analyzer.helper_scope_map, &analyzer.unresolved_reference_nodes, &explicit_globals, &origins, .{ .require_declaration_anchors = true });
        if (poison == 0) try std.testing.expect(report.isClean()) else try std.testing.expect(!report.isClean());
    }
}

test "output structure gives the strict checker the same scopes and parents" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "const n = 1; function f(a) { { let n = a; return n; } } f(n);",
        "let key = 'x'; class A { [key](v) { return arguments[0] + v; } }",
        "function f(x) { switch (x) { case 1: let x = 2; return x; } }",
        "const read = (x: number) => () => x; type T = typeof read;",
    }) |input| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var scanner = try Scanner.init(a, input);
        var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
        parser.configureFromExtension(".ts");
        const root = try parser.parse();
        try std.testing.expectEqual(0, parser.errors.items.len);
        var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
        try analyzer.analyze();
        const owners = &analyzer.scope_owner_map;
        const scopes = analyzer.scopes.items;
        var shape: OutputStructure = .{};
        defer shape.deinit(allocator);
        try collectOutputStructure(allocator, &parser.ast, root, owners, &shape);
        try std.testing.expect(shape.share_traces);
        var facts: TraceFacts = .{};
        var parents: ParentTraces = .empty;
        defer parents.deinit(allocator);
        var traces = try collectTraces(allocator, &parser.ast, root, analyzer.symbol_ids.items, analyzer.symbols.items, scopes, owners, &parents, &facts);
        defer traces.deinit(allocator);
        try std.testing.expect(shape.reachable_nodes.present.eql(traces.present));
        try std.testing.expectEqual(facts.has_types, shape.has_types);
        var nodes = traces.iterator();
        while (nodes.next()) |node| {
            const raw = node.key_ptr.*;
            try std.testing.expectEqualDeep(node.value_ptr.*, shape.traceAt(raw, owners, scopes).?);
            if (parents.get(raw)) |parent| {
                try std.testing.expect(!parent.ambiguous);
                try std.testing.expectEqual(parent.parent, shape.parent_by_node.get(raw).?);
            } else try std.testing.expect(!shape.parent_by_node.contains(raw));
        }
    }
}

test "output structure defers special scopes and shared paths to the strict walk" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "const f = function inner() { return inner; };",
        "const { x: local } = value;",
    }) |input| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var scanner = try Scanner.init(arena.allocator(), input);
        var parser = @import("../parser/parser.zig").Parser.init(arena.allocator(), &scanner);
        const root = try parser.parse();
        try std.testing.expectEqual(0, parser.errors.items.len);
        var owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer owners.deinit(allocator);
        try owners.put(allocator, @backingInt(root), 0);
        var shape: OutputStructure = .{};
        defer shape.deinit(allocator);
        try collectOutputStructure(allocator, &parser.ast, root, &owners, &shape);
        try std.testing.expect(!shape.share_traces);
    }
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    const name = try ast.addString("x");
    const id = try makeTestIdentifierNode(&ast, .identifier_reference, name);
    const first = try ast.addListNode(.block_statement, name, try ast.addNodeList(&.{id}));
    const second = try ast.addListNode(.block_statement, name, try ast.addNodeList(&.{id}));
    const root = try ast.addListNode(.program, name, try ast.addNodeList(&.{ first, second }));
    var owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer owners.deinit(allocator);
    try owners.put(allocator, @backingInt(root), 0);
    var shape: OutputStructure = .{};
    defer shape.deinit(allocator);
    try collectOutputStructure(allocator, &ast, root, &owners, &shape);
    try std.testing.expect(!shape.share_traces);
    try std.testing.expectEqual(2, shape.reference_node_use_edges.get(@backingInt(id)).?.count);
    ast.nodes.items[@backingInt(root)].data.list.len += 1;
    var invalid: OutputStructure = .{};
    defer invalid.deinit(allocator);
    try collectOutputStructure(allocator, &ast, root, &owners, &invalid);
    try std.testing.expect(!invalid.share_traces);
    try std.testing.expectEqual(1, invalid.report.invalid_ast_layout);
}

fn exerciseOutputStructure(allocator: std.mem.Allocator, ast: *const Ast, root: NodeIndex, owners: *const std.AutoHashMapUnmanaged(u32, u32)) !void {
    var shape: OutputStructure = .{};
    defer shape.deinit(allocator);
    try collectOutputStructure(allocator, ast, root, owners, &shape);
    try std.testing.expect(shape.share_traces);
}

test "output structure releases partially collected maps on allocation failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "function f(a) { return a; } f(1);");
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    const root = try parser.parse();
    var owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    try owners.put(a, @backingInt(root), 0);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseOutputStructure, .{ &parser.ast, root, &owners });
}
