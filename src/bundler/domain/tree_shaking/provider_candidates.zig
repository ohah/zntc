//! Skip a consumer scan only when none of its sources can supply the
//! requested information. A positive answer always goes through the normal
//! linker and source-identity checks. There are no borrowed keys or symbols.
const std = @import("std");
const Module = @import("../graph/module.zig").Module;
const module_workers = @import("../graph/module_workers.zig");
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const namespace_path = @import("../symbol/namespace_path.zig");

pub const Provider = packed struct {
    examined: bool = false,
    scalar: bool = false,
    annotated: bool = false,

    const unknown_source: Provider = .{ .examined = true, .scalar = true, .annotated = true };

    pub fn inspect(m: *const Module) Provider {
        if (m.synthetic_named_exports != null) return unknown_source;
        // Neither query accepts a CommonJS property without an ESM export row.
        if (m.export_bindings.len == 0) return .{ .examined = true };
        if (m.wrap_kind == .cjs) return unknown_source;
        const sem = if (m.semantic) |*value| value else return unknown_source;
        var result: Provider = .{ .examined = true };
        for (m.export_bindings) |binding| {
            if (binding.kind != .local) return unknown_source;
            const id = m.exportBindingSemanticIndex(binding) orelse return unknown_source;
            // A local export can forward an import (including a default
            // facade). The linker follows its actual declaration anchor.
            if (binding.local_symbol_node != null and m.import_bindings.len != 0) {
                _ = m.exportBindingLocalNodeSemanticIndex(binding) orelse return unknown_source;
            }
            const symbol = sem.symbols.items[id];
            if (symbol.kind == .import_binding) return unknown_source;
            if (symbol.const_kind != .none) result.scalar = true;
            if (symbol.decl_flags.no_side_effects) result.annotated = true;
        }
        // Materialized imports can forward through a var or const slot.
        for (m.import_bindings) |binding| if (binding.local_role != .import_binding) return unknown_source;
        return result;
    }
};

/// Fills the rows that are still missing, on the threads of `io`. After that `mayImport` only reads.
pub fn inspectAll(graph: *const ModuleGraph, providers: []Provider, io: ?std.Io) void {
    const Scan = struct {
        graph: *const ModuleGraph,
        providers: []Provider,

        fn step(scan: *const @This(), index: usize) void {
            const row = &scan.providers[index];
            if (!row.examined) row.* = if (scan.graph.getModule(.fromUsize(index))) |module| .inspect(module) else .unknown_source;
        }
    };
    const scan: Scan = .{ .graph = graph, .providers = providers };
    module_workers.forEach(io, graph.runtime.parallelism(graph.max_threads), providers.len, &scan, Scan.step);
}

pub fn mayImport(
    graph: *const ModuleGraph,
    consumer: *const Module,
    providers: []Provider,
    comptime kind: enum { scalar, annotated },
) bool {
    for (consumer.import_bindings) |binding| {
        if (binding.kind == .namespace or binding.import_record_index >= consumer.import_records.len) continue;
        const source = consumer.import_records[binding.import_record_index].resolved;
        if (source.isNone()) continue;
        const i = source.toU32();
        if (i >= providers.len or namespace_path.split(binding.imported_name) != null) return true;
        const state = &providers[i];
        if (!state.examined) state.* = Provider.inspect(graph.getModule(source) orelse return true);
        if (if (kind == .scalar) state.scalar else state.annotated) return true;
    }
    return false;
}
