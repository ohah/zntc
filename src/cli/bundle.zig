//! Bundling from the native command line: where the output goes, and the terminal as a host of
//! a watch session.
const std = @import("std");
const lib = @import("zntc_lib");
const watch_cli = @import("watch.zig");
const CliOptions = @import("options.zig").CliOptions;
const publication = lib.bundler.publication;
const error_report = lib.bundler.report;
const watch_scan = lib.server.watch_scan;
const watch_config = lib.server.watch_config;
const writeJsonString = lib.string_escape.writeJsonString;
const BundleResult = lib.bundler.BundleResult;
const Session = lib.bundler.IncrementalBundler;
pub const Outputs = watch_scan.Outputs;

pub const config_path = "zntc.config.json";

pub const Published = struct {
    bytes: usize = 0,
    failure: ?[]const u8 = null,

    pub fn ok(self: Published) bool {
        return self.failure == null;
    }
};

pub const Phase = enum { initial, rebuild };

/// Check the whole result before touching any output, including the metafile.
/// Diagnostics borrow from result until the watch event has been written.
pub fn publishBundle(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: *const CliOptions,
    result: *const BundleResult,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    phase: Phase,
    outputs: *Outputs,
) !Published {
    if (publication.firstBlockingError(result)) |message| return .{ .failure = message };
    // A watched tsconfig can lose outDir. Never fall back to writing chunks
    // into the working directory while waiting for the next valid generation.
    if (opts.output_dir == null and (opts.splitting or opts.preserve_modules))
        return .{ .failure = "splitting and preserve-modules require --outdir or tsconfig outDir" };
    if (result.outputs == null and opts.output_file == null and publication.needsAdditionalFiles(result)) {
        const message = "additional output files require an output path (-o or --outdir), stdout can only carry one file";
        if (!opts.watch) {
            try stderr.print("zntc: {s}\n", .{message});
            try stderr.flush();
        }
        return .{ .failure = message };
    }
    var report: ?lib.app.DiskOutput.Report = if (opts.mangle_report_path != null and publication.canPublishReport(result))
        .{ .path = opts.mangle_report_path.? }
    else
        null;
    const bytes = writeBundle(allocator, io, opts, result, stdout, stderr, phase, outputs, if (report) |*r| r else null) catch |err| {
        if (err == error.WouldOverwriteInput) {
            const message = "output would overwrite input file (use --allow-overwrite to permit)";
            if (!opts.watch) try stderr.print("zntc: {s}\n", .{message});
            return .{ .failure = message };
        }
        // `flush` has printed the path.
        if (err == error.OutputPathCollision) return .{ .failure = "more than one output file has the same path" };
        if (!opts.watch or err == error.OutOfMemory) return err;
        return .{ .failure = @errorName(err) };
    };
    // Publish optional instrumentation only after all mandatory writes.
    if (report) |r| {
        const written = if (result.mangle_report_json) |json|
            r.replace(io, json)
        else
            error.ReportUnavailable;
        if (written) |_| {
            if (opts.watch_roots_list.items.len > 0) outputs.record(io, r.path);
        } else |err| {
            if (opts.log_level != .silent and opts.log_level != .@"error")
                try stderr.print("warning: --mangle-report: cannot write '{s}': {s}\n", .{ r.path, @errorName(err) });
        }
    }
    return .{ .bytes = bytes };
}

