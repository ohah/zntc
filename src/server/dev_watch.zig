//! The dev server as a host of a watch session: pages learn about a build over their socket.
//! Styles that no bundle contains skip the build and are swapped in place.
const std = @import("std");
const lib = @import("../root.zig");
const profile = @import("../profile.zig");
const DevServer = @import("dev_server.zig").DevServer;
const FileWatcher = @import("file_watcher.zig").FileWatcher;
const EventType = @import("events.zig").EventType;
const watch_config = @import("watch_config.zig");
const watch_scan = @import("watch_scan.zig");
const writeEscaped = lib.string_escape.writeEscaped;
const url_path = @import("../util/url_path.zig");
const BundleResult = lib.bundler.BundleResult;
const Session = lib.bundler.IncrementalBundler;
const Paths = std.StringHashMapUnmanaged(void);

const interval_ms: u32 = 500;

pub const DevWatch = struct {
    pub const Changes = struct {
        paths: []const []const u8,
        set: *const Paths,
    };

    /// Pages can only run a bundle without errors.
    const Published = struct {
        complete: bool,

        pub fn ok(self: Published) bool {
            return self.complete;
        }
    };

    server: *DevServer,
    config: *watch_config.State,
    session: *Session,
    watcher: FileWatcher,
    root: ?[]const u8,
    /// Everything the watcher has a subscription for, except the root folder.
    watched: Paths = .empty,
    /// Stylesheets below the root, whether or not a module imports them.
    styles: Paths = .empty,
    changed: std.ArrayList([]const u8) = .empty,
    changed_set: Paths = .empty,
    /// Inputs that were written while a build ran. No event will name them.
    written: Paths = .empty,
    /// Until the first inputs are watched, what the server read for a page can be out of date, too.
    since: i96,
    build_id: u64 = 0,
    build_start_ns: i96 = 0,
    snapshot: ?profile.ProfileSnapshot = null,

    pub fn run(server: *DevServer) void {
        const allocator = server.allocator;
        const io = server.io;
        var config = watch_config.State.init(allocator, server.config_source);
        defer config.deinit();
        var options = server.bundleOptions(server.abs_entries);
        options.collect_module_codes = true;
        var session = Session.init(allocator, options);
        defer session.deinit();
        var result = config.build(io, &session, .{}) catch return;
        defer result.deinit(allocator);

        const root = std.Io.Dir.cwd().realPathFileAlloc(io, server.root_path, allocator) catch null;
        defer if (root) |path| allocator.free(path);
        var self: DevWatch = .{
            .server = server,
            .config = &config,
            .session = &session,
            .watcher = FileWatcher.init(allocator, io) catch return,
            .root = root,
            .since = server.started,
        };
        defer self.deinit();
        self.watchStyles();
        lib.bundler.watch.run(&session, &self, io, &result) catch |err| {
            server.routineLog("  [watch] stopped: {s}\n", .{@errorName(err)});
        };
    }

    fn deinit(self: *DevWatch) void {
        self.clearChanges();
        self.changed.deinit(self.server.allocator);
        for ([_]*Paths{ &self.changed_set, &self.watched, &self.styles, &self.written }) |paths| {
            self.clear(paths);
            paths.deinit(self.server.allocator);
        }
        self.watcher.deinit();
    }

    fn clear(self: *DevWatch, paths: *Paths) void {
        var it = paths.keyIterator();
        while (it.next()) |path| self.server.allocator.free(path.*);
        paths.clearRetainingCapacity();
    }

    pub fn policy(_: *DevWatch) ?Session.Policy {
        return .{ .any_input = true };
    }

    /// waitForChanges 는 interval_ms 타임아웃이라 shutdown 후 늦어도 한 폴링 주기 안에
    /// 빠져나간다(deinit join 이 그만큼만 대기, #4063).
    pub fn next(self: *DevWatch) !?Changes {
        const server = self.server;
        while (!server.shutdown_requested.load(.acquire)) {
            const events = self.watcher.waitForChanges(if (self.written.count() == 0) interval_ms else 0) catch continue;
            if (server.shutdown_requested.load(.acquire)) return null;

            // Control API 경유 캐시 리셋 요청 처리 — 파일 변경 없어도 다음 rebuild를 전체 빌드로.
            if (server.cache_reset_requested.swap(false, .acquire)) {
                self.session.reset();
                server.publishEvent(EventType.cache_reset, "{\"type\":\"cache_reset\"}");
                server.routineLog("  [ctrl] cache reset via /reset-cache\n", .{});
            }

            self.clearChanges();
            // A new .env can appear while its folder has no subscription.
            // Reconcile the bounded list against the last read.
            if (server.config_source) |source| if (source.app) |app| {
                if (app.changedInput(server.io)) |path| _ = try self.addChange(path);
            };
            var root_changed = false;
            var written = self.written.keyIterator();
            while (written.next()) |path| root_changed = try self.touch(path.*) or root_changed;
            self.clear(&self.written);
            for (events) |event| root_changed = try self.touch(event.path) or root_changed;
            // issue #3858 — an event of the folder only says that something came or went.
            if (root_changed) try self.rescanStyles();
            if (self.changed.items.len == 0 or self.swapStyles()) continue;
            return .{ .paths = self.changed.items, .set = &self.changed_set };
        }
        return null;
    }

    /// Returns whether it was the root folder.
    fn touch(self: *DevWatch, path: []const u8) !bool {
        const is_root = self.isRoot(path);
        if (self.session.followsFolder(path)) {
            try self.findArrivals(path);
            if (!is_root) return false;
        }
        if (self.session.sameFolder(self.server.io, path)) return is_root;
        self.server.routineLog("  [watch] changed: {s}\n", .{std.fs.path.basename(path)});
        // The build can have listed the root for import.meta.glob.
        if ((!is_root or self.session.isAuxiliary(path)) and try self.addChange(path)) self.announce(path);
        return is_root;
    }

    /// New files that an import would find now.
    fn findArrivals(self: *DevWatch, folder: []const u8) !void {
        const allocator = self.server.allocator;
        var paths: std.ArrayList([]const u8) = .empty;
        defer {
            for (paths.items) |path| allocator.free(path);
            paths.deinit(allocator);
        }
        try self.session.arrivals(self.server.io, folder, allocator, &paths);
        for (paths.items) |path| if (try self.addChange(path)) self.announce(path);
    }

    fn isRoot(self: *const DevWatch, path: []const u8) bool {
        return if (self.root) |root| std.mem.eql(u8, path, root) else false;
    }

    /// The watcher frees its paths together with their subscription, so a batch owns its own.
    fn addChange(self: *DevWatch, path: []const u8) !bool {
        const allocator = self.server.allocator;
        if (self.changed_set.contains(path)) return false;
        const copy = try allocator.dupe(u8, path);
        errdefer allocator.free(copy);
        try self.changed.ensureUnusedCapacity(allocator, 1);
        try self.changed_set.put(allocator, copy, {});
        self.changed.appendAssumeCapacity(copy);
        return true;
    }

    fn clearChanges(self: *DevWatch) void {
        self.changed_set.clearRetainingCapacity();
        for (self.changed.items) |path| self.server.allocator.free(path);
        self.changed.clearRetainingCapacity();
    }

    fn announce(self: *DevWatch, path: []const u8) void {
        var buf: [1024]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.writeAll("{\"type\":\"watch_change\",\"file\":\"") catch return;
        writeEscaped(&w, path) catch return;
        w.writeAll("\"}") catch return;
        self.server.publishEvent(EventType.watch_change, w.buffered());
    }

    // ─── Styles outside the bundle ───

    fn watchStyles(self: *DevWatch) void {
        const root = self.root orelse return;
        self.watcher.addPath(root) catch {};
        var found = self.findStyles(root);
        defer found.deinit(self.server.allocator);
        for (found.items) |path| self.addStyle(path) catch self.server.allocator.free(path);
    }

    /// Caller owns the list and passes every path on or frees it.
    fn findStyles(self: *DevWatch, root: []const u8) std.ArrayList([]const u8) {
        var found: std.ArrayList([]const u8) = .empty;
        DevServer.collectCssFiles(self.server.allocator, self.server.io, self.server.root_dir, root, &found);
        return found;
    }

    /// Takes `path` over, unless it fails.
    fn addStyle(self: *DevWatch, path: []const u8) !void {
        try self.styles.putNoClobber(self.server.allocator, path, {});
        self.inputs().add(path, std.math.maxInt(i96), true);
    }

    fn rescanStyles(self: *DevWatch) !void {
        const allocator = self.server.allocator;
        const root = self.root orelse return;
        var found = self.findStyles(root);
        defer found.deinit(allocator);
        var present: Paths = .empty;
        defer present.deinit(allocator);
        for (found.items, 0..) |path, i| {
            errdefer for (found.items[i..]) |rest| allocator.free(rest);
            if (self.styles.getKey(path)) |known| {
                try present.put(allocator, known, {});
                allocator.free(path);
                continue;
            }
            try present.ensureUnusedCapacity(allocator, 1);
            _ = try self.addChange(path);
            self.server.routineLog("  [watch] new file added: {s}\n", .{std.fs.path.basename(path)});
            try self.addStyle(path);
            present.putAssumeCapacity(path, {});
        }

        var gone: std.ArrayList([]const u8) = .empty;
        defer gone.deinit(allocator);
        var it = self.styles.keyIterator();
        while (it.next()) |path| if (!present.contains(path.*)) try gone.append(allocator, path.*);
        for (gone.items) |path| {
            _ = try self.addChange(path);
            self.server.routineLog("  [watch] file removed: {s}\n", .{std.fs.path.basename(path)});
            self.inputs().remove(path);
            _ = self.styles.remove(path);
            allocator.free(path);
        }
    }

    /// Standalone stylesheets can update directly. A CSS file read by a worker or another
    /// auxiliary input must rebuild its parent. True when no build is needed.
    fn swapStyles(self: *DevWatch) bool {
        var needs_bundle = false;
        for (self.changed.items) |path| {
            if (!std.mem.endsWith(u8, path, ".css") or self.session.isAuxiliary(path)) {
                needs_bundle = true;
                continue;
            }
            const name = if (self.root) |root|
                if (std.mem.startsWith(u8, path, root)) std.mem.trimStart(u8, path[root.len..], "/") else std.fs.path.basename(path)
            else
                std.fs.path.basename(path);
            const address = url_path.encode(self.server.allocator, name, .markup) catch continue;
            defer self.server.allocator.free(address);
            var buf: [512]u8 = undefined;
            const message = std.fmt.bufPrint(&buf, "{{\"type\":\"css-update\",\"file\":\"/{s}\"}}", .{address}) catch continue;
            self.server.ws_clients.broadcast(self.server.io, message);
            self.server.routineLog("  [hmr] css update: {s}\n", .{std.fs.path.basename(path)});
        }
        return !needs_bundle;
    }

    // ─── Builds ───

    pub fn build(self: *DevWatch, changes: Changes) !BundleResult {
        self.build_id = self.server.loadSeq();
        self.publishBuildEvent(EventType.bundle_build_started);
        self.build_start_ns = std.Io.Timestamp.now(self.server.io, .awake).toNanoseconds();
        self.snapshot = null;
        const profiling = profile.anyEnabled();
        defer if (profiling) profile.resetCounters();
        const result = try self.config.build(self.server.io, self.session, .{
            .changed_files = changes.set,
            .changed_paths = changes.paths,
        });
        if (profiling) self.snapshot = profile.takeSnapshot();
        return result;
    }

    fn publishBuildEvent(self: *DevWatch, event: []const u8) void {
        var buf: [256]u8 = undefined;
        const json = std.fmt.bufPrint(&buf, "{{\"type\":\"{s}\",\"id\":\"{d}\"}}", .{ event, self.build_id }) catch return;
        self.server.publishEvent(event, json);
    }

    pub fn failed(self: *DevWatch, err: anyerror) !void {
        self.server.reportBuildFailure(err);
    }

    pub fn publish(_: *DevWatch, result: *BundleResult, _: bool) !Published {
        return .{ .complete = !result.hasErrors() };
    }

    pub fn track(self: *DevWatch, result: *BundleResult) !void {
        try lib.bundler.watch.reconcile(self.server.allocator, self.inputs(), self.server.abs_entries, result);
        self.since = std.math.maxInt(i96);
        // Whatever broke the build may be repaired by a file that returns unchanged.
        if (result.hasErrors()) {
            for (result.module_paths orelse &.{}) |path| self.watcher.notifyOnRecovery(path);
        }
        self.server.routineLog("  [watch] watching {d} files for changes...\n", .{self.watcher.watchCount()});
    }

    pub fn notify(self: *DevWatch, round: anytype) !bool {
        const server = self.server;
        if (!round.published.ok()) {
            server.reportBuildErrors(round.result);
            if (round.changes == null) return true;
            server.routineLog("  [watch] build error, overlay sent\n", .{});
            self.publishBuildEvent(EventType.bundle_build_failed);
            return true;
        }
        // A page builds its first bundle when it asks for it.
        if (round.changes == null) return true;
        if (round.failure) |err| {
            server.reportBuildFailure(err);
            return false;
        }

        server.error_state.clear(server.io, server.allocator);
        server.ws_clients.broadcast(server.io, "{\"type\":\"clear-error\"}");
        const updates = round.delivery.updates orelse &.{};
        // PR-4-i: 코드 변경이 있으면 lazy on-demand 청크 캐시 무효화(stale 방지).
        // full-reload(seed 도 다음 GET 에 갱신)와 HMR update(seed 불변, 청크 바이트만 stale)
        // 둘 다 청크 캐시는 비워야 한다.
        //
        // **이 watch 빌드는 eager**(session 에 lazy_compilation/code_splitting 없음).
        // lazy defer 는 `dev_mode and code_splitting and lazy_compilation and dynamic_import`
        // 게이트라(PR-3a-i), eager 빌드에선 동적 import 타겟(heavy.ts)도 normal addModule
        // 로 *파싱·watch 대상* 이 된다. 따라서 lazy seed 모듈을 편집해도 여기 updates
        // 에 잡혀 무효화가 발동한다(React.lazy 라우트 HMR 이 성립하는 것과 같은 이유).
        if (round.delivery.full or updates.len > 0) server.invalidateLazyChunksOnRebuild();
        self.publishDone(round.result);

        if (round.delivery.full) {
            // update 로 따라잡을 수 없는 변경 → full-reload (stylesheet, 설정, polyfill 등)
            server.ws_clients.broadcast(server.io, "{\"type\":\"full-reload\"}");
            server.routineLog("  [hmr] inputs changed, full-reload\n", .{});
        } else if (updates.len > 0) {
            // 변경 모듈만 HMR update
            server.ws_clients.broadcast(server.io, "{\"type\":\"update-start\"}");
            if (DevServer.buildHmrUpdateFromModules(server.allocator, updates)) |message| {
                defer server.allocator.free(message);
                server.ws_clients.broadcast(server.io, message);
                server.routineLog("  [hmr] incremental update ({d} modules)\n", .{updates.len});
            } else server.ws_clients.broadcast(server.io, "{\"type\":\"full-reload\"}");
            server.ws_clients.broadcast(server.io, "{\"type\":\"update-done\"}");
        } else {
            // 코드 diff 없음 (타입만 변경 등) → Vite와 동일하게 무시
            server.routineLog("  [hmr] no code change, skipping\n", .{});
        }
        return true;
    }

    /// RFC #3940 Sub-PR-L.0c — ZNTC_PROFILE 활성 시 profile snapshot 을 함께 싣는다.
    fn publishDone(self: *DevWatch, result: *const BundleResult) void {
        const ns = std.Io.Timestamp.now(self.server.io, .awake).toNanoseconds() - self.build_start_ns;
        const ms = @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
        const modules = if (result.module_paths) |paths| paths.len else 0;
        var aw: std.Io.Writer.Allocating = .init(self.server.allocator);
        defer aw.deinit();
        const w = &aw.writer;
        w.print("{{\"type\":\"bundle_build_done\",\"id\":\"{d}\",\"totalModules\":{d},\"duration\":{d:.2}", .{ self.build_id, modules, ms }) catch return;
        if (self.snapshot) |snapshot| {
            w.writeAll(",\"profile\":") catch return;
            // 0.1ms threshold — sub-100us noise skip
            profile.snapshotToJson(snapshot, w, 0.1) catch return;
        }
        w.writeByte('}') catch return;
        self.server.publishEvent(EventType.bundle_build_done, aw.writer.buffered());
    }

    /// The set of inputs `bundler.watch.reconcile` keeps up to date.
    const Inputs = struct {
        watch: *DevWatch,

        pub fn contains(self: Inputs, path: []const u8) bool {
            return self.watch.watched.contains(path);
        }

        pub fn keyIterator(self: Inputs) Paths.KeyIterator {
            return self.watch.watched.keyIterator();
        }

        pub fn add(self: Inputs, path: []const u8, since: i96, existed: bool) void {
            const watch = self.watch;
            if (self.follow(path) and watch_scan.changedSince(watch.server.io, path, @min(since, watch.since), existed))
                put(watch.server.allocator, &watch.written, path);
        }

        fn follow(self: Inputs, path: []const u8) bool {
            if (self.contains(path)) return false;
            self.watch.watcher.addPath(path) catch return false;
            put(self.watch.server.allocator, &self.watch.watched, path);
            return true;
        }

        fn put(allocator: std.mem.Allocator, paths: *Paths, path: []const u8) void {
            if (paths.contains(path)) return;
            const copy = allocator.dupe(u8, path) catch return;
            paths.put(allocator, copy, {}) catch allocator.free(copy);
        }

        /// One that came while the build ran is there now.
        pub fn addMissing(self: Inputs, path: []const u8) void {
            const server = self.watch.server;
            if (!self.follow(path)) return;
            std.Io.Dir.cwd().access(server.io, path, .{}) catch return;
            put(server.allocator, &self.watch.written, path);
        }

        pub fn remove(self: Inputs, path: []const u8) void {
            // The root stays watched for its stylesheets.
            if (!self.watch.isRoot(path)) self.watch.watcher.removePath(path);
            if (self.watch.watched.fetchRemove(path)) |entry| self.watch.server.allocator.free(entry.key);
        }

        pub fn notifyOnRecovery(self: Inputs, path: []const u8) void {
            self.watch.watcher.notifyOnRecovery(path);
        }

        pub fn ownedByFolder(self: Inputs, path: []const u8) bool {
            return self.watch.styles.contains(path);
        }
    };

    fn inputs(self: *DevWatch) Inputs {
        return .{ .watch = self };
    }
};
