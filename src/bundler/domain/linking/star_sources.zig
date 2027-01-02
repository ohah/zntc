//! `export *` of modules whose names are known only when they run: external packages and
//! CommonJS modules. Output with an `exports` object copies those names at run time.

const std = @import("std");
const Module = @import("../graph/module.zig").Module;
const ModuleIndex = @import("../types.zig").ModuleIndex;
const Linker = @import("linker.zig").Linker;

pub const Source = union(enum) {
    /// The import record of the file that has the `export *`.
    external: *const @import("../types.zig").ImportRecord,
    commonjs: *const Module,
};

/// Whether a file has `export *` of a CommonJS file.
pub fn passesCommonJs(graph: *const @import("../graph/graph.zig").ModuleGraph) bool {
    var modules = graph.modulesIterator();
    while (modules.next()) |module| {
        if (module.wrap_kind == .cjs) continue;
        for (module.export_bindings) |binding| {
            if (binding.kind != .re_export_star) continue;
            const index = binding.import_record_index orelse continue;
            if (index >= module.import_records.len) continue;
            const source = graph.getModule(module.import_records[index].resolved) orelse continue;
            if (source.wrap_kind == .cjs) return true;
        }
    }
    return false;
}

/// Whether a file has `export * as ns` of a CommonJS file, or `import * as ns; export { ns }`. Most
/// builds have none, which only a look at all files shows. The threads of `io` share them.
pub fn exportsCommonJsNamespace(graph: *const @import("../graph/graph.zig").ModuleGraph, io: ?std.Io) bool {
    const Search = struct {
        graph: *const @import("../graph/graph.zig").ModuleGraph,
        found: std.atomic.Value(bool) = .init(false),

        fn step(self: *@This(), index: usize) void {
            if (self.found.load(.monotonic)) return;
            const module = self.graph.getModule(.fromUsize(index)) orelse return;
            if (exportsCommonJsNamespaceOf(self.graph, module)) self.found.store(true, .monotonic);
        }
    };
    var search: Search = .{ .graph = graph };
    @import("../graph/module_workers.zig").forEach(io, graph.runtime.parallelism(graph.max_threads), graph.moduleCount(), &search, Search.step);
    return search.found.raw;
}

fn exportsCommonJsNamespaceOf(graph: *const @import("../graph/graph.zig").ModuleGraph, module: *const Module) bool {
    if (module.wrap_kind == .cjs) return false;
    for (module.export_bindings) |*binding| {
        if (binding.kind == .re_export_namespace and isCommonJs(graph, module, binding.import_record_index)) return true;
    }
    for (module.import_bindings) |*imported| {
        if (imported.kind != .namespace or !isCommonJs(graph, module, imported.import_record_index)) continue;
        for (module.export_bindings) |binding| {
            if (@import("../symbol/canonical_export.zig").sameImportedSourceLocal(module, binding, imported.*)) return true;
        }
    }
    return false;
}

fn isCommonJs(graph: *const @import("../graph/graph.zig").ModuleGraph, module: *const Module, record: ?u32) bool {
    const index = record orelse return false;
    if (index >= module.import_records.len) return false;
    const source = graph.getModule(module.import_records[index].resolved) orelse return false;
    return source.wrap_kind == .cjs;
}

/// The ES modules whose namespace gets names of CommonJS files while the program runs.
pub fn passing(a: std.mem.Allocator, graph: *const @import("../graph/graph.zig").ModuleGraph) !std.AutoHashMapUnmanaged(ModuleIndex, void) {
    var found: std.AutoHashMapUnmanaged(ModuleIndex, void) = .empty;
    errdefer found.deinit(a);
    var files: std.ArrayList(*const Module) = .empty;
    defer files.deinit(a);
    var modules = graph.modulesIterator();
    while (modules.next()) |module| {
        if (module.wrap_kind == .cjs) continue;
        for (module.export_bindings) |binding| {
            if (binding.kind == .re_export_star) break;
        } else continue;
        try files.append(a, module);
    }
    var changed = true;
    while (changed) {
        changed = false;
        next: for (files.items) |module| {
            if (found.contains(module.index)) continue;
            for (module.export_bindings) |binding| {
                if (binding.kind != .re_export_star) continue;
                const index = binding.import_record_index orelse continue;
                if (index >= module.import_records.len) continue;
                const source = graph.getModule(module.import_records[index].resolved) orelse continue;
                if (source.wrap_kind != .cjs and !found.contains(source.index)) continue;
                try found.put(a, module.index, {});
                changed = true;
                continue :next;
            }
        }
    }
    return found;
}

