//! Short-lived mutable access for lowering after tree shaking. No access to
//! the analyzer, linker or its other caches. Published views borrow these slices.
const std = @import("std");
const Module = @import("../graph/module.zig").Module;
const NodeIndex = @import("../../../parser/ast.zig").NodeIndex;
const Infos = @import("stmt_info.zig").ModuleStmtInfos;
const Reachability = @import("reachability.zig").Reachability;

pub const Updates = struct {
    view: Reachability,
    included: *std.DynamicBitSet,
    reachable_stmts: []?std.DynamicBitSet,
    module_stmt_infos: []?Infos,
    prebuilt_mask: *?std.DynamicBitSet,
    allocator: std.mem.Allocator,

    fn validate(s: Updates, module: *const Module) !void {
        if (s.view.graph.getModule(module.index) != module) return error.ForeignReachabilityGraph;
        const index = module.index.toU32();
        if (s.included != s.view.included or
            s.reachable_stmts.ptr != s.view.reachable_stmts.ptr or s.reachable_stmts.len != s.view.reachable_stmts.len or
            s.module_stmt_infos.ptr != s.view.module_stmt_infos.ptr or s.module_stmt_infos.len != s.view.module_stmt_infos.len or
            index >= s.reachable_stmts.len or index >= s.included.capacity()) return error.InvalidGuardedStatementState;
    }

    pub fn refresh(s: Updates, module: *Module, rebuilt: Infos, newly_live: []const NodeIndex) !void {
        try s.validate(module);
        const a = module.parse_arena.?.allocator();
        const index = module.index.toU32();
        if (index >= s.module_stmt_infos.len) return error.InvalidGuardedStatementState;
        const old = s.module_stmt_infos[index] orelse return; // Preserve opaque wrapped-module policy.
        var alive: std.AutoHashMapUnmanaged(u32, void) = .empty;
        if (s.reachable_stmts[index]) |reachable| {
            for (old.stmts, 0..) |statement, i| if (i < reachable.capacity() and reachable.isSet(i)) try alive.put(a, statement.node_idx, {});
        }
        for (newly_live) |statement| try alive.put(a, @backingInt(statement), {});
        var replacement = try std.DynamicBitSet.initEmpty(s.allocator, rebuilt.stmts.len);
        errdefer replacement.deinit();
        for (rebuilt.stmts, 0..) |statement, i| if (alive.contains(statement.node_idx)) replacement.set(i);
        if (s.prebuilt_mask.*) |*mask| {
            if (index >= mask.capacity()) return error.InvalidGuardedStatementState;
            if (!mask.isSet(index)) {
                var owned = old;
                owned.deinit();
            }
            mask.set(index);
        } else return error.InvalidGuardedStatementState;
        if (s.reachable_stmts[index]) |*previous| previous.deinit();
        s.reachable_stmts[index] = replacement;
        s.module_stmt_infos[index] = rebuilt;
        module.reachable_stmts = &s.reachable_stmts[index].?;
        module.symbol_to_stmt = rebuilt.symbol_to_stmt;
    }
};

/// Clone before changing either mirror. On allocation failure the previous
/// provider and its statements remain valid for a retry.
pub fn activate(updates: ?Updates, module: *Module, reachable: *std.DynamicBitSet, infos: Infos) !void {
    if (updates) |s| {
        try s.validate(module);
        const index = module.index.toU32();
        const replacement = try reachable.clone(s.allocator);
        s.included.set(index);
        if (s.reachable_stmts[index]) |*old| old.deinit();
        s.reachable_stmts[index] = replacement;
        module.tree_shaker_active = true;
        module.reachable_stmts = &s.reachable_stmts[index].?;
    } else {
        module.reachable_stmts = reachable;
    }
    module.is_included = true;
    module.symbol_to_stmt = infos.symbol_to_stmt;
}
