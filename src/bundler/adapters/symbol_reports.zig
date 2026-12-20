//! Native stderr formatting for compiler and bundle symbol diagnostics.
const std = @import("std");
const coverage = @import("../../transformer/symbol_coverage.zig");
const ScopeKind = @import("../../semantic/scope.zig").ScopeKind;
const Report = coverage.Report;
const ExactReport = coverage.ExactReport;
const PostMinifyReport = coverage.PostMinifyReport;
const StrictReport = coverage.StrictReport;
const StrictStatus = coverage.StrictStatus;
const ExactFinding = coverage.ExactFinding;
const ScopeOwnerFinding = coverage.ScopeOwnerFinding;

/// stderr 한 줄 요약 + 누락 목록(이름·태그별 개수).
pub fn print(allocator: std.mem.Allocator, file_path: []const u8, report: *const Report) void {
    var counts: std.StringArrayHashMapUnmanaged(usize) = .empty;
    defer {
        for (counts.keys()) |k| allocator.free(k);
        counts.deinit(allocator);
    }
    for (report.missing.items) |f| {
        const key = std.fmt.allocPrint(allocator, "{s}({s})", .{ f.name, @tagName(f.tag) }) catch return;
        const gop = counts.getOrPut(allocator, key) catch return;
        if (gop.found_existing) {
            allocator.free(key);
            gop.value_ptr.* += 1;
        } else gop.value_ptr.* = 1;
    }
    std.debug.print("zntc: symbol-coverage {s}: new_user_idents={d} missing={d} wrong={d}\n", .{ file_path, report.new_user_idents, report.missing.items.len, report.wrong.items.len });
    for (report.wrong.items) |f| std.debug.print("  wrong {s}({s})\n", .{ f.name, @tagName(f.tag) });
    for (counts.keys(), counts.values()) |k, v| std.debug.print("  missing {s} x{d}\n", .{ k, v });
}

pub fn printPostMinify(file_path: []const u8, report: PostMinifyReport) void {
    std.debug.print(
        "zntc: symbol-identity-post-minify {s}: bindings={d} references={d} external={d} helpers={d} preserved_transform_refs={d} invalid_binding_id={d} invalid_reference_id={d} missing_binding_id={d} missing_reference_id={d} dangling_reference_id={d} wrong_reference_target={d} shadowed_external_reference={d} unproven_external_reference={d} clean={d}\n",
        .{
            file_path,
            report.bindings_checked,
            report.references_checked,
            report.external_references,
            report.helper_references,
            report.preserved_transform_references,
            report.invalid_binding_id,
            report.invalid_reference_id,
            report.missing_binding_id,
            report.missing_reference_id,
            report.dangling_reference_id,
            report.wrong_reference_target,
            report.shadowed_external_reference,
            report.unproven_external_reference,
            @intFromBool(report.isClean()),
        },
    );
}

pub fn printExact(file_path: []const u8, report: ExactReport) void {
    printExactNamed("symbol-identity", file_path, report);
}

/// Phase labels only: counters, findings, and schema use the existing printer.
pub fn printExactSourceSlots(file_path: []const u8, report: ExactReport) void {
    printExactNamed("symbol-identity-source-slots", file_path, report);
}

pub fn printExactRejectedOutput(file_path: []const u8, report: ExactReport) void {
    printExactNamed("symbol-identity-rejected-output", file_path, report);
}

pub fn printExactPrepass(file_path: []const u8, report: ExactReport, retained_graph: bool) void {
    const graph = if (retained_graph) "retained" else "reanalyzed";
    std.debug.print("zntc: symbol-identity-prepass-mode {s}: semantic_graph={s}\n", .{ file_path, graph });
    printExactNamed("symbol-identity-prepass", file_path, report);
}

