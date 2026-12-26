//! JS supplies final paths after plugins, post-processing and outfile mapping.
//! Checking the same layout as Zig callers avoids maintaining two path policies.
const std = @import("std");
const common = @import("common.zig");
const c = common.c;
const DiskOutput = @import("zntc_lib").app.DiskOutput;

// A partial array would validate only a subset of the files JS is about to write.
fn paths(env: c.napi_env, obj: c.napi_value, name: [*:0]const u8, a: std.mem.Allocator) ?[]const []const u8 {
    const value = common.getNamedProperty(env, obj, name) orelse return null;
    var count: u32 = 0;
    if (c.napi_get_array_length(env, value, &count) != c.napi_ok) return null;
    const parsed = common.parseStringArray(env, value, a) orelse return null;
    if (parsed.len != count) return null;
    for (parsed) |path| if (std.mem.indexOfScalar(u8, path, 0) != null) return null;
    return parsed;
}

pub fn validateOutputPaths(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argc: usize = 1;
    var argv: [1]c.napi_value = undefined;
    if (c.napi_get_cb_info(env, info, &argc, &argv, null, null) != c.napi_ok or argc != 1)
        return common.throwError(env, "expected an output layout");
    var disk = DiskOutput.init(common.nativeAlloc(), common.io(), ".");
    defer disk.deinit();
    const a = disk.arena.allocator();
    const obj = argv[0];
    const inputs = paths(env, obj, "inputs", a) orelse return common.throwError(env, "invalid input paths");
    const outputs = paths(env, obj, "outputs", a) orelse return common.throwError(env, "invalid output paths");
    const roots = paths(env, obj, "roots", a) orelse return common.throwError(env, "invalid output directories");
    if (outputs.len != roots.len) return common.throwError(env, "invalid output layout");
    disk.allow_overwrite = common.getObjectBool(env, obj, "allowOverwrite", false);
    if (common.getNamedProperty(env, obj, "cleanRoot")) |value| {
        disk.clean = true;
        disk.outdir = common.getStringArg(env, value, a) orelse return common.throwError(env, "invalid clean directory");
    }
    disk.protectAll(inputs) catch return common.throwError(env, "OutOfMemory");
    disk.sources = paths(env, obj, "sources", a) orelse return common.throwError(env, "invalid source paths");
    for (outputs, roots) |file, root| disk.add(file, "", if (std.mem.eql(u8, root, "-")) null else root) catch |err|
        return common.throwError(env, @errorName(err));
    disk.validate() catch |err| return common.throwError(env, switch (err) {
        error.WouldOverwriteInput => "output would overwrite input file (set allowOverwrite: true or use --allow-overwrite to permit)",
        error.InvalidOutputPath => "output path is invalid or escapes the output directory",
        error.OutputPathCollision => std.fmt.allocPrintSentinel(a, DiskOutput.collision_message, .{disk.conflict}, 0) catch "OutOfMemory",
        error.UnsafeCleanDirectory => "--clean would remove input files or the working directory",
        else => @errorName(err),
    });
    var result: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &result);
    return result;
}