/// Whether a file can tell `module.exports` from the names that `export *` passes on, which have no
/// `default`. It cannot when all it does is to read other names.
pub fn seesExactNames(binding: @import("../symbol/binding_scanner.zig").ImportBinding) bool {
    const names = binding.namespace_used_properties orelse return true;
    for (names) |name| {
        if (std.mem.eql(u8, name, "default") or std.mem.eql(u8, name, "__esModule")) return true;
    }
    return false;
}

/// Whether `import()` of a file has to read the object for its names: the chunk of the file is an ES
/// module, and such a chunk cannot export what only the running program knows. The entries of the
/// program keep their exports as they are.
pub fn importReadsObject(linker: *const Linker, chunk: *const @import("../chunk/chunk.zig").Chunk, target: *const Module) !bool {
    if (linker.format != .esm or linker.dev_mode or target.wrap_kind != .none or linker.graph.preserve_modules) return false;
    if (chunk.kind != .entry_point or !chunk.kind.entry_point.is_dynamic or chunk.kind.entry_point.module != target.index) return false;
    const sources = try collect(linker.allocator, linker, target);
    defer linker.allocator.free(sources);
    for (sources) |source| if (source == .commonjs) return true;
    return false;
}

/// The sources behind `module`, in the order of evaluation. ES modules on the way are followed.
pub fn collect(a: std.mem.Allocator, linker: *const Linker, module: *const Module) ![]const Source {
    var sources: std.ArrayList(Source) = .empty;
    errdefer sources.deinit(a);
    var seen: std.AutoHashMapUnmanaged(ModuleIndex, void) = .empty;
    defer seen.deinit(a);
    try visit(a, linker, module, &sources, &seen);
    return sources.toOwnedSlice(a);
}

/// The sources that `module` only has through other files, whose names those files copy at run time.
pub fn inherited(a: std.mem.Allocator, linker: *const Linker, module: *const Module) ![]const Source {
    const all = try collect(a, linker, module);
    defer a.free(all);
    var found: std.ArrayList(Source) = .empty;
    errdefer found.deinit(a);
    next: for (all) |source| {
        for (module.export_bindings) |binding| {
            if (binding.kind != .re_export_star) continue;
            const index = binding.import_record_index orelse continue;
            if (index >= module.import_records.len) continue;
            const record = &module.import_records[index];
            switch (source) {
                .external => |other| if (other == record) continue :next,
                .commonjs => |file| if (record.resolved == file.index) continue :next,
            }
        }
        try found.append(a, source);
    }
    return found.toOwnedSlice(a);
}

fn visit(a: std.mem.Allocator, linker: *const Linker, module: *const Module, sources: *std.ArrayList(Source), seen: *std.AutoHashMapUnmanaged(ModuleIndex, void)) !void {
    if ((try seen.getOrPut(a, module.index)).found_existing) return;
    next: for (module.export_bindings) |binding| {
        if (binding.kind != .re_export_star) continue;
        const index = binding.import_record_index orelse continue;
        if (index >= module.import_records.len) continue;
        const record = &module.import_records[index];
        if (record.is_external) {
            for (sources.items) |known| if (known == .external and std.mem.eql(u8, known.external.externalName(), record.externalName())) continue :next;
            try sources.append(a, .{ .external = record });
            continue;
        }
        const target = linker.graph.getModule(record.resolved) orelse continue;
        if (target.wrap_kind != .cjs) {
            try visit(a, linker, target, sources, seen);
        } else if (!linker.tree_shaker_active or target.is_included) {
            if (!(try seen.getOrPut(a, target.index)).found_existing) try sources.append(a, .{ .commonjs = target });
        }
    }
}