fn printExactNamed(name: []const u8, file_path: []const u8, report: ExactReport) void {
    const schema = ExactReport.schemaCounts();
    var ast_structure_buffer: [320]u8 = undefined;
    const ast_structure_counts = std.fmt.bufPrint(
        &ast_structure_buffer,
        "ambiguous_ast_parent={d} cyclic_ast_edges={d} invalid_ast_root={d} invalid_ast_edge={d} invalid_ast_layout={d} invariant_counter_count={d} observation_field_count={d} diagnostic_field_count={d}",
        .{
            report.ambiguous_ast_parent,
            report.cyclic_ast_edges,
            report.invalid_ast_root,
            report.invalid_ast_edge,
            report.invalid_ast_layout,
            schema.invariant_counters,
            schema.observation_fields,
            schema.diagnostic_fields,
        },
    ) catch unreachable;
    var secondary_counts_buffer: [512]u8 = undefined;
    const secondary_counts = std.fmt.bufPrint(
        &secondary_counts_buffer,
        "namespace_iife_params={d} namespace_iife_param_mismatch={d} enum_iife_params={d} enum_iife_param_mismatch={d} helper_symbol_mismatch={d} scope_resolution_mismatch={d} invisible_reference={d} unclassified_reference={d} reference_statement_mismatch={d} reference_scope_statement_alias={d} reference_node_use_alias={d} declaration_scope_mismatch={d} declaration_identity_mismatch={d} declaration_anchor_mismatch={d} reference_count_mismatch={d} write_count_mismatch={d}",
        .{
            report.namespace_iife_params,
            report.namespace_iife_param_mismatch,
            report.enum_iife_params,
            report.enum_iife_param_mismatch,
            report.helper_symbol_mismatch,
            report.scope_resolution_mismatch,
            report.invisible_reference,
            report.unclassified_reference,
            report.reference_statement_mismatch,
            report.reference_scope_statement_alias,
            report.reference_node_use_alias,
            report.declaration_scope_mismatch,
            report.declaration_identity_mismatch,
            report.declaration_anchor_mismatch,
            report.reference_count_mismatch,
            report.write_count_mismatch,
        },
    ) catch unreachable;
    std.debug.print(
        "zntc: {s} {s}: generated_bindings={d} generated_references={d} generated_scope_owners_checked={d} external={d} declaration_anchors_checked={d} missing_binding={d} invalid_reference_node={d} unreachable_reference={d} {s} shadowed_external_reference={d} invalid_id={d} missing_reference={d} duplicate_reference={d} identity_mismatch={d} binding_scope_mismatch={d} binding_scope_unknown={d} invalid_scope={d} reference_scope_mismatch={d} scope_map_mismatch={d} scope_owner_mismatch={d} scope_owner_parent_mismatch={d} duplicate_scope_owner={d} scope_strictness_mismatch={d} {s} clean={d} legacy_debt_fingerprint={x} schema_fingerprint={x}\n",
        .{
            name,
            file_path,
            report.generated_bindings,
            report.generated_references,
            report.generated_scope_owners_checked,
            report.external_references,
            report.declaration_anchors_checked,
            report.missing_binding,
            report.invalid_reference_node,
            report.unreachable_reference,
            ast_structure_counts,
            report.shadowed_external_reference,
            report.invalid_id,
            report.missing_reference,
            report.duplicate_reference,
            report.identity_mismatch,
            report.binding_scope_mismatch,
            report.binding_scope_unknown,
            report.invalid_scope,
            report.reference_scope_mismatch,
            report.scope_map_mismatch,
            report.scope_owner_mismatch,
            report.scope_owner_parent_mismatch,
            report.duplicate_scope_owner,
            report.scope_strictness_mismatch,
            secondary_counts,
            @intFromBool(report.isClean()),
            report.legacy_debt_fingerprint,
            ExactReport.schemaFingerprint(),
        },
    );
    if (report.first_missing_binding) |finding| printExactFinding(file_path, "missing_binding", finding);
    if (report.first_missing_reference) |finding| printExactFinding(file_path, "missing_reference", finding);
    if (report.first_declaration_anchor_mismatch) |finding| printExactFinding(file_path, "declaration_anchor_mismatch", finding);
    if (report.first_unclassified_reference) |finding| printExactFinding(file_path, "unclassified_reference", finding);
    if (report.first_shadowed_external_reference) |finding| printExactFinding(file_path, "shadowed_external_reference", finding);
    printExactDiagnostics(file_path, report);
}

/// Report scope ownership against the original analyzed AST, before lowering
/// can move lexical owners into wrappers that preserve their source ScopeIds.
pub fn printSourceScopeOwnerAudit(file_path: []const u8, report: ExactReport) void {
    std.debug.print(
        "zntc: symbol-source-scope-owner {s}: scope_owner_mismatch={d} scope_owner_parent_mismatch={d} duplicate_scope_owner={d}\n",
        .{
            file_path,
            report.scope_owner_mismatch,
            report.scope_owner_parent_mismatch,
            report.duplicate_scope_owner,
        },
    );
    if (report.first_scope_owner_mismatch) |finding| printScopeOwnerMismatch(file_path, finding);
    if (report.first_duplicate_scope_owner) |finding| printDuplicateScopeOwner(file_path, finding);
}

fn printExactFinding(file_path: []const u8, issue: []const u8, finding: ExactFinding) void {
    std.debug.print(
        "zntc: symbol-identity-detail {s}: {s} {s}({s}) node={d} span={d}\n",
        .{ file_path, issue, finding.name, @tagName(finding.tag), finding.node_index, finding.span_start },
    );
}

