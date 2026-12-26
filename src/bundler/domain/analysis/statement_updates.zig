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

    /// Which of the `rebuilt` statements the output keeps. It reads the state of this module
    /// only, so several modules can be asked at once. Null: the module has no statements of
    /// its own to choose from.
    pub fn kept(s: Updates, module: *const Module, rebuilt: Infos, newly_live: []const NodeIndex) !?std.DynamicBitSet {
        try s.validate(module);
        const index = module.index.toU32();
        if (index >= s.module_stmt_infos.len) return error.InvalidGuardedStatementState;
        const old = s.module_stmt_infos[index] orelse return null;
        // A statement that the analysis did not see was made after it, because something needs it.
        var dropped = try std.DynamicBitSetUnmanaged.initEmpty(s.allocator, module.ast.?.nodes.items.len);
        defer dropped.deinit(s.allocator);
        for (old.stmts, 0..) |statement, i| if (!s.view.isStmtReachable(index, @intCast(i))) dropped.set(statement.node_idx);
        for (newly_live) |statement| dropped.unset(@backingInt(statement));
        var result = try std.DynamicBitSet.initEmpty(s.allocator, rebuilt.stmts.len);
        for (rebuilt.stmts, 0..) |statement, i| if (!dropped.isSet(statement.node_idx)) result.set(i);
        return result;
    }

    /// Takes over the statements and what `kept` chose of them.
    pub fn publish(s: Updates, module: *Module, rebuilt: Infos, chosen: std.DynamicBitSet) !void {
        var replacement = chosen;
        errdefer replacement.deinit();
        const index = module.index.toU32();
        const old = s.module_stmt_infos[index].?;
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
