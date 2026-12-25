//! Imports of external modules in a wrapped ES module.
//!
//! The functions of such a module and the getters of its exports are outside of the factory.
//! The variables they read have to be there too, and the factory only assigns them. In ESM
//! output nothing is assigned: the import statements of the file declare the same names.
const Module = @import("../graph/module.zig").Module;
const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;
const types = @import("../types.zig");

pub fn isAssigned(m: *const Module, ib: ImportBinding, format: types.Format) bool {
    if (m.wrap_kind != .esm or ib.import_record_index >= m.import_records.len) return false;
    const rec = m.import_records[ib.import_record_index];
    if (!rec.resolved.isNone() or rec.is_lazy_resolved or rec.callsite_lowered or !rec.kind.isEagerEvalDependency()) return false;
    return format != .esm or !rec.is_external;
}

/// The external module that `export … from` of a wrapped module reads.
pub fn reExported(m: *const Module, record_index: ?u32) ?types.ImportRecord {
    if (m.wrap_kind != .esm) return null;
    const index = record_index orelse return null;
    if (index >= m.import_records.len) return null;
    const rec = m.import_records[index];
    return if (rec.is_external and rec.kind == .re_export) rec else null;
}
