//! Per-build services. Workers read a stable snapshot rather than probing the host.
const std = @import("std");

pub const Flags = struct {
    // A switch can disable a fast path, never force it past its safety checks.
    ns_rewrite_disabled: bool = false,
    ns_access_skip_disabled: bool = false,
    import_sym_skip_disabled: bool = false,
    reexport_alias_skip_disabled: bool = false,
    cjs_wrap_mangle_disabled: bool = false,
    renumber_identity_fastpath_disabled: bool = false,
    decl_coalesce_disabled: bool = false,
    transpile_fast_path_disabled: bool = false,
    mem_profile: bool = false,
    debug_synthetic_coverage: bool = false,
    debug_symbol_coverage: bool = false,
};

/// The message borrows the caller's arguments only for the duration of emit.
/// Formatting directly to the sink avoids truncation and extra allocations.
pub const Message = struct {
    data: *const anyopaque,
    write: *const fn (*const anyopaque, *std.Io.Writer) std.Io.Writer.Error!void,

    pub fn format(self: Message, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.write(self.data, writer);
    }
};

pub const Level = enum { warn, err, raw };
pub const SymbolAudit = enum { source_slots, source_scope_owners, retained_prepass, output, rejected_output };
const coverage = @import("../../transformer/symbol_coverage.zig");

/// The compiler owns these reports until the callback returns.
pub const CompilerAudit = union(enum) {
    symbols: struct { allocator: std.mem.Allocator, report: *const coverage.Report },
    strict: *const coverage.StrictReport,
    post_minify: *const coverage.PostMinifyReport,
};
pub const ExactReport = @import("../../transformer/symbol_coverage.zig").ExactReport;

pub const Diagnostics = struct {
    context: ?*anyopaque = null,
    /// A shared sink must allow concurrent calls from workers.
    emitFn: ?*const fn (?*anyopaque, Level, Message) void = null,
    auditFn: ?*const fn (?*anyopaque, SymbolAudit, []const u8, *const ExactReport) void = null,

    compilerAuditFn: ?*const fn (?*anyopaque, []const u8, CompilerAudit) void = null,

    pub fn compilerAudit(self: Diagnostics, path: []const u8, report: CompilerAudit) void {
        const send = self.compilerAuditFn orelse return;
        send(self.context, path, report);
    }

    pub fn audit(self: Diagnostics, phase: SymbolAudit, path: []const u8, report: *const ExactReport) void {
        const send = self.auditFn orelse return;
        send(self.context, phase, path, report);
    }

    pub fn emit(self: Diagnostics, level: Level, comptime fmt: []const u8, args: anytype) void {
        const send = self.emitFn orelse return;
        const Args = @TypeOf(args);
        const Formatter = struct {
            fn write(data: *const anyopaque, writer: *std.Io.Writer) std.Io.Writer.Error!void {
                const values: *const Args = @ptrCast(@alignCast(data));
                try writer.print(fmt, values.*);
            }
        };
        send(self.context, level, .{ .data = @ptrCast(&args), .write = Formatter.write });
    }
};

const Category = @import("../../debug_category.zig").Category;

/// Immutable category mask and a borrowed diagnostic sink for one build.
/// The host provides a clock only when it supports timed audit messages.
pub const Trace = struct {
    categories: u64 = 0,
    diagnostics: Diagnostics = .{},
    io: ?std.Io = null,

    pub inline fn enabled(self: *const Trace, comptime category: Category) bool {
        return self.categories & (@as(u64, 1) << @backingInt(category)) != 0;
    }

    pub fn print(self: *const Trace, comptime category: Category, comptime fmt: []const u8, args: anytype) void {
        if (self.enabled(category)) self.diagnostics.emit(.raw, "[" ++ @tagName(category) ++ "] " ++ fmt, args);
    }

    const Scope = struct {
        on: bool,
        clock: ?std.Io,
        start: ?std.Io.Timestamp,

        pub fn elapsedNs(self: *const Scope) u64 {
            const start = self.start orelse return 0;
            return @intCast(@max(0, start.untilNow(self.clock.?, .awake).toNanoseconds()));
        }
    };

    pub inline fn auditScope(self: *const Trace, comptime category: Category) Scope {
        const on = self.enabled(category);
        return .{
            .on = on,
            .clock = self.io,
            .start = if (on and self.io != null) std.Io.Timestamp.now(self.io.?, .awake) else null,
        };
    }
};

