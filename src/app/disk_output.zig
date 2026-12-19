//! Native output adapter. The bundler owns the order of publication, while
//! hosts choose the directory and may specify an explicit single-file path.
const std = @import("std");
const Artifact = @import("../bundler/publication.zig").Artifact;
const DiskOutput = @This();

allocator: std.mem.Allocator,
io: std.Io,
outdir: []const u8,
explicit_bundle_path: ?[]const u8 = null,
report: ?*Report = null,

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
    if (self.report) |report| report.exclude(self.io, full_path);
}

/// Optional sidecar with a caller-specified path. Observe mandatory files as
/// they are written, but never let a report failure interrupt those writes.
pub const Report = struct {
    path: []const u8,
    failure: ?anyerror = null,

    pub fn exclude(self: *Report, io: std.Io, protected: []const u8) void {
        if (self.failure != null) return;
        if (std.mem.eql(u8, self.path, protected)) {
            self.failure = error.OutputPathCollision;
            return;
        }
        const cwd = std.Io.Dir.cwd();
        // Compare physical identities so directory aliases and case folding
        // also work when CLI inputs and outputs use different path spellings.
        const target = cwd.statFile(io, self.path, .{}) catch |err| {
            if (err != error.FileNotFound) self.failure = err;
            return;
        };
        const actual = cwd.statFile(io, protected, .{}) catch |err| {
            if (err != error.FileNotFound) self.failure = err;
            return;
        };
        if (target.inode == actual.inode) self.failure = error.OutputPathCollision;
    }

    pub fn replace(self: Report, io: std.Io, json: []const u8, inputs: []const []const u8) !void {
        if (self.failure) |err| return err;
        if (self.path.len == 0 or std.fs.path.isSep(self.path[self.path.len - 1])) return error.InvalidOutputPath;
        const cwd = std.Io.Dir.cwd();
        const previous = cwd.statFile(io, self.path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (previous) |stat| {
            if (stat.kind != .file) return error.InvalidOutputPath;
            if (stat.permissions.readOnly()) return error.AccessDenied;
            // Module paths may name a symlink even when the report uses its
            // target's real path. Only an existing report can alias an input.
            for (inputs) |input| {
                if (std.mem.eql(u8, self.path, input)) return error.OutputPathCollision;
                if (!std.fs.path.isAbsolute(input) or std.mem.indexOfScalar(u8, input, 0) != null) continue;
                const source = cwd.statFile(io, input, .{}) catch |err| switch (err) {
                    error.FileNotFound => continue, // e.g. virtual modules
                    else => return err,
                };
                if (stat.inode == source.inode) return error.OutputPathCollision;
            }
        }
        var tmp = try cwd.createFileAtomic(io, self.path, .{
            .replace = true,
            .permissions = if (previous) |stat| stat.permissions else .default_file,
        });
        defer tmp.deinit(io);
        try tmp.file.writeStreamingAll(io, json);
        try tmp.replace(io);
    }
};
