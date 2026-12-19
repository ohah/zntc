//! A borrowed, read-only view of a completed analysis. Invalidating or
//! freeing the analysis ends the borrow. No linker or analyzer handle escapes.
const std = @import("std");
const types = @import("types.zig");
const bundler_symbol = @import("symbol.zig");
const import_records = @import("tree_shaker/import_records.zig");
const ModuleGraph = @import("graph.zig").ModuleGraph;
const StmtInfos = @import("stmt_info.zig").ModuleStmtInfos;

pub const Reachability = struct {
    graph: *const ModuleGraph,
    allocator: std.mem.Allocator,
    used_exports: *const std.StringHashMapUnmanaged(void),
    re_export_star_targets: ?std.DynamicBitSet,
    reachable_stmts: []const ?std.DynamicBitSet,
    module_stmt_infos: []const ?StmtInfos,

    pub fn isExportUsed(self: *const Reachability, module_index: u32, export_name: []const u8) bool {
        var mk: types.ModuleKey = .{};
        defer mk.deinit(self.allocator);
        // 조회 전용 — OOM 시 빈 키(항상 miss) → "사용 안 됨"으로 안전 폴백.
        const key = mk.makeOrEmpty(self.allocator, module_index, export_name);
        return self.used_exports.contains(key);
    }

    pub fn isReExportStarTarget(self: *const Reachability, module_index: u32) bool {
        const mask = self.re_export_star_targets orelse return false;
        if (module_index >= mask.capacity()) return false;
        return mask.isSet(module_index);
    }

    pub fn isImportSymbolLive(self: *const Reachability, module_index: u32, local: bundler_symbol.SymbolRef) bool {
        if (module_index >= self.reachable_stmts.len) return true;
        const reachable = self.reachable_stmts[module_index] orelse return true;
        const infos = if (module_index < self.module_stmt_infos.len) (self.module_stmt_infos[module_index] orelse return true) else return true;
        const module = self.graph.getModule(types.ModuleIndex.fromUsize(module_index)) orelse return true;
        if (local.moduleIndex() != module.index) return true;
        const id = local.semanticIndex() orelse return true;
        const semantic = module.semantic orelse return true;
        if (id >= semantic.symbols.items.len) return true;
        for (infos.referencingStmts(id)) |statement| {
            if (reachable.isSet(statement) and !import_records.isImportDeclarationStmt(module, infos, statement)) return true;
        }
        return false;
    }
};
