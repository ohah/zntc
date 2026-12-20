//! Native CPU discovery, process environment and diagnostic output.
const std = @import("std");
const debug_log = @import("../../debug_log.zig");
const env = @import("../../env_flag.zig");
const port = @import("../ports/runtime.zig");

pub const system: port.Runtime = .{
    .diagnostics = .{ .emitFn = emit, .auditFn = audit },
    .cpuCountFn = cpuCount,
    .flagsFn = flags,
    .traceMaskFn = debug_log.snapshotMask,
    .clockIoFn = debug_log.clockIo,
    .addCategoriesFn = debug_log.addCategories,
};

fn cpuCount() ?usize {
    return std.Thread.getCpuCount() catch null;
}

fn flags() port.Flags {
    return .{
        .ns_rewrite_disabled = env.Once("ZNTC_NO_NS_REWRITE").enabled(),
        .ns_access_skip_disabled = env.Once("ZNTC_NO_NS_ACCESS_SKIP").enabled(),
        .import_sym_skip_disabled = env.Once("ZNTC_NO_IMPORT_SYM_SKIP").enabled(),
        .reexport_alias_skip_disabled = env.Once("ZNTC_NO_REEXPORT_ALIAS_SKIP").enabled(),
        .cjs_wrap_mangle_disabled = env.Once("ZNTC_NO_CJS_WRAP_MANGLE").enabled(),
        .renumber_identity_fastpath_disabled = env.Once("ZNTC_NO_RENUMBER_FASTPATH").enabled(),
        .debug_symbol_coverage = env.Once("ZNTC_DEBUG_SYMBOL_COVERAGE").enabled(),
    };
}

fn emit(_: ?*anyopaque, level: port.Level, message: port.Message) void {
    switch (level) {
        .warn => std.log.warn("{f}", .{message}),
        .err => std.log.err("{f}", .{message}),
        .raw => std.debug.print("{f}", .{message}),
    }
}

fn audit(_: ?*anyopaque, phase: port.SymbolAudit, path: []const u8, report: *const port.ExactReport) void {
    const coverage = @import("../../transformer/symbol_coverage.zig");
    switch (phase) {
        .source_slots => coverage.printExactSourceSlots(path, report.*),
        .source_scope_owners => coverage.printSourceScopeOwnerAudit(path, report.*),
        .retained_prepass => coverage.printExactPrepass(path, report.*, true),
    }
}
