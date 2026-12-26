//! Events of the operating system as batches of files whose contents really changed.
//!
//! Collects a burst of saves, follows files that come and go below watched folders, and drops
//! events that left a file as it was. The set of inputs comes from `bundler.watch.reconcile`.
const std = @import("std");
const bundler = @import("../bundler/mod.zig");
const watch_scan = @import("watch_scan.zig");
const TrackedFileSet = @import("tracked_file_set.zig").TrackedFileSet;
const ChangeEvent = @import("file_watcher.zig").ChangeEvent;

/// How long a wait for events may take until the stop flag is looked at again.
const poll_timeout_ms: u32 = 200;
/// A file that changes all the time must not hold up a build forever.
const debounce_max_ns = 500 * std.time.ns_per_ms;
/// 파일 내용 해시 상한 (#1233). RN 등 대형 프로젝트의 vendor 번들/asset catalog/locale
/// JSON이 수십 MB에 이를 수 있어 넉넉히 잡음. 초과 시 `util.wyhash.hashFileStreaming`이
/// size+mtime 기반 pseudo-hash로 폴백한다 — 해당 파일이 영영 리빌드 트리거되지 않는 stale
/// output 방지.
const hash_max_bytes: usize = 256 * 1024 * 1024;

const Paths = std.StringHashMapUnmanaged(void);

pub const Batch = struct {
    /// Changed, created and deleted files.
    changed: []const []const u8,
    /// Everything there was an event for.
    touched: *const Paths,
    started_ns: i96,
    detect_ns: u64,
};

pub const Options = struct {
    filesystem: bundler.FileSystem,
    folders: watch_scan.Folders = .{},
    /// 첫 이벤트 이후 정적(idle) 구간 — 연속 저장 병합 윈도우. 0 이면 즉시 넘긴다.
    debounce_ms: u32,
    stop: *const std.atomic.Value(bool),
    /// Set by a host that needs a build although no file changed.
    demand: *std.atomic.Value(bool),
};