/// Both cold and incremental builds use the same file layout. Keep stdout
/// (including the NDJSON channel) and human-readable status in the CLI.
fn writeBundle(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: *const CliOptions,
    result: *const BundleResult,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    phase: Phase,
    outputs: *Outputs,
    report: ?*lib.app.DiskOutput.Report,
) !usize {
    const split = result.outputs != null;
    const outdir = if (split) opts.output_dir orelse "." else if (opts.output_file) |file| std.fs.path.dirname(file) orelse "." else ".";
    var disk = lib.app.DiskOutput.init(allocator, io, outdir);
    defer disk.deinit();
    defer if (opts.watch_roots_list.items.len > 0) outputs.recordWrites(&disk);
    disk.allow_overwrite = opts.allow_overwrite;
    disk.report = report;
    disk.clean = opts.clean and phase == .initial and opts.output_dir != null and std.mem.eql(u8, opts.output_dir.?, outdir);
    if (!split and opts.output_dir == null) disk.explicit_bundle_path = opts.output_file;
    if (opts.input_file) |entry| try disk.protect(entry);
    try disk.protectAll(opts.extra_inputs.items);
    try result.protectInputs(&disk);
    if (opts.metafile_path) |file| if (result.metafile_json) |json| try disk.add(file, json, null);
    if (!split and opts.output_file == null) {
        try flush(&disk, opts, stderr);
        if (phase == .initial and !opts.watch_json) try stdout.writeAll(result.output);
        return result.output.len;
    }
    const stats = try publication.publish(allocator, result, .{
        .single_path = disk.explicit_bundle_path orelse if (opts.output_file) |file| std.fs.path.basename(file) else null,
    }, &disk);
    try flush(&disk, opts, stderr);
    if (!opts.watch_json) {
        if (result.outputs) |chunks| {
            if (phase == .initial) {
                for (chunks) |chunk| {
                    const path = try std.fs.path.join(allocator, &.{ outdir, chunk.path });
                    defer allocator.free(path);
                    try stdout.print("  {s} ({d} bytes)\n", .{ path, chunk.contents.len });
                }
                try stdout.print("Bundled → {d} chunks in {s}/\n", .{ chunks.len, outdir });
            } else try stderr.print("[watch] Rebuilt → {d} chunks\n", .{chunks.len});
        } else if (phase == .initial) {
            try stdout.print("Bundled → {s} ({d} bytes)\n", .{ opts.output_file.?, stats.code_bytes });
        } else try stderr.print("[watch] Rebuilt → {s} ({d} bytes)\n", .{ opts.output_file.?, stats.code_bytes });
    }
    return stats.code_bytes;
}

fn flush(disk: *lib.app.DiskOutput, opts: *const CliOptions, stderr: *std.Io.Writer) !void {
    disk.flush() catch |err| {
        if (err == error.OutputPathCollision and !opts.watch) {
            try stderr.print("zntc: " ++ lib.app.DiskOutput.collision_message ++ "\n", .{disk.conflict});
            try stderr.flush();
        }
        return err;
    };
}

