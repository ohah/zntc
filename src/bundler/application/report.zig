//! How the errors of a build read, for every host: a terminal, the overlay of a dev server,
//! an exception, an event. A host picks a form and decides where it goes, never how a
//! diagnostic is worded.
const std = @import("std");
const BundleResult = @import("build.zig").BundleResult;
const Diagnostic = @import("../ports/diagnostic.zig").OwnedDiagnostic;
const rich = @import("../../rich_diagnostic.zig");
const codeOf = rich.bundlerErrorCode;
const escape = @import("../../string_escape.zig");
const Writer = std.Io.Writer;

/// Why a build ended without a result.
pub const failure = rich.describeFailure;

pub const Level = enum {
    silent,
    @"error",
    warning,
    info,
    debug,
    verbose,

    fn shows(self: Level, severity: @FieldType(Diagnostic, "severity")) bool {
        return switch (self) {
            .silent => false,
            .@"error" => severity == .@"error",
            .warning => severity != .info,
            else => true,
        };
    }
};

/// The label a user can look up. Codes without a page have only their name.
fn label(d: *const Diagnostic) []const u8 {
    return if (codeOf(d.code)) |code| code.format() else @tagName(d.code);
}

/// Printed with `{f}` as `message (detail)`. An unresolved import is only recognizable with the
/// name it was imported by.
const Message = struct {
    d: *const Diagnostic,

    pub fn format(self: Message, w: *Writer) Writer.Error!void {
        try w.writeAll(self.d.message);
        if (self.d.suggestion) |detail| try w.print(" ({s})", .{detail});
    }
};

/// Several lines for a terminal: code, place and message, then a hint and the documentation.
pub fn write(w: *Writer, result: *const BundleResult, level: Level, options: struct {
    /// The place gets a line of its own.
    place_below: bool = false,
    /// The most errors and the most warnings to write. 0 is no limit.
    limit: u32 = 0,
}) !void {
    var written = std.EnumArray(@FieldType(Diagnostic, "severity"), u32).initFill(0);
    for (result.getDiagnostics()) |*d| {
        if (!level.shows(d.severity)) continue;
        const count = written.getPtr(d.severity);
        count.* += 1;
        if (options.limit > 0 and count.* > options.limit) continue;
        const code = codeOf(d.code);
        const severity = @tagName(d.severity);
        if (options.place_below) {
            if (code) |c| try w.print("[{s}] {s}: ", .{ c.format(), severity }) else try w.print("{s}[{s}]: ", .{ severity, label(d) });
            try w.print("{s}\n", .{d.message});
            if (d.file_path.len > 0) try w.print("  at {f}\n", .{d.place()});
        } else {
            if (code) |c| try w.print("[{s}] {s}: ", .{ c.format(), severity }) else try w.print("[{s}] ", .{severity});
            try w.print("{f}: {s}\n", .{ d.place(), d.message });
        }
        if (d.stack) |stack| try writePlaces(w, stack);
        // The detail is an import specifier or a piece of advice, never a corrected spelling.
        if (d.suggestion) |detail| try w.print("  hint: {s}\n", .{detail});
        if (code) |c| try w.print("  docs: {s}\n", .{c.docsUrl()});
    }
}

/// The places of a stack. Above them engines repeat the message.
fn writePlaces(w: *Writer, stack: []const u8) Writer.Error!void {
    var lines = std.mem.splitScalar(u8, stack, '\n');
    while (lines.next()) |line| {
        const place = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, place, "at ")) try w.print("    {s}\n", .{place});
    }
}

/// The errors, one per line, for a host that reports a failure as text. Caller owns the result.
pub fn text(allocator: std.mem.Allocator, result: *const BundleResult) ![]u8 {
    const max_shown = 10;
    var aw: Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    var count: usize = 0;
    for (result.getDiagnostics()) |*d| {
        if (d.severity != .@"error") continue;
        count += 1;
        if (count > max_shown) continue;
        if (count > 1) try w.writeByte('\n');
        if (d.file_path.len > 0) try w.print("{f}: ", .{d.place()});
        try w.print("{f}", .{Message{ .d = d }});
    }
    if (count == 0) try w.writeAll("Build failed without a diagnostic");
    if (count > max_shown) try w.print("\n... and {d} more", .{count - max_shown});
    return aw.toOwnedSlice();
}

