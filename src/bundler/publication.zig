//! Bundle outputs borrowed for one synchronous visit. Adapters implement
//! write(Artifact) and must copy anything they retain beyond that call.
const std = @import("std");
const BundleResult = @import("bundler.zig").BundleResult;
const OutputFile = @import("emitter.zig").OutputFile;

pub const Artifact = struct {
    kind: enum { bundle, chunk, asset, sourcemap },
    path: []const u8,
    contents: []const u8,
    /// Chunk metadata is valid for the same lifetime as the bytes.
    chunk: ?*const OutputFile = null,
};

pub const Options = struct {
    /// null for a host with no single-file destination.
    single_path: ?[]const u8 = "bundle.js",
    maps: enum { none, eager, materialize } = .materialize,
    assets: bool = true,
};

pub const Stats = struct {
    files: usize = 0,
    code_bytes: usize = 0,
    asset_bytes: usize = 0,
};

/// Ordinary unresolved imports remain external. A failed worker build has
/// no script to reference. Hosts may also impose a stricter policy.
pub fn firstBlockingError(result: *const BundleResult) ?[]const u8 {
    for (result.getDiagnostics()) |d| {
        if (d.severity == .@"error" and (d.blocks_output or d.code != .unresolved_import)) return d.message;
    }
    return null;
}

pub fn hasBlockingError(result: *const BundleResult) bool {
    return firstBlockingError(result) != null;
}

fn writeMap(allocator: std.mem.Allocator, sink: anytype, path: []const u8, json: []const u8) !void {
    const name = try std.fmt.allocPrint(allocator, "{s}.map", .{path});
    defer allocator.free(name);
    try sink.write(.{ .kind = .sourcemap, .path = name, .contents = json });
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
            try writeMap(allocator, sink, chunk.path, json);
            stats.files += 1;
        }
    } else if (!result.module_delta and options.single_path != null) {
        const path = options.single_path.?;
        try sink.write(.{ .kind = .bundle, .path = path, .contents = result.output });
        stats.files += 1;
        stats.code_bytes = result.output.len;
        if (options.maps != .none) {
            if (result.sourcemap) |json| {
                try writeMap(allocator, sink, path, json);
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
    diags[0].blocks_output = true;
    try std.testing.expect(hasBlockingError(&result));
    diags[0].blocks_output = false;
    diags[1].severity = .@"error";
    try std.testing.expect(hasBlockingError(&result));
    try std.testing.expectEqualStrings(diags[1].message, firstBlockingError(&result).?);
}

test "publication generates lazy chunk maps only when a host requests them" {
    const Sink = struct {
        maps: usize = 0,

        pub fn write(self: *@This(), file: Artifact) !void {
            if (file.kind != .sourcemap) return;
            try std.testing.expectEqualStrings("chunk.js.map", file.path);
            try std.testing.expect(std.mem.indexOf(u8, file.contents, "\"file\":\"chunk.js\"") != null);
            self.maps += 1;
        }
    };
    var builder = @import("../codegen/sourcemap.zig").SourceMapBuilder.init(std.testing.allocator);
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