/// Polls the modification times of the inputs. An edit of the CLI configuration ends the
/// session with `error.ReloadWatchConfig`, because it can change every option.
pub const Watch = struct {
    pub const Changes = []const []const u8;

    allocator: std.mem.Allocator,
    io: std.Io,
    opts: *const CliOptions,
    config: *watch_config.State,
    session: *Session,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    outputs: *Outputs,
    /// Entry points and the CLI configuration, watched whether or not a build reads them.
    entries: []const []const u8,
    /// The output directory of the command line. Without one a tsconfig decides.
    requested_outdir: ?[]const u8,
    /// This session replaces one that ended for a new configuration.
    reload: bool,
    started: bool = false,
    mtimes: watch_cli.Mtimes = .empty,
    folders: watch_cli.WatchFolders = undefined,
    changed: std.ArrayList([]const u8) = .empty,

    pub fn run(self: *Watch, first: *BundleResult) !void {
        self.folders = .{ .allocator = self.allocator, .io = self.io, .files = &self.mtimes, .outputs = self.outputs };
        defer {
            var it = self.mtimes.keyIterator();
            while (it.next()) |path| self.allocator.free(path.*);
            self.mtimes.deinit(self.allocator);
            self.folders.deinit();
            self.clearChanged();
            self.changed.deinit(self.allocator);
        }
        try lib.bundler.watch.run(self.session, self, self.io, first);
    }

    /// Only machine readable events list single modules.
    pub fn policy(self: *Watch) ?Session.Policy {
        return if (self.opts.watch_json) .{} else null;
    }

    fn watched(self: *const Watch) watch_scan.Folders {
        return .{ .roots = self.opts.watch_roots_list.items, .filter = .{
            .include = self.opts.watch_include_list.items,
            .exclude = self.opts.watch_exclude_list.items,
        } };
    }

    pub fn next(self: *Watch) !?Changes {
        // 폴링 간격 = --watch-delay (기본 16ms). 과거엔 500ms 하드코딩이라 watch
        // 반응성이 폴링 대기에 묻혔다(watch_cli.pollIntervalMs 가 0/과소값 floor).
        const interval = watch_cli.pollIntervalMs(self.opts.watch_delay_ms);
        while (true) {
            self.io.sleep(std.Io.Duration.fromMilliseconds(interval), .awake) catch {};
            if (self.folders.changed()) try self.refreshFolders();
            self.clearChanged();
            var it = self.mtimes.iterator();
            while (it.next()) |entry| {
                const path = entry.key_ptr.*;
                const mtime = watch_cli.bundleInputMtime(self.io, path);
                if (mtime == entry.value_ptr.*) continue;
                if (self.session.sameFolder(self.io, path)) {
                    entry.value_ptr.* = mtime;
                    continue;
                }
                if (self.session.followsFolder(path)) {
                    entry.value_ptr.* = mtime;
                    const known = self.changed.items.len;
                    try self.session.arrivals(self.io, path, self.allocator, &self.changed);
                    var i = known;
                    while (i < self.changed.items.len) {
                        const file = self.changed.items[i];
                        // An input that was missing is watched itself.
                        if (self.mtimes.contains(file)) {
                            self.allocator.free(self.changed.orderedRemove(i));
                            continue;
                        }
                        if (!self.opts.watch_json) try self.stderr.print("[watch] Found: {s}\n", .{file});
                        i += 1;
                    }
                    continue;
                }
                if (!self.opts.watch_json) try self.stderr.print("[watch] Changed: {s}\n", .{path});
                if (std.mem.eql(u8, path, config_path)) return error.ReloadWatchConfig;
                entry.value_ptr.* = mtime;
                // The build can drop the path from the inputs before it is reported.
                try self.changed.append(self.allocator, try self.allocator.dupe(u8, path));
            }
            if (self.changed.items.len > 0) return self.changed.items;
        }
    }

    fn clearChanged(self: *Watch) void {
        for (self.changed.items) |path| self.allocator.free(path);
        self.changed.clearRetainingCapacity();
    }

    fn fileCount(self: *const Watch, result: *const BundleResult) usize {
        return self.mtimes.count() -| result.followed_folders.len;
    }

    fn refreshFolders(self: *Watch) !void {
        const folders = self.watched();
        try self.folders.refresh(folders.roots, folders.filter, self.stderr);
    }

    pub fn build(self: *Watch, changes: Changes) !BundleResult {
        return self.config.build(self.io, self.session, .{ .changed_paths = changes });
    }

    pub fn failed(self: *Watch, err: anyerror) !void {
        const reason = error_report.failure(err);
        if (!self.opts.watch_json) return self.stderr.print("[watch] Bundle failed: {s}\n", .{reason});
        try self.stdout.writeAll("{\"type\":\"rebuild\",\"success\":false,\"error\":");
        try writeJsonString(self.stdout, reason);
        try self.stdout.writeAll("}\n");
    }

    pub fn publish(self: *Watch, result: *BundleResult, _: bool) !Published {
        var opts = self.opts.*;
        if (self.started and self.requested_outdir == null and self.config.source != null) opts.output_dir = self.config.out_dir;
        const phase: Phase = if (self.started or self.reload) .rebuild else .initial;
        return publishBundle(self.allocator, self.io, &opts, result, self.stdout, self.stderr, phase, self.outputs);
    }

    pub fn track(self: *Watch, result: *BundleResult) !void {
        try lib.bundler.watch.reconcile(self.allocator, Inputs{ .watch = self }, self.entries, result);
        // The output is written by now. Its folder can be one of those.
        if (!self.started) try self.refreshFolders();
    }

    pub fn notify(self: *Watch, round: anytype) !bool {
        self.started = true;
        const changes = round.changes orelse return self.notifyReady(round);
        const result = round.result;
        const failure = round.published.failure orelse if (round.failure) |err| @errorName(err) else null;
        // An unresolved import does not stop the output, so it has to be reported on its own.
        if (result.hasErrors() and self.opts.log_level != .silent)
            try error_report.write(self.stderr, result, .@"error", .{});
        if (!self.opts.watch_json) {
            if (failure) |message| {
                if (self.opts.log_level != .silent and publication.hasBlockingError(result))
                    try self.stderr.writeAll("[watch] Rebuild failed\n")
                else
                    try self.stderr.print("[watch] Rebuild failed: {s}\n", .{message});
            }
            return true;
        }

        const w = self.stdout;
        if (failure) |message| {
            try w.writeAll("{\"type\":\"rebuild\",\"success\":false,\"error\":");
            try self.writeFailure(result, message);
            try w.writeAll("}\n");
            return true;
        }
        try w.writeAll("{\"type\":\"rebuild\",\"success\":true,\"changed\":");
        try writeList(w, changes);
        if (result.module_dev_codes == null) {
            // dev_mode가 아닌 경우 기존 modules 필드 유지 (하위 호환)
            try w.writeAll(",\"modules\":");
            try writeList(w, result.module_paths orelse &.{});
        } else if (round.delivery.updates) |updates| {
            try w.writeAll(",\"updates\":[");
            for (updates, 0..) |update, i| {
                if (i > 0) try w.writeByte(',');
                try w.writeAll("{\"id\":");
                try writeJsonString(w, update.id);
                try w.writeAll(",\"code\":");
                try writeJsonString(w, update.code);
                if (update.map) |map| {
                    try w.writeAll(",\"map\":");
                    try writeJsonString(w, map);
                }
                try w.writeByte('}');
            }
            try w.writeByte(']');
            if (round.delivery.other_modules) try w.writeAll(",\"graph_changed\":true");
        } else {
            // updates 로 따라잡을 수 없는 변경 → full reload
            try w.writeAll(",\"graph_changed\":true");
        }
        try w.print(",\"bytes\":{d}}}\n", .{round.published.bytes});
        return true;
    }

    fn notifyReady(self: *Watch, round: anytype) !bool {
        const published = round.published;
        if (!self.opts.watch_json) {
            if (published.failure) |message| {
                if (!publication.hasBlockingError(round.result))
                    try self.stderr.print("[watch] Output failed: {s}\n", .{message});
            }
            try writeAnalysis(self.stderr, self.opts, round.result);
            try self.stderr.print("[watch] Watching {d} files for changes...\n", .{self.fileCount(round.result)});
            return true;
        }
        try writeAnalysis(self.stderr, self.opts, round.result);
        const w = self.stdout;
        if (self.reload) {
            try w.writeAll("{\"type\":\"rebuild\",\"changed\":[\"" ++ config_path ++ "\"],\"graph_changed\":true");
            if (published.ok()) try w.writeAll(",\"success\":true");
        } else {
            try w.print("{{\"type\":\"ready\",\"files\":{d},\"bytes\":{d}", .{ self.fileCount(round.result), published.bytes });
        }
        if (published.failure) |message| {
            try w.writeAll(",\"success\":false,\"error\":");
            try self.writeFailure(round.result, message);
        }
        try w.writeAll("}\n");
        return true;
    }

    fn writeFailure(self: *Watch, result: *const BundleResult, message: []const u8) !void {
        if (!publication.hasBlockingError(result)) return writeJsonString(self.stdout, message);
        const text = try error_report.text(self.allocator, result);
        defer self.allocator.free(text);
        try writeJsonString(self.stdout, text);
    }

    fn writeList(w: *std.Io.Writer, items: []const []const u8) !void {
        try w.writeByte('[');
        for (items, 0..) |item, i| {
            if (i > 0) try w.writeByte(',');
            try writeJsonString(w, item);
        }
        try w.writeByte(']');
    }

    /// The set of inputs `bundler.watch.reconcile` keeps up to date. A path without a file has
    /// the lowest time, so that its appearance is a change like any other.
    const Inputs = struct {
        watch: *Watch,

        pub fn contains(self: Inputs, path: []const u8) bool {
            return self.watch.mtimes.contains(path);
        }

        pub fn keyIterator(self: Inputs) watch_cli.Mtimes.KeyIterator {
            return self.watch.mtimes.keyIterator();
        }

        pub fn add(self: Inputs, path: []const u8, since: i96, existed: bool) void {
            const watch = self.watch;
            watch_cli.upsertMtimePath(watch.allocator, watch.io, &watch.mtimes, path);
            // Any other time than that of the file makes it a change.
            if (watch_scan.changedSince(watch.io, path, since, existed)) if (watch.mtimes.getPtr(path)) |mtime| {
                mtime.* += 1;
            };
        }

        pub fn addMissing(self: Inputs, path: []const u8) void {
            self.add(path, std.math.maxInt(i96), false);
            if (self.watch.mtimes.getPtr(path)) |mtime| mtime.* = std.math.minInt(i128);
        }

        pub fn remove(self: Inputs, path: []const u8) void {
            if (self.watch.mtimes.fetchRemove(path)) |entry| self.watch.allocator.free(entry.key);
        }

        pub fn notifyOnRecovery(_: Inputs, _: []const u8) void {}

        pub fn ownedByFolder(self: Inputs, path: []const u8) bool {
            if (self.watch.mtimes.get(path).? == std.math.minInt(i128)) return false;
            return self.watch.watched().own(path, self.watch.outputs);
        }
    };
};

/// analyze 출력 (stderr)
pub fn writeAnalysis(stderr: *std.Io.Writer, opts: *const CliOptions, result: *const BundleResult) !void {
    if (!opts.analyze) return;
    if (result.metafile_json) |json| try stderr.print("\n{s}", .{json});
}
