//! OS 네이티브 파일 감시 — kqueue (macOS/BSD), inotify (Linux), mtime 폴백
//!
//! 사용법:
//!   var watcher = try FileWatcher.init(allocator);
//!   defer watcher.deinit();
//!   try watcher.addPath("/abs/path/to/file.ts");
//!   const changed = try watcher.waitForChanges(5000); // 최대 5초 대기
//!   for (changed) |path| { ... }
//!
//! kqueue/inotify를 지원하지 않는 OS에서는 자동으로 mtime 폴링 폴백.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

/// 변경 이벤트 종류.
pub const ChangeKind = enum {
    modified,
    deleted,
    created,
};

/// 변경 이벤트.
pub const ChangeEvent = struct {
    path: []const u8,
    kind: ChangeKind,
    /// The watched inode itself moved or disappeared. A replacement tree can
    /// reuse every descendant path while their descriptors still point away.
    detached: bool = false,
};

/// 크로스 플랫폼 파일 감시.
pub const FileWatcher = struct {
    allocator: std.mem.Allocator,
    backend: Backend,

    /// 플랫폼별 백엔드 선택.
    const Backend = if (builtin.target.os.tag == .macos or
        builtin.target.os.tag == .ios or
        builtin.target.os.tag == .freebsd or
        builtin.target.os.tag == .netbsd or
        builtin.target.os.tag == .openbsd or
        builtin.target.os.tag == .dragonfly)
        KqueueBackend
    else if (builtin.target.os.tag == .linux)
        InotifyBackend
    else
        MtimeBackend;

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !FileWatcher {
        return .{
            .allocator = allocator,
            // 0.16: 백엔드가 fd close(Io.File.close)/statFile 에 io 를 쓰므로
            // io 를 backend 가 per-instance 보관 (init 시 1회 전달).
            .backend = try Backend.init(allocator, io),
        };
    }

    pub fn deinit(self: *FileWatcher) void {
        self.backend.deinit(self.allocator);
    }

    /// 감시 대상 파일 추가. 절대 경로를 권장.
    pub fn addPath(self: *FileWatcher, path: []const u8) !void {
        try self.backend.addPath(self.allocator, path);
    }

    /// Preserve the requested kind even if the directory doesn't yet exist.
    /// Its first appearance needs a scan even when it arrives already full.
    pub fn addDirectory(self: *FileWatcher, path: []const u8) !void {
        if (Backend == InotifyBackend) return self.backend.addDirectory(self.allocator, path);
        try self.addPath(path);
        if (Backend == KqueueBackend) {
            if (self.backend.watch_fds.getPtr(path)) |entry| entry.directory = true;
        }
    }

    /// A build explicitly observed absence. Notify only those consumers on
    /// recovery, without turning every editor inode replacement into a rebuild.
    pub fn notifyOnRecovery(self: *FileWatcher, path: []const u8) void {
        if (Backend == KqueueBackend) {
            if (self.backend.watch_fds.getPtr(path)) |entry| entry.notify_recovery = true;
        }
    }

    /// 감시 대상에서 파일 제거.
    pub fn removePath(self: *FileWatcher, path: []const u8) void {
        self.backend.removePath(self.allocator, path);
    }

    /// 모든 감시 대상 제거.
    pub fn clearPaths(self: *FileWatcher) void {
        self.backend.clearPaths(self.allocator);
    }

    /// 파일 변경 대기. timeout_ms 밀리초 후 빈 슬라이스 반환.
    /// 반환값은 다음 waitForChanges 호출 시 무효화됨.
    pub fn waitForChanges(self: *FileWatcher, timeout_ms: u32) ![]const ChangeEvent {
        return self.backend.waitForChanges(self.allocator, timeout_ms);
    }

    /// 현재 감시 중인 파일 수.
    pub fn watchCount(self: *const FileWatcher) usize {
        return self.backend.watchCount();
    }
};

// ============================================================
// kqueue 백엔드 (macOS, FreeBSD, NetBSD, OpenBSD, DragonFly)
// ============================================================