pub const ChangeFeed = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    tracked: TrackedFileSet,
    outputs: watch_scan.Outputs,
    /// Inputs that came into being or were written while a build ran. No further event will name them.
    arrived: Paths = .empty,
    unreadable: ?Unreadable = null,
    touched: Paths = .empty,
    deleted: Paths = .empty,
    /// New files that an import would find now.
    found: Paths = .empty,
    changed: std.ArrayList([]const u8) = .empty,

    /// kqueue re-arms a missing file without sending a creation event. Only
    /// poll the failed input, and wait for a real state change before retrying
    /// (a directory or an oversized file may remain unreadable indefinitely).
    const Unreadable = struct {
        path: []const u8,
        stat: ?bundler.fs.FileStat,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, options: Options) !ChangeFeed {
        return .{
            .allocator = allocator,
            .io = io,
            .options = options,
            .tracked = try .init(allocator, io, hash_max_bytes),
            .outputs = .init(allocator),
        };
    }

    pub fn deinit(self: *ChangeFeed) void {
        for ([_]*Paths{ &self.arrived, &self.touched, &self.deleted, &self.found }) |paths| {
            self.clear(paths);
            paths.deinit(self.allocator);
        }
        self.changed.deinit(self.allocator);
        self.outputs.deinit();
        self.tracked.deinit();
    }

    /// Waits for the next batch, valid until the next call. Null after the stop flag was set.
    /// `session` knows the inputs that also matter when their contents stay the same.
    pub fn next(self: *ChangeFeed, session: anytype) ?Batch {
        while (!self.stopped()) {
            self.clear(&self.touched);
            self.clear(&self.deleted);
            self.clear(&self.found);
            self.changed.clearRetainingCapacity();
            const events = self.tracked.waitForChanges(if (self.arrived.count() == 0) poll_timeout_ms else 0) catch &[_]ChangeEvent{};
            if (self.stopped()) return null;
            const started = self.now();

            std.mem.swap(Paths, &self.touched, &self.arrived);
            self.touch(events);
            if (self.unreadable) |input| {
                if (self.reappeared(input)) add(self.allocator, &self.touched, input.path);
            }
            const demanded = self.options.demand.swap(false, .acq_rel);
            if (self.touched.count() == 0 and !demanded) continue;
            self.drain();
            if (self.stopped()) return null;
            self.findArrivals(session);
            self.rescan();
            self.filter(session);
            if (self.changed.items.len == 0 and !demanded) continue;
            return .{
                .changed = self.changed.items,
                .touched = &self.touched,
                .started_ns = started,
                .detect_ns = @intCast(@max(0, self.now() - started)),
            };
        }
        return null;
    }

    /// Watch the folders themselves. Files that are there already are not changes.
    pub fn scanFolders(self: *ChangeFeed) void {
        for (self.options.folders.roots) |root| self.scan(root, null) catch {};
    }

    /// Poll an input that could not be read until its state changes. Borrows `path`.
    pub fn retryUnreadable(self: *ChangeFeed, path: ?[]const u8) void {
        self.unreadable = if (path) |p| .{ .path = p, .stat = self.stat(p) } else null;
    }

    fn stopped(self: *const ChangeFeed) bool {
        return self.options.stop.load(.acquire);
    }

    fn now(self: *const ChangeFeed) i96 {
        return std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
    }

    fn stat(self: *const ChangeFeed, path: []const u8) ?bundler.fs.FileStat {
        return self.options.filesystem.statFile(self.io, path) catch null;
    }

    fn reappeared(self: *const ChangeFeed, input: Unreadable) bool {
        return !std.meta.eql(input.stat, self.stat(input.path));
    }

    /// Events are only valid until the next wait, so every path is copied.
    fn add(allocator: std.mem.Allocator, set: *Paths, path: []const u8) void {
        if (set.contains(path)) return;
        const copy = allocator.dupe(u8, path) catch return;
        set.put(allocator, copy, {}) catch allocator.free(copy);
    }

    fn touch(self: *ChangeFeed, events: []const ChangeEvent) void {
        for (events) |event| add(self.allocator, &self.touched, event.path);
    }

    fn clear(self: *ChangeFeed, paths: *Paths) void {
        var it = paths.keyIterator();
        while (it.next()) |path| self.allocator.free(path.*);
        paths.clearRetainingCapacity();
    }

    /// Wait until no more events come in, at most for `debounce_max_ns`.
    fn drain(self: *ChangeFeed) void {
        const start = self.now();
        while (self.options.debounce_ms > 0 and !self.stopped()) {
            const more = self.tracked.waitForChanges(self.options.debounce_ms) catch break;
            if (more.len == 0) break;
            self.touch(more);
            if (self.now() - start > debounce_max_ns) break;
        }
    }

    /// A folder is touched whenever a file in it comes or goes, also when an editor replaces one.
    fn findArrivals(self: *ChangeFeed, session: anytype) void {
        var folders: std.ArrayList([]const u8) = .empty;
        defer folders.deinit(self.allocator);
        var it = self.touched.keyIterator();
        while (it.next()) |path| {
            if (session.followsFolder(path.*)) folders.append(self.allocator, path.*) catch {};
        }
        var paths: std.ArrayList([]const u8) = .empty;
        defer {
            for (paths.items) |path| self.allocator.free(path);
            paths.deinit(self.allocator);
        }
        for (folders.items) |folder| {
            session.arrivals(self.io, folder, self.allocator, &paths) catch {};
            // Folders of the user are still to be scanned.
            if (self.tracked.isDirPath(folder)) continue;
            if (self.touched.fetchRemove(folder)) |entry| self.allocator.free(entry.key);
        }
        // One that is watched already is compared like any other.
        for (paths.items) |path| add(self.allocator, if (self.tracked.contains(path)) &self.touched else &self.found, path);
    }

    /// issue #3858 — an event of a folder only says that something below it came or went.
    fn rescan(self: *ChangeFeed) void {
        var dirs: std.ArrayList([]const u8) = .empty;
        defer dirs.deinit(self.allocator);
        var it = self.touched.keyIterator();
        while (it.next()) |path| {
            if (self.tracked.isDirPath(path.*)) dirs.append(self.allocator, path.*) catch {};
        }
        if (dirs.items.len == 0) return;
        for (dirs.items) |dir| {
            if (self.touched.fetchRemove(dir)) |entry| self.allocator.free(entry.key);
        }

        var complete = true;
        self.tracked.beginDirScan() catch {
            complete = false;
        };
        // A replacement can reuse every path without any file event.
        // Recheck hashes for affected graph inputs as well as folder files.
        if (self.tracked.has_detached) {
            var keys = self.tracked.keyIterator();
            while (keys.next()) |key| {
                if (self.tracked.hasDetachedAncestor(key.*)) add(self.allocator, &self.touched, key.*);
            }
        }
        for (self.options.folders.roots) |root| {
            self.rescanRoot(root) catch {
                complete = false;
            };
        }
        if (complete) self.tracked.finishDirScan();
    }

    /// Compare the files below a root with the tracked ones. New files are touched, so that
    /// the content check registers them. Deleted ones have no content left to check.
    fn rescanRoot(self: *ChangeFeed, root: []const u8) !void {
        const allocator = self.allocator;
        var found: Paths = .empty;
        defer {
            self.clear(&found);
            found.deinit(allocator);
        }
        self.scan(root, &found) catch |err| {
            // A vanished root has an empty file set, but remains subscribed for
            // recovery. Never interpret a failed traversal of a live tree as empty.
            if (err != error.FileNotFound and err != error.NotDir) return err;
            if (self.options.filesystem.statFile(self.io, root)) |entry| {
                if (entry.kind == .directory) return err;
            } else |stat_err| {
                if (stat_err != error.NotFound and stat_err != error.NotDirectory) return stat_err;
            }
            self.clear(&found);
        };

        // A graph input may already be subscribed while missing. Its first
        // appearance still needs a hash check even without a separate file event.
        var it = found.keyIterator();
        while (it.next()) |path| {
            if (self.tracked.hashes.get(path.*)) |hash| {
                if (hash != 0) continue;
            } else if (!self.tracked.addWatcherOnly(path.*)) continue;
            add(allocator, &self.touched, path.*);
        }

        var gone: std.ArrayList([]const u8) = .empty;
        defer gone.deinit(allocator);
        const folder: watch_scan.Folders = .{ .roots = &.{root}, .filter = self.options.folders.filter };
        var tracked = self.tracked.keyIterator();
        while (tracked.next()) |path| {
            // A path newly discovered as a directory can still own the old
            // file's hash. Its deletion must leave the directory watch intact.
            if (!folder.own(path.*, &self.outputs) or found.contains(path.*)) continue;
            // Absent optional inputs already have a recovery watch. They weren't
            // deleted by this directory event and must not trigger a phantom edit.
            if (self.tracked.hashes.get(path.*) == 0) continue;
            add(allocator, &self.deleted, path.*);
            if (self.deleted.getKey(path.*)) |copy| gone.append(allocator, copy) catch {};
        }
        for (gone.items) |path| self.tracked.removePath(path);
    }

    /// The names of files go to `found`, or without one the files are watched right away.
    fn scan(self: *ChangeFeed, root: []const u8, found: ?*Paths) !void {
        const Visitor = struct {
            feed: *ChangeFeed,
            found: ?*Paths,

            fn visit(visitor: @This(), path: []const u8, kind: std.Io.File.Kind) bool {
                const feed = visitor.feed;
                if (kind == .directory) {
                    _ = feed.tracked.addDirPath(path);
                } else if (visitor.found) |paths| {
                    const slot = paths.getOrPut(feed.allocator, path) catch return false;
                    return !slot.found_existing;
                } else {
                    _ = feed.tracked.addPath(path, false);
                }
                return false;
            }
        };
        _ = self.tracked.addDirPath(root);
        try watch_scan.scanRoot(self.allocator, self.io, root, self.options.folders.filter, &self.outputs, Visitor{ .feed = self, .found = found }, Visitor.visit);
    }

    fn filter(self: *ChangeFeed, session: anytype) void {
        var it = self.touched.keyIterator();
        while (it.next()) |path| {
            if (self.deleted.contains(path.*)) continue;
            if (self.tracked.markIfChanged(path.*) or self.changedOtherwise(path.*, session))
                self.changed.append(self.allocator, path.*) catch {};
        }
        // The host tells an added from a deleted file by looking for it.
        it = self.deleted.keyIterator();
        while (it.next()) |path| self.changed.append(self.allocator, path.*) catch {};
        it = self.found.keyIterator();
        while (it.next()) |path| {
            if (!self.changedBelow(path.*)) self.changed.append(self.allocator, path.*) catch {};
            // The session has to know a new folder, too, when its files are listed.
            add(self.allocator, &self.touched, path.*);
        }
    }

    /// Whether the batch has the path itself or a file in the folder of that name.
    fn changedBelow(self: *const ChangeFeed, path: []const u8) bool {
        for (self.changed.items) |other| {
            if (!std.mem.startsWith(u8, other, path)) continue;
            if (other.len == path.len or std.fs.path.isSep(other[path.len])) return true;
        }
        return false;
    }

    /// The content hash cannot describe a deletion, or a file
    /// restored with the same bytes as the last successful build.
    fn changedOtherwise(self: *ChangeFeed, path: []const u8, session: anytype) bool {
        const current = self.stat(path) orelse return self.tracked.markMissing(path);
        if (!session.isAuxiliary(path)) return false;
        if (self.unreadable) |input| {
            if (std.mem.eql(u8, input.path, path)) return self.reappeared(input);
        }
        if (session.sameFolder(self.io, path)) return false;
        return current.kind != .file or current.size >= hash_max_bytes;
    }

    /// The set of inputs `bundler.watch.reconcile` keeps up to date.
    pub const Inputs = struct {
        feed: *ChangeFeed,

        pub fn contains(self: Inputs, path: []const u8) bool {
            return self.feed.tracked.contains(path);
        }

        pub fn keyIterator(self: Inputs) std.StringHashMapUnmanaged(u64).KeyIterator {
            return self.feed.tracked.keyIterator();
        }

        pub fn add(self: Inputs, path: []const u8, since: i96, existed: bool) void {
            const feed = self.feed;
            if (!feed.tracked.addPath(path, false) or !watch_scan.changedSince(feed.io, path, since, existed)) return;
            feed.tracked.forgetContents(path);
            ChangeFeed.add(feed.allocator, &feed.arrived, path);
        }

        pub fn remove(self: Inputs, path: []const u8) void {
            self.feed.tracked.removePath(path);
        }

        /// Has no hash, so that its first appearance counts as a change. One that was created
        /// while the build was still running sends no further event and goes to the next batch.
        pub fn addMissing(self: Inputs, path: []const u8) void {
            const feed = self.feed;
            if (!feed.tracked.addWatcherOnly(path)) return;
            std.Io.Dir.cwd().access(feed.io, path, .{}) catch return;
            ChangeFeed.add(feed.allocator, &feed.arrived, path);
        }

        pub fn notifyOnRecovery(self: Inputs, path: []const u8) void {
            self.feed.tracked.watcher.notifyOnRecovery(path);
        }

        pub fn ownedByFolder(self: Inputs, path: []const u8) bool {
            return self.feed.options.folders.own(path, &self.feed.outputs);
        }
    };

    pub fn inputs(self: *ChangeFeed) Inputs {
        return .{ .feed = self };
    }
};
