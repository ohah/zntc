//! A borrowed, read-only view of a completed analysis. Invalidating or
//! freeing the analysis ends the borrow. No linker or analyzer handle escapes.
const std = @import("std");
const types = @import("../types.zig");
const bundler_symbol = @import("../symbol/symbol.zig");
const usage = @import("import_usage.zig");
const Module = @import("../graph/module.zig").Module;
pub const ALL_EXPORTS_SENTINEL: []const u8 = "*";
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const StmtInfos = @import("stmt_info.zig").ModuleStmtInfos;

pub const Reachability = struct {
    graph: *const ModuleGraph,
    allocator: std.mem.Allocator,
    included: *const std.DynamicBitSet,
    used_exports: *const std.StringHashMapUnmanaged(void),
    reachable_stmts: []const ?std.DynamicBitSet,
    module_stmt_infos: []const ?StmtInfos,

    pub fn validateOwner(self: *const Reachability, graph: *const ModuleGraph) !void {
        if (self.graph != graph or self.included.capacity() != graph.moduleCount()) return error.ForeignReachabilityGraph;
    }

    pub fn isIncluded(self: *const Reachability, index: u32) bool {
        return index < self.included.capacity() and self.included.isSet(index);
    }

    pub fn getModuleStmtInfos(self: *const Reachability, index: u32) ?StmtInfos {
        return if (index < self.module_stmt_infos.len) self.module_stmt_infos[index] else null;
    }

    pub fn isStmtReachable(self: *const Reachability, index: u32, statement: u32) bool {
        if (index >= self.reachable_stmts.len) return true;
        const reachable = self.reachable_stmts[index] orelse return true;
        return statement >= reachable.capacity() or reachable.isSet(statement);
    }

    /// Whether the bundle has the statement that declares `symbol`.
    pub fn isDeclared(self: *const Reachability, symbol: bundler_symbol.SymbolID) bool {
        const index = symbol.module.toU32();
        if (!self.isIncluded(index)) return false;
        const infos = self.getModuleStmtInfos(index) orelse return true;
        const statement = infos.declaredStmtBySymbol(@backingInt(symbol.inner)) orelse return true;
        return self.isStmtReachable(index, statement);
    }

    /// Stands for the statements of a module that the bundle needs.
    pub fn statementsHash(self: *const Reachability, index: u32) u64 {
        if (index >= self.reachable_stmts.len) return 0;
        const reachable = &(self.reachable_stmts[index] orelse return 0);
        var hash = std.hash.Wyhash.init(reachable.capacity());
        var statements = reachable.iterator(.{});
        while (statements.next()) |statement| hash.update(std.mem.asBytes(&statement));
        return hash.final();
    }

    /// A single read of a dynamic record needs no mutable analysis cache.
    pub fn isImportRecordLive(self: *const Reachability, module: *const Module, record: usize) bool {
        const index = module.index.toU32();
        if (self.graph.getModule(module.index) != module or record >= module.import_records.len) return true;
        const infos = self.getModuleStmtInfos(index) orelse return true;
        const statement = @import("stmt_info.zig").findStmtIndexFromInfos(infos, module.import_records[record].span.start) orelse return true;
        return self.isStmtReachable(index, statement);
    }

    pub fn isImportBindingLive(self: *const Reachability, module: *const Module, binding: @import("../symbol/binding_scanner.zig").ImportBinding) bool {
        const index = module.index.toU32();
        if (index >= self.reachable_stmts.len or self.reachable_stmts[index] == null) return true;
        if (self.graph.getModule(module.index) != module) return true;
        const semantic = if (module.semantic) |*sem| sem else return true;
        const sid = usage.sourceSemanticIndex(module, semantic, binding) orelse return true;
        return self.isImportSymbolLive(index, bundler_symbol.SymbolRef.makeSemantic(module.index, sid));
    }

    pub fn isExportUsed(self: *const Reachability, module_index: u32, export_name: []const u8) bool {
        var mk: types.ModuleKey = .{};
        defer mk.deinit(self.allocator);
        // 조회 전용 — OOM 시 빈 키(항상 miss) → "사용 안 됨"으로 안전 폴백.
        const key = mk.makeOrEmpty(self.allocator, module_index, export_name);
        return self.used_exports.contains(key);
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
            if (statement >= reachable.capacity()) return true;
            if (reachable.isSet(statement) and !usage.isImportDeclarationStmt(module, infos, statement)) return true;
        }
        return false;
    }
};
