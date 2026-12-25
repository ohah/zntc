//! The names that `export *` passes on. A dev build lists them in the code of the module, but the
//! text of the module stays the same when a file behind it gets another export.
const std = @import("std");
const ModuleIndex = @import("../types.zig").ModuleIndex;
const Module = @import("../graph/module.zig").Module;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;

pub fn hasExportStar(module: *const Module) bool {
    for (module.export_bindings) |binding| if (binding.kind == .re_export_star) return true;
    return false;
}

/// Hashes for one build. Every module is read once, however many barrels lead to it.
pub const PassedExports = struct {
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    known: std.AutoHashMapUnmanaged(ModuleIndex, u64) = .empty,

    pub fn deinit(self: *PassedExports) void {
        self.known.deinit(self.allocator);
    }

    /// Null for a module without `export *`.
    pub fn ofBarrel(self: *PassedExports, module: *const Module) std.mem.Allocator.Error!?u64 {
        return if (hasExportStar(module)) try self.hash(module) else null;
    }

    /// Changes when the names change that `module` exports, also through other files. In a cycle
    /// the value depends on where the first question was asked, which can only cost a cache hit.
    pub fn hash(self: *PassedExports, module: *const Module) std.mem.Allocator.Error!u64 {
        const slot = try self.known.getOrPut(self.allocator, module.index);
        if (slot.found_existing) return slot.value_ptr.*;
        slot.value_ptr.* = 0;
        var state = std.hash.Wyhash.init(0);
        state.update(&.{@backingInt(module.exports_kind)});
        for (module.export_bindings) |binding| {
            state.update(binding.exported_name);
            state.update(&.{ 0, @backingInt(binding.kind) });
            if (binding.kind != .re_export_star) continue;
            const record = binding.import_record_index orelse continue;
            if (record >= module.import_records.len) continue;
            const source = self.graph.getModule(module.import_records[record].resolved) orelse continue;
            state.update(std.mem.asBytes(&try self.hash(source)));
        }
        const result = state.final();
        self.known.putAssumeCapacity(module.index, result);
        return result;
    }
};
