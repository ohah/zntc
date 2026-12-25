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