/// The most important error alone, for a host with room for one message.
pub fn headline(allocator: std.mem.Allocator, result: *const BundleResult) !?[]u8 {
    const d = @import("publication.zig").primaryDiagnostic(result) orelse return null;
    var aw: Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("× ");
    if (d.file_path.len > 0) try w.print("{f}: ", .{d.place()});
    try w.print("{s} [{s}]", .{ d.message, label(d) });
    if (d.suggestion) |detail| try w.print("\n  hint: {s}", .{detail});
    return try aw.toOwnedSlice();
}

/// The message that opens the error overlay of a page. Caller owns the result.
pub fn overlay(allocator: std.mem.Allocator, result: *const BundleResult) ![]u8 {
    var aw: Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"type\":\"error\",\"errors\":[");
    var first = true;
    for (result.getDiagnostics()) |*d| {
        if (d.severity != .@"error") continue;
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll("{\"file\":\"");
        try escape.writeEscaped(w, d.file_path);
        try w.print("{f}", .{d.position()});
        try w.writeAll("\",\"message\":\"");
        try escape.writeEscaped(w, d.message);
        if (d.suggestion) |detail| {
            try w.writeAll(" (");
            try escape.writeEscaped(w, detail);
            try w.writeByte(')');
        }
        try w.writeAll("\"}");
    }
    try w.writeAll("]}");
    return aw.toOwnedSlice();
}

/// As `overlay`, for a build that ended without a result.
pub fn failureOverlay(allocator: std.mem.Allocator, err: anyerror) ![]u8 {
    var aw: Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"type\":\"error\",\"errors\":[{\"file\":\"\",\"message\":\"Bundle failed: ");
    try escape.writeEscaped(w, failure(err));
    try w.writeAll("\"}]}");
    return aw.toOwnedSlice();
}

/// The files that no loader could read. A host may have a way to prepare some of them.
pub const Unloadable = struct {
    diagnostics: []const Diagnostic,

    pub fn of(result: *const BundleResult) Unloadable {
        return .{ .diagnostics = result.getDiagnostics() };
    }

    pub fn next(self: *Unloadable) ?[]const u8 {
        while (self.diagnostics.len > 0) {
            const first = self.diagnostics[0];
            self.diagnostics = self.diagnostics[1..];
            if (first.code == .no_loader) return first.file_path;
        }
        return null;
    }
};

/// Errors that outlive their result, for a host that delivers them on another thread.
pub const Errors = struct {
    items: []Entry = &.{},

    pub const Entry = struct {
        code: @FieldType(Diagnostic, "code"),
        file: []const u8,
        message: []const u8,
        /// One-based line and zero-based byte column, as in a build result.
        line: ?u32,
        column: ?u32,
        /// Where a plugin hook threw.
        stack: ?[]const u8,
    };

    pub fn copy(allocator: std.mem.Allocator, result: *const BundleResult) !Errors {
        var items: std.ArrayList(Entry) = .empty;
        errdefer {
            for (items.items) |entry| free(allocator, entry);
            items.deinit(allocator);
        }
        for (result.getDiagnostics()) |*d| {
            if (d.severity != .@"error") continue;
            try items.ensureUnusedCapacity(allocator, 1);
            const file = try allocator.dupe(u8, d.file_path);
            errdefer allocator.free(file);
            const stack = if (d.stack) |frames| try allocator.dupe(u8, frames) else null;
            errdefer if (stack) |frames| allocator.free(frames);
            const message = try std.fmt.allocPrint(allocator, "{f}", .{Message{ .d = d }});
            items.appendAssumeCapacity(.{ .code = d.code, .file = file, .message = message, .line = d.line, .column = d.column, .stack = stack });
        }
        return .{ .items = try items.toOwnedSlice(allocator) };
    }

    pub fn deinit(self: Errors, allocator: std.mem.Allocator) void {
        for (self.items) |entry| free(allocator, entry);
        allocator.free(self.items);
    }

    fn free(allocator: std.mem.Allocator, entry: Entry) void {
        allocator.free(entry.file);
        allocator.free(entry.message);
        if (entry.stack) |frames| allocator.free(frames);
    }
};

