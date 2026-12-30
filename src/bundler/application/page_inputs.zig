//! A page input record points at an independently verified output slot.
//! It is published only after a complete discovery and successful emit.
//! A missing record, interrupted write or validation error takes the normal
//! graph path, which can still reuse the output slot.
const std = @import("std");
const obs = @import("page_observations.zig");
const page = @import("page_cache.zig");
const Result = @import("build.zig").BundleResult;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Id = [32]u8;

const Record = struct {
    observations: *const obs.Log,
    id: Id,
    result: *const Result,

    fn count(w: *Io.Writer, n: usize) !void {
        if (n > std.math.maxInt(u32)) return error.TooLarge;
        try w.writeInt(u32, @intCast(n), .little);
    }

    fn paths(self: Record, w: *Io.Writer, values: []const []const u8) !void {
        try count(w, values.len);
        for (values) |path| try obs.writePath(w, self.observations.base, path);
    }

    pub fn writeTo(self: Record, w: *Io.Writer) !void {
        try w.writeAll(&self.id);
        try self.observations.writeTo(w);
        const result = self.result;
        try self.paths(w, result.module_paths orelse return error.Incomplete);
        try count(w, result.full_reload_inputs.len);
        try count(w, result.protected_inputs.len);
        try count(w, result.missing_inputs.len);
        try self.paths(w, result.css_module_paths);
        try count(w, result.getDiagnostics().len);
        for (result.getDiagnostics()) |d| try obs.writePath(w, self.observations.base, d.file_path);
    }
};

const cycle_message = "Circular dependency detected";

pub fn remember(binding: anytype, io: Io, log: *const obs.Log, request: Id, output: Id, result: *const Result) void {
    if (log.failed.load(.monotonic) or result.inputs_unknown or result.module_paths == null) return;
    // A cycle depends only on the validated graph. Rebuild all other
    // diagnostics, in particular optional dependencies and config warnings.
    for (result.getDiagnostics()) |d| {
        if (d.code != .circular_dependency or d.step != .link or d.severity != .warning or
            d.blocks_output or d.line != null or d.column != null or d.span != null or
            d.suggestion != null or d.stack != null or !std.mem.eql(u8, d.message, cycle_message)) return;
    }
    binding.storePageInputs(io, request, Record{ .observations = log, .id = output, .result = result });
}

fn readPaths(r: *obs.Reader, a: Allocator, base: []const u8) ![]const []const u8 {
    const n = try r.int();
    if (n > r.bytes.len / 4 or n > 1_000_000) return error.Invalid;
    const values = try a.alloc([]const u8, n);
    errdefer a.free(values);
    var filled: usize = 0;
    errdefer for (values[0..filled]) |v| a.free(v);
    while (filled < n) : (filled += 1) values[filled] = try r.path(a, base, true);
    return values;
}

fn readCycles(r: *obs.Reader, a: Allocator, base: []const u8) !?[]Result.OwnedDiagnostic {
    const n = try r.int();
    if (n == 0) return null;
    if (n > r.bytes.len / 4 or n > 100_000) return error.Invalid;
    const items = try a.alloc(Result.OwnedDiagnostic, n);
    errdefer a.free(items);
    var filled: usize = 0;
    errdefer for (items[0..filled]) |*item| item.deinit(a);
    for (items) |*item| {
        const path = try r.path(a, base, true);
        errdefer a.free(path);
        item.* = .{
            .file_path = path,
            .message = try a.dupe(u8, cycle_message),
            .step = .link,
            .code = .circular_dependency,
            .severity = .warning,
            .suggestion = null,
        };
        filled += 1;
    }
    return items;
}

fn readInputs(r: *obs.Reader, a: Allocator, base: []const u8) !Result {
    var result: Result = .{ .output = "", .diagnostics = null };
    errdefer result.deinit(a);
    const paths = try readPaths(r, a, base);
    result.module_paths = paths;
    const reload = try r.int();
    const protected = try r.int();
    const missing = try r.int();
    if (paths.len == 0 or reload > paths.len or missing > reload or protected > reload - missing) return error.Invalid;
    const end = paths.len - missing;
    result.full_reload_inputs = paths[paths.len - reload ..];
    result.protected_inputs = paths[end - protected .. end];
    result.missing_inputs = paths[end..];
    result.css_module_paths = try readPaths(r, a, base);
    result.diagnostics = try readCycles(r, a, base);
    if (r.bytes.len != 0) return error.Invalid;
    return result;
}

pub fn restore(binding: anytype, io: Io, log: *const obs.Log, request: Id, threads: usize) ?Result {
    const a = log.allocator;
    const data = binding.loadPageInputs(io, a, request) orelse return null;
    defer a.free(data);
    var r: obs.Reader = .{ .bytes = data };
    const output = (r.take(32) catch return null)[0..32].*;
    if (!(obs.validate(log, io, &r, threads) catch false)) return null;
    var result = readInputs(&r, a, log.base) catch return null;
    const files = page.restore(binding, io, a, output) orelse {
        result.deinit(a);
        return null;
    };
    result.cached_page = files;
    result.outputs = files.chunks;
    result.asset_outputs = files.assets;
    return result;
}
fn checkInputs(a: Allocator, bytes: []const u8) !void {
    var reader = obs.Reader{ .bytes = bytes };
    const result = try readInputs(&reader, a, "/new");
    defer result.deinit(a);
    try std.testing.expectEqualStrings("/new/style.css", result.module_paths.?[0]);
    try std.testing.expectEqualStrings("/old-other/file.js", result.module_paths.?[1]);
    try std.testing.expectEqualStrings("aux", result.full_reload_inputs[0]);
    try std.testing.expectEqualStrings("package.json", result.protected_inputs[0]);
    try std.testing.expectEqualStrings("missing", result.missing_inputs[0]);
    try std.testing.expectEqualStrings("style.css", result.css_module_paths[0]);
    try std.testing.expectEqualStrings("cycle.js", result.getDiagnostics()[0].file_path);
    try std.testing.expectEqualStrings(cycle_message, result.getDiagnostics()[0].message);
}

test "page input records restore path ownership, prepared directories and diagnostics" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try Record.count(w, 5);
    for ([_][]const u8{ "/old/style.css", "/old-other/file.js", "aux", "package.json", "missing" }) |path|
        try obs.writePath(w, "/old", path);
    for ([_]usize{ 3, 1, 1, 1 }) |n| try Record.count(w, n);
    try obs.writePath(w, "/old", "style.css");
    try Record.count(w, 1);
    try obs.writePath(w, "/old", "cycle.js");
    const bytes = out.written();
    try std.testing.checkAllAllocationFailures(a, checkInputs, .{bytes});
    for (0..bytes.len) |len| try std.testing.expectError(error.Invalid, checkInputs(a, bytes[0..len]));
    try w.writeByte(1);
    try std.testing.expectError(error.Invalid, checkInputs(a, out.written()));
}

test "page input records reject invalid suffix lengths before slicing" {
    var bytes: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&bytes);
    try Record.count(&w, 1);
    try obs.writePath(&w, "", "entry");
    for ([_]usize{ 1, 1, 1, 0, 0 }) |n| try Record.count(&w, n);
    try std.testing.expectError(error.Invalid, checkInputs(std.testing.allocator, w.buffered()));
}