fn optionalScopeKindName(kind: ?ScopeKind) []const u8 {
    return if (kind) |value| @tagName(value) else "none";
}

fn optionalIndexText(buffer: []u8, value: ?u32) []const u8 {
    return if (value) |index| std.fmt.bufPrint(buffer, "{d}", .{index}) catch "format-error" else "none";
}

fn printExactDiagnostics(file_path: []const u8, report: ExactReport) void {
    if (report.first_scope_strictness_mismatch) |finding| {
        var parent_buffer: [16]u8 = undefined;
        std.debug.print(
            "zntc: symbol-identity-detail {s}: scope_strictness_mismatch scope={d} parent={s} issue={s}\n",
            .{
                file_path,
                finding.scope_id,
                optionalIndexText(&parent_buffer, finding.parent_scope_id),
                finding.issue,
            },
        );
    }
    if (report.first_ambiguous_ast_parent) |finding| {
        var first_parent_buffer: [16]u8 = undefined;
        std.debug.print(
            "zntc: symbol-identity-detail {s}: ambiguous_ast_parent node={d} first_parent={s} additional_parent={d}\n",
            .{
                file_path,
                finding.node_index,
                optionalIndexText(&first_parent_buffer, finding.first_parent),
                finding.additional_parent,
            },
        );
    }
    if (report.first_invalid_ast_edge) |finding| {
        std.debug.print(
            "zntc: symbol-identity-detail {s}: invalid_ast_edge parent={d}:{s} child={d}\n",
            .{ file_path, finding.parent_node_index, @tagName(finding.parent_tag), finding.child_node_index },
        );
    }
    if (report.first_invalid_ast_root) |finding| {
        std.debug.print("zntc: symbol-identity-detail {s}: invalid_ast_root root={d}\n", .{ file_path, finding });
    }
    if (report.first_invalid_ast_layout) |finding| {
        var data_index_buffer: [24]u8 = undefined;
        std.debug.print(
            "zntc: symbol-identity-detail {s}: invalid_ast_layout node={d}:{s} issue={s} data_index={s}\n",
            .{
                file_path,
                finding.node_index,
                @tagName(finding.tag),
                @tagName(finding.issue),
                optionalIndexText(&data_index_buffer, if (finding.data_index) |index| @intCast(index) else null),
            },
        );
    }
    if (report.first_scope_owner_mismatch) |finding| {
        printScopeOwnerMismatch(file_path, finding);
    }
    if (report.first_reference_statement_mismatch) |finding| {
        var actual_buffer: [16]u8 = undefined;
        var expected_buffer: [16]u8 = undefined;
        var first_parent_buffer: [16]u8 = undefined;
        var additional_parent_buffer: [16]u8 = undefined;
        std.debug.print(
            "zntc: symbol-identity-detail {s}: reference_statement_mismatch node={d} stmt_idx={s} expected_stmt_idx={s} first_parent={s} additional_parent={s}\n",
            .{
                file_path,
                finding.node_index,
                optionalIndexText(&actual_buffer, finding.reference_stmt_idx),
                optionalIndexText(&expected_buffer, finding.expected_stmt_idx),
                optionalIndexText(&first_parent_buffer, finding.first_parent),
                optionalIndexText(&additional_parent_buffer, finding.additional_parent),
            },
        );
    }
    if (report.first_reference_scope_statement_alias) |finding| {
        std.debug.print(
            "zntc: symbol-identity-detail {s}: reference_scope_statement_alias node={d} first_parent={d} additional_parent={d} first_statement_list_owner={d} additional_statement_list_owner={d} first_statement_index={d} additional_statement_index={d}\n",
            .{
                file_path,
                finding.node_index,
                finding.first_parent,
                finding.additional_parent,
                finding.first_owner,
                finding.additional_owner,
                finding.first_statement_index,
                finding.additional_statement_index,
            },
        );
    }
    if (report.first_reference_node_use_alias) |finding| {
        std.debug.print(
            "zntc: symbol-identity-detail {s}: reference_node_use_alias node={d}:{s}({s}@{d}) first_parent={d}:{s} additional_parent={d}:{s} additional_uses={d}\n",
            .{
                file_path,
                finding.node_index,
                @tagName(finding.tag),
                finding.name,
                finding.span_start,
                finding.first_parent,
                @tagName(finding.first_parent_tag),
                finding.additional_parent,
                @tagName(finding.additional_parent_tag),
                finding.additional_uses,
            },
        );
    }
    if (report.first_duplicate_scope_owner) |finding| {
        printDuplicateScopeOwner(file_path, finding);
    }
    if (report.first_scope_map_mismatch) |finding| {
        var scope_buffer: [16]u8 = undefined;
        var symbol_buffer: [16]u8 = undefined;
        std.debug.print(
            "zntc: symbol-identity-detail {s}: scope_map issue={s} scope={s} symbol={s} name={s}\n",
            .{
                file_path,
                finding.issue,
                optionalIndexText(&scope_buffer, finding.scope_id),
                optionalIndexText(&symbol_buffer, finding.symbol_id),
                finding.name orelse "none",
            },
        );
    }
}

