//! `require()` returns at once, so it cannot hand out a module that waits at its top level.

const std = @import("std");
const ModuleIndex = @import("../types.zig").ModuleIndex;
const Module = @import("../graph/module.zig").Module;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const Reachability = @import("reachability.zig").Reachability;

/// Reports every `require()` of such a module and returns whether there was one.
pub fn diagnose(graph: *ModuleGraph, reachable: ?*const Reachability) !bool {
    var found = false;
    var modules = graph.modulesIterator();
    while (modules.next()) |module| {
        // The cone follows `require()` too, so it holds every module to look at.
        if (!module.in_async_cone or !isIncluded(reachable, module)) continue;
        for (module.import_records) |record| {
            if (record.kind != .require or record.resolved.isNone()) continue;
            const waiting = try reach(graph, reachable, record.resolved, null) orelse continue;
            // A file that imports the module as well runs when that is finished.
            if (try reach(graph, reachable, module.index, record.resolved) != null) continue;

            const direct = waiting.index == record.resolved;
            const message = try std.fmt.allocPrint(graph.allocator, "require(\"{s}\") cannot wait for the top-level await {s}{s}", .{
                record.specifier,
                if (direct) "of this module" else "of an import of this module: ",
                if (direct) "" else waiting.path,
            });
            defer graph.allocator.free(message);
            try graph.addOwnedDiagnostic(.{
                .code = .require_async_module,
                .severity = .@"error",
                .file_path = module.path,
                .span = record.span,
                .step = .link,
                .message = message,
                .suggestion = "Load the module with import or await import().",
            });
            found = true;
        }
    }
    return found;
}

/// Follows static imports from `start` to `wanted`, or to any module that waits itself.
fn reach(graph: *const ModuleGraph, reachable: ?*const Reachability, start: ModuleIndex, wanted: ?ModuleIndex) !?*const Module {
    var seen: std.AutoHashMapUnmanaged(ModuleIndex, void) = .empty;
    defer seen.deinit(graph.allocator);
    var pending: std.ArrayList(ModuleIndex) = .empty;
    defer pending.deinit(graph.allocator);
    try pending.append(graph.allocator, start);
    while (pending.pop()) |index| {
        if ((try seen.getOrPut(graph.allocator, index)).found_existing) continue;
        const module = graph.getModule(index) orelse continue;
        if (!isIncluded(reachable, module)) continue;
        if (if (wanted) |target| index == target else module.self_uses_top_level_await or module.tla_iife_stmt != null) return module;
        for (module.import_records) |record| {
            if (record.kind.isEagerEvalDependency() and !record.ts_elided and !record.resolved.isNone())
                try pending.append(graph.allocator, record.resolved);
        }
    }
    return null;
}

fn isIncluded(reachable: ?*const Reachability, module: *const Module) bool {
    return if (reachable) |view| view.isIncluded(module.index.toU32()) else true;
}
