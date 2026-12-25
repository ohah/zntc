//! The default export of an external package in CommonJS output.
//!
//! A package that was written as an ES module says so with `__esModule` and has its default under
//! `default`. Any other package is its default itself. Which one it is turns out when the output runs.

const types = @import("../types.zig");
const external_reexport = @import("external_reexport.zig");
const Linker = @import("linker.zig").Linker;
const Module = @import("../graph/module.zig").Module;
const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;
const isDefaultExportName = @import("preamble_writer.zig").isDefaultExportName;
const isNodeBuiltin = @import("../dependency/resolve_cache.zig").isNodeBuiltin;

/// Whether a read of the default has to ask. A module of Node never has the mark.
pub fn needsInterop(linker: *const Linker, record: *const types.ImportRecord) bool {
    return linker.format == .cjs and record.is_external and !isNodeBuiltin(record.externalName());
}

/// Whether the variable of an import reads the default, by itself or as a member of the namespace.
pub fn importNeedsInterop(linker: *const Linker, binding: ImportBinding, record: *const types.ImportRecord) bool {
    if (binding.is_helper or linker.format != .cjs or !record.is_external) return false;
    if (binding.kind != .namespace) return binding.importsDefault() and needsInterop(linker, record);
    for (binding.namespace_used_properties orelse return true) |name| if (isDefaultExportName(name)) return true;
    return false;
}

/// Whether the file needs `__toESM` for an external package.
pub fn fileNeedsInterop(linker: *const Linker, module: *const Module) !bool {
    if (linker.format != .cjs) return false;
    for (module.import_bindings) |binding| {
        if (binding.import_record_index >= module.import_records.len) continue;
        const direct = linker.externalImport(module, binding);
        const record = if (direct) |*value| &value.record else &module.import_records[binding.import_record_index];
        if (importNeedsInterop(linker, if (direct) |value| value.binding else binding, record)) return true;
        if (binding.kind == .namespace and !record.is_external and
            try external_reexport.passesDefault(linker, record.resolved, binding.namespace_used_properties)) return true;
    }
    for (module.export_bindings) |binding| switch (binding.kind) {
        .re_export, .re_export_namespace, .re_export_star => return external_reexport.passesDefault(linker, module.index, null),
        else => {},
    };
    return false;
}
