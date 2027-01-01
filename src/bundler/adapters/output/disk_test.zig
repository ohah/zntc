const std = @import("std");
const DiskOutput = @import("disk.zig");
const fs_path = std.fs.path;
const allocator = if (@import("builtin").sanitize_thread) std.heap.c_allocator else std.testing.allocator;

test "workers that check inputs in parallel preserve hard links, report order and the first failure before any write" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "input.js", .data = "original" });
    try tmp.dir.hardLink("input.js", tmp.dir, "linked.js", io, .{});
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const input = try fs_path.join(a, &.{ root, "input.js" });
    const report_path = try fs_path.join(a, &.{ root, "report.json" });
    const missing = try fs_path.join(a, &.{ root, "next.js" });
    for ([_]bool{ true, false }) |report_first| {
        var disk = DiskOutput.init(allocator, io, root);
        defer disk.deinit();
        var report: DiskOutput.Report = .{ .path = report_path };
        disk.report = &report;
        try disk.writeFile("next.js", "never created");
        try disk.writeFile("linked.js", "never written");
        var inputs: [2051][]const u8 = @splat("");
        inputs[0] = if (report_first) report_path else input;
        inputs[1025] = if (report_first) input else report_path;
        inputs[2050] = missing;
        try disk.protectAll(&inputs);
        try t.expectError(error.WouldOverwriteInput, disk.flush());
        try t.expectEqual(@as(?anyerror, if (report_first) error.OutputPathCollision else null), report.failure);
        try t.expectEqual(0, disk.written_count);
        inputs[0] = "";
        inputs[1025] = "";
        disk.inputs.clearRetainingCapacity();
        try disk.protectAll(&inputs);
        try t.expectError(error.WouldOverwriteInput, disk.validate());
    }
    try t.expectEqualStrings("original", try tmp.dir.readFileAlloc(io, "input.js", a, .limited(64)));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "next.js", .{}));
}

test "workers that check inputs in parallel reject a clean that would remove a trailing source through a symlink" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dist");
    try tmp.dir.writeFile(io, .{ .sub_path = "input.js", .data = "before" });
    tmp.dir.symLink(io, "../input.js", "dist/alias.js", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const dist = try fs_path.join(a, &.{ root, "dist" });
    var disk = DiskOutput.init(allocator, io, dist);
    defer disk.deinit();
    disk.clean = true;
    try disk.writeFile("new.js", "after");
    var inputs: [1025][]const u8 = @splat(try fs_path.join(a, &.{ root, "input.js" }));
    inputs[1024] = try fs_path.join(a, &.{ dist, "alias.js" });
    try disk.protectAll(&inputs);
    try t.expectError(error.UnsafeCleanDirectory, disk.flush());
    try t.expectEqual(0, disk.written_count);
    try t.expectEqualStrings("before", try tmp.dir.readFileAlloc(io, "dist/alias.js", a, .limited(64)));
}

test "workers that check inputs honor path order across ranges and resolve missing leaves under links" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dist");
    tmp.dir.symLink(io, "dist", "alias", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    try tmp.dir.symLink(io, "gone", "dangling", .{});
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const dangling = try fs_path.join(a, &.{ root, "dangling" });
    const missing = try fs_path.join(a, &.{ root, "alias", "next.js" });
    const report_path = try fs_path.join(a, &.{ root, "report.json" });

    // With two workers the second range belongs to worker 1, the third
    // to worker 0. Reducing by worker number would reverse their errors.
    for ([_]bool{ true, false }) |report_first| {
        var disk = DiskOutput.init(allocator, io, root);
        defer disk.deinit();
        var report: DiskOutput.Report = .{ .path = report_path };
        disk.report = &report;
        try disk.writeFile("dist/next.js", "never written");
        var inputs: [1024][]const u8 = @splat("");
        inputs[64] = if (report_first) report_path else dangling;
        inputs[128] = missing;
        inputs[192] = if (report_first) dangling else report_path;
        try disk.protectAll(&inputs);
        try t.expectError(if (report_first) error.WouldOverwriteInput else error.InvalidOutputPath, disk.flush());
        try t.expectEqual(@as(?anyerror, if (report_first) error.OutputPathCollision else null), report.failure);
        try t.expectEqual(0, disk.written_count);
    }
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "dist/next.js", .{}));
}
