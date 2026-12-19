//! Native output adapter. The bundler owns the order of publication, while
//! hosts choose the directory and may specify an explicit single-file path.
const std = @import("std");
const Artifact = @import("../bundler/publication.zig").Artifact;
const DiskOutput = @This();

allocator: std.mem.Allocator,
io: std.Io,
outdir: []const u8,
explicit_bundle_path: ?[]const u8 = null,

pub fn write(self: DiskOutput, file: Artifact) !void {
    if (self.explicit_bundle_path) |entry| {
        if (file.kind == .bundle or file.kind == .sourcemap)
            return self.writePath(file.path, file.contents);
        if (file.kind == .asset and self.outdir.len == 0) {
            var sibling = self;
            sibling.outdir = std.fs.path.dirname(entry) orelse "";
            return sibling.writeFile(file.path, file.contents);
        }
    }
    try self.writeFile(file.path, file.contents);
}

pub fn writeFile(self: DiskOutput, path: []const u8, contents: []const u8) !void {
    // Derived names (including user templates) must stay under the output
    // directory. The explicit outfile and its map are handled separately.
    if (std.fs.path.isAbsolute(path) or std.fs.path.diskDesignator(path).len != 0)
        return error.InvalidOutputPath;
    var parts = std.mem.tokenizeAny(u8, path, if (std.fs.path.sep == '/') "/" else "/\\");
    var depth: usize = 0;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (depth == 0) return error.InvalidOutputPath;
            depth -= 1;
        } else depth += 1;
    }
    try self.writePath(path, contents);
}

fn writePath(self: DiskOutput, path: []const u8, contents: []const u8) !void {
    const joined = if (self.outdir.len == 0 or std.fs.path.isAbsolute(path))
        null
    else
        try std.fs.path.join(self.allocator, &.{ self.outdir, path });
    defer if (joined) |p| self.allocator.free(p);
    const full_path = joined orelse path;
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(full_path)) |dir| try cwd.createDirPath(self.io, dir);
    try cwd.writeFile(self.io, .{ .sub_path = full_path, .data = contents });
}