const KqueueBackend = struct {
    /// 0.16: posix.close 제거 → fd 정리에 Io.File.close(io) 사용. backend 가 io 보관.
    io: std.Io,
    kq: i32,
    /// 감시 대상: path → fd 매핑
    watch_fds: std.StringHashMapUnmanaged(WatchEntry) = .empty,
    /// fd → path 역참조 (kqueue 이벤트에서 O(1) 경로 조회)
    fd_to_path: std.AutoHashMapUnmanaged(i32, []const u8) = .empty,
    /// kevent 결과 버퍼. 0.16: posix.Kevent 제거 → std.c.Kevent.
    eventbuf: [64]std.c.Kevent = undefined,
    /// waitForChanges 결과 버퍼
    result_buf: std.ArrayList(ChangeEvent),

    const WatchEntry = struct {
        /// 열린 파일 디스크립터. `stale_fd` = 경로는 지켜보지만 지금은 붙들고 있는
        /// 파일이 없다는 뜻 (#4682).
        fd: i32,
        notify_recovery: bool = false,
        directory: bool = false,
    };

    /// (#4682) "이 경로는 지금 열 수 없다" 는 표시. 재등록에 실패하면 옛 fd 를 **즉시
    /// 놓아주고**(고아 inode 의 디스크 블록 반환) 이 값을 넣어 둔다. 경로는 계속
    /// 목록에 남아 폴마다 `access` 한 번으로 복귀를 살핀다.
    ///
    /// 재시도 횟수에 상한을 두지 않는 이유: 파일이 없는 틈은 수 ms 일 수도(에디터),
    /// 수 초일 수도(`git checkout`, 브랜치 전환) 있다. 상한을 두면 그 경계를 넘긴
    /// 복귀가 조용히 유실된다 — 실측에서 1.5초 틈이 그렇게 사라졌다. 대신 붙들고 있는
    /// 자원이 없으므로 오래 남아도 비용은 `access` 한 번뿐이다.
    const stale_fd: i32 = -1;

    /// (#4682) 감시할 vnode 이벤트. `addPath` 와 `rearmPath` 가 공유한다.
    const vnode_fflags = std.c.NOTE.WRITE | std.c.NOTE.DELETE | std.c.NOTE.RENAME | std.c.NOTE.ATTRIB;

    /// 0.16: posix.close/Io.File.close(io) — fd 를 File 로 감싸 close.
    fn closeFd(self: *const KqueueBackend, fd: i32) void {
        // (#4682) `stale_fd` 는 "붙들고 있는 파일 없음" 표시일 뿐 진짜 fd 가 아니다.
        // 정리 경로 어디서 불려도 안전하도록 여기 한 곳에서 막는다.
        if (fd == stale_fd) return;
        // 0.16: std.Io.File 은 handle + flags(nonblocking) 필드. watch fd 는 동기.
        const f: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        f.close(self.io);
    }

    fn init(allocator: std.mem.Allocator, io: std.Io) !KqueueBackend {
        _ = allocator;
        // 0.16: posix.kqueue 제거 → libc kqueue() 직접 호출.
        const kq = std.c.kqueue();
        if (kq < 0) return error.KqueueInitFailed;
        return .{
            .io = io,
            .kq = kq,
            .watch_fds = .empty,
            .fd_to_path = .empty,
            .result_buf = .empty,
        };
    }

    fn deinit(self: *KqueueBackend, allocator: std.mem.Allocator) void {
        var it = self.watch_fds.iterator();
        while (it.next()) |entry| {
            self.closeFd(entry.value_ptr.fd);
            allocator.free(entry.key_ptr.*);
        }
        self.watch_fds.deinit(allocator);
        self.fd_to_path.deinit(allocator);
        self.result_buf.deinit(allocator);
        self.closeFd(self.kq);
    }

    fn addPath(self: *KqueueBackend, allocator: std.mem.Allocator, path: []const u8) !void {
        if (self.watch_fds.contains(path)) return;

        // (#4683) 지금 열 수 없어도 **경로는 등록**한다. 예전에는 조용히 반환해서,
        // 호출자는 "등록됐다" 고 믿는데 실제 감시는 없는 상태가 영구히 남았다 —
        // 빌드가 실패한 뒤 아직 없는 모듈을 다시 등록할 때가 정확히 그 경우다.
        // `stale_fd` 로 넣어 두면 `retryRearms` 가 파일이 생기는 즉시 달아 준다.
        const fd = self.openAndArm(path) orelse stale_fd;
        const path_owned = try allocator.dupe(u8, path);

        self.watch_fds.put(allocator, path_owned, .{ .fd = fd }) catch {
            self.closeFd(fd);
            allocator.free(path_owned);
            return;
        };
        if (fd == stale_fd) return;
        self.fd_to_path.put(allocator, fd, path_owned) catch {
            _ = self.watch_fds.remove(path_owned);
            self.closeFd(fd);
            allocator.free(path_owned);
            return;
        };
    }

    fn removePath(self: *KqueueBackend, allocator: std.mem.Allocator, path: []const u8) void {
        if (self.watch_fds.fetchRemove(path)) |kv| {
            if (kv.value.fd == stale_fd) {
                allocator.free(kv.key);
                return;
            }
            var changelist = [_]std.c.Kevent{.{
                .ident = @intCast(kv.value.fd),
                .filter = std.c.EVFILT.VNODE,
                .flags = std.c.EV.DELETE,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            }};
            _ = std.c.kevent(self.kq, &changelist, 1, &self.eventbuf, 0, null);
            _ = self.fd_to_path.remove(kv.value.fd);
            self.closeFd(kv.value.fd);
            allocator.free(kv.key);
        }
    }

    fn clearPaths(self: *KqueueBackend, allocator: std.mem.Allocator) void {
        var it = self.watch_fds.iterator();
        while (it.next()) |entry| {
            self.closeFd(entry.value_ptr.fd);
            allocator.free(entry.key_ptr.*);
        }
        self.watch_fds.clearRetainingCapacity();
        self.fd_to_path.clearRetainingCapacity();
    }

    /// (#4682) kqueue 에 vnode 감시를 건다. 성공하면 fd, 실패하면 null.
    /// `addPath` 와 `rearmPath` 가 **같은 이벤트 마스크**를 쓰도록 한 곳에 모은다 —
    /// 한쪽에만 플래그를 추가하면 "첫 저장 뒤부터 다르게 동작" 하는 가장 찾기 힘든
    /// 모양이 된다.
    fn openAndArm(self: *KqueueBackend, path: []const u8) ?i32 {
        const file = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch return null;
        const fd: i32 = @intCast(file.handle);
        var changelist = [_]std.c.Kevent{.{
            .ident = @intCast(fd),
            .filter = std.c.EVFILT.VNODE,
            .flags = std.c.EV.ADD | std.c.EV.CLEAR | std.c.EV.ENABLE,
            .fflags = vnode_fflags,
            .data = 0,
            .udata = 0,
        }};
        if (std.c.kevent(self.kq, &changelist, 1, &self.eventbuf, 0, null) < 0) {
            self.closeFd(fd);
            return null;
        }
        return fd;
    }

    /// (#4682) 교체된 파일로 감시를 옮겨 단다.
    ///
    /// kqueue 의 감시 단위는 경로가 아니라 **열린 파일(inode)** 이다. 에디터가 원자적으로
    /// 저장하면(임시파일에 쓰고 rename) 원래 inode 는 unlink 되어 `NOTE_DELETE` 가 한 번
    /// 뜨고, 그 뒤 fd 는 아무도 쓰지 않는 고아를 붙들게 된다 — 경로에 대한 이후 쓰기는
    /// 영영 안 보인다.
    ///
    /// `path` 슬라이스는 `watch_fds` 가 소유하며 여기서는 **빌려 쓰기만** 한다. 이번
    /// `waitForChanges` 가 이미 `result_buf` 에 담은 이벤트도 같은 슬라이스를 가리키므로
    /// 절대 free 하면 안 된다.
    ///
    /// 다시 열 수 없으면 fd만 닫고 경로는 보존한다. 이후 retryRearms가
    /// 같은 경로를 다시 열고 복구 알림을 요청한 소비자에게 변경을 전달한다.
    fn rearmPath(self: *KqueueBackend, allocator: std.mem.Allocator, path: []const u8, entry: *WatchEntry) bool {
        const old_fd = entry.fd;
        const new_fd = self.openAndArm(path) orelse {
            // 지금은 열 수 없다. 옛 fd 는 고아라 어떤 이벤트도 주지 않으므로 바로
            // 놓아주고, 경로만 남겨 다음 폴부터 복귀를 살핀다.
            self.releaseFd(entry, old_fd);
            return false;
        };

        // ⚠️ 옛 fd 는 **역참조 맵 갱신이 성공한 뒤에** 닫는다. 미리 닫고 실패하면 맵에
        // 옛 fd 가 남아 `deinit` 이 한 번 더 닫는데, 그 사이 같은 번호로 열린 **엉뚱한
        // 파일**이 닫힐 수 있다.
        self.fd_to_path.put(allocator, new_fd, path) catch {
            self.closeFd(new_fd);
            self.releaseFd(entry, old_fd);
            return false;
        };
        entry.fd = new_fd; // watch_fds 는 구조 변경 없음 — 포인터로 값만 바꾼다.
        _ = self.fd_to_path.remove(old_fd);
        self.closeFd(old_fd);
        return true;
    }

    /// (#4682) 붙들고 있던 fd 를 놓아주고 엔트리를 "지금은 열 수 없음" 으로 표시한다.
    /// 경로는 목록에 남으므로 파일이 돌아오면 `retryRearms` 가 다시 단다.
    fn releaseFd(self: *KqueueBackend, entry: *WatchEntry, fd: i32) void {
        if (fd == stale_fd) return;
        _ = self.fd_to_path.remove(fd);
        self.closeFd(fd);
        entry.fd = stale_fd;
    }

    /// (#4682) "지금은 열 수 없음" 으로 표시된 경로가 돌아왔는지 살피고 다시 단다.
    ///
    /// `watch_fds` 를 **직접 순회**한다 — 별도 큐를 두면 "이번 폴에 몇 개까지" 같은
    /// 상한이 생기고, HashMap 순회 순서가 안정적이라 뒤쪽 엔트리가 영영 차례를 못 받는다.
    /// 값만 포인터로 고치므로(구조 변경 없음) 순회 중 무효화되지 않는다.
    ///
    /// 재등록에 성공하면 `.modified` 를 실어 보낸다. 감시가 끊겨 있던 동안의 쓰기는
    /// 커널이 알려 주지 않으므로, 이걸 빠뜨리면 되살아난 파일의 내용이 조용히 묻힌다.
    fn retryRearms(self: *KqueueBackend, allocator: std.mem.Allocator) void {
        var it = self.watch_fds.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.fd != stale_fd) continue;
            const path = e.key_ptr.*;
            // 아직 없으면 `access` 한 번으로 끝 — 열기를 시도하지 않는다.
            std.Io.Dir.cwd().access(self.io, path, .{}) catch continue;
            const new_fd = self.openAndArm(path) orelse continue;
            self.fd_to_path.put(allocator, new_fd, path) catch {
                self.closeFd(new_fd);
                continue;
            };
            e.value_ptr.fd = new_fd;
            if (e.value_ptr.directory or e.value_ptr.notify_recovery) {
                self.result_buf.append(allocator, .{ .path = path, .kind = .modified }) catch continue;
                e.value_ptr.notify_recovery = false;
            }
        }
    }

    fn waitForChanges(self: *KqueueBackend, allocator: std.mem.Allocator, timeout_ms: u32) ![]const ChangeEvent {
        self.result_buf.clearRetainingCapacity();
        self.retryRearms(allocator);

        const timeout = std.c.timespec{
            .sec = @intCast(timeout_ms / 1000),
            .nsec = @intCast((@as(u64, timeout_ms % 1000)) * 1_000_000),
        };

        // changelist 없이(nchanges=0) eventlist 수신만. 같은 버퍼를 changelist
        // 자리에 넘겨도 nchanges=0 이라 미참조(무해).
        const rc = std.c.kevent(self.kq, &self.eventbuf, 0, &self.eventbuf, self.eventbuf.len, &timeout);
        if (rc < 0) return error.KeventFailed;
        const n: usize = @intCast(rc);

        for (self.eventbuf[0..n]) |ev| {
            // fd → path O(1) 역참조
            const fd: i32 = @intCast(ev.ident);
            const path = self.fd_to_path.get(fd) orelse continue;

            // (#4682) DELETE / RENAME 은 "이 inode 가 경로에서 떨어져 나갔다" 는 뜻이지
            // "파일이 사라졌다" 가 아니다. 원자적 저장은 같은 경로에 **새 파일**을 남긴다.
            // 그래서 경로를 다시 열어 보고, 열리면 교체(=수정)로, 안 열리면 삭제로 본다.
            const gone = ev.fflags & (std.c.NOTE.DELETE | std.c.NOTE.RENAME) != 0;
            const entry = self.watch_fds.getPtr(path);
            // `or` 는 short-circuit 이라 교체가 아닐 땐 rearmPath 를 부르지 않는다.
            const kind: ChangeKind = if (!gone or
                (entry != null and self.rearmPath(allocator, path, entry.?)))
                .modified
            else
                .deleted;

            try self.result_buf.append(allocator, .{ .path = path, .kind = kind, .detached = gone });
        }

        return self.result_buf.items;
    }

    fn watchCount(self: *const KqueueBackend) usize {
        return self.watch_fds.count();
    }
};