pub const Snapshot = struct {
    trace: Trace = .{},
    flags: Flags = .{},
    diagnostics: Diagnostics = .{},
    cpu_count: ?usize = null,
    /// Zero keeps the fixed ranges used by hosts without a shared scan limit.
    shared_scan_workers: usize = 0,

    /// Task granularity only. The I/O pool retains its independent worker cap.
    pub fn parallelism(self: Snapshot, max_threads: u32) usize {
        return if (max_threads != 0) max_threads else @max(1, self.cpu_count orelse 8);
    }
};

pub const Runtime = struct {
    shared_scan_workers: usize = 0,
    diagnostics: Diagnostics = .{},
    flagsFn: ?*const fn () Flags = null,
    cpuCountFn: ?*const fn () ?usize = null,

    traceMaskFn: ?*const fn () u64 = null,
    clockIoFn: ?*const fn () ?std.Io = null,

    /// Explicit bundle categories belong to this build only, even when the
    /// host supplies a shared process-wide mask.
    pub fn traceForBuild(self: Runtime, names: []const []const u8) Trace {
        var result = self.trace();
        for (names) |name| {
            if (Category.fromString(name)) |category|
                result.categories |= @as(u64, 1) << @backingInt(category);
        }
        return result;
    }

    pub fn trace(self: Runtime) Trace {
        return .{
            .categories = if (self.traceMaskFn) |mask| mask() else 0,
            .diagnostics = self.diagnostics,
            .io = if (self.clockIoFn) |clock| clock() else null,
        };
    }

    pub fn cpuCount(self: Runtime) ?usize {
        const probe = self.cpuCountFn orelse return null;
        return probe();
    }

    pub fn snapshot(self: Runtime, max_threads: u32) Snapshot {
        return self.snapshotForBuild(max_threads, &.{});
    }

    pub fn snapshotForBuild(self: Runtime, max_threads: u32, names: []const []const u8) Snapshot {
        return .{
            .diagnostics = self.diagnostics,
            .trace = self.traceForBuild(names),
            .flags = if (self.flagsFn) |read| read() else .{},
            .cpu_count = if (max_threads == 0) self.cpuCount() else null,
            .shared_scan_workers = if (max_threads == 0) self.shared_scan_workers else 0,
        };
    }
};

test "runtime snapshot: missing CPU, explicit jobs, and independent flags" {
    const Fake = struct {
        fn cpuCount() ?usize {
            return 12;
        }
        fn flags() Flags {
            return .{ .ns_rewrite_disabled = true, .debug_symbol_coverage = true };
        }
    };
    const runtime: Runtime = .{ .cpuCountFn = Fake.cpuCount, .flagsFn = Fake.flags, .shared_scan_workers = 6 };
    const automatic = runtime.snapshot(0);
    try std.testing.expectEqual(@as(usize, 12), automatic.parallelism(0));
    try std.testing.expect(automatic.flags.ns_rewrite_disabled and automatic.flags.debug_symbol_coverage);
    try std.testing.expect(!automatic.flags.import_sym_skip_disabled);
    const explicit = runtime.snapshot(1);
    try std.testing.expect(explicit.cpu_count == null);
    try std.testing.expectEqual(6, automatic.shared_scan_workers);
    try std.testing.expectEqual(0, explicit.shared_scan_workers);
    try std.testing.expectEqual(@as(usize, 1), explicit.parallelism(1));
    const missing = (Runtime{}).snapshot(0);
    try std.testing.expectEqual(@as(usize, 8), missing.parallelism(0));
    try std.testing.expect(!missing.flags.ns_rewrite_disabled);
}

test "runtime debug categories are local to a single build" {
    const Fake = struct {
        fn traceMask() u64 {
            return @as(u64, 1) << @backingInt(Category.resolve_audit);
        }
    };
    const host: Runtime = .{ .traceMaskFn = Fake.traceMask };
    const first = host.snapshotForBuild(1, &.{ "mangle_audit", "unknown", "mangle_audit" });
    const second = host.snapshotForBuild(1, &.{"dead_toplevel_audit"});
    try std.testing.expect(first.trace.enabled(.resolve_audit) and second.trace.enabled(.resolve_audit));
    try std.testing.expect(first.trace.enabled(.mangle_audit) and !second.trace.enabled(.mangle_audit));
    try std.testing.expect(!first.trace.enabled(.dead_toplevel_audit) and second.trace.enabled(.dead_toplevel_audit));
    try std.testing.expect(!host.trace().enabled(.mangle_audit));
}
