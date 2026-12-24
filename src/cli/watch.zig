//! CLI watch helpers.

const std = @import("std");

/// 폴링 fallback watch 의 mtime 확인 주기(ms). `--watch-delay`(기본 16) 값을 쓰되 0/과소값은
/// busy-loop 방지로 10ms floor. JS CLI(bin/zntc.mjs)의 fs.watch debounce 와 같은 노브 —
/// 거기선 이벤트 후 debounce, 폴링인 여기선 확인 주기. (예전엔 500ms 하드코딩이라 반응성 저하.)
pub fn pollIntervalMs(delay_ms: u32) i64 {
    return @max(@as(i64, delay_ms), 10);
}

/// 단일 파일을 폴링 방식으로 감시한다 (D048).
/// 파일의 mtime을 `delay_ms`(--watch-delay, 기본 16ms)마다 확인하여 변경되면 재트랜스파일.
/// Ctrl+C로 종료될 때까지 무한 루프를 돈다.
pub fn watchFile(
    comptime transpileFn: anytype,
    allocator: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    output_path: ?[]const u8,
    delay_ms: u32,
    options: anytype,
    stderr: anytype,
) !void {
    var stdout_state = std.Io.File.stdout().writerStreaming(io, &.{});
    const stdout = &stdout_state.interface;

    // 초기 mtime 저장
    var last_mtime = getFileMtime(io, file_path) catch |err| {
        try stderr.print("zntc: cannot stat '{s}': {}\n", .{ file_path, err });
        return error.WatchFailed;
    };

    try stdout.print("[watch] Watching for file changes...\n", .{});

    const poll_ms = pollIntervalMs(delay_ms);
    while (true) {
        io.sleep(std.Io.Duration.fromMilliseconds(poll_ms), .awake) catch {};

        const current_mtime = getFileMtime(io, file_path) catch continue;

        if (current_mtime != last_mtime) {
            last_mtime = current_mtime;
            try stdout.print("[watch] File changed: {s}\n", .{file_path});
            transpileFn(allocator, io, file_path, null, output_path, options) catch |err| {
                try stderr.print("zntc: watch re-transpile error: {}\n", .{err});
            };
        }
    }
}

const DiskOutput = @import("zntc_lib").app.DiskOutput;

/// Directory transpilation checks every destination, including unmodified files
/// during watch, before compiling the first changed file.
pub fn planTranspileTarget(disk: *DiskOutput, path: []const u8, relative: []const u8, source_map: bool) ![]const u8 {
    const a = disk.arena.allocator();
    const stem = relative[0 .. relative.len - std.fs.path.extension(relative).len];
    const output_rel = try std.fmt.allocPrint(a, "{s}.js", .{stem});
    const dest = try std.fs.path.join(a, &.{ disk.outdir, output_rel });
    try disk.protect(path);
    try disk.add(dest, "", disk.outdir);
    if (source_map) try disk.add(try std.fmt.allocPrint(a, "{s}.map", .{dest}), "", disk.outdir);
    return dest;
}

/// 디렉토리를 폴링 방식으로 감시한다 (D048).
/// 매 `delay_ms`(--watch-delay, 기본 16ms)마다 디렉토리를 재순회하여 .ts/.tsx 파일의
/// mtime을 확인하고, 변경된 파일만 재트랜스파일한다.
pub fn watchDirectory(
    comptime transpileFn: anytype,
    allocator: std.mem.Allocator,
    io: std.Io,
    input_dir: []const u8,
    output_dir: []const u8,
    delay_ms: u32,
    options: anytype,
    stderr: anytype,
) !void {
    var stdout_state = std.Io.File.stdout().writerStreaming(io, &.{});
    const stdout = &stdout_state.interface;

    // mtime 맵: 파일 경로(소유) -> mtime
    var mtime_map: std.StringHashMapUnmanaged(i128) = .empty;
    defer {
        var it = mtime_map.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
        }
        mtime_map.deinit(allocator);
    }

    // 초기 mtime 수집
    try collectMtimes(allocator, io, input_dir, &mtime_map);

    try stdout.print("[watch] Watching for file changes...\n", .{});

    const poll_ms = pollIntervalMs(delay_ms);
    while (true) {
        io.sleep(std.Io.Duration.fromMilliseconds(poll_ms), .awake) catch {};

        // 현재 파일 상태 수집
        var current_mtimes: std.StringHashMapUnmanaged(i128) = .empty;
        defer {
            var it = current_mtimes.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
            }
            current_mtimes.deinit(allocator);
        }

        collectMtimes(allocator, io, input_dir, &current_mtimes) catch continue;

        var it = current_mtimes.iterator();
        while (it.next()) |entry| {
            if (mtime_map.get(entry.key_ptr.*) != entry.value_ptr.*) break;
        } else continue;

        const Job = struct { path: []const u8, dest: []const u8 };
        var disk = DiskOutput.init(allocator, io, output_dir);
        defer disk.deinit();
        disk.allow_overwrite = options.allow_overwrite;
        try disk.protectAll(options.config_inputs);
        var changes: std.ArrayList(Job) = .empty;
        it = current_mtimes.iterator();
        while (it.next()) |entry| {
            const path = entry.key_ptr.*;
            const rel = std.mem.trimStart(u8, path[input_dir.len..], if (std.fs.path.sep == '/') "/" else "/\\");
            const dest = try planTranspileTarget(&disk, path, rel, options.core.sourcemap);
            if (mtime_map.get(path) == entry.value_ptr.*) continue;
            try stdout.print("[watch] File changed: {s}\n", .{path});
            try changes.append(disk.arena.allocator(), .{ .path = path, .dest = dest });
        }
        if (disk.validate()) |_| {
            for (changes.items) |job| {
                transpileFn(allocator, io, job.path, null, job.dest, options) catch |err| {
                    try stderr.print("zntc: watch re-transpile error: {}\n", .{err});
                };
            }
        } else |err| try stderr.print("zntc: watch output validation failed: {}\n", .{err});
        std.mem.swap(std.StringHashMapUnmanaged(i128), &mtime_map, &current_mtimes);
    }
}

