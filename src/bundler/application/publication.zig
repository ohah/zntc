//! Bundle outputs borrowed for one synchronous visit. Adapters implement
//! write(Artifact). A sink that also holds the result may retain its bytes
//! through flush. Generated map names and lazy map bytes are temporary.
const std = @import("std");
const BundleResult = @import("build.zig").BundleResult;
const OutputFile = @import("../domain/emission/output_file.zig").OutputFile;

const port = @import("../ports/output.zig");
pub const Artifact = port.Artifact;
pub const Options = port.Options;
pub const Stats = port.Stats;

/// Ordinary unresolved imports remain external. A failed worker build has
/// no script to reference. Hosts may also impose a stricter policy.
pub fn primaryDiagnostic(result: *const BundleResult) ?*const BundleResult.OwnedDiagnostic {
    const diagnostics = result.getDiagnostics();
    const policy = @import("../domain/diagnostic_policy.zig");
    const index = policy.firstError(diagnostics, .blocking) orelse policy.firstError(diagnostics, .all) orelse return null;
    return &diagnostics[index];
}

pub fn needsAdditionalFiles(result: *const BundleResult) bool {
    return if (result.asset_outputs) |assets| assets.len != 0 else false;
}

pub fn firstBlockingError(result: *const BundleResult) ?[]const u8 {
    const diagnostics = result.getDiagnostics();
    const index = @import("../domain/diagnostic_policy.zig").firstError(diagnostics, .blocking) orelse return null;
    return diagnostics[index].message;
}

pub fn hasBlockingError(result: *const BundleResult) bool {
    return firstBlockingError(result) != null;
}

/// A measurement describes one complete, successful build. An unresolved
/// external may still produce usable JS, but cannot replace a good report.
pub fn canPublishReport(result: *const BundleResult) bool {
    return !result.module_delta and !result.hasErrors();
}

fn writeMap(allocator: std.mem.Allocator, sink: anytype, path: []const u8, json: []const u8, from_result: bool) !void {
    const name = try std.fmt.allocPrint(allocator, "{s}.map", .{path});
    defer allocator.free(name);
    try sink.write(.{ .kind = .sourcemap, .path = name, .contents = json, .map_from_result = from_result });
}

/// Each result has exactly one primary representation, followed by any assets.
/// Stop on the first sink failure. The caller must not announce a successful
/// publication in that case. Already written files are not rolled back.
pub fn publish(allocator: std.mem.Allocator, result: *const BundleResult, options: Options, sink: anytype) !Stats {
    var stats: Stats = .{};
    if (result.outputs) |chunks| {
        for (chunks) |*chunk| {
            try sink.write(.{ .kind = .chunk, .path = chunk.path, .contents = chunk.contents, .chunk = chunk });
            stats.files += 1;
            stats.code_bytes += chunk.contents.len;
            if (options.maps == .none) continue;
            // generateJSON borrows the builder's buffer. Never free it with
            // the adapter's allocator or force lazy maps during HMR.
            const json = chunk.sourcemap orelse if (options.maps == .materialize and chunk.sourcemap_builder != null)
                try chunk.sourcemap_builder.?.generateJSON(chunk.path)
            else
                continue;
            try writeMap(allocator, sink, chunk.path, json, chunk.sourcemap != null);
            stats.files += 1;
        }
    } else if (!result.module_delta and options.single_path != null) {
        const path = options.single_path.?;
        try sink.write(.{ .kind = .bundle, .path = path, .contents = result.output });
        stats.files += 1;
        stats.code_bytes = result.output.len;
        if (options.maps != .none) {
            if (result.sourcemap) |json| {
                try writeMap(allocator, sink, path, json, true);
                stats.files += 1;
            }
        }
    }
    if (options.assets) {
        for (result.asset_outputs orelse &.{}) |asset| {
            try sink.write(.{ .kind = .asset, .path = asset.path, .contents = asset.contents });
            stats.files += 1;
            stats.asset_bytes += asset.contents.len;
        }
    }
    return stats;
}

test "publication selects one primary output, visits binary assets and stops at a failed map" {
    const Recorder = struct {
        paths: [4][]const u8 = .{ "nested/chunk.js", "nested/chunk.js.map", "next.js", "image.bin" },
        index: usize = 0,
        fail_at: ?usize = null,

        pub fn write(self: *@This(), file: Artifact) !void {
            try std.testing.expectEqualStrings(self.paths[self.index], file.path);
            if (file.kind == .asset) try std.testing.expectEqualSlices(u8, "\x00\xff", file.contents);
            try std.testing.expectEqual(file.kind == .chunk, file.chunk != null);
            try std.testing.expectEqual(file.kind == .sourcemap, file.map_from_result);
            if (self.fail_at == self.index) return error.WriteFailed;
            self.index += 1;
        }
    };
    var chunks = [_]OutputFile{
        .{ .path = "nested/chunk.js", .contents = "abc", .sourcemap = "{}" },
        .{ .path = "next.js", .contents = "de" },
    };
    var assets = [_]OutputFile{.{ .path = "image.bin", .contents = "\x00\xff", .kind = .asset }};
    var result: BundleResult = .{ .output = "ignored", .diagnostics = null, .outputs = &chunks, .asset_outputs = &assets };
    var recorder: Recorder = .{ .fail_at = 1 };
    try std.testing.expectError(error.WriteFailed, publish(std.testing.allocator, &result, .{}, &recorder));
    try std.testing.expectEqual(1, recorder.index);
    recorder = .{};
    const stats = try publish(std.testing.allocator, &result, .{}, &recorder);
    try std.testing.expectEqual(4, stats.files);
    try std.testing.expectEqual(5, stats.code_bytes);
    try std.testing.expectEqual(2, stats.asset_bytes);
    result.outputs = null;
    recorder.index = 3;
    result.module_delta = true;
    const delta = try publish(std.testing.allocator, &result, .{}, &recorder);
    try std.testing.expectEqual(0, delta.code_bytes);
    try std.testing.expectEqual(1, delta.files);
}

