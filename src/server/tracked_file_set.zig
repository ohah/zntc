//! 파일 워처 + 내용 해시 캐시를 묶은 상위 자료구조.
//!
//! `FileWatcher`는 OS 수준 변경만 알려준다 (kqueue/inotify/mtime). 저장·touch
//! 이벤트가 실제 내용 변경과 일치하지 않는 경우가 많아(atomic-write 후 재작성,
//! 에디터 touch 등), NAPI watch 모드는 파일별로 Wyhash-64 해시를 캐싱해서
//! "내용이 진짜 바뀐 파일"만 리빌드로 보낸다.
//!
//! 기존엔 napi_entry.zig에 `addAndCacheHash` 로컬 헬퍼 + 해시맵 수동 관리로
//! 흩어져 있었다. 이 모듈은 그 패턴을 캡슐화한다 (#1229 Part 2).

const std = @import("std");
const file_watcher = @import("file_watcher.zig");
const FileWatcher = file_watcher.FileWatcher;
const ChangeEvent = file_watcher.ChangeEvent;
const wyhash = @import("../util/wyhash.zig");

/// FileWatcher + path→content-hash 맵.
///
/// key 소유: `addPath` 시 경로 문자열을 dupe해서 해시맵 키로 가진다.
/// FileWatcher도 내부적으로 dupe하므로 두 쪽이 별도 복사본을 소유한다 —
/// `removePath`에서 맞춰 해제한다.
pub const TrackedFileSet = struct {
    allocator: std.mem.Allocator,
    /// 0.16: FileWatcher.init / wyhash.hashFileStreaming 에 io 필요. init 에서 보관.
    io: std.Io,
    watcher: FileWatcher,
    hashes: std.StringHashMapUnmanaged(u64) = .empty,
    /// issue #3858 — dir 자체를 watch 대상으로 등록한 path 들. addDirPath 가 set.
    /// caller (watchWorkerThread) 가 isDirPath 로 event dispatch 분기.
    dir_paths: std.StringArrayHashMapUnmanaged(Directory) = .empty,
    has_detached: bool = false,
    max_bytes: usize,

    const Self = @This();
    const Directory = struct {
        seen: bool = true,
        detached: bool = false,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, max_bytes: usize) !Self {
        return .{
            .allocator = allocator,
            .io = io,
            .watcher = try FileWatcher.init(allocator, io),
            .hashes = .empty,
            .dir_paths = .empty,
            .max_bytes = max_bytes,
        };
    }

    pub fn deinit(self: *Self) void {
        self.watcher.deinit();
        var it = self.hashes.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.hashes.deinit(self.allocator);
        for (self.dir_paths.keys()) |path| self.allocator.free(path);
        self.dir_paths.deinit(self.allocator);
    }

    /// 감시 대상 등록 + 해시 캐시 갱신.
    /// `overwrite=false`면 기존 해시를 보존한다 (증분 재-싱크 용도).
    /// 반환값: watcher 등록 성공 여부.
    pub fn addPath(self: *Self, path: []const u8, overwrite: bool) bool {
        self.watcher.addPath(path) catch return false;
        const gop = self.hashes.getOrPut(self.allocator, path) catch return true;
        if (gop.found_existing) {
            if (!overwrite) return true;
        } else {
            const key = self.allocator.dupe(u8, path) catch {
                _ = self.hashes.remove(path);
                return true;
            };
            gop.key_ptr.* = key;
        }
        gop.value_ptr.* = wyhash.hashFileStreaming(self.io, path, self.max_bytes) orelse 0;
        return true;
    }

    /// issue #3858 — dir 자체를 감시 대상으로 등록. file 과 다른 점:
    /// (a) hash 비교 우회 (dir 의 content hash 의미 없음, markIfChanged 시 dir_paths 면 항상 true)
    /// (b) waitForChanges 가 dir entry 변화 시 dir path 의 ChangeEvent emit (PR-1 의 dir-watch)
    /// caller (watchWorkerThread) 가 dir event 시 rescan + 신규 file 의 addPath 수행.
    /// 반환값: watcher 등록 성공 여부.
    pub fn addDirPath(self: *Self, path: []const u8) bool {
        if (self.dir_paths.getPtr(path)) |dir| {
            dir.seen = true;
            return true;
        }
        const key = self.allocator.dupe(u8, path) catch return false;
        self.dir_paths.ensureUnusedCapacity(self.allocator, 1) catch {
            self.allocator.free(key);
            return false;
        };
        self.watcher.addDirectory(path) catch {
            self.allocator.free(key);
            return false;
        };
        self.dir_paths.putAssumeCapacityNoClobber(key, .{});
        return true;
    }

    pub fn hasDetachedAncestor(self: *const Self, path: []const u8) bool {
        if (!self.has_detached) return false;
        var parent = std.fs.path.dirname(path);
        while (parent) |dir| : (parent = std.fs.path.dirname(dir)) {
            if (self.dir_paths.get(dir)) |entry| {
                if (entry.detached) return true;
            }
        }
        return false;
    }

    /// A move only notifies the top inode. Release all affected subscriptions
    /// before reattaching any: on Linux siblings share a directory descriptor.
    pub fn beginDirScan(self: *Self) !void {
        for (self.dir_paths.values()) |*entry| entry.seen = false;
        if (!self.has_detached) return;

        var files = self.hashes.keyIterator();
        while (files.next()) |key| {
            if (self.hasDetachedAncestor(key.*)) self.watcher.removePath(key.*);
        }
        for (self.dir_paths.keys()) |dir| {
            if (self.hasDetachedAncestor(dir)) self.watcher.removePath(dir);
        }
        for (self.dir_paths.keys()) |dir| {
            if (self.hasDetachedAncestor(dir)) try self.watcher.addDirectory(dir);
        }
        files = self.hashes.keyIterator();
        while (files.next()) |key| {
            if (!self.hasDetachedAncestor(key.*)) continue;
            try self.watcher.addPath(key.*);
            self.watcher.notifyOnRecovery(key.*);
        }
    }

    /// All roots participate in one scan. Keep explicit missing roots for
    /// recovery and drop vanished descendants only after a complete traversal.
    pub fn finishDirScan(self: *Self) void {
        var i = self.dir_paths.count();
        while (i > 0) {
            i -= 1;
            const entry = &self.dir_paths.values()[i];
            entry.detached = false;
            if (entry.seen) continue;
            const path = self.dir_paths.keys()[i];
            self.dir_paths.swapRemoveAt(i);
            self.watcher.removePath(path);
            if (self.hashes.contains(path)) self.watcher.addPath(path) catch {};
            self.allocator.free(path);
        }
        self.has_detached = false;
    }

    /// issue #3858 — path 가 dir-path 로 등록됐는지. caller 가 event 의 path
    /// 가 dir 인지 file 인지 dispatch 분기에 사용.
    pub fn isDirPath(self: *const Self, path: []const u8) bool {
        return self.dir_paths.contains(path);
    }

    /// issue #3858 — rescan 후 발견된 신규 file 등록. watcher.addPath + hashes
    /// 에 dummy hash(0) 등록 (key 는 dupe). 이렇게 하면:
    /// (a) markIfChanged 의 첫 호출이 실 hash 와 0 비교 → 다르면 true → changed_files
    ///     에 들어가 첫 emit 정상 작동
    /// (b) keyIterator 가 path 를 iterate — 이후 delete detect 시 to_remove 에
    ///     정상 추가됨 (이전엔 hashes 미등록이라 iterate 안 되어 누락)
    /// 반환값: watcher 등록 성공 여부.
    pub fn addWatcherOnly(self: *Self, path: []const u8) bool {
        self.watcher.addPath(path) catch return false;
        const gop = self.hashes.getOrPut(self.allocator, path) catch return true;
        if (!gop.found_existing) {
            const key = self.allocator.dupe(u8, path) catch {
                _ = self.hashes.remove(path);
                return true;
            };
            gop.key_ptr.* = key;
            gop.value_ptr.* = 0; // dummy — markIfChanged 의 첫 호출이 실 hash 로 갱신 + true 반환
        }
        return true;
    }

    /// File membership can expire independently of a watchFolders root.
    pub fn removePath(self: *Self, path: []const u8) void {
        if (!self.isDirPath(path)) self.watcher.removePath(path);
        if (self.hashes.fetchRemove(path)) |kv| self.allocator.free(kv.key);
    }

    pub fn contains(self: *const Self, path: []const u8) bool {
        return self.hashes.contains(path);
    }

    pub fn keyIterator(self: *Self) std.StringHashMapUnmanaged(u64).KeyIterator {
        return self.hashes.keyIterator();
    }

    /// Whatever `path` contains now, it is not what the last build read. Nor was it missing then,
    /// which is what 0 stands for.
    pub fn forgetContents(self: *Self, path: []const u8) void {
        if (self.hashes.getPtr(path)) |hash| hash.* = 1;
    }

    /// 파일의 현재 내용 해시를 캐시와 비교. 내용이 바뀌었으면 캐시 갱신 후 true.
    /// 읽기 실패/크기 초과 시 false.
    /// A missing file must invalidate its previous hash so restoring the
    /// same bytes still constitutes a change.
    pub fn markMissing(self: *Self, path: []const u8) bool {
        const previous = self.hashes.getPtr(path) orelse return false;
        const changed = previous.* != 0;
        previous.* = 0;
        self.watcher.notifyOnRecovery(path);
        return changed;
    }

    pub fn markIfChanged(self: *Self, path: []const u8) bool {
        const new_hash = wyhash.hashFileStreaming(self.io, path, self.max_bytes) orelse return false;
        const gop = self.hashes.getOrPut(self.allocator, path) catch return false;
        if (gop.found_existing) {
            if (gop.value_ptr.* == new_hash) return false;
        } else {
            const key = self.allocator.dupe(u8, path) catch {
                _ = self.hashes.remove(path);
                return false;
            };
            gop.key_ptr.* = key;
        }
        gop.value_ptr.* = new_hash;
        return true;
    }

    pub fn watchCount(self: *const Self) usize {
        return self.watcher.watchCount();
    }

    pub fn waitForChanges(self: *Self, timeout_ms: u32) ![]const ChangeEvent {
        const events = try self.watcher.waitForChanges(timeout_ms);
        for (events) |event| {
            if (!event.detached) continue;
            if (self.dir_paths.getPtr(event.path)) |dir| {
                dir.detached = true;
                self.has_detached = true;
            }
        }
        return events;
    }
};