// ============================================================
// inotify 백엔드 (Linux) — 디렉토리 단위 감시
//
// 파일 단위 감시의 구조적 결함(atomic write, inode 추적, 재등록 복잡성)을
// 해결하기 위해 부모 디렉토리를 감시한다. chokidar/Vite와 동일한 접근.
// ============================================================

const InotifyBackend = struct {
    const Watch = struct { wd: i32, users: usize };

    /// 0.16: statFile/close 에 io 필요 (Linux 백엔드). init 에서 보관.
    io: std.Io,
    inotify_fd: i32,
    /// 감시 대상 파일 경로 (allocator 소유)
    watched_files: std.StringHashMapUnmanaged(void) = .empty,
    /// 감시 대상 디렉토리 경로 (allocator 소유). dir 자체가 watch 대상이면
    /// dir entry 변화(IN.CREATE/IN.DELETE/IN.MOVED_*) 시 dir path 의
    /// ChangeEvent emit — caller 가 rescan 으로 신규 file 발견.
    /// issue #3858 — graph 외 .css 파일의 add/delete 감지를 위한 dir-watch.
    watched_dirs: std.StringHashMapUnmanaged(void) = .empty,
    // A directory inode can have several logical paths (symlinked packages).
    // Inotify returns the same descriptor for all of them.
    dir_wds: std.StringHashMapUnmanaged(Watch) = .empty,
    wd_dirs: std.AutoHashMapUnmanaged(i32, std.ArrayList([]const u8)) = .empty,
    // Keys borrow from watched_files or watched_dirs, never from the caller.
    pending: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// 읽기 버퍼
    read_buf: [8192]u8 = undefined,
    result_buf: std.ArrayList(ChangeEvent),

    // 디렉토리 이벤트: 파일 생성/수정/이동/삭제 감지
    const dir_mask = std.os.linux.IN.MODIFY |
        std.os.linux.IN.CLOSE_WRITE |
        std.os.linux.IN.CREATE |
        std.os.linux.IN.DELETE |
        std.os.linux.IN.MOVED_FROM |
        std.os.linux.IN.MOVED_TO |
        std.os.linux.IN.DELETE_SELF |
        std.os.linux.IN.MOVE_SELF |
        std.os.linux.IN.ONLYDIR;

    /// 0.16: posix.close 제거 → fd 를 Io.File 로 감싸 close(io).
    fn closeFd(self: *const InotifyBackend, fd: i32) void {
        const f: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        f.close(self.io);
    }

    /// 0.16: posix.inotify_add_watch 제거 → libc inotify_add_watch(sentinel path).
    /// 실패(-1) 시 null (caller 의 `orelse return` 으로 기존 `catch return` 보존).
    fn addWatch(self: *InotifyBackend, allocator: std.mem.Allocator, p: []const u8) ?i32 {
        // 0.17: Allocator.dupeZ 제거 → Allocator.dupeSentinel.
        const path_z = allocator.dupeSentinel(u8, p, 0) catch return null;
        defer allocator.free(path_z);
        const wd = std.c.inotify_add_watch(self.inotify_fd, path_z, dir_mask);
        if (wd < 0) return null;
        return wd;
    }

    fn init(allocator: std.mem.Allocator, io: std.Io) !InotifyBackend {
        _ = allocator;
        // 0.16: posix.inotify_init1 제거 → libc inotify_init1.
        const fd = std.c.inotify_init1(std.os.linux.IN.NONBLOCK | std.os.linux.IN.CLOEXEC);
        if (fd < 0) return error.InotifyInitFailed;
        return .{
            .io = io,
            .inotify_fd = fd,
            .watched_files = .empty,
            .watched_dirs = .empty,
            .dir_wds = .empty,
            .wd_dirs = .empty,
            .result_buf = .empty,
        };
    }

    fn deinit(self: *InotifyBackend, allocator: std.mem.Allocator) void {
        self.clearPaths(allocator);
        self.pending.deinit(allocator);
        self.watched_files.deinit(allocator);
        self.watched_dirs.deinit(allocator);
        self.dir_wds.deinit(allocator);
        self.wd_dirs.deinit(allocator);
        self.result_buf.deinit(allocator);
        self.closeFd(self.inotify_fd);
    }

    fn watchDir(path: []const u8, is_dir: bool) []const u8 {
        return if (is_dir) path else std.fs.path.dirname(path) orelse ".";
    }

    fn attach(self: *InotifyBackend, allocator: std.mem.Allocator, dir: []const u8) !bool {
        if (self.dir_wds.getPtr(dir)) |watch| {
            watch.users += 1;
            return true;
        }
        const wd = self.addWatch(allocator, dir) orelse return false;
        errdefer if (!self.wd_dirs.contains(wd)) {
            _ = std.os.linux.inotify_rm_watch(self.inotify_fd, wd);
        };
        const owned = try allocator.dupe(u8, dir);
        errdefer allocator.free(owned);
        try self.dir_wds.ensureUnusedCapacity(allocator, 1);
        const dirs = try self.wd_dirs.getOrPut(allocator, wd);
        if (!dirs.found_existing) dirs.value_ptr.* = .empty;
        errdefer if (!dirs.found_existing) {
            _ = self.wd_dirs.remove(wd);
        };
        try dirs.value_ptr.append(allocator, owned);
        self.dir_wds.putAssumeCapacityNoClobber(owned, .{ .wd = wd, .users = 1 });
        return true;
    }

    fn addPath(self: *InotifyBackend, allocator: std.mem.Allocator, path: []const u8) !void {
        if (self.watched_files.contains(path) or self.watched_dirs.contains(path)) return;
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch null;
        const is_dir = if (stat) |value| value.kind == .directory else false;
        try self.register(allocator, path, is_dir);
    }

    fn addDirectory(self: *InotifyBackend, allocator: std.mem.Allocator, path: []const u8) !void {
        if (self.watched_dirs.contains(path)) return;
        if (self.watched_files.contains(path)) self.removePath(allocator, path);
        try self.register(allocator, path, true);
    }

    fn register(self: *InotifyBackend, allocator: std.mem.Allocator, path: []const u8, is_dir: bool) !void {
        const paths = if (is_dir) &self.watched_dirs else &self.watched_files;
        const owned = try allocator.dupe(u8, path);
        errdefer allocator.free(owned);
        try paths.ensureUnusedCapacity(allocator, 1);
        if (!try self.attach(allocator, watchDir(path, is_dir)))
            try self.pending.put(allocator, owned, {});
        paths.putAssumeCapacityNoClobber(owned, {});
    }

    fn removePath(self: *InotifyBackend, allocator: std.mem.Allocator, path: []const u8) void {
        const is_dir = self.watched_dirs.contains(path);
        const paths = if (is_dir) &self.watched_dirs else &self.watched_files;
        const entry = paths.fetchRemove(path) orelse return;
        defer allocator.free(entry.key);
        if (self.pending.swapRemove(path)) return;
        const dir = watchDir(path, is_dir);
        const watch = self.dir_wds.getPtr(dir) orelse return;
        watch.users -= 1;
        if (watch.users != 0) return;
        const wd = watch.wd;
        const dirs = self.wd_dirs.getPtr(wd).?;
        for (dirs.items, 0..) |name, i| {
            if (!std.mem.eql(u8, name, dir)) continue;
            _ = self.dir_wds.remove(name);
            allocator.free(dirs.swapRemove(i));
            break;
        }
        if (dirs.items.len == 0) {
            dirs.deinit(allocator);
            _ = self.wd_dirs.remove(wd);
            _ = std.os.linux.inotify_rm_watch(self.inotify_fd, wd);
        }
    }

    fn clearPaths(self: *InotifyBackend, allocator: std.mem.Allocator) void {
        self.pending.clearRetainingCapacity();
        for ([_]*std.StringHashMapUnmanaged(void){ &self.watched_files, &self.watched_dirs }) |paths| {
            var it = paths.keyIterator();
            while (it.next()) |key| allocator.free(key.*);
            paths.clearRetainingCapacity();
        }
        var watches = self.wd_dirs.iterator();
        while (watches.next()) |entry| {
            _ = std.os.linux.inotify_rm_watch(self.inotify_fd, entry.key_ptr.*);
            for (entry.value_ptr.items) |name| allocator.free(name);
            entry.value_ptr.deinit(allocator);
        }
        self.dir_wds.clearRetainingCapacity();
        self.wd_dirs.clearRetainingCapacity();
    }

    // A package install may create the directory and all its files before
    // the next poll. Arm the watch before checking which inputs now exist.
    fn retryPending(self: *InotifyBackend, allocator: std.mem.Allocator) !void {
        var i = self.pending.count();
        while (i > 0) {
            i -= 1;
            const path = self.pending.keys()[i];
            if (!try self.attach(allocator, watchDir(path, self.watched_dirs.contains(path)))) continue;
            self.pending.swapRemoveAt(i);
            std.Io.Dir.cwd().access(self.io, path, .{}) catch continue;
            try self.result_buf.append(allocator, .{ .path = path, .kind = .modified });
        }
    }

    // On a directory move the descriptor follows the old inode. Keep the
    // requested names instead, so installing a replacement re-arms them.
    fn detached(self: *InotifyBackend, allocator: std.mem.Allocator, wd: i32) !void {
        const dirs = self.wd_dirs.getPtr(wd) orelse return;
        var users: usize = 0;
        for (dirs.items) |dir| users += self.dir_wds.get(dir).?.users;
        try self.pending.ensureUnusedCapacity(allocator, users);
        try self.result_buf.ensureUnusedCapacity(allocator, users);
        for (dirs.items) |dir| {
            if (self.watched_dirs.getKey(dir)) |path| {
                self.pending.putAssumeCapacity(path, {});
                self.result_buf.appendAssumeCapacity(.{ .path = path, .kind = .deleted, .detached = true });
            }
            var files = self.watched_files.keyIterator();
            while (files.next()) |key| {
                if (!std.mem.eql(u8, watchDir(key.*, false), dir)) continue;
                self.pending.putAssumeCapacity(key.*, {});
                self.result_buf.appendAssumeCapacity(.{ .path = key.*, .kind = .deleted });
            }
            _ = self.dir_wds.remove(dir);
            allocator.free(dir);
        }
        dirs.deinit(allocator);
        _ = self.wd_dirs.remove(wd);
        _ = std.os.linux.inotify_rm_watch(self.inotify_fd, wd);
    }

    fn waitForChanges(self: *InotifyBackend, allocator: std.mem.Allocator, timeout_ms: u32) ![]const ChangeEvent {
        self.result_buf.clearRetainingCapacity();

        try self.retryPending(allocator);
        if (self.result_buf.items.len > 0) return self.result_buf.items;

        var fds = [_]std.posix.pollfd{.{
            .fd = self.inotify_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const poll_result = try std.posix.poll(&fds, @intCast(timeout_ms));
        if (poll_result == 0) return self.result_buf.items;

        const n = std.posix.read(self.inotify_fd, &self.read_buf) catch return self.result_buf.items;
        var offset: usize = 0;

        while (offset < n) {
            const event: *const std.os.linux.inotify_event = @ptrCast(@alignCast(&self.read_buf[offset]));
            offset += @sizeOf(std.os.linux.inotify_event) + event.len;

            if (event.mask & (std.os.linux.IN.IGNORED | std.os.linux.IN.MOVE_SELF | std.os.linux.IN.DELETE_SELF) != 0) {
                try self.detached(allocator, event.wd);
                continue;
            }
            const dirs = self.wd_dirs.get(event.wd) orelse continue;
            for (dirs.items) |dir_path| {
                // issue #3858 — dir-watch (watched_dirs) 모드: dir entry 변화
                // (IN.CREATE/IN.DELETE/IN.MOVED_*) 시 dir path 자체의 ChangeEvent
                // emit. caller 가 rescan 으로 신규 file 발견 → addPath. file watch
                // (아래) 와 별개 — 동일 event 가 두 path 로 dispatch 가능.
                if (self.watched_dirs.getKey(dir_path)) |dir_owned_path| {
                    const is_create = event.mask & std.os.linux.IN.CREATE != 0;
                    const is_delete = event.mask & std.os.linux.IN.DELETE != 0;
                    const is_moved = event.mask & (std.os.linux.IN.MOVED_FROM | std.os.linux.IN.MOVED_TO) != 0;
                    if (is_create or is_delete or is_moved) {
                        const kind: ChangeKind = if (is_delete) .deleted else if (is_create) .created else .modified;
                        try self.result_buf.append(allocator, .{ .path = dir_owned_path, .kind = kind });
                    }
                }

                // 이벤트에서 파일 이름 추출
                if (event.len == 0) continue;
                const name_ptr: [*]const u8 = @ptrCast(@as([*]const u8, @ptrCast(event)) + @sizeOf(std.os.linux.inotify_event));
                const name = std.mem.sliceTo(name_ptr[0..event.len], 0);
                if (name.len == 0) continue;

                var path_buf: [std.fs.max_path_bytes]u8 = undefined;
                const separator = if (std.mem.endsWith(u8, dir_path, "/")) "" else "/";
                const full_path = std.fmt.bufPrint(&path_buf, "{s}{s}{s}", .{ dir_path, separator, name }) catch continue;
                // getKey 1회로 존재 확인 + 소유 키 획득 (contains+getKey 이중 조회 제거)
                const watched_path = self.watched_files.getKey(full_path);

                const is_delete = event.mask & std.os.linux.IN.DELETE != 0;
                const is_moved_from = event.mask & std.os.linux.IN.MOVED_FROM != 0;
                const kind: ChangeKind = if (is_delete or is_moved_from) .deleted else .modified;
                const observed = if (std.mem.eql(u8, dir_path, ".")) self.watched_files.getKey(name) else null;
                if (watched_path) |file| try self.result_buf.append(allocator, .{ .path = file, .kind = kind });
                if (observed) |bare| try self.result_buf.append(allocator, .{ .path = bare, .kind = kind });
            }
        }

        return self.result_buf.items;
    }

    fn watchCount(self: *const InotifyBackend) usize {
        return self.watched_files.count() + self.watched_dirs.count();
    }
};

// ============================================================
// mtime 폴링 폴백 (Windows, 기타 OS)
// ============================================================

const MtimeBackend = struct {
    /// 0.16: statFile 에 io 필요 (Windows/기타 폴백). init 에서 보관.
    io: std.Io,
    paths: std.StringHashMapUnmanaged(i128) = .empty, // path → mtime
    result_buf: std.ArrayList(ChangeEvent),

    fn init(allocator: std.mem.Allocator, io: std.Io) !MtimeBackend {
        _ = allocator;
        return .{
            .io = io,
            .paths = .empty,
            .result_buf = .empty,
        };
    }

    fn deinit(self: *MtimeBackend, allocator: std.mem.Allocator) void {
        var it = self.paths.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
        }
        self.paths.deinit(allocator);
        self.result_buf.deinit(allocator);
    }

    fn addPath(self: *MtimeBackend, allocator: std.mem.Allocator, path: []const u8) !void {
        if (self.paths.contains(path)) return;
        const path_owned = try allocator.dupe(u8, path);
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch {
            try self.paths.put(allocator, path_owned, 0);
            return;
        };
        try self.paths.put(allocator, path_owned, stat.mtime.toNanoseconds());
    }

    fn removePath(self: *MtimeBackend, allocator: std.mem.Allocator, path: []const u8) void {
        if (self.paths.fetchRemove(path)) |kv| {
            allocator.free(kv.key);
        }
    }

    fn clearPaths(self: *MtimeBackend, allocator: std.mem.Allocator) void {
        var it = self.paths.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
        }
        self.paths.clearRetainingCapacity();
    }

    fn waitForChanges(self: *MtimeBackend, allocator: std.mem.Allocator, timeout_ms: u32) ![]const ChangeEvent {
        self.result_buf.clearRetainingCapacity();

        // mtime 폴링: timeout/2 간격으로 2회 체크
        const interval = @max(timeout_ms / 2, 100);
        var elapsed: u32 = 0;

        while (elapsed < timeout_ms) {
            // 0.16: std.Thread.sleep 제거 → io.sleep(duration, clock).
            self.io.sleep(std.Io.Duration.fromMilliseconds(@intCast(interval)), .awake) catch {};
            elapsed += interval;

            var it = self.paths.iterator();
            while (it.next()) |entry| {
                const stat = std.Io.Dir.cwd().statFile(self.io, entry.key_ptr.*, .{}) catch {
                    if (entry.value_ptr.* != 0) {
                        entry.value_ptr.* = 0;
                        try self.result_buf.append(allocator, .{ .path = entry.key_ptr.*, .kind = .deleted });
                    }
                    continue;
                };
                if (stat.mtime.toNanoseconds() != entry.value_ptr.*) {
                    entry.value_ptr.* = stat.mtime.toNanoseconds();
                    try self.result_buf.append(allocator, .{ .path = entry.key_ptr.*, .kind = .modified });
                }
            }

            if (self.result_buf.items.len > 0) break;
        }

        return self.result_buf.items;
    }

    fn watchCount(self: *const MtimeBackend) usize {
        return self.paths.count();
    }
};