test "publication checks all unfiltered diagnostics" {
    var diags = [_]BundleResult.OwnedDiagnostic{
        .{ .code = .unresolved_import, .severity = .@"error", .message = "", .file_path = "", .step = .resolve, .suggestion = null },
        .{ .code = .missing_export, .severity = .warning, .message = "missing export", .file_path = "", .step = .link, .suggestion = null },
    };
    const result: BundleResult = .{ .output = "", .diagnostics = &diags };
    try std.testing.expect(result.hasErrors());
    try std.testing.expect(!hasBlockingError(&result));
    try std.testing.expect(!canPublishReport(&result));
    diags[0].blocks_output = true;
    try std.testing.expect(hasBlockingError(&result));
    diags[0].blocks_output = false;
    diags[1].severity = .@"error";
    try std.testing.expect(hasBlockingError(&result));
    try std.testing.expectEqualStrings(diags[1].message, firstBlockingError(&result).?);
    try std.testing.expect(primaryDiagnostic(&result) == &diags[1]);
    diags[1].severity = .warning;
    try std.testing.expect(primaryDiagnostic(&result) == &diags[0]);
    diags[0].severity = .warning;
    diags[1].severity = .warning;
    try std.testing.expect(canPublishReport(&result));
    var delta = result;
    delta.module_delta = true;
    try std.testing.expect(!canPublishReport(&delta));
}

test "publication generates lazy chunk maps only when a host requests them" {
    const Sink = struct {
        maps: usize = 0,

        pub fn write(self: *@This(), file: Artifact) !void {
            if (file.kind != .sourcemap) return;
            try std.testing.expect(!file.map_from_result);
            try std.testing.expectEqualStrings("chunk.js.map", file.path);
            try std.testing.expect(std.mem.indexOf(u8, file.contents, "\"file\":\"chunk.js\"") != null);
            self.maps += 1;
        }
    };
    var builder = @import("../../codegen/sourcemap.zig").SourceMapBuilder.init(std.testing.allocator);
    defer builder.deinit();
    _ = try builder.addSource("original.ts");
    var chunks = [_]OutputFile{.{ .path = "chunk.js", .contents = "x", .sourcemap_builder = &builder }};
    const result: BundleResult = .{ .output = "", .outputs = &chunks, .diagnostics = null };
    var sink: Sink = .{};
    _ = try publish(std.testing.allocator, &result, .{ .maps = .eager }, &sink);
    try std.testing.expectEqual(0, builder.buf.items.len);
    try std.testing.expectEqual(0, sink.maps);
    _ = try publish(std.testing.allocator, &result, .{}, &sink);
    try std.testing.expectEqual(1, sink.maps);
}

test "mangle report is opt-in BundleResult data and the core never writes a legacy path" {
    const helpers = @import("../tests/test_helpers.zig");
    const Bundler = @import("../composition.zig").Bundler;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.js", "function compute(value) { return value+1; } console.log(compute(1));");
    try helpers.writeFile(tmp.dir, "report.json", "PREVIOUS");
    const entry = try helpers.absPath(&tmp, "entry.js");
    defer allocator.free(entry);
    const path = try helpers.absPath(&tmp, "report.json");
    defer allocator.free(path);
    for (0..3) |mode| {
        const result = blk: {
            var bundler = Bundler.init(allocator, .{
                .entry_points = &.{entry},
                .minify_identifiers = true,
                .mangle_report = mode == 1,
                .mangle_report_path = if (mode == 2) path else null,
            });
            defer bundler.deinit();
            break :blk try bundler.bundle(std.testing.io);
        };
        defer result.deinit(allocator);
        try std.testing.expect(canPublishReport(&result));
        try std.testing.expectEqual(mode != 0, result.mangle_report_json != null);
        if (result.mangle_report_json) |json| {
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
            defer parsed.deinit();
            try std.testing.expectEqual(@as(i64, @intCast(result.output.len)), parsed.value.object.get("bundle_size_bytes").?.integer);
        }
        const saved = try tmp.dir.readFileAlloc(std.testing.io, "report.json", allocator, .limited(4096));
        defer allocator.free(saved);
        try std.testing.expectEqualStrings("PREVIOUS", saved);
    }
}