/// JSON 문자열을 이스케이프하여 출력한다 (--watch-json용).
pub fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => if (c < 0x20) {
                // RFC 8259: 제어 문자 (0x00-0x1F)는 \u00XX로 이스케이프
                try writer.print("\\u{x:0>4}", .{@as(u16, c)});
            } else {
                try writer.writeByte(c);
            },
        }
    }
    try writer.writeByte('"');
}

/// 파일의 mtime(수정 시각)을 i128 나노초 단위로 반환한다.
pub fn getFileMtime(io: std.Io, path: []const u8) !i128 {
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    // 0.16: stat.mtime 은 Io.Timestamp → ns(i128) 로 변환.
    return stat.mtime.toNanoseconds();
}

/// Keep unavailable bundle inputs in the polling set. A separate sentinel
/// detects both deletion and recreation, including files timestamped at epoch.
pub fn bundleInputMtime(io: std.Io, path: []const u8) i128 {
    return getFileMtime(io, path) catch std.math.minInt(i128);
}

/// path → mtime upsert. 키 충돌 시 std.HashMap.put 이 기존 키 유지 +
/// 값만 갱신하는 동작 때문에 무조건 dupe 후 put 하면 두 번째 dupe 가 leak.
/// getPtr 로 존재 확인 후 새 entry 일 때만 dupe.
pub fn upsertMtimePath(
    allocator: std.mem.Allocator,
    io: std.Io,
    map: *std.StringHashMapUnmanaged(i128),
    path: []const u8,
) void {
    const mt = bundleInputMtime(io, path);
    if (map.getPtr(path)) |existing| {
        existing.* = mt;
        return;
    }
    const duped = allocator.dupe(u8, path) catch return;
    map.put(allocator, duped, mt) catch allocator.free(duped);
}

/// 디렉토리를 순회하며 .ts/.tsx 파일의 mtime을 수집한다.
/// mtime_map에 파일 전체 경로(소유) -> mtime을 저장한다.
pub fn collectMtimes(
    allocator: std.mem.Allocator,
    io: std.Io,
    input_dir: []const u8,
    mtime_map: *std.StringHashMapUnmanaged(i128),
) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, input_dir, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(allocator);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;

        const path = entry.path;
        if (std.mem.indexOf(u8, path, "node_modules") != null) continue;

        const is_ts = std.mem.endsWith(u8, path, ".ts");
        const is_tsx = std.mem.endsWith(u8, path, ".tsx");
        if (!is_ts and !is_tsx) continue;
        if (std.mem.endsWith(u8, path, ".d.ts")) continue;

        // 전체 경로 구성
        const full_path = try std.fs.path.join(allocator, &.{ input_dir, path });

        const mtime = getFileMtime(io, full_path) catch {
            allocator.free(full_path);
            continue;
        };

        // full_path를 키로 소유권 이전
        mtime_map.put(allocator, full_path, mtime) catch {
            allocator.free(full_path);
            continue;
        };
    }
}

const scan = @import("zntc_lib").server.watch_scan;
const Mtimes = std.StringHashMapUnmanaged(i128);

/// Directory changes trigger discovery. Existing file mtimes belong to the
/// polling loop so rescanning during an edit never consumes the edit.
pub const WatchFolders = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    outputs: *const scan.Outputs,
    dirs: Mtimes = .empty,
    files: *Mtimes,
    initial: bool = true,
    retry: bool = false,

    pub fn deinit(self: *WatchFolders) void {
        var it = self.dirs.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.dirs.deinit(self.allocator);
        self.dirs = .empty;
    }

    pub fn changed(self: *const WatchFolders) bool {
        if (self.retry) return true;
        var it = self.dirs.iterator();
        while (it.next()) |entry| {
            if (bundleInputMtime(self.io, entry.key_ptr.*) != entry.value_ptr.*) return true;
        }
        return false;
    }

    pub fn refresh(self: *WatchFolders, roots: []const []const u8, filter: scan.Filter, stderr: *std.Io.Writer) !void {
        self.deinit();
        self.retry = false;
        for (roots) |root| {
            upsertMtimePath(self.allocator, self.io, &self.dirs, root);
            scan.scanRoot(self.allocator, self.io, root, filter, self.outputs, self, visit) catch |err| {
                // A root can be deleted and re-created while watching. Its
                // own timestamp remains registered even when openDir fails.
                if (self.initial) try stderr.print("[watch] failed to scan --watch-folder '{s}': {}\n", .{ root, err });
                if (err == error.OutOfMemory) return err;
                if (err == error.FileNotFound and bundleInputMtime(self.io, root) != std.math.minInt(i128)) self.retry = true;
            };
        }
        self.initial = false;
    }

    fn visit(self: *WatchFolders, path: []const u8, kind: std.Io.File.Kind) bool {
        const map = if (kind == .directory) &self.dirs else self.files;
        const slot = map.getOrPut(self.allocator, path) catch return false;
        if (slot.found_existing) return false;
        slot.value_ptr.* = if (self.initial or kind == .directory)
            bundleInputMtime(self.io, path)
        else
            std.math.minInt(i128);
        return true;
    }
};
