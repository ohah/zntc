//! Calls of functions that another module declares with @__NO_SIDE_EFFECTS__.

const std = @import("std");
const Module = @import("../graph/module.zig").Module;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const ModuleSemanticData = @import("../graph/module.zig").ModuleSemanticData;
const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;
const Ast = @import("../../../parser/ast.zig").Ast;
const CallFlags = @import("../../../parser/ast.zig").CallFlags;
const profile = @import("../../../profile.zig");

pub fn purityImportLocalSemanticIndex(module: *const Module, sem: *const ModuleSemanticData, ib: ImportBinding) ?u32 {
    const anchored = module.checkedImportBindingSourceSymbol(ib) catch return null;
    if (!anchored.isValid() or anchored.moduleIndex() != module.index) return null;
    if (ib.local_symbol.isValid() and !ib.local_symbol.eql(anchored)) return null;
    const sid = anchored.semanticIndex() orelse return null;
    if (sid >= sem.symbols.items.len or sem.symbols.items[sid].kind != .import_binding) return null;
    return sid;
}

/// Cross-module @__NO_SIDE_EFFECTS__ 전파.
///
/// 단일 모듈 내에서는 semantic analyzer가 callee symbol의 no_side_effects 플래그를 보고
/// call_expression에 is_pure를 자동 설정한다 (analyzer.zig:863-876).
/// 하지만 cross-module import의 경우, importing 모듈의 semantic analyzer는 원본 모듈의
/// symbol을 모르므로 is_pure가 설정되지 않는다.
///
/// 이 함수는 linker가 해석한 import→export 바인딩을 활용하여:
/// 1. import한 symbol이 원본 모듈에서 no_side_effects로 선언되었는지 확인
/// 2. 해당 symbol을 callee로 사용하는 call_expression에 is_pure 플래그 설정
///
/// Returns the calls it marked, as their offsets in `extra_data`. Caller owns the list.
pub fn mark(
    links: anytype,
    graph: *const ModuleGraph,
    module: *const Module,
    ast: *Ast,
    symbol_ids: []const ?u32,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error![]const u32 {
    const sem = module.semantic orelse return &.{};
    if (graph.getModule(module.index) != module) return &.{};
    if (module.import_bindings.len == 0) return &.{};
    if (symbol_ids.len == 0) return &.{};

    const sym_count = sem.symbols.items.len;
    if (sym_count == 0) return &.{};

    var purity_scope = profile.begin(.emit_output_purity);
    defer purity_scope.end();

    const CandidateCall = struct {
        symbol_idx: usize,
        call_extra: u32,
    };
    var candidate_calls: std.ArrayListUnmanaged(CandidateCall) = .empty;
    defer candidate_calls.deinit(allocator);

    // import 목록 전체를 linker로 해석하기 전에, import binding을 callee로 쓰는 호출만
    // 추린다. 값/인자로만 쓰이는 대량 import는 이후 단계에서 건너뛴다.
    {
        var scope = profile.begin(.emit_output_purity_candidates);
        defer scope.end();
        for (ast.nodes.items) |node| {
            if (node.tag != .call_expression and node.tag != .new_expression) continue;
            const e = node.data.extra;
            if (!ast.hasExtra(e, 3)) continue;

            const callee_idx = ast.readExtraNode(e, 0);
            if (callee_idx.isNone()) continue;
            const callee_ni = @backingInt(callee_idx);
            if (callee_ni >= ast.nodes.items.len or callee_ni >= symbol_ids.len) continue;
            if (ast.nodes.items[callee_ni].tag != .identifier_reference) continue;
            const sym_idx = symbol_ids[callee_ni] orelse continue;
            if (sym_idx >= sym_count or sem.symbols.items[sym_idx].kind != .import_binding) continue;

            try candidate_calls.append(allocator, .{
                .symbol_idx = @intCast(sym_idx),
                .call_extra = @intCast(e),
            });
        }
    }
    if (candidate_calls.items.len == 0) return &.{};

    // 0 = 무관, 1 = 호출 callee 후보, 2 = @__NO_SIDE_EFFECTS__ import.
    // 기존과 같이 작은 모듈은 stack, 큰 모듈만 emitter arena를 사용한다.
    var import_call_state_buf: [256]u8 = @splat(0);
    const import_call_state: []u8 = if (sym_count <= import_call_state_buf.len)
        import_call_state_buf[0..sym_count]
    else
        try allocator.alloc(u8, sym_count);
    defer if (sym_count > import_call_state_buf.len) allocator.free(import_call_state);
    if (sym_count > import_call_state_buf.len) @memset(import_call_state, 0);
    for (candidate_calls.items) |call| import_call_state[call.symbol_idx] = 1;

    var has_any_pure = false;
    {
        var scope = profile.begin(.emit_output_purity_bindings);
        defer scope.end();
        for (module.import_bindings) |ib| {
            if (ib.kind == .namespace) continue;
            // A populated local ref must agree with the checked declaration.
            // Only reject unrelated callees here, never trust a hit as proof.
            if (ib.local_symbol.isValid()) {
                const cached = ib.local_symbol.semanticIndex() orelse continue;
                if (cached >= sym_count or import_call_state[cached] != 1) continue;
            }
            const local_sym_idx = purityImportLocalSemanticIndex(module, &sem, ib) orelse continue;
            if (local_sym_idx >= sym_count or import_call_state[local_sym_idx] != 1) continue;

            if (ib.import_record_index >= module.import_records.len) continue;
            const record = module.import_records[ib.import_record_index];
            if (record.resolved.isNone() or record.is_external) continue;
            const direct_source = graph.getModule(record.resolved) orelse continue;
            // `ib.symbol` is populated from this direct edge. Re-check the pair
            // before following a canonical re-export chain, which may otherwise
            // lend purity from a same-named but unrelated export. A name that
            // comes through `export *` has no such edge.
            if (direct_source.findExportBinding(ib.imported_name)) |direct_export| {
                if (!ib.symbol.isValid() or !ib.symbol.eql(direct_export.symbol)) continue;
            }
            const canonical = links.resolveExportChain(record.resolved, ib.imported_name, 0) orelse continue;
            if (canonical.synthetic_member != null) continue;
            const target_module = graph.getModule(canonical.module_index) orelse continue;
            const target_sem = target_module.semantic orelse continue;
            const target_binding = target_module.findExportBinding(canonical.export_name) orelse continue;
            const target_sym_idx = target_module.exportBindingSemanticIndex(target_binding.*) orelse continue;
            // The annotation speaks for the function it is written on, not for one assigned later.
            const target_symbol = target_sem.symbols.items[target_sym_idx];
            if (!target_symbol.decl_flags.no_side_effects or target_symbol.write_count > 0) continue;
            // Validate the exact declaring syntax for every actual candidate.
            const target_ref = @import("../chunk/cross_chunk_export.zig").checkedSymbol(allocator, target_module, target_binding) catch continue;
            if (!target_ref.eql(target_binding.symbol)) continue;

            import_call_state[local_sym_idx] = 2;
            has_any_pure = true;
        }
    }

    if (!has_any_pure) return &.{};

    // 후보 호출만 다시 확인해 import callee를 pure로 표시한다.
    var marked: std.ArrayListUnmanaged(u32) = .empty;
    errdefer marked.deinit(allocator);
    var scope = profile.begin(.emit_output_purity_apply);
    defer scope.end();
    for (candidate_calls.items) |call| {
        if (import_call_state[call.symbol_idx] != 2) continue;
        const flags = &ast.extra_data.items[call.call_extra + 3];
        if (flags.* & CallFlags.is_pure != 0) continue;
        try marked.append(allocator, call.call_extra);
        flags.* |= CallFlags.is_pure;
    }
    return marked.toOwnedSlice(allocator);
}

/// Takes the marks off again. The tree may be used for longer than what they were derived from.
pub fn unmark(ast: *Ast, calls: []const u32) void {
    for (calls) |call| ast.extra_data.items[call + 3] &= ~@as(u32, CallFlags.is_pure);
}