// ─── 테스트 ───

const testing = std.testing;

test "folder scans drop vanished descendants but retain overlapping explicit roots" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "parent/child/nested");
    const root = try tmp.dir.realPathFileAlloc(testing.io, "parent", testing.allocator);
    defer testing.allocator.free(root);
    const child = try tmp.dir.realPathFileAlloc(testing.io, "parent/child", testing.allocator);
    defer testing.allocator.free(child);
    const nested = try tmp.dir.realPathFileAlloc(testing.io, "parent/child/nested", testing.allocator);
    defer testing.allocator.free(nested);
    var set = try TrackedFileSet.init(testing.allocator, testing.io, 1024);
    defer set.deinit();
    try testing.expect(set.addDirPath(root));
    try testing.expect(set.addDirPath(child));
    try testing.expect(set.addDirPath(nested));
    try testing.expectEqual(@as(usize, 3), set.watchCount());
    try tmp.dir.deleteTree(testing.io, "parent");
    try set.beginDirScan();
    try testing.expect(set.addDirPath(root));
    try testing.expect(set.addDirPath(child));
    set.finishDirScan();
    try testing.expectEqual(@as(usize, 2), set.watchCount());
    try testing.expect(!set.isDirPath(nested));
    try testing.expect(set.isDirPath(child));
    try testing.expect(set.isDirPath(root));
}

