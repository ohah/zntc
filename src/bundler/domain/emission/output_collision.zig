//! Two results with one file name: only one of them could be written, and imports would read the wrong file.

const std = @import("std");
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const OutputFile = @import("output_file.zig").OutputFile;

/// Reports every name that more than one chunk has and returns whether there was one.
pub fn diagnoseChunks(graph: *ModuleGraph, chunks: []const OutputFile) !bool {
    var counts: std.StringArrayHashMapUnmanaged(usize) = .empty;
    defer counts.deinit(graph.allocator);
    for (chunks) |chunk| {
        const count = try counts.getOrPutValue(graph.allocator, chunk.path, 0);
        count.value_ptr.* += 1;
    }
    var found = false;
    for (counts.keys(), counts.values()) |name, count| if (count > 1) {
        try report(graph, chunks, name);
        found = true;
    };
    return found;
}

/// Names the source files that end up in `name`, as far as the graph knows them.
pub fn report(graph: *ModuleGraph, chunks: []const OutputFile, name: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(graph.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var sources: std.ArrayList([]const u8) = .empty;
    var chunk_count: usize = 0;
    var has_implementation = false;
    for (chunks) |chunk| if (std.mem.eql(u8, chunk.path, name)) if (sourceOf(chunk)) |path| {
        chunk_count += 1;
        has_implementation = has_implementation or isImplementation(chunks, chunk, path);
        for (sources.items) |known| {
            if (std.mem.eql(u8, known, path)) break;
        } else try sources.append(a, path);
    };
    const from_chunks = sources.items.len;
    var modules = graph.modulesIterator();
    while (modules.next()) |module| {
        const asset = module.asset_data orelse continue;
        var writes = std.mem.eql(u8, asset.output_name, name);
        for (asset.scale_variants) |variant| writes = writes or std.mem.eql(u8, variant.output_name, name);
        if (writes) try sources.append(a, module.path);
    }

    var message: std.ArrayList(u8) = .empty;
    try message.print(a, "More than one file would be written as \"{s}\"", .{name});
    for (sources.items, 0..) |path, index| try message.print(a, "{s}{s}", .{ if (index == 0) ": " else ", ", path });

    // Three files with one name are met twice.
    for (graph.diagnostics.items) |known|
        if (known.code == .output_path_collision and std.mem.eql(u8, known.message, message.items)) return;

    try graph.addOwnedDiagnostic(.{
        .code = .output_path_collision,
        .severity = .@"error",
        .blocks_output = true,
        .file_path = if (sources.items.len > 0) sources.items[sources.items.len - 1] else "",
        .span = @import("../../../lexer/token.zig").Span.EMPTY,
        .step = .emit,
        .message = message.items,
        .suggestion = if (sources.items.len > from_chunks)
            "Add [hash] to --asset-names."
        else if (chunk_count < 2)
            null
        else if (has_implementation)
            "Add [hash] to --chunk-names."
        else if (graph.preserve_modules)
            try preservedAdvice(a, chunks, sources.items)
        else
            "Add [hash] to --entry-names or --chunk-names, or rename one of the files.",
    });
}

/// The entry of a chunk is its last module, since everything it imports runs before it.
fn sourceOf(chunk: OutputFile) ?[]const u8 {
    if (chunk.public_entry_facade) |facade| return facade.source_path;
    return if (chunk.module_ids.len > 0) chunk.module_ids[chunk.module_ids.len - 1] else null;
}

/// A preserved CommonJS entry has two files: the one with its name loads the other one, which is named
/// like a chunk.
fn isImplementation(chunks: []const OutputFile, chunk: OutputFile, source: []const u8) bool {
    if (chunk.public_entry_facade != null) return false;
    for (chunks) |other| if (other.public_entry_facade) |facade| if (std.mem.eql(u8, facade.source_path, source)) return true;
    return false;
}

/// A root above all files keeps their folders, which leaves only names that differ in the extension.
fn preservedAdvice(a: std.mem.Allocator, chunks: []const OutputFile, sources: []const []const u8) ![]const u8 {
    for (sources, 0..) |path, index| for (sources[0..index]) |other| {
        if (std.mem.eql(u8, withoutExtension(path), withoutExtension(other)))
            return "Rename one of the files. Their names differ only in the extension.";
    };
    var files: std.ArrayList([]const u8) = .empty;
    for (chunks) |chunk| if (sourceOf(chunk)) |path| if (std.fs.path.isAbsolute(path)) try files.append(a, path);
    const root = try @import("../graph/module_id.zig").commonAncestorDir(a, files.items);
    if (root.len == 0) return "Pass a folder that contains all files with --preserve-modules-root to keep the folders of the source files.";
    return std.fmt.allocPrint(a, "Pass --preserve-modules-root={s} to keep the folders of the source files.", .{root});
}

fn withoutExtension(path: []const u8) []const u8 {
    return path[0 .. path.len - std.fs.path.extension(path).len];
}