fn printDuplicateScopeOwner(file_path: []const u8, finding: ScopeOwnerFinding) void {
    var scope_buffer: [16]u8 = undefined;
    var first_owner_buffer: [16]u8 = undefined;
    std.debug.print(
        "zntc: symbol-identity-detail {s}: duplicate_scope_owner node={d}:{s} scope={s} first_owner={s}\n",
        .{
            file_path,
            finding.node_index,
            @tagName(finding.tag),
            optionalIndexText(&scope_buffer, finding.scope_id),
            optionalIndexText(&first_owner_buffer, finding.first_owner_node_index),
        },
    );
}

fn printScopeOwnerMismatch(file_path: []const u8, finding: ScopeOwnerFinding) void {
    var scope_buffer: [16]u8 = undefined;
    var expected_parent_buffer: [16]u8 = undefined;
    var actual_parent_buffer: [16]u8 = undefined;
    std.debug.print(
        "zntc: symbol-identity-detail {s}: scope_owner issue={s} node={d} tag={s} scope={s} expected={s} actual={s} expected_parent={s} actual_parent={s}\n",
        .{
            file_path,
            finding.issue,
            finding.node_index,
            @tagName(finding.tag),
            optionalIndexText(&scope_buffer, finding.scope_id),
            optionalScopeKindName(finding.expected_kind),
            optionalScopeKindName(finding.actual_kind),
            optionalIndexText(&expected_parent_buffer, finding.expected_parent_scope_id),
            optionalIndexText(&actual_parent_buffer, finding.actual_parent_scope_id),
        },
    );
}

pub fn printStrict(file_path: []const u8, report: *const StrictReport) void {
    var buffer: [16 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    const report_written = blk: {
        writer.print("zntc: synthetic-coverage {s}:", .{file_path}) catch break :blk false;
        inline for (std.meta.tags(StrictStatus)) |status| {
            writer.print(" {s}={d}", .{ @tagName(status), report.counts[@backingInt(status)] }) catch break :blk false;
        }
        writer.print(
            " orphan_symbols={d} cyclic_ast_edges={d} marked_synthetic={d} consistent={d} symbol_identity_complete={d} strict_status_count={d} strict_status_fingerprint={x}\n",
            .{ report.orphan_symbols, report.cyclic_ast_edges, report.marked_synthetic, @intFromBool(report.isConsistent()), @intFromBool(report.hasCompleteSymbolIdentity()), StrictReport.statusCount(), StrictReport.statusSchemaFingerprint() },
        ) catch break :blk false;
        break :blk true;
    };
    if (report_written) {
        std.debug.print("{s}", .{writer.buffered()});
    } else {
        // Incomplete report output must fail the integration schema gate.
        std.debug.print("zntc: synthetic-coverage {s}: report_format_overflow=1\n", .{file_path});
    }
    for (report.orphan_symbol_findings.items[0..@min(report.orphan_symbol_findings.items.len, 8)]) |finding| {
        std.debug.print("  synthetic-coverage orphan_symbol id={d} name={s} kind={s} scope={d}\n", .{
            finding.symbol_id,
            finding.name,
            @tagName(finding.kind),
            @backingInt(finding.scope_id),
        });
    }
    var printed: [StrictReport.statusCount()]usize = @splat(0);
    for (report.findings.items) |finding| {
        if (finding.status == .bound or finding.status == .external) continue;
        const group = @backingInt(finding.status);
        if (printed[group] == 8) continue;
        std.debug.print("  synthetic-coverage {s} node={d} {s}({s}) marked={any} sid={any} ref_sid={any} scope={any} binding_required_scope={any} symbol_scope={any} origin_scope={any} ref_scope={any}\n", .{
            @tagName(finding.status),       finding.node,                finding.name,              @tagName(finding.tag),             finding.marked_synthetic,
            finding.symbol_id,              finding.reference_symbol_id, finding.expected_scope_id, finding.binding_required_scope_id, finding.symbol_scope_id,
            finding.symbol_origin_scope_id, finding.reference_scope_id,
        });
        printed[group] += 1;
    }
}