test "addPath registers watcher + caches hash" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "hello" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "a.txt", testing.allocator);
    defer testing.allocator.free(path);

    var set = try TrackedFileSet.init(testing.allocator, testing.io, 1024 * 1024);
    defer set.deinit();

    try testing.expect(set.addPath(path, true));
    try testing.expect(set.contains(path));
    try testing.expectEqual(@as(usize, 1), set.watchCount());
}

test "markIfChanged detects content change, same content returns false" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "v1" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "a.txt", testing.allocator);
    defer testing.allocator.free(path);

    var set = try TrackedFileSet.init(testing.allocator, testing.io, 1024 * 1024);
    defer set.deinit();

    _ = set.addPath(path, true);
    try testing.expect(!set.markIfChanged(path)); // 같은 내용

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "v2-different" });
    try testing.expect(set.markIfChanged(path)); // 바뀜
    try testing.expect(!set.markIfChanged(path)); // 캐시 갱신됨
}

test "overwrite=false preserves existing hash" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "v1" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "a.txt", testing.allocator);
    defer testing.allocator.free(path);

    var set = try TrackedFileSet.init(testing.allocator, testing.io, 1024 * 1024);
    defer set.deinit();

    _ = set.addPath(path, true);
    const h1 = set.hashes.get(path).?;

    // 파일 내용 변경, overwrite=false — 캐시된 해시가 유지되어야 함 (재-싱크 시맨틱)
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "v2" });
    _ = set.addPath(path, false);
    try testing.expectEqual(h1, set.hashes.get(path).?);
}

test "removePath clears from both watcher and hash cache" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "x" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "a.txt", testing.allocator);
    defer testing.allocator.free(path);

    var set = try TrackedFileSet.init(testing.allocator, testing.io, 1024 * 1024);
    defer set.deinit();

    _ = set.addPath(path, true);
    set.removePath(path);
    try testing.expect(!set.contains(path));
}