const t = std.testing;

fn sample(diagnostics: []Diagnostic) BundleResult {
    return .{ .output = "", .diagnostics = diagnostics };
}

test "every form of a report names the place and the reason" {
    var diagnostics = [_]Diagnostic{
        .{ .code = .circular_dependency, .severity = .warning, .message = "loop", .file_path = "/w.js", .step = .link, .suggestion = null },
        .{ .code = .unresolved_import, .severity = .@"error", .message = "Cannot resolve \"x\"", .file_path = "/a b.js", .line = 3, .column = 4, .step = .resolve, .suggestion = "./x\x01" },
        .{ .code = .plugin_error, .severity = .@"error", .message = "bad", .file_path = "/c.js", .step = .parse, .suggestion = null, .stack = "Error: bad\n    at load (/p.js:1:2)" },
    };
    const result = sample(&diagnostics);

    const lines = try text(t.allocator, &result);
    defer t.allocator.free(lines);
    try t.expectEqualStrings("/a b.js:3:5: Cannot resolve \"x\" (./x\x01)\n/c.js: bad", lines);

    const page = try overlay(t.allocator, &result);
    defer t.allocator.free(page);
    const Page = struct { type: []const u8, errors: []const struct { file: []const u8, message: []const u8 } };
    const parsed = try std.json.parseFromSlice(Page, t.allocator, page, .{});
    defer parsed.deinit();
    try t.expectEqual(2, parsed.value.errors.len);
    try t.expectEqualStrings("/a b.js:3:5", parsed.value.errors[0].file);
    try t.expectEqualStrings("Cannot resolve \"x\" (./x\x01)", parsed.value.errors[0].message);

    // A syntax error stops the output, an unresolved import does not.
    const one = (try headline(t.allocator, &result)).?;
    defer t.allocator.free(one);
    try t.expect(std.mem.startsWith(u8, one, "× /c.js: bad [ZNTC"));

    for ([_]struct { Level, usize }{ .{ .silent, 0 }, .{ .@"error", 2 }, .{ .warning, 3 }, .{ .info, 3 } }) |case| {
        for ([_]bool{ false, true }) |below| {
            var aw: Writer.Allocating = .init(t.allocator);
            defer aw.deinit();
            try write(&aw.writer, &result, case[0], .{ .place_below = below });
            try t.expectEqual(case[1], std.mem.count(u8, aw.writer.buffered(), "  docs: "));
            if (case[1] == 0) continue;
            const place = if (below) "error: Cannot resolve \"x\"\n  at /a b.js:3:5\n  hint: ./x" else "error: /a b.js:3:5: Cannot resolve \"x\"\n  hint: ./x";
            try t.expect(std.mem.indexOf(u8, aw.writer.buffered(), place) != null);
            const thrown = if (below) "  at /c.js\n    at load (/p.js:1:2)\n" else ": bad\n    at load (/p.js:1:2)\n";
            try t.expect(std.mem.indexOf(u8, aw.writer.buffered(), thrown) != null);
        }
    }
    try t.expectEqualStrings("OutOfMemory", failure(error.OutOfMemory));
    try t.expect(std.mem.startsWith(u8, failure(error.LoopDynamicScope), "ZNTC1509: "));
}

test "copied errors survive any failed allocation" {
    var diagnostics = [_]Diagnostic{
        .{ .code = .unresolved_import, .severity = .@"error", .message = "one", .file_path = "/a.js", .line = 1, .column = 0, .step = .resolve, .suggestion = "./x" },
        .{ .code = .parse_error, .severity = .@"error", .message = "two", .file_path = "/b.js", .step = .parse, .suggestion = null, .stack = "at load (/p.js:1:2)" },
    };
    const result = sample(&diagnostics);
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(allocator: std.mem.Allocator, source: *const BundleResult) !void {
            const errors = try Errors.copy(allocator, source);
            defer errors.deinit(allocator);
            try t.expectEqual(2, errors.items.len);
            try t.expectEqualStrings("one (./x)", errors.items[0].message);
            try t.expectEqual(null, errors.items[1].line);
            try t.expectEqualStrings("at load (/p.js:1:2)", errors.items[1].stack.?);
        }
    }.run, .{&result});
}
