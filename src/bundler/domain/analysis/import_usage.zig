//! Source identity and evaluation rules shared by analysis and rendering.
const Module = @import("../graph/module.zig").Module;
const ModuleSemanticData = @import("../graph/module.zig").ModuleSemanticData;
const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;
const semantic_symbol = @import("../../../semantic/symbol.zig");
const StmtInfos = @import("stmt_info.zig").ModuleStmtInfos;

/// Whether an import binding is elided, so its module is not evaluated for it.
/// Only TypeScript elides an import used as a type alone; a JS import
/// evaluates its module even when the binding is unused or was inlined
/// (`import { v } from './dep'` keeps dep's effects, #5571 — esbuild and
/// rolldown do the same). The type-only judgement is the source's.
pub fn isImportElided(m: *const Module, sem: *const ModuleSemanticData, ib: ImportBinding) bool {
    if (!m.module_type.isTypeScript()) return false;
    if (ib.source_type_only) |type_only| return type_only;
    return isImportBindingTypeOnly(m, sem, ib);
}

pub fn isImportBindingTypeOnly(
    module: *const Module,
    sem: *const ModuleSemanticData,
    ib: ImportBinding,
) bool {
    // helper binding (JSX runtime / runtime helper) 은 런타임 호출이라 type-only 가 아니다.
    if (ib.is_helper) return false;
    // Parse-time source classification is already tied to the import's exact
    // scanner node, so it remains authoritative if the derived SID is absent.
    if (ib.source_type_only) |type_only| return type_only;
    // named 한정 — default / namespace 는 JSX pragma 등 implicit value use 위험이
    // 큼 (#1793 revert 원인). transformer 와 동일 제한.
    if (ib.kind != .named) return false;
    const sym_idx = if (ib.local_symbol.isValid()) blk: {
        if (ib.local_symbol.moduleIndex() != module.index) return false;
        const sid = ib.local_symbol.semanticIndex() orelse return false;
        if (module.ast != null) {
            // A same-kind SID cannot stand in for the source declaration.
            // When source is present, require the exact scanner anchor even
            // if the retained node field was lost.
            const anchored = module.checkedImportBindingSourceSymbol(ib) catch return false;
            if (!ib.local_symbol.eql(anchored)) return false;
        }
        break :blk sid;
    } else blk: {
        // A missing derived ref may use the source anchor, but never a
        // spelling-map row. Anchorless analyzed modules stay conservative.
        const anchored = module.checkedImportBindingSourceSymbol(ib) catch return false;
        if (anchored.moduleIndex() != module.index) return false;
        break :blk anchored.semanticIndex() orelse return false;
    };
    if (!importBindingHasExpectedKind(ib, sem, sym_idx)) return false;
    // 판정 로직은 `Reference.isValueUse` 에 집약 — transformer 의
    // `isImportSpecifierUnused` 와 동일 기준. TODO #1791: `references` 를 매번 linear
    // scan 하는 대신 모듈별 `symbol_id → Reference indices` 맵 사전 구축 고려 (실측 후).
    for (sem.references) |r| {
        if (@backingInt(r.symbol_id) != sym_idx) continue;
        if (r.isValueUse()) return false;
    }
    return true;
}

pub fn importBindingHasExpectedKind(ib: ImportBinding, semantic: *const ModuleSemanticData, symbol_index: usize) bool {
    if (symbol_index >= semantic.symbols.items.len) return false;
    const expected_kind: semantic_symbol.SymbolKind = switch (ib.local_role) {
        .import_binding => .import_binding,
        .materialized_var => .variable_var,
        .materialized_const => .variable_const,
    };
    return semantic.symbols.items[symbol_index].kind == expected_kind;
}

pub fn isImportDeclarationStmt(m: *const Module, infos: StmtInfos, stmt_idx: u32) bool {
    if (stmt_idx >= infos.stmts.len) return false;
    const ast = &(m.ast orelse return false);
    const ni: usize = infos.stmts[stmt_idx].node_idx;
    return ni < ast.nodes.items.len and ast.nodes.items[ni].tag == .import_declaration;
}

/// Cached SIDs must still designate the scanner-owned local. Graphless
/// compatibility rows are handled separately by the analysis adapter.
pub fn sourceSemanticIndex(module: *const Module, semantic: *const ModuleSemanticData, binding: ImportBinding) ?u32 {
    const anchored = module.checkedSourceImportLocalSymbol(binding) catch return null;
    if (!anchored.isValid() or anchored.moduleIndex() != module.index) return null;
    if (binding.local_symbol.isValid() and !binding.local_symbol.eql(anchored)) return null;
    const index = anchored.semanticIndex() orelse return null;
    if (!importBindingHasExpectedKind(binding, semantic, index)) return null;
    return index;
}
