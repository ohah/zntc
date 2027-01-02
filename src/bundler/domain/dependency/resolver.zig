//! ZNTC Bundler — Module Resolver
//!
//! import 경로를 절대 파일 경로로 해석한다 (D081 Layer 1).
//! 상대 경로(`./`, `../`)와 절대 경로를 처리.
//! bare specifier (node_modules)는 PR #4에서 추가.
//!
//! 해석 알고리즘 (D064):
//!   1. 경로 조합 (source_dir + specifier)
//!   2. 정확한 파일 존재 확인
//!   3. 확장자 추가: .ts, .tsx, .js, .jsx, .json
//!   4. TS 확장자 매핑: .js → .ts/.tsx (Rolldown 방식)
//!   5. 디렉토리 index: dir/index.ts, dir/index.tsx, dir/index.js
//!   6. 없으면 ModuleNotFound
//!
//! 참고:
//!   - references/esbuild/internal/resolver/resolver.go
//!   - references/rolldown/crates/rolldown_resolver/src/resolver.rs
//!   - references/bun/src/resolver/resolver.zig

const std = @import("std");
const StringKey = @import("../../../util/shard.zig").StringKey;
const InputSet = @import("input_set.zig").InputSet;
const spin = @import("../../../util/spin_lock.zig");
const types = @import("../types.zig");
const ModuleType = types.ModuleType;
const pkg_json = @import("package_json.zig");
const fs = @import("../../ports/filesystem.zig");
const PackageJson = pkg_json.PackageJson;
const resolve_cache = @import("resolve_cache.zig");
const profile = @import("../../../profile.zig");
const module_specifier = @import("../../../module_specifier.zig");

pub const ResolveResult = struct {
    /// 해석된 절대 파일 경로
    path: []const u8,
    /// 확장자에서 추론한 모듈 타입
    module_type: ModuleType,
    /// package.json "browser" 필드에서 false로 매핑된 파일.
    /// platform=browser에서 빈 CJS 모듈로 대체한다 (esbuild "(disabled)" 방식).
    disabled: bool = false,
    /// package.json "module" 필드를 통해 resolve된 파일.
    /// .js 확장자라도 ESM으로 파싱해야 함.
    is_module_field: bool = false,
    /// `preserveSymlinks` 의 기본 module identity 는 logical path 이지만, 표준 pnpm
    /// package symlink 는 Metro 와 맞추기 위해 real package path 로 정규화될 수 있다.
    /// 이 값이 있으면 후속 dependency lookup 은 `path` 의 dirname 대신 여기서 시작한다.
    /// null 이면 dirname(path) 를 사용한다.
    resolve_dir: ?[]const u8 = null,
};

pub const ResolveError = error{
    ModuleNotFound,
    /// 사용자가 `--alias`/`--fallback` 으로 매핑한 대상이 해석되지 않았다 (#4606). 실패
    /// **지점**(매핑을 적용한 resolver)이 이 사실을 기록한다 — 소비 쪽에서 원래 specifier 로
    /// "매핑됐었나" 를 되짚으면 alias(prefix)·fallback(exact)·`browser` remap 이 어긋난다.
    /// 그 외 의미는 `ModuleNotFound` 와 같다.
    MappedTargetNotFound,
    OutOfMemory,
};

/// 기본 확장자 탐색 순서.
/// TypeScript 확장자가 먼저 (TS 프로젝트에서 .ts가 .js보다 우선).
/// .mts/.cts는 ESM/CJS 모듈 전용 TypeScript 확장자.
const default_extensions: []const []const u8 = &.{ ".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs", ".json" };

/// TS 확장자 매핑 (D064).
/// import './foo.js'가 실제로 ./foo.ts를 가리킬 수 있음.
const ts_extension_map: []const struct { from: []const u8, to: []const []const u8 } = &.{
    .{ .from = ".js", .to = &.{ ".ts", ".tsx" } },
    .{ .from = ".jsx", .to = &.{".tsx"} },
    .{ .from = ".mjs", .to = &.{".mts"} },
    .{ .from = ".cjs", .to = &.{".cts"} },
};

/// index 파일 탐색 순서 (디렉토리 해석 시).
const index_files: []const []const u8 = &.{ "index.ts", "index.tsx", "index.js", "index.jsx" };

pub const AliasEntry = types.AliasEntry;
pub const FallbackEntry = types.FallbackEntry;

/// tsconfig paths entry 의 key 패턴이 specifier 와 매칭되는지 검사.
/// 매칭되면 wildcard capture (key 가 wildcard 면 `*` 위치의 중간 문자열, 아니면 빈 문자열) 반환.
/// 매칭 안 되면 null.
fn matchTsPathEntry(entry: @import("../../../config.zig").TsConfig.PathEntry, specifier: []const u8) ?[]const u8 {
    if (!entry.has_wildcard) {
        if (std.mem.eql(u8, specifier, entry.key_prefix)) return ""; // exact 매칭 — capture 없음
        return null;
    }
    if (specifier.len < entry.key_prefix.len + entry.key_suffix.len) return null;
    if (!std.mem.startsWith(u8, specifier, entry.key_prefix)) return null;
    if (!std.mem.endsWith(u8, specifier, entry.key_suffix)) return null;
    return specifier[entry.key_prefix.len .. specifier.len - entry.key_suffix.len];
}

/// 디렉토리 엔트리 캐시 (esbuild 방식).
/// 디렉토리를 처음 접근할 때 readdir()로 파일 목록을 통째로 읽어 캐시.
/// 이후 같은 디렉토리의 파일 존재 확인은 syscall 없이 메모리 조회.
///
/// 멀티스레드 resolve 에서 공유된다. 두 가지 contention 회피:
///   1. 최근에 읽은 디렉터리는 게시된 목록을 바로 읽는다. 나머지는 공유 잠금 아래에서
///      경로 맵을 조회한다.
///   2. 같은 경로의 첫 조회는 한 작업자만 디렉터리를 읽는다. 느린 I/O 동안
///      전역 잠금을 놓아 다른 경로의 캐시 조회와 등록이 계속 진행된다.
///
/// `EntrySet` 은 heap 에 두고 map 에는 `*EntrySet` 만 저장 — `getOrLoad` 가 돌려준
/// 포인터가 이후 다른 스레드의 삽입(map rehash)에도 dangling 되지 않게 한다.
pub const DirEntryCache = struct {
    filesystem: fs.FileSystem,
    /// Absolute directory paths. A null value records an unavailable listing.
    cache: std.StringHashMapUnmanaged(?*EntrySet) = .empty,
    rwlock: spin.SpinRwLock = .{},
    // Sibling imports can read the same immutable listing without competing
    // for the reader counter. Collisions fall back to the owning map.
    recent: [128]std.atomic.Value(?*EntrySet) = @splat(.init(null)),
    loaders: [64]std.Io.Mutex = @splat(.init),
    allocator: std.mem.Allocator,
    /// For a session that uses the answers again. An import finds a name first that it looked for
    /// in vain as soon as it exists, so every folder outside of node_modules keeps such names.
    keeps_absent: bool = false,
    const Kind = enum { file, dir };
    const EntrySet = struct {
        // Borrows the map's owned bytes, never the caller's temporary probe.
        key: StringKey,
        files: std.StringHashMapUnmanaged(void) = .empty,
        dirs: std.StringHashMapUnmanaged(void) = .empty,
        /// Hashes of the names that are neither.
        absent: std.AutoHashMapUnmanaged(u64, void) = .empty,
        absent_lock: spin.SpinLock = .{},
        realpath_loader: std.Io.Mutex = .init,
        // Only a direct NotFound from listDir can start a shortcut. The
        // length names a prefix of this same path, never another allocation.
        not_found: bool = false,
        next_search: std.atomic.Value(usize) = .init(0),

        fn isLink(set: *const EntrySet, name: []const u8) bool {
            return set.dirs.contains(name) and set.files.contains(name);
        }

        fn hash(kind: Kind, name: []const u8) u64 {
            return std.hash.Wyhash.hash(@backingInt(kind), name);
        }
    };

    pub fn init(allocator: std.mem.Allocator, filesystem: fs.FileSystem) DirEntryCache {
        return .{
            .cache = .empty,
            .filesystem = filesystem,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *DirEntryCache) void {
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*) |set| self.destroyEntrySet(set);
            self.allocator.free(entry.key_ptr.*);
        }
        self.cache.deinit(self.allocator);
    }

    fn destroyEntrySet(self: *DirEntryCache, set: *EntrySet) void {
        var fit = set.files.keyIterator();
        while (fit.next()) |k| self.allocator.free(k.*);
        set.files.deinit(self.allocator);
        var dit = set.dirs.keyIterator();
        while (dit.next()) |k| self.allocator.free(k.*);
        set.dirs.deinit(self.allocator);
        set.absent.deinit(self.allocator);
        self.allocator.destroy(set);
    }

    /// 디렉토리 내 파일 존재 확인. 캐시 미스 시 readdir() 후 캐시.
    pub fn hasFile(self: *DirEntryCache, io: std.Io, dir_path: []const u8, file_name: []const u8) bool {
        return self.has(io, dir_path, .file, file_name);
    }

    /// 디렉토리 내 서브디렉토리 존재 확인.
    pub fn hasDir(self: *DirEntryCache, io: std.Io, dir_path: []const u8, dir_name: []const u8) bool {
        return self.has(io, dir_path, .dir, dir_name);
    }

    /// Whether this file is a symbolic link itself: only links count as both.
    pub fn isLink(self: *DirEntryCache, io: std.Io, dir_path: []const u8, name: []const u8) bool {
        const set = self.getOrLoad(io, dir_path) orelse return false;
        return set.isLink(name);
    }

    /// One stack-local directory lookup across the exact name and its
    /// extension candidates. Entry sets survive map growth and are only
    /// replaced between builds, after all resolver workers have stopped.
    const Directory = struct {
        path: []const u8,
        // Outer null means not looked up yet, inner null means missing.
        listing: ??*EntrySet = null,

        fn parentOf(path: []const u8) Directory {
            // A path without a directory component is relative to cwd (#4645).
            return .{ .path = std.fs.path.dirname(path) orelse "." };
        }

        fn entries(dir: *Directory, cache: *DirEntryCache, io: std.Io) ?*EntrySet {
            if (dir.listing) |known| return known;
            const found = cache.getOrLoad(io, dir.path);
            dir.listing = found;
            return found;
        }
    };

    fn has(self: *DirEntryCache, io: std.Io, dir_path: []const u8, kind: Kind, name: []const u8) bool {
        var dir = Directory{ .path = dir_path };
        return self.hasIn(io, &dir, kind, name);
    }

    fn hasIn(self: *DirEntryCache, io: std.Io, dir: *Directory, kind: Kind, name: []const u8) bool {
        if (dir.entries(self, io)) |set| if (switch (kind) {
            .file => set.files.contains(name),
            .dir => set.dirs.contains(name),
        }) return true;
        self.keepAbsentIn(io, dir, kind, name);
        return false;
    }

    /// An import looked for this name in vain.
    fn keepAbsent(self: *DirEntryCache, io: std.Io, dir_path: []const u8, kind: Kind, name: []const u8) void {
        var dir = Directory{ .path = dir_path };
        self.keepAbsentIn(io, &dir, kind, name);
    }

    fn keepAbsentIn(self: *DirEntryCache, io: std.Io, dir: *Directory, kind: Kind, name: []const u8) void {
        const dir_path = dir.path;
        if (!self.keeps_absent or std.mem.eql(u8, name, "node_modules") or
            std.mem.indexOf(u8, dir_path, std.fs.path.sep_str ++ "node_modules") != null) return;
        const set = dir.entries(self, io) orelse {
            // The folder has to come first.
            const parent = std.fs.path.dirname(dir_path) orelse return;
            return self.keepAbsent(io, parent, .dir, std.fs.path.basename(dir_path));
        };
        set.absent_lock.lock();
        defer set.absent_lock.unlock();
        set.absent.put(self.allocator, EntrySet.hash(kind, name), {}) catch {};
    }

    /// Folders in which a new file can take the place of the one an import finds now. The caller
    /// owns the list and its paths. Not while other threads resolve.
    pub fn followedFolders(self: *const DirEntryCache, allocator: std.mem.Allocator) ![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (list.items) |path| allocator.free(path);
            list.deinit(allocator);
        }
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            const set = entry.value_ptr.* orelse continue;
            if (set.absent.count() == 0) continue;
            try list.ensureUnusedCapacity(allocator, 1);
            list.appendAssumeCapacity(try allocator.dupe(u8, entry.key_ptr.*));
        }
        return list.toOwnedSlice(allocator);
    }

    pub fn follows(self: *const DirEntryCache, dir_path: []const u8) bool {
        const set = (self.cache.get(dir_path) orelse return false) orelse return false;
        return set.absent.count() > 0;
    }

    /// Whether an import looked for `path` in vain that is there now. A lookup asks for a folder of
    /// the name of a file, too, so what it is counts.
    pub fn missed(self: *const DirEntryCache, io: std.Io, path: []const u8) bool {
        const set = (self.cache.get(std.fs.path.dirname(path) orelse ".") orelse return false) orelse return false;
        const name = std.fs.path.basename(path);
        const as_file = set.absent.contains(EntrySet.hash(.file, name));
        const as_dir = set.absent.contains(EntrySet.hash(.dir, name));
        if (!as_file and !as_dir) return false;
        const stat = self.filesystem.statFile(io, path) catch return false;
        return if (stat.is_dir) as_dir else as_file;
    }

    /// Reads a folder again and adds what is new in it and was missed to `list`. The caller owns
    /// the paths. Not while other threads resolve.
    pub fn reread(self: *DirEntryCache, io: std.Io, dir_path: []const u8, allocator: std.mem.Allocator, list: *std.ArrayList([]const u8)) !void {
        const slot = self.cache.getPtr(dir_path) orelse return;
        const old = slot.* orelse return;
        if (old.not_found) return;
        const now = self.buildEntrySet(io, old.key, false) orelse return;
        errdefer self.destroyEntrySet(now);
        for ([_]Kind{ .file, .dir }) |kind| {
            const names, const known = switch (kind) {
                .file => .{ &now.files, &old.files },
                .dir => .{ &now.dirs, &old.dirs },
            };
            var it = names.keyIterator();
            while (it.next()) |name| {
                if (known.contains(name.*) or !old.absent.contains(EntrySet.hash(kind, name.*))) continue;
                try list.ensureUnusedCapacity(allocator, 1);
                list.appendAssumeCapacity(try std.fs.path.join(allocator, &.{ dir_path, name.* }));
            }
        }
        std.mem.swap(@TypeOf(old.absent), &now.absent, &old.absent);
        slot.* = now;
        // No resolver is active during a watch refresh. Replace the only
        // slot that could still point at the old listing before freeing it.
        self.publish(now);
        self.destroyEntrySet(old);
    }

    /// 디렉토리 자체가 존재하는지 확인.
    pub fn dirExists(self: *DirEntryCache, io: std.Io, path: []const u8) bool {
        // 부모 디렉토리의 캐시에서 이 디렉토리 이름을 찾기.
        // dirname 이 없는 경로 (= 디렉토리 성분 없는 `sub`) 는 cwd 기준으로 본다 (#4645) —
        // VFS 처럼 cwd 가 없어 path.resolve 가 절대경로를 못 만드는 환경에서만 발생한다.
        const parent = std.fs.path.dirname(path) orelse ".";
        const name = std.fs.path.basename(path);
        if (name.len == 0) return false;
        return self.hasDir(io, parent, name);
    }

    fn publish(self: *DirEntryCache, set: *EntrySet) void {
        self.recent[set.key.index(self.recent.len)].store(set, .release);
    }

    // Only the outer null requires a filesystem lookup.
    fn lookup(self: *DirEntryCache, key: StringKey) ??*EntrySet {
        if (self.recent[key.index(self.recent.len)].load(.acquire)) |set| {
            if (set.key.hash_value == key.hash_value and std.mem.eql(u8, set.key.bytes, key.bytes)) return set;
        }
        self.rwlock.lockShared();
        const found = self.cache.getAdapted(key, StringKey.Adapter{});
        self.rwlock.unlockShared();
        if (found orelse null) |set| self.publish(set);
        return found;
    }

    fn getOrLoad(self: *DirEntryCache, io: std.Io, dir_path: []const u8) ?*EntrySet {
        const entry = self.load(io, dir_path, false) orelse return null;
        return if (entry.not_found) null else entry;
    }

    fn load(self: *DirEntryCache, io: std.Io, dir_path: []const u8, remember_not_found: bool) ?*EntrySet {
        const query = StringKey.init(dir_path);
        if (self.lookup(query)) |cached| return cached;

        // Recheck after waiting for the worker loading this directory.
        // No map slot or spin lock survives the call to listDir.
        const loader = &self.loaders[@intCast(query.hash_value % self.loaders.len)];
        loader.lockUncancelable(io);
        defer loader.unlock(io);
        if (self.lookup(query)) |cached| return cached;

        const key = self.allocator.dupe(u8, dir_path) catch return null;
        const built = self.buildEntrySet(io, .{ .bytes = key, .hash_value = query.hash_value }, remember_not_found);
        self.rwlock.lock();
        const slot = self.cache.getOrPutAdapted(self.allocator, query, StringKey.Adapter{}) catch {
            self.rwlock.unlock();
            self.allocator.free(key);
            if (built) |set| self.destroyEntrySet(set);
            return null;
        };
        std.debug.assert(!slot.found_existing);
        slot.key_ptr.* = key;
        slot.value_ptr.* = built;
        self.rwlock.unlock();
        if (built) |set| self.publish(set);
        return built;
    }

    /// Missing package directories can be skipped on later walks. A failed
    /// or partial listing provides no such evidence.
    fn buildEntrySet(self: *DirEntryCache, io: std.Io, key: StringKey, remember_not_found: bool) ?*EntrySet {
        const entries = self.filesystem.listDir(io, self.allocator, key.bytes) catch |err| {
            if (err != error.NotFound or !remember_not_found) return null;
            const missing = self.allocator.create(EntrySet) catch return null;
            missing.* = .{ .key = key, .not_found = true };
            return missing;
        };
        // entries 의 name 은 hashmap 으로 소유권 이전되거나 free 됨 — slice 자체만 free.
        defer self.allocator.free(entries);

        const set = self.allocator.create(EntrySet) catch {
            for (entries) |entry| self.allocator.free(entry.name);
            return null;
        };
        set.* = .{ .key = key };

        for (entries) |entry| {
            switch (entry.kind) {
                .file => set.files.put(self.allocator, entry.name, {}) catch self.allocator.free(entry.name),
                .directory => set.dirs.put(self.allocator, entry.name, {}) catch self.allocator.free(entry.name),
                .symlink => {
                    // symlink는 대상이 파일인지 디렉토리인지 readdir만으로 알 수 없으므로 양쪽에 등록.
                    // Linux의 bun install이 node_modules에 symlink 디렉토리를 만들기 때문에 필수.
                    // dupe 를 *먼저* — entry.name 을 put 실패 시 free 해도 name2 가 dangling 안 되게.
                    const name2 = self.allocator.dupe(u8, entry.name) catch null;
                    // files.put 실패 시 entry.name free — file/directory arm 과 동일 소유권(leak 방지).
                    set.files.put(self.allocator, entry.name, {}) catch self.allocator.free(entry.name);
                    if (name2) |n2| set.dirs.put(self.allocator, n2, {}) catch self.allocator.free(n2);
                },
                else => self.allocator.free(entry.name),
            }
        }
        return set;
    }
};

/// Directory-level realpath 캐시.
///
/// `makeResult()` 는 모듈마다 `fs.realpath()` syscall 을 호출하는데, 대형 그래프
/// (5000+ 모듈) 에서 이 호출이 38% 비중 (`resolve.realpath` profile, 2026-05-11
/// 실측). 같은 디렉토리의 N 개 파일도 N 번 syscall 한다.
///
/// 이 캐시는 path 의 dirname 만 realpath 하고 basename 은 join — pnpm/.bun
/// symlink 패턴 (디렉토리 단위 symlink) 을 그대로 cover 한다. 같은 디렉토리의
/// 파일 1000 개 → realpath syscall 1 회.
///
/// 파일 자체가 symlink 면 basename join 으로는 따라가지 못한다. 디렉토리 목록이 symlink 라고
/// 알려 주는 파일만 전체 경로를 realpath 한다.
/// dir-level realpath cache. 같은 dir 의 여러 path 가 자주 호출되므로 dir 만 realpath
/// 한 후 basename join (R2 #3745 — symlink-heavy workspace 에서 syscall 80%+ 감소).
///
/// thread-safety (R2): 16-shard. `util/shard.zig` 로 shard 선택 —
/// `PathInternPool` / `cacheShardFor` 와 동일 방식. resolve hot path 에서 worker
/// 들이 single mutex 에 직렬화되던 걸 분산.
pub const RealpathCache = struct {
    pub const num_shards = 16;

    comptime {
        std.debug.assert(@popCount(@as(u32, num_shards)) == 1);
        // (review) cross-pool drift 방지 — PathInternPool / cache_shards 와 같은 N (16).
        // resolve_cache 가 cyclic import 라 직접 비교 못해 hard-coded 16 assert. 변경 시
        // resolve_cache.zig 의 `num_resolve_cache_shards` + `PathInternPool.num_shards` 도 동시 변경 필요.
        std.debug.assert(num_shards == 16);
    }

    shards: [num_shards]Shard,
    filesystem: fs.FileSystem,
    allocator: std.mem.Allocator,

    const Shard = struct {
        // The owning map may rehash. Only publish stable directory records
        // from this cache, never a borrowed probe or a listing from another cache.
        const Directory = struct {
            key: []const u8,
            canonical: ?[]const u8,

            fn join(dir: *const Directory, allocator: std.mem.Allocator, path: []const u8, basename: []const u8) ![]const u8 {
                // The caller needs an owned path. Copy it once when joining the
                // unchanged directory and basename would reproduce it verbatim.
                const end = dir.key.len;
                if (dir.canonical == null and end != 0 and basename.len != 0 and
                    path.len == end + 1 + basename.len and path[end] == std.fs.path.sep and
                    !std.fs.path.isSep(dir.key[end - 1]))
                    return allocator.dupe(u8, path);
                return std.fs.path.join(allocator, &.{ dir.canonical orelse dir.key, basename });
            }
        };
        const Slot = std.atomic.Value(?*const Directory);

        cache: std.StringHashMapUnmanaged(*const Directory) = .empty,
        directories: std.heap.MemoryPool(Directory) = .empty,
        mutex: spin.SpinLock = .{},
        recent: [8]Slot = @splat(.init(null)),

        fn slot(shard: *Shard, key: StringKey) *Slot {
            // Skip the bits already used to select this shard.
            return &shard.recent[key.index(num_shards * shard.recent.len) / num_shards];
        }

        fn find(shard: *Shard, key: StringKey) ?*const Directory {
            if (shard.slot(key).load(.acquire)) |entry| {
                if (std.mem.eql(u8, entry.key, key.bytes)) return entry;
            }
            shard.mutex.lock();
            defer shard.mutex.unlock();
            return shard.findLocked(key);
        }

        fn findLocked(shard: *Shard, key: StringKey) ?*const Directory {
            const entry = shard.cache.getAdapted(key, StringKey.Adapter{}) orelse return null;
            shard.slot(key).store(entry, .release);
            return entry;
        }

        // No removal during a build. Readers may keep a published pointer
        // even after a sibling replaces that slot. Deinit follows worker join.
        fn insertLocked(shard: *Shard, allocator: std.mem.Allocator, lookup: StringKey, canonical: []const u8) !*const Directory {
            try shard.cache.ensureUnusedCapacity(allocator, 1);
            const same = std.mem.eql(u8, canonical, lookup.bytes);
            const key = if (same) canonical else try allocator.dupe(u8, lookup.bytes);
            errdefer if (!same) allocator.free(key);
            const entry = try shard.directories.create(allocator);
            entry.* = .{ .key = key, .canonical = if (same) null else canonical };
            shard.cache.putAssumeCapacityNoClobber(key, entry);
            shard.slot(lookup).store(entry, .release);
            return entry;
        }
    };

    pub fn init(allocator: std.mem.Allocator, filesystem: fs.FileSystem) RealpathCache {
        var rc: RealpathCache = .{
            .shards = undefined,
            .filesystem = filesystem,
            .allocator = allocator,
        };
        for (&rc.shards) |*s| {
            s.* = .{ .cache = .empty };
        }
        return rc;
    }

    pub fn deinit(self: *RealpathCache) void {
        for (&self.shards) |*s| {
            var it = s.cache.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                if (entry.value_ptr.*.canonical) |canonical| self.allocator.free(canonical);
            }
            s.cache.deinit(self.allocator);
            s.directories.deinit(self.allocator);
        }
    }

    /// The real path of `dir` without asking the system, when both the real path and the listing of its
    /// parent are at hand and the listing has `dir` as a folder. A link is listed as a file, too.
    fn inKnownParent(self: *RealpathCache, dir: []const u8, entries: ?*DirEntryCache) error{OutOfMemory}!?[]const u8 {
        const known = entries orelse return null;
        const name = std.fs.path.basename(dir);
        // `.` and `..` are in no listing.
        const listing = (known.lookup(StringKey.init(std.fs.path.dirname(dir) orelse return null)) orelse return null) orelse return null;
        if (listing.not_found or !listing.dirs.contains(name) or listing.files.contains(name)) return null;
        const parent = self.shards[listing.key.index(num_shards)].find(listing.key) orelse return null;
        return try std.fs.path.join(self.allocator, &.{ parent.canonical orelse parent.key, name });
    }

    /// path 의 realpath 를 owned slice 로 반환.
    /// dir-level 캐시 적중 시 syscall 0. 캐시 miss 면 dir 만 realpath 후 cache + join.
    pub fn resolve(self: *RealpathCache, io: std.Io, path: []const u8, entries: ?*DirEntryCache) error{OutOfMemory}![]const u8 {
        return self.resolveIn(io, path, entries, null);
    }

    fn resolveIn(self: *RealpathCache, io: std.Io, path: []const u8, entries: ?*DirEntryCache, folder: ?*const DirEntryCache.Directory) error{OutOfMemory}![]const u8 {
        const dir = std.fs.path.dirname(path) orelse {
            // dirname 없음 (root path "/"). 그대로 dupe.
            return self.allocator.dupe(u8, path);
        };
        const basename = std.fs.path.basename(path);
        // An exact or extension match often has this listing already. Do
        // not take the global directory cache lock twice for the same file.
        const listing = if (entries) |known| check: {
            if (folder) |f| if (f.listing orelse null) |set| {
                if (std.mem.eql(u8, f.path, dir)) break :check set;
            };
            break :check known.getOrLoad(io, dir);
        } else null;
        if (listing) |set| if (set.isLink(basename))
            return self.filesystem.realpath(io, self.allocator, path) catch self.allocator.dupe(u8, path);
        // 조회 실패든 아니든 **같은 값**을 쓴다 — 한 빌드 안에서 같은 디렉토리가 호출마다 다른
        // 답을 주면 module identity 가 갈라져 같은 파일이 두 경로로 중복 번들된다.
        const lookup = if (listing) |set| set.key else StringKey.init(dir);
        const shard = &self.shards[lookup.index(num_shards)];
        const resolved_dir = shard.find(lookup) orelse blk: {
            // Workers resolving siblings can arrive together after readdir.
            // Let one read the canonical path. No map lock spans the I/O.
            if (listing) |set| set.realpath_loader.lockUncancelable(io);
            defer if (listing) |set| set.realpath_loader.unlock(io);
            if (listing != null) if (shard.find(lookup)) |found| break :blk found;

            // realpath 실패는 논리 경로로 대신한다 — 이 값은 module identity 로 쓰이므로
            // 한 빌드 안에서 같은 디렉토리가 항상 같은 답을 줘야 한다.
            const new_dir = try self.inKnownParent(dir, entries) orelse (self.filesystem.realpath(io, self.allocator, dir) catch
                self.allocator.dupe(u8, dir) catch return error.OutOfMemory);

            errdefer self.allocator.free(new_dir);
            shard.mutex.lock();
            defer shard.mutex.unlock();
            // A caller without a listing can still win the race.
            if (shard.findLocked(lookup)) |existing| {
                self.allocator.free(new_dir);
                break :blk existing;
            }
            break :blk try shard.insertLocked(self.allocator, lookup, new_dir);
        };
        return resolved_dir.join(self.allocator, path, basename);
    }
};

const NodeModulesPackagePath = struct {
    name: []const u8,
    node_modules_index: usize,
};

/// `<...>/node_modules/<pkg-or-scope/pkg>` 의 안쪽부터 시작해서 `.pnpm` 은 skip,
/// 실제 패키지명을 가진 segment 의 이름과 node_modules 위치를 반환.
/// resolve_cache.findPackageDirPath 를 single source of truth 로 재사용 — `@scope`
/// 와 OS sep 처리가 그쪽에 일원화돼 있다.
fn lastNodeModulesPackagePath(path: []const u8) ?NodeModulesPackagePath {
    const nm = "node_modules" ++ std.fs.path.sep_str;
    var search_end: usize = path.len;
    while (true) {
        const dir = resolve_cache.findPackageDirPath(path[0..search_end]) orelse return null;
        const at = std.mem.lastIndexOf(u8, dir, nm) orelse return null;
        const name = dir[at + nm.len ..];
        if (!std.mem.eql(u8, name, ".pnpm")) {
            return .{ .name = name, .node_modules_index = at };
        }
        // .pnpm 자체는 패키지가 아니라 pnpm hard-link store — outer node_modules 로 재탐색.
        search_end = at;
    }
}

fn hasNodeModulesPnpmPrefix(path: []const u8) bool {
    const nm = "node_modules" ++ std.fs.path.sep_str;
    var search_end: usize = path.len;
    while (true) {
        const dir = resolve_cache.findPackageDirPath(path[0..search_end]) orelse return false;
        const at = std.mem.lastIndexOf(u8, dir, nm) orelse return false;
        if (std.mem.eql(u8, dir[at + nm.len ..], ".pnpm")) return true;
        search_end = at;
    }
}

fn shouldCanonicalizePnpmPackageSymlink(logical_path: []const u8, real_path: []const u8) bool {
    if (std.mem.eql(u8, logical_path, real_path)) return false;

    const logical_pkg = lastNodeModulesPackagePath(logical_path) orelse return false;
    const real_pkg = lastNodeModulesPackagePath(real_path) orelse return false;
    if (!std.mem.eql(u8, logical_pkg.name, real_pkg.name)) return false;

    return hasNodeModulesPnpmPrefix(real_path[0..real_pkg.node_modules_index]);
}

pub const Resolver = struct {
    trace: @import("../../ports/runtime.zig").Trace = .{},
    filesystem: fs.FileSystem,
    allocator: std.mem.Allocator,
    /// 조건 세트 (D064: import kind별로 다를 수 있음).
    /// ResolveCache.conditionsFor()에서 platform+kind별로 설정.
    /// 기본값은 테스트용 (브라우저 ESM).
    conditions: []const []const u8 = &.{ "import", "module", "browser", "default" },
    /// symlink 를 따라가지 않고 링크 자체 경로로 해석 (--preserve-symlinks).
    /// 기본은 esbuild/Node 처럼 link path 를 module identity 로 쓰지만,
    /// `resolve_symlink_siblings` 와 함께 켠 표준 pnpm package symlink 는 Metro처럼
    /// 실제 `.pnpm/<pkg>/node_modules/<pkg>` 경로 하나로 정규화한다. 같은 native
    /// package 가 app/node_modules 와 peer package node_modules 양쪽에서 들어와 두 번
    /// evaluate 되는 RN 회귀를 막기 위함이다.
    preserve_symlinks: bool = false,

    /// `--fallback` 대상 재해석 중인지 — `paths` 범위 게이트를 우회한다 (#4607).
    paths_scope_bypass: bool = false,
    /// `preserve_symlinks` 로 logical path 를 module identity 로 보존한 상태에서,
    /// logical node_modules 탐색이 실패한 bare specifier 를 realpath 디렉토리 기준으로
    /// 한 번 더 찾는다.
    /// pnpm 처럼 `app/node_modules/pkg` 가 `.pnpm/.../pkg` 로 symlink 된 환경에서,
    /// `pkg` 의 sibling dependency (예: `code-push`) 가 `.pnpm/.../node_modules/` 에만
    /// 존재하는 경우 Metro/Node 와 같은 결과를 만든다. workspace symlink 패키지는
    /// 앱의 logical node_modules 를 먼저 보므로 consuming app dependency 를 놓치지 않는다.
    /// `preserve_symlinks` 와 직교한 옵션이며, 둘은 함께 켜는 것이 일반적이다.
    resolve_symlink_siblings: bool = false,
    /// `resolveNodeModules` 의 parent dir walk-up 차단 (Metro `resolver.
    /// disableHierarchicalLookup` 호환). monorepo 에서 dependency hoisting
    /// 을 강제하거나, 워크스페이스 루트 외부의 `node_modules` 가 의도치
    /// 않게 탐색되는 것을 막을 때 사용. 기본 false — 일반 Node.js algorithm
    /// (cwd 부터 root 까지 hierarchical lookup) 그대로.
    disable_hierarchical_lookup: bool = false,
    /// import 경로 별칭 (--alias:K=V). resolve 시 specifier 앞부분을 치환.
    /// 정확 매칭: "react" → "preact/compat"
    /// 접두사 매칭: "react/hooks" → "preact/compat/hooks"
    alias: []const AliasEntry = &.{},
    /// tsconfig `paths` — alias 와 달리 `*` wildcard 가 위치 자유, 다중 후보 순차 시도.
    /// resolver 가 패턴 매칭 + 파일 존재 확인을 수행해 첫 resolvable 후보를 반환.
    /// 절대 경로로 정규화된 상태를 기대 (`config.resolveTsPaths` 참고).
    ts_paths: []const @import("../../../config.zig").TsConfig.PathEntry = &.{},
    prepared_styles: types.PreparedStyles = .{},
    /// Fallback 엔트리 (webpack `resolve.fallback` / Metro `extraNodeModules` 호환).
    /// alias와 달리 일반 해석이 **실패했을 때만** 적용. 정확 매칭만 지원 (webpack과 동일).
    /// `to == null`이면 빈 모듈(disabled result)로 대체.
    ///
    /// ⚠️ `to` 가 상대 경로면 **import 를 한 파일** 기준으로 해석된다(alias 도 동일). 전역
    /// 옵션인데 기준이 importer 마다 달라지므로, 특히 의존 패키지 깊은 곳의 `require('crypto')`
    /// 를 잡는 용도에선 상대 경로가 사실상 동작하지 않는다 — 절대 경로나 패키지 이름 권장.
    /// 지정한 `to` 가 해석되지 않으면 그 이름은 해석 실패로 남는다 — browser 플랫폼에서
    /// Node 빌트인 이름이면 조용히 빈 모듈로 대체되는 문제가 있다 (#4606).
    fallback: []const FallbackEntry = &.{},
    /// blockList — Metro resolver.blockList 호환. 매칭되는 절대 경로는 ModuleNotFound 처리.
    /// 패턴 구문은 `block_list.zig` 참조 (regex 최소 서브셋).
    block_list: []const []const u8 = &.{},
    /// 커스텀 확장자 탐색 순서 (--resolve-extensions). 비어있으면 default_extensions 사용.
    /// RN 예: .ios.ts, .ios.tsx, .native.ts, .native.tsx, .ts, .tsx, .js, .jsx, .json
    custom_extensions: []const []const u8 = &.{},
    /// package.json 필드 해석 순서 (--main-fields). 비어있으면 기본 순서 (module → main).
    /// RN 예: react-native, browser, main
    main_fields: []const []const u8 = &.{},
    /// 디렉토리 엔트리 캐시. null이면 캐시 없이 매번 stat() 호출 (테스트용).
    dir_cache: ?*DirEntryCache = null,
    /// The cache keeps the names that were missed, also when a lookup asks the disk instead of it.
    absent: ?*DirEntryCache = null,
    /// Directory-level realpath 캐시. null 이면 매번 fs.realpath() 호출 (테스트용).
    /// 같은 디렉토리의 N 개 파일 → 1 realpath syscall. 대형 그래프에서 큰 비중.
    realpath_cache: ?*RealpathCache = null,
    /// package.json 파싱 캐시. null 이면 매번 read+parse (테스트용).
    /// 같은 `node_modules/<pkg>/package.json` 을 importer 디렉토리마다 다시 읽지 않게.
    pkg_json_cache: ?*pkg_json.PackageJsonCache = null,
    inputs: ?*InputSet = null,
    /// Only set while a failed lookup is repeated to learn which names it tried.
    missing: ?*InputSet = null,
    /// A successful lookup can still depend on a missing file: a preferred
    /// package entry, or the output of a stylesheet the host has yet to prepare.
    pending_inputs: ?*InputSet = null,
    /// NODE_PATH 추가 탐색 경로 (--node-paths). 상위 디렉토리 탐색 실패 시 폴백.
    node_paths: []const []const u8 = &.{},
    /// React Native asset resolver 호환: `name.ext` base 파일이 없어도
    /// `name@2x.ext` / `name@3x.ext` 같은 scale variant가 있으면 그 파일로 해석한다.
    react_native_asset_scale_fallback: bool = false,
    /// 이 resolve 의 지정자가 **모듈 지정자가 아니라 URL 상대 참조**인지 (#4604).
    /// CSS `url(spec)` 과 `new URL(spec, import.meta.url)` — 둘 다 base 가 참조하는 파일
    /// 자신의 URL 이라 `"x.png"` 와 `"./x.png"` 가 같은 파일을 가리켜야 한다.
    ///
    /// 호출자(`ResolveCache`)가 kind 를 보고 `conditions` 와 같은 방식으로 매 resolve 마다
    /// 지정한다. 켜지면 `resolveInner` 가 tsconfig `paths` 를 건너뛰고 형제 파일을 먼저 찾는다.
    ///
    /// ⚠️ **지정자를 재작성하는 방식으로 구현하면 안 된다.** `"./" ++ spec` 을 만들어 다시
    /// 태우면 alias·`--fallback`·패키지 `browser` 필드·external 패턴·캐시 키가 전부 **다른
    /// 철자**를 보게 돼 각각 어긋난다. 그래서 철자는 그대로 두고 탐색 순서만 바꾼다.
    url_relative: bool = false,

    /// 이 resolve 가 **URL 참조**인지 (`.css_url` / `.worker`). `url_relative` 와 달리
    /// 철자와 무관하게 **kind 만** 본다.
    ///
    /// URL 은 파일을 가리키는 참조라 디렉토리는 결코 유효한 대상이 아니다. 그런데
    /// `DirEntryCache` 는 readdir 만으로 symlink 대상을 알 수 없어 files·dirs 양쪽에
    /// 등록하므로, 디렉토리 symlink 가 `fileExists` 에 걸려 파일로 넘어가고 나중에 읽기
    /// 단계에서 `ZNTC0200` 으로 **빌드 전체가 죽는다**.
    ///
    /// ⚠️ 이 판정을 `url_relative`(bare 철자 전용)에 얹으면 안 된다 — `url(logo.png)` 는
    /// 살고 `url(./logo.png)` 는 죽어서, #4604 가 없애려던 바로 그 "두 철자가 갈린다" 가
    /// 다시 생긴다. 성질이 철자가 아니라 kind 에 속하므로 플래그도 kind 로 둔다.
    url_kind: bool = false,
    /// CSS URLs and imports are not delivered through the JS HMR registry.
    track_stylesheet_url: bool = false,
    /// An `@import` wants a stylesheet, where a script wants a module.
    stylesheet_import: bool = false,
    /// 0.16: fs 연산이 io 를 요구한다. Resolver 는 fs 프로빙이 25+ 메서드에 깊게
    /// 퍼진 stateful 서브시스템이라, public 진입점 `resolve()` 에서 1회 저장한
    /// per-instance io 를 내부 메서드가 self.io 로 읽는다 (전역 아님 — resolve_cache
    /// 의 thread-safe 경로는 resolver 를 복사하므로 io 는 스레드-로컬). std.http.Client
    /// 가 io 를 필드로 갖는 것과 동형.
    io: std.Io = undefined,

    pub fn init(allocator: std.mem.Allocator, filesystem: fs.FileSystem) Resolver {
        return .{ .filesystem = filesystem, .allocator = allocator };
    }

    /// alias 규칙을 specifier에 적용한다.
    /// 정확 매칭: specifier == entry.from → entry.to
    /// 접두사 매칭: specifier가 entry.from + "/" 로 시작 → entry.to + 나머지
    /// 매칭 없으면 null 반환. 반환값은 allocator 소유 (호출자가 해제).
    pub fn applyAlias(allocator: std.mem.Allocator, alias_entries: []const AliasEntry, specifier: []const u8) error{OutOfMemory}!?[]const u8 {
        const m = matchAlias(alias_entries, specifier) orelse return null;
        if (m.suffix.len == 0) return try allocator.dupe(u8, m.entry.to);
        var result = try allocator.alloc(u8, m.entry.to.len + m.suffix.len);
        @memcpy(result[0..m.entry.to.len], m.entry.to);
        @memcpy(result[m.entry.to.len..], m.suffix);
        return result;
    }

    pub const AliasMatch = struct { entry: *const AliasEntry, suffix: []const u8 };

    /// alias 매칭 판별 (치환·할당 없음). `applyAlias` 와 **같은 규칙**을 써야 하므로 양쪽이
    /// 이 함수를 공유한다 — 규칙이 갈라지면 "매핑됐다고 판정했는데 치환은 안 되는"(또는 그 반대)
    /// 상태가 생긴다.
    pub fn matchAlias(alias_entries: []const AliasEntry, specifier: []const u8) ?AliasMatch {
        for (alias_entries) |*entry| {
            // 정확 매칭
            if (std.mem.eql(u8, specifier, entry.from)) return .{ .entry = entry, .suffix = "" };
            // `exact = true` 인 entry 는 prefix 매칭 skip — `to` 가 단일 파일이면 subpath
            // import 가 깨지므로 명시적 opt-in 한 경우에만 prefix 도 허용.
            if (entry.exact) continue;
            // 접두사 매칭: specifier가 "from/" 로 시작
            if (specifier.len > entry.from.len and
                std.mem.startsWith(u8, specifier, entry.from) and
                specifier[entry.from.len] == '/')
            {
                return .{ .entry = entry, .suffix = specifier[entry.from.len..] }; // "/hooks" 등
            }
        }
        return null;
    }

    /// fallback 매핑을 specifier에 적용. bare 해석 실패 시에만 호출됨.
    /// 정확 매칭만 (webpack/Metro 동작). to=null이면 빈 모듈, to=path/name이면 재해석.
    fn applyFallback(self: *Resolver, source_dir: []const u8, specifier: []const u8) ResolveError!?ResolveResult {
        for (self.fallback) |entry| {
            if (!std.mem.eql(u8, specifier, entry.from)) continue;
            if (entry.to) |target| {
                // target을 새로운 specifier로 보고 재해석. fallback 재귀는 막기 위해
                // 임시로 fallback을 비워 resolve한다 (잘못된 fallback chain 방지).
                const saved = self.fallback;
                self.fallback = &.{};
                defer self.fallback = saved;
                // `url_relative` 도 함께 끈다 (#4604). fallback **대상**은 사용자가 옵션에 쓴
                // 평범한 모듈 지정자지, URL 상대 참조가 아니다. 켠 채로 재진입하면 대상이
                // 형제 우선으로 해석돼 `--fallback:logo.png=somepkg` 가 동명 형제에 가려진다.
                const saved_url_relative = self.url_relative;
                self.url_relative = false;
                defer self.url_relative = saved_url_relative;
                // `paths` 범위 게이트도 끈다 (#4607). fallback **대상**은 사용자가 옵션에 쓴
                // 지정자지 importer 의 코드가 아니다. importer 가 node_modules 안이라고
                // 막으면 `--fallback:missingmod=@shims/x` 가 의존 패키지에서만 안 먹는데,
                // 의존 패키지를 shim 하는 게 `--fallback` 의 주 용도다.
                const saved_scope = self.paths_scope_bypass;
                self.paths_scope_bypass = true;
                defer self.paths_scope_bypass = saved_scope;
                return self.resolve(self.io, source_dir, target) catch |err| switch (err) {
                    error.ModuleNotFound => error.MappedTargetNotFound,
                    else => err,
                };
            }
            // target=null → 빈 모듈 (webpack `false`)
            const path_dup = self.allocator.dupe(u8, specifier) catch return error.OutOfMemory;
            return .{ .path = path_dup, .module_type = .js, .disabled = true };
        }
        return null;
    }

    /// tsconfig `paths` 적용.
    ///
    /// 1. 매칭되는 엔트리 중 **가장 구체적인 것 하나**를 고른다 (`isMoreSpecificPathEntry`).
    /// 2. 그 엔트리의 targets 만 선언 순서대로 시도 — 파일 존재 확인까지 포함.
    /// 3. 첫 resolvable target 의 ResolveResult 반환. 없으면 null → caller 가 일반 경로로 진행.
    ///
    /// ⚠️ 2 는 **선택된 엔트리 안에서만** 이다. 덜 구체적인 다른 엔트리가 구제하지 않는다 —
    /// `{"shim": ["./missing.ts"], "*": ["src/*"]}` 에서 `shim` 은 catch-all 로 넘어가지 않고
    /// 그대로 해석 실패한다.
    ///
    /// 이전엔 선언 순서대로 훑어 **첫 매칭**을 썼다. 그래서 catch-all(`"*"`) 이 더 구체적인 키를
    /// 이겼고, 결과가 **JSON 키 작성 순서에 의존**했다 — 같은 소스·같은 매핑인데 키 순서만 바꾸면
    /// 다른 모듈이 번들된다(실측).
    /// `paths` 적용에서 제외할 importer 인지 (#4607).
    ///
    /// ⚠️ `preserve_symlinks` 에서는 **끄고 간다(fail-open)**. 그 모드는 경로를 canonical 로
    /// 만들지 않는 게 목적이라 `source_dir` 이 논리 경로다 — 워크스페이스 패키지가
    /// `apps/app/node_modules/@scope/pkg/...` 로 남아, 실제 소스가 node_modules 밖인데도 텍스트
    /// 규칙이 걸어 버린다. RN 프리셋이 이 옵션을 켜므로 그대로 두면 모노레포 빌드가 `paths` 를
    /// 잃고 **하드 에러**가 난다. 여기서 realpath 를 부르는 건 이 축에서 이미 무너진 길이다
    /// (#4607 시도1) — 그래서 판정을 포기하고 종전 동작을 유지한다.
    fn pathsScopeExcluded(self: *const Resolver, source_dir: []const u8) bool {
        if (self.paths_scope_bypass) return false;
        if (self.preserve_symlinks) return false;
        return isUnderNodeModules(source_dir);
    }

    fn tryTsPaths(self: *Resolver, specifier: []const u8) ResolveError!?ResolveResult {
        // (importer 범위) 의존 패키지 안의 파일에는 프로젝트 tsconfig 의 paths 를 적용하지 않는다.
        // `paths` 는 **그 tsconfig 가 커버하는 파일**에만 적용돼야 하는데 zntc 는
        // 전역 1벌을 모든 파일에 적용해서, 의존 패키지 내부의 bare import 까지 앱 소스가 가로챘다:
        // `node_modules/mypkg/index.js` 의 `require('helper')` 가 실제 의존성 대신 `src/helper.ts`
        // 로 해석돼 **다른 모듈이 조용히 번들된다**(그 파일에 해당 export 가 없으면 런타임 TypeError).
        var best: ?PathEntry = null;
        var best_captured: []const u8 = "";
        for (self.ts_paths) |entry| {
            const captured = matchTsPathEntry(entry, specifier) orelse continue;
            if (best) |b| if (!isMoreSpecificPathEntry(entry, b)) continue;
            best = entry;
            best_captured = captured;
        }
        const entry = best orelse return null;
        // 게이트는 **매칭이 성립한 뒤에만** 판정한다 — 어떤 키에도 안 걸리는 지정자는 게이트를
        // 칠 이유가 없다. 다만 catch-all(`"*"`)이 있으면 모든 non-relative 지정자가 매칭되므로
        // 이 순서만으로는 비용이 줄지 않는다(그 구성에선 게이트가 원래 필요한 지점이기도 하다).
        for (entry.targets) |t| {
            // target.prefix 는 tsconfig_dir 기준 절대 경로로 join 만 되어 있음.
            // capture 와 concat 후 `path.resolve` 로 한꺼번에 normalize (`./././` 등 정리).
            const raw = try std.mem.concat(self.allocator, u8, &.{ t.prefix, best_captured, t.suffix });
            defer self.allocator.free(raw);
            const candidate = try std.fs.path.resolve(self.allocator, &.{raw});
            defer self.allocator.free(candidate);
            if (try self.tryResolvePathLike(candidate)) |r| return r;
        }
        return null;
    }

    const PathEntry = @import("../../../config.zig").TsConfig.PathEntry;

    /// 두 매칭 엔트리 중 `a` 가 더 구체적인가 (동률이면 false → 먼저 선언된 것 유지, 결정성).
    ///   1. exact(비-wildcard) 키가 wildcard 키를 이긴다
    ///   2. wildcard 끼리는 `key_prefix` 가 가장 긴 것
    ///   3. prefix 까지 같으면 `key_suffix` 가 가장 긴 것 — `{"@app/*", "@app/*.js"}` 처럼
    ///      prefix 가 동률인 쌍이 실재한다. 이 단계가 없으면 그런 쌍은 다시 **선언 순서**로
    ///      갈려서, 이 함수가 없애려는 순서 의존이 그대로 남는다.
    fn isMoreSpecificPathEntry(a: PathEntry, b: PathEntry) bool {
        const a_exact = !a.has_wildcard;
        const b_exact = !b.has_wildcard;
        if (a_exact != b_exact) return a_exact;
        if (a.key_prefix.len != b.key_prefix.len) return a.key_prefix.len > b.key_prefix.len;
        return a.key_suffix.len > b.key_suffix.len;
    }

    test isMoreSpecificPathEntry {
        const wild = struct {
            fn e(prefix: []const u8, suffix: []const u8) PathEntry {
                return .{ .key_prefix = prefix, .key_suffix = suffix, .has_wildcard = true, .targets = &.{} };
            }
        }.e;
        const exact = struct {
            fn e(key: []const u8) PathEntry {
                return .{ .key_prefix = key, .key_suffix = "", .has_wildcard = false, .targets = &.{} };
            }
        }.e;

        // exact 가 wildcard 를 이긴다 — prefix 가 짧아도.
        try std.testing.expect(isMoreSpecificPathEntry(exact("lib"), wild("", "")));
        try std.testing.expect(!isMoreSpecificPathEntry(wild("", ""), exact("lib")));
        // wildcard 끼리는 최장 prefix.
        try std.testing.expect(isMoreSpecificPathEntry(wild("@app/ui/", ""), wild("@app/", "")));
        try std.testing.expect(!isMoreSpecificPathEntry(wild("@app/", ""), wild("@app/ui/", "")));
        // prefix 동률이면 최장 suffix.
        try std.testing.expect(isMoreSpecificPathEntry(wild("@app/", ".js"), wild("@app/", "")));
        try std.testing.expect(!isMoreSpecificPathEntry(wild("@app/", ""), wild("@app/", ".js")));
        // 완전 동률 → false (먼저 선언된 것 유지).
        try std.testing.expect(!isMoreSpecificPathEntry(wild("@app/", ".js"), wild("@app/", ".js")));
    }

    fn isPathSepChar(c: u8) bool {
        return c == '/' or c == '\\';
    }

    /// 절대 경로 1 개에 대해 `resolveInner` 의 pass #1–#4 와 동일 로직으로 resolve 시도.
    /// pnpm symlink package root alias 처럼 file 과 dir 양쪽으로 보이는 경우는
    /// `tryDirectoryIndex` 를 먼저 시도해 package entry(index/main/exports) 로 간다.
    fn tryResolvePathLike(self: *Resolver, abs_path: []const u8) ResolveError!?ResolveResult {
        var dir = DirEntryCache.Directory.parentOf(abs_path);
        const stem = std.fs.path.basename(abs_path);
        const maybe_dir = self.dirExistsIn(&dir, stem, abs_path);
        const maybe_file = self.fileExistsIn(&dir, stem);

        // DirEntryCache 는 symlink target 을 readdir 만으로 알 수 없어 file+dir
        // 양쪽에 등록한다. pnpm package symlink root 를 alias 로 직접 가리키면
        // fileExists 가 먼저 true 가 되어 package entry(index/main/exports)를 건너뛰므로,
        // **양쪽에 등록된(ambiguous)** 후보만 package/directory resolve 를 먼저 시도한다.
        //
        // ⚠️ 이 조건을 `maybe_dir` 만으로 넓히면 안 된다. 순수 디렉토리까지 걸려서
        // `./util` 이 형제 파일 `util.ts` 를 제치고 `util/index.ts` 로 간다 — Node/TS 는
        // 물론 esbuild·rolldown 도 전부 파일 우선이다 (3사 실측).
        //
        // URL kind 는 제외 — `url(x)` 가 디렉토리 인덱스로 해석되면 안 된다.
        if (maybe_dir and maybe_file and !self.url_kind) {
            if (try self.tryDirectoryIndex(abs_path)) |result| return result;
        }

        if (maybe_file and self.confirmNotDirectory(abs_path, maybe_dir))
            return try self.makeResultIn(abs_path, &dir);
        if (try self.tryReactNativeScaleAssetFallback(abs_path)) |result| return result;
        if (try self.tryExtensionsIn(&dir, stem, abs_path)) |result| return result;
        if (try self.tryTsExtensionMapping(abs_path)) |result| return result;
        // 순수 디렉토리는 확장자 후보를 **전부 본 뒤에** index 로 간다.
        // (이 자리는 이전에 `!maybe_dir` 조건이었는데, tryDirectoryIndex 자신이 dirExists
        // 가드로 시작하므로 항상 null 이 되는 죽은 코드였다.)
        if (maybe_dir and !maybe_file and !self.url_kind) {
            if (try self.tryDirectoryIndex(abs_path)) |result| return result;
        }
        try self.noteMissing(abs_path, .path);
        return null;
    }

    /// What a build uses instead of the stylesheet `path`: the script that stands for a Sass file or a
    /// CSS Module, for an `@import` the CSS. Null if it is `path` itself, also while the host has yet
    /// to prepare it. The appearance of the result is a change then.
    pub fn preparedModule(self: *const Resolver, path: []const u8) error{OutOfMemory}!?[]const u8 {
        const styles = self.prepared_styles;
        if (styles.base.len == 0 or (self.url_kind and !self.stylesheet_import)) return null;
        const source = types.stripPathQuery(path);
        const query = path[source.len..];
        if (types.PreparedStyles.isSass(source)) {
            const names = try types.PreparedStyles.compiledNames(self.allocator, source);
            defer for (names) |name| self.allocator.free(name);
            for (names) |name| {
                const script = try std.mem.concat(self.allocator, u8, &.{ name, ".js" });
                defer self.allocator.free(script);
                if (!try self.isPrepared(script)) continue;
                return try std.mem.concat(self.allocator, u8, &.{ if (self.stylesheet_import) name else script, query });
            }
            const script = try std.mem.concat(self.allocator, u8, &.{ names[1], ".js" });
            defer self.allocator.free(script);
            try self.awaitPrepared(script);
            return null;
        }
        if (!std.mem.endsWith(u8, source, ".css")) return null;
        // An `@import` of a CSS Module takes the file as it is.
        if (std.mem.endsWith(u8, source, ".module.css") and !self.stylesheet_import) {
            const script = try std.mem.concat(self.allocator, u8, &.{ source, ".js" });
            defer self.allocator.free(script);
            if (try self.isPrepared(script)) return try std.mem.concat(self.allocator, u8, &.{ script, query });
            try self.awaitPrepared(script);
        } else if (styles.plain_css and !try self.isPrepared(source)) try self.awaitPrepared(source);
        return null;
    }

    fn isPrepared(self: *const Resolver, name: []const u8) error{OutOfMemory}!bool {
        const place = try self.prepared_styles.place(self.allocator, name) orelse return false;
        defer self.allocator.free(place);
        const stat = self.filesystem.statFile(self.io, place) catch return false;
        return stat.kind == .file;
    }

    fn awaitPrepared(self: *const Resolver, name: []const u8) error{OutOfMemory}!void {
        const set = self.pending_inputs orelse return;
        if (!self.prepared_styles.owns(name)) return;
        const place = try self.prepared_styles.place(self.allocator, name) orelse return;
        defer self.allocator.free(place);
        try set.add(place);
    }

    /// Note every name that would have satisfied a failed lookup of `path`.
    /// Creating one of them later has to run the lookup again.
    /// A missing package entry can fall back to another field or index.
    /// These successful lookups never reach the retry on ModuleNotFound.
    fn noteMissing(self: *Resolver, path: []const u8, kind: enum { path, main_field, exports }) ResolveError!void {
        const set = (if (kind == .path) self.missing else self.pending_inputs orelse self.missing) orelse return;
        const extensions = if (self.custom_extensions.len > 0) self.custom_extensions else default_extensions;
        if (!self.dirExists(path)) {
            if (!self.fileExists(path)) try set.add(path);
        } else if (kind == .main_field or (kind == .path and !self.url_kind)) {
            const index = try std.fs.path.join(self.allocator, &.{ path, "index" });
            defer self.allocator.free(index);
            try self.noteExtensions(set, index, extensions);
        }
        try self.noteExtensions(set, path, extensions);
        // Neither main fields nor exports try TypeScript extension substitutions.
        if (kind != .path) return;
        const ext = std.fs.path.extension(path);
        for (ts_extension_map) |mapping| {
            if (std.mem.eql(u8, ext, mapping.from))
                return self.noteExtensions(set, path[0 .. path.len - ext.len], mapping.to);
        }
    }

    fn noteExtensions(self: *Resolver, set: *InputSet, base: []const u8, extensions: []const []const u8) ResolveError!void {
        for (extensions) |ext| {
            const path = try std.mem.concat(self.allocator, u8, &.{ base, ext });
            defer self.allocator.free(path);
            if (!self.fileExists(path)) try set.add(path);
        }
    }

    /// URL kind 에서 `fileExists` 히트가 **정말 파일인지** 확인한다. dir 로도 등록된
    /// (= symlink 라 대상을 모르는) 후보만 stat 으로 확정하므로, 순수 파일인 흔한 경우는
    /// 추가 syscall 이 없다.
    ///
    /// ⚠️ stat 실패는 **디렉토리가 아닌 것으로 친다.** 여기서 후보를 버리면 깨진 symlink 나
    /// 일시적 EMFILE 이 조용히 "동명 패키지로 폴백" 으로 바뀌어, 원래 파일 이름을 짚어 주던
    /// `ZNTC0200` 이 사라지고 전혀 다른 자산이 실린다 (같은 빌드가 실행마다 다른 결과를
    /// 낼 수도 있다). 못 읽는 건 못 읽는다고 시끄럽게 실패하는 편이 낫다.
    fn confirmNotDirectory(self: *Resolver, abs_path: []const u8, maybe_dir: bool) bool {
        if (!self.url_kind or !maybe_dir) return true;
        const st = self.filesystem.statFile(self.io, abs_path) catch return true;
        return !st.is_dir;
    }

    fn isReactNativeScaleAssetExt(ext: []const u8) bool {
        inline for (&[_][]const u8{
            ".bmp", ".gif",  ".jpg", ".jpeg", ".png", ".psd",  ".svg",   ".webp", ".tiff", ".tif", ".xml", ".avif", ".ico",
            ".m4v", ".mov",  ".mp4", ".mpeg", ".mpg", ".webm", ".aac",   ".aiff", ".caf",  ".m4a", ".mp3", ".wav",  ".html",
            ".pdf", ".yaml", ".yml", ".otf",  ".ttf", ".woff", ".woff2",
        }) |candidate| {
            if (std.ascii.eqlIgnoreCase(ext, candidate)) return true;
        }
        return false;
    }

    fn hasScaleSuffix(name_without_ext: []const u8) bool {
        if (name_without_ext.len < 4 or name_without_ext[name_without_ext.len - 1] != 'x') return false;

        var cursor = name_without_ext.len - 1;
        var saw_digit = false;
        var saw_dot = false;
        while (cursor > 0) {
            const ch = name_without_ext[cursor - 1];
            if (std.ascii.isDigit(ch)) {
                saw_digit = true;
                cursor -= 1;
                continue;
            }
            if (ch == '.' and !saw_dot and saw_digit) {
                saw_dot = true;
                saw_digit = false;
                cursor -= 1;
                continue;
            }
            break;
        }
        return saw_digit and cursor > 0 and name_without_ext[cursor - 1] == '@';
    }

    fn tryReactNativeScaleAssetFallback(self: *Resolver, abs_path: []const u8) ResolveError!?ResolveResult {
        if (!self.react_native_asset_scale_fallback) return null;

        const ext = std.fs.path.extension(abs_path);
        if (ext.len == 0 or !isReactNativeScaleAssetExt(ext)) return null;

        const dir = std.fs.path.dirname(abs_path) orelse return null;
        const basename = std.fs.path.basename(abs_path);
        if (basename.len <= ext.len) return null;

        const name_without_ext = basename[0 .. basename.len - ext.len];
        if (hasScaleSuffix(name_without_ext)) return null;

        // Metro 기본 assetResolutions. base 파일은 위 fileExists에서 이미 확인했다.
        var folder = DirEntryCache.Directory{ .path = dir };
        for ([_][]const u8{ "1", "1.5", "2", "3", "4" }) |scale| {
            const variant_name = try std.fmt.allocPrint(self.allocator, "{s}@{s}x{s}", .{ name_without_ext, scale, ext });
            defer self.allocator.free(variant_name);
            if (!self.fileExistsIn(&folder, variant_name)) continue;

            const variant_path = try std.fs.path.join(self.allocator, &.{ dir, variant_name });
            defer self.allocator.free(variant_path);
            return self.makeResultIn(variant_path, &folder);
        }

        return null;
    }

    pub fn resolve(self: *Resolver, io: std.Io, source_dir: []const u8, specifier: []const u8) ResolveError!ResolveResult {
        self.io = io;

        // Vite query-suffix (`./a.txt?raw`, `./w.js?worker`) — 파일시스템을 치기 전에
        // query 를 벗기고, **모든 정책 검사를 통과한 뒤** 절대경로에 다시 붙인다 (#4467).
        //
        // query 를 붙인 채로 두는 이유: 같은 파일이라도 query 마다 다른 모듈이어야 한다
        // (`x.png` 는 자산, `x.png?raw` 는 문자열). 모듈 경로가 곧 dedup 키라 query 가
        // 살아 있어야 둘이 갈린다. loader 결정도 이 query 를 읽는다.
        //
        // ⚠️ 재부착은 block_list 검사 **뒤** 여야 한다. 앞에서 early-return 하면
        // `forbidden/x.txt` 는 막히는데 `forbidden/x.txt?raw` 는 통과하는, query 를
        // 붙이기만 하면 차단 정책이 뚫리는 구멍이 생긴다.
        //
        // vue/svelte SFC 의 `?vue&lang.css` 처럼 **알려지지 않은** query 는 건드리지
        // 않는다 — 그쪽은 플러그인이 가상 경로로 처리하는 기존 관용구다.
        const has_vite_query = types.ViteQuery.fromPath(specifier) != null;
        const bare_specifier = if (has_vite_query) types.stripPathQuery(specifier) else specifier;

        var result = try self.resolveInner(source_dir, bare_specifier);
        if (self.block_list.len > 0 and !result.disabled) {
            const bl = @import("block_list.zig");
            for (self.block_list) |pat| {
                if (bl.matches(pat, result.path)) {
                    self.allocator.free(result.path);
                    if (result.resolve_dir) |dir| self.allocator.free(dir);
                    return error.ModuleNotFound;
                }
            }
        }

        if (has_vite_query) {
            const suffix = specifier[bare_specifier.len..];
            const with_q = std.mem.concat(self.allocator, u8, &.{ result.path, suffix }) catch {
                self.allocator.free(result.path);
                if (result.resolve_dir) |dir| self.allocator.free(dir);
                return error.OutOfMemory;
            };
            self.allocator.free(result.path);
            result.path = with_q;
        }
        return result;
    }

    fn resolveInner(self: *Resolver, source_dir: []const u8, specifier: []const u8) ResolveError!ResolveResult {
        // 사용자 `--alias` 를 먼저 적용 — CLI 옵션이 tsconfig 보다 우선이라는 원칙.
        // alias 가 치환하면 치환된 specifier 로 계속 (tsconfig paths 는 원본 specifier 로 매칭될 수 없음).
        const effective_specifier = if (self.alias.len > 0)
            (applyAlias(self.allocator, self.alias, specifier) catch return error.OutOfMemory) orelse specifier
        else
            specifier;
        const alias_applied = effective_specifier.ptr != specifier.ptr;
        defer if (alias_applied) self.allocator.free(effective_specifier);

        return self.resolveResolved(source_dir, specifier, effective_specifier, alias_applied) catch |err| {
            const mapped_err = if (alias_applied and err == error.ModuleNotFound) error.MappedTargetNotFound else err;
            if (err != error.ModuleNotFound or !self.url_relative) return mapped_err;
            // **마지막 수단** — 원문 철자로 전체 경로 사다리를 태운다 (확장자 추론·`.js`→`.ts`
            // 매핑·디렉토리 인덱스·RN `@2x`).
            //
            // 앞의 `trySiblingExact` 는 "형제가 paths·패키지를 이긴다" 만 담당하고 추론은 하지
            // 않는다. 추론까지 앞세우면 동명 형제가 없는데도 패키지가 조용히 가려지기 때문이다.
            // 하지만 추론 자체를 없애면 `new URL("worker.js")` + 디스크의 `worker.ts`
            // (moduleResolution NodeNext 가 요구하는 철자) 같은 게 **해석 자체를 못 해**
            // warning 만 남기고 원문이 방출된다 → 404. 그래서 아무것도 해석되지 않았을 때만
            // 여기서 돌린다.
            //
            // main 의 `"./" ++ spec` 재시도와 같은 위치·같은 효과다. 다만 **철자를 바꾸지
            // 않으므로** alias·`--fallback`·`browser` 필드·external 패턴·캐시 키가 어긋나지
            // 않는다. alias 대상이 없을 때 원문 형제로 구제되는 것도 이 경로다 (main 동일).
            if (try self.tryJoinedPath(source_dir, specifier)) |r| return r;
            return mapped_err;
        };
    }

    fn resolveResolved(
        self: *Resolver,
        source_dir: []const u8,
        specifier: []const u8,
        effective_specifier: []const u8,
        alias_applied: bool,
    ) ResolveError!ResolveResult {

        // tsconfig paths 적용 시점.
        //
        // **상대 specifier(`./`, `../`) 에는 paths 를 적용하지 않는다** — 폴백도 없이 완전 배제.
        // 이전엔 무조건 먼저 적용해서 catch-all 매핑(`"paths": { "*": ["src/*"] }` — 실사용
        // 패턴)이 형제 파일 import 까지 가로챘다: `src/workers/main.ts` 의 `import './config'`
        // 가 형제 `src/workers/config.ts` 대신 `src/config.ts` 로 해석돼 **다른 모듈이 조용히
        // 번들된다**(export 가 없으면 TypeError).
        //
        // "일반 해석 먼저, 실패 시 paths 폴백" 안도 검토했지만 채택하지 않았다. 그 의미론은
        // 어느 참조 구현에도 없어 영구 divergence 를 남기고, 무엇보다 **상대 키가 죽은 설정이
        // 됐다는 사실을 영원히 감춘다**(아래 검증 참고).
        //
        // ⚠️ 술어는 `isRelativeOrAbsolute` 가 아니라 **relative 만**이다. `/@/*` 같은 rooted
        // 매핑은 실사용 패턴이라 `/` 까지 배제하면 그런 프로젝트가 전면 빌드 실패한다.
        //
        // alias 미적용 조건: alias 가 이미 치환했다면 일반 경로로 continue.
        // 치환 후 이름으로 paths 를 태워 봤지만 되돌렸다 — catch-all(`"*"`) 이 alias target 을
        // 가로채 `--alias:oldname=realpkg` 가 설치된 패키지 대신 동명의 앱 파일을 조용히
        // 번들했다(실측). alias target 을 paths 로 표현하는 조합은 #4606 에서 따로 다룬다.

        // URL 상대 참조(`.css_url` / `.worker`)의 bare 지정자는 **형제 파일을 먼저** 본다
        // (#4604). base 가 파일 자신의 URL 이므로 형제가 곧 그 URL 의 대상이고, paths·패키지
        // 해석은 형제가 없을 때의 폴백이다. esbuild 실측과 같은 순서다.
        //
        // ⚠️ `paths` 를 **배제하지는 않는다.** esbuild 는 `url(@/assets/logo.png)` 를 tsconfig
        // `paths` 로 정상 해석한다 — 배제하면 `"@/*": ["src/*"]` 같은 가장 흔한 prefix alias 가
        // URL 참조에서만 통째로 깨진다. 필요한 건 배제가 아니라 **형제가 앞서는 것**이다.
        //
        // ⚠️ **정확히 그 이름의 파일이 있을 때만** 이긴다 (`trySiblingExact`). 일반 경로 해석
        // 사다리(`tryResolvePathLike`)를 태우면 확장자 붙이기·`.js`→`.ts` 매핑·RN `@2x`
        // variant·디렉토리 인덱스까지 걸려, 동명 형제가 없는데도 패키지가 조용히 가려진다.
        // URL 은 실제 파일명을 그대로 쓰므로 확장자 추론이 애초에 URL 의미론이 아니다.
        if (self.url_relative and !alias_applied and !isRelativeOrAbsolute(specifier)) {
            if (try self.trySiblingExact(source_dir, specifier)) |r| return r;
        }

        // tsconfig `paths` 는 **node_modules 안에서 온 import 에는 적용하지 않는다** (#4607).
        // tsc 는 `paths` 를 그 tsconfig 의 program 에 속한 파일에만 적용하고 program 의 기본
        // `exclude` 는 node_modules 다. esbuild·rolldown 실측도 동일.
        if (self.ts_paths.len > 0 and !alias_applied and !isRelativePath(specifier) and
            !self.pathsScopeExcluded(source_dir))
        {
            if (try self.tryTsPaths(specifier)) |r| return r;
        }

        // #specifier → package.json "imports" 필드 (Node.js subpath imports)
        if (effective_specifier.len > 0 and effective_specifier[0] == '#') {
            return self.resolveSubpathImports(source_dir, effective_specifier);
        }

        // bare specifier → node_modules 탐색
        if (!isRelativeOrAbsolute(effective_specifier)) {
            return self.resolveNodeModules(source_dir, effective_specifier) catch |err| {
                if (err == error.ModuleNotFound and self.resolve_symlink_siblings) {
                    if (self.resolveNodeModulesFromRealpath(source_dir, effective_specifier)) |r| return r else |fallback_err| {
                        if (fallback_err != error.ModuleNotFound) return fallback_err;
                    }
                }
                if (err == error.ModuleNotFound and self.node_paths.len > 0) {
                    if (self.resolveNodeModulesFromNodePaths(effective_specifier)) |r| return r else |fallback_err| {
                        if (fallback_err != error.ModuleNotFound) return fallback_err;
                    }
                }
                if (err == error.ModuleNotFound and self.fallback.len > 0) {
                    if (try self.applyFallback(source_dir, effective_specifier)) |r| return r;
                }
                return err;
            };
        }

        // 경로 조합
        if (try self.tryJoinedPath(source_dir, effective_specifier)) |result| return result;
        if (alias_applied) if (try self.resolveAliasedPackage(specifier)) |result| return result;

        return error.ModuleNotFound;
    }

    /// 패키지 이름을 그 패키지의 폴더로 매핑한 alias(`react-native` → `/app/node_modules/react-native`)
    /// 는 어느 사본을 쓸지 정할 뿐이다. 파일로 없는 하위 경로는 그 패키지의 `exports` 로 찾는다.
    fn resolveAliasedPackage(self: *Resolver, specifier: []const u8) ResolveError!?ResolveResult {
        const match = matchAlias(self.alias, specifier) orelse return null;
        if (match.suffix.len == 0 or !std.fs.path.isAbsolute(match.entry.to) or
            !std.mem.eql(u8, splitBareSpecifier(specifier).pkg_name, match.entry.from)) return null;
        return self.resolvePackage(match.entry.to, match.suffix);
    }

    /// URL 상대 참조의 형제 우선 탐색 (#4604) — `source_dir/specifier` 가 **정확히 그 이름의
    /// 파일**로 존재할 때만 결과를 돌려준다. 없으면 null 이라 호출자가 paths·node_modules 로
    /// 계속 간다.
    ///
    /// 일반 경로 해석(`tryResolvePathLike`)과 달리 확장자 붙이기·TS 확장자 매핑·RN scale
    /// variant·디렉토리 인덱스를 **타지 않는다**. URL 은 실제 파일명을 그대로 쓰므로 추론이
    /// 의미론에 없고, 태우면 동명 형제가 없는데도 패키지·paths 대상이 조용히 가려진다.
    ///
    /// `block_list` 에 걸리는 후보는 없는 것으로 친다. 여기서 그냥 돌려주면 상위 `resolve()`
    /// 가 차단 후 `ModuleNotFound` 로 끝내 버려, 원래 이기던 paths·node_modules 대상까지
    /// 도달하지 못한다.
    fn trySiblingExact(self: *Resolver, source_dir: []const u8, specifier: []const u8) ResolveError!?ResolveResult {
        const joined = std.fs.path.resolve(self.allocator, &.{ source_dir, specifier }) catch
            return error.OutOfMemory;
        defer self.allocator.free(joined);

        // A newly created sibling takes precedence over a package or the
        // unresolved URL previously left verbatim in the stylesheet.
        if (self.track_stylesheet_url) try self.trackUrl(joined);
        if (!self.fileExists(joined)) return null;
        // 디렉토리 symlink 배제는 `tryResolvePathLike` 와 **같은 헬퍼**를 쓴다. 여기서만
        // 막으면 bare 철자는 살고 `./` 철자는 죽는다 (#4612 리뷰에서 실측).
        if (!self.confirmNotDirectory(joined, self.dirExists(joined))) return null;

        const result = (try self.makeResult(joined)) orelse return null;
        // ⚠️ 검사는 **`makeResult` 뒤**(= realpath 적용 후) 여야 한다. 상위 `resolve()` 의
        // block_list 가드가 realpath 기준이라, 여기서 joined(심볼릭 링크 해석 전) 로 보면
        // canonical 경로가 차단 대상인 형제가 이 검사를 통과해 반환된 뒤 상위에서 hard-block
        // 되고, 그 시점엔 paths·node_modules 를 이미 건너뛴 뒤라 폴백에 도달하지 못한다.
        if (self.block_list.len > 0) {
            const bl = @import("block_list.zig");
            for (self.block_list) |pat| {
                if (!bl.matches(pat, result.path)) continue;
                self.allocator.free(result.path);
                if (result.resolve_dir) |dir| self.allocator.free(dir);
                return null;
            }
        }
        return result;
    }

    fn trackUrl(self: *Resolver, joined: []const u8) ResolveError!void {
        const inputs = self.inputs orelse return;
        // An imported stylesheet that exists is a module, which is followed as such.
        if (self.stylesheet_import and self.fileExists(joined)) return;
        if (!self.dirExists(joined)) try inputs.add(joined);
    }

    /// `source_dir` 기준으로 지정자를 이어붙여 파일을 찾는다. 못 찾으면 null.
    fn tryJoinedPath(self: *Resolver, source_dir: []const u8, specifier: []const u8) ResolveError!?ResolveResult {
        // Only the result and any watch records outlive the probe.
        var storage: [512]u8 = undefined;
        var scratch = std.heap.BufferFirstAllocator.init(&storage, self.allocator);
        const temp = scratch.allocator();
        var path = try std.ArrayList(u8).initCapacity(temp, storage.len);
        defer path.deinit(temp);
        {
            var path_scope = profile.begin(.resolve_path);
            defer path_scope.end();
            try std.fs.path.resolveAppend(temp, &path, &.{ source_dir, specifier });
        }
        const joined = path.items;

        if (self.track_stylesheet_url and isRelativePath(specifier)) try self.trackUrl(joined);
        return self.tryResolvePathLike(joined);
    }

    /// 상대 specifier 판별. 정의와 테스트는 `src/module_specifier.zig` 가 단일 권위 —
    /// tsconfig 를 파싱하는 config 쪽도 같은 술어를 써야 "config 는 등록했는데 resolver 는
    /// 영원히 매칭 안 하는" 죽은 매핑이 안 생긴다.
    pub const isRelativePath = module_specifier.isRelative;

    /// Package targets try the exact name before probing extensions. Keep
    /// that directory listing through the final symlink check as well.
    fn tryFileOrExtensions(self: *Resolver, path: []const u8) ResolveError!?ResolveResult {
        var dir = DirEntryCache.Directory.parentOf(path);
        const stem = std.fs.path.basename(path);
        if (self.fileExistsIn(&dir, stem)) return self.makeResultIn(path, &dir);
        return self.tryExtensionsIn(&dir, stem, path);
    }

    /// 확장자를 하나씩 붙여서 존재하는 파일을 찾는다.
    /// custom_extensions가 설정되어 있으면 그것을 사용, 아니면 default_extensions.
    fn tryExtensionsIn(self: *Resolver, dir: *DirEntryCache.Directory, stem: []const u8, base: []const u8) ResolveError!?ResolveResult {
        var scope = profile.begin(.resolve_extensions);
        defer scope.end();

        const extensions = if (self.custom_extensions.len > 0) self.custom_extensions else default_extensions;
        // stem 이 비면 후보가 확장자뿐(`.ts`)이 되어 의도치 않은 매칭이 된다.
        var name_buf: [std.fs.max_name_bytes]u8 = undefined;
        if (stem.len == 0 or stem.len > name_buf.len) return null;
        @memcpy(name_buf[0..stem.len], stem);
        for (extensions) |ext| {
            if (stem.len + ext.len > name_buf.len) continue; // NAME_MAX 초과 — 실존 불가
            @memcpy(name_buf[stem.len..][0..ext.len], ext);
            if (!self.fileExistsIn(dir, name_buf[0 .. stem.len + ext.len])) continue;

            // makeResult owns its result. Only unusually long input paths
            // need a second allocation while it canonicalizes the name.
            var buf: [512]u8 = undefined;
            const len = base.len + ext.len;
            const path = if (len <= buf.len) buf[0..len] else try self.allocator.alloc(u8, len);
            defer if (len > buf.len) self.allocator.free(path);
            @memcpy(path[0..base.len], base);
            @memcpy(path[base.len..], ext);
            return self.makeResultIn(path, dir);
        }
        return null;
    }

    /// TS 확장자 매핑: .js → .ts/.tsx 등.
    /// import './foo.js' 했는데 foo.js는 없고 foo.ts가 있으면 foo.ts로 해석.
    fn tryTsExtensionMapping(self: *Resolver, path: []const u8) ResolveError!?ResolveResult {
        var scope = profile.begin(.resolve_ts_extension_map);
        defer scope.end();

        const ext = std.fs.path.extension(path);
        for (ts_extension_map) |mapping| {
            if (std.mem.eql(u8, ext, mapping.from)) {
                // 확장자를 벗기고 대체 확장자를 붙임
                const base = path[0 .. path.len - ext.len];
                for (mapping.to) |to_ext| {
                    const mapped = std.mem.concat(self.allocator, u8, &.{ base, to_ext }) catch
                        return error.OutOfMemory;
                    defer self.allocator.free(mapped);

                    if (self.fileExists(mapped)) {
                        return self.makeResult(mapped);
                    }
                }
                break;
            }
        }
        return null;
    }

    /// 디렉토리인 경우 index 파일을 탐색한다.
    fn tryDirectoryIndex(self: *Resolver, path: []const u8) ResolveError!?ResolveResult {
        var scope = profile.begin(.resolve_directory_index);
        defer scope.end();

        // path가 디렉토리인지 확인
        if (!self.dirExists(path)) return null;

        // 디렉토리 내 package.json의 main/module 필드 확인 (서브패스 package.json 패턴)
        // 예: fp-ts/function/package.json → { "main": "../lib/function.js", "module": "../es6/function.js" }
        if (try self.tryDirectoryPackageJson(path)) |result| return result;
        return self.tryIndexFiles(path);
    }

    fn tryIndexFiles(self: *Resolver, path: []const u8) ResolveError!?ResolveResult {
        const extensions = if (self.custom_extensions.len > 0) self.custom_extensions else default_extensions;
        // `index<ext>` 후보는 짧으니 stack 버퍼에서 조립 → dir_cache 멤버십만 확인,
        // hit 일 때만 full path 를 1회 alloc (cf. tryExtensions).
        var dir = DirEntryCache.Directory{ .path = path };
        const idx_prefix = "index";
        var name_buf: [std.fs.max_name_bytes]u8 = undefined;
        @memcpy(name_buf[0..idx_prefix.len], idx_prefix);
        for (extensions) |ext| {
            if (idx_prefix.len + ext.len > name_buf.len) continue;
            @memcpy(name_buf[idx_prefix.len..][0..ext.len], ext);
            const index_name = name_buf[0 .. idx_prefix.len + ext.len];
            if (!self.fileExistsIn(&dir, index_name)) continue;
            const index_path = std.fs.path.resolve(self.allocator, &.{ path, index_name }) catch
                return error.OutOfMemory;
            defer self.allocator.free(index_path);
            return self.makeResultIn(index_path, &dir);
        }
        return null;
    }

    /// package.json 을 캐시(있으면) 또는 직접 read+parse 한다.
    /// 캐시 hit/miss 면 borrowed 포인터 (deinit 금지) + `owned_out` 는 null 그대로.
    /// 캐시 없으면 (테스트 경로) `owned_out` 에 by-value 결과를 두고 그 포인터를 반환 — 호출자가
    /// `owned_out` 의 lifetime/deinit 을 관리. 어느 쪽이든 반환은 `*ParsedPackageJson`.
    fn getPackageJson(
        self: *Resolver,
        dir_path: []const u8,
        owned_out: *?pkg_json.ParsedPackageJson,
    ) pkg_json.PkgJsonCacheError!*pkg_json.ParsedPackageJson {
        var pj_scope = profile.begin(.resolve_resolver_pkg_json);
        defer pj_scope.end();
        if (self.pkg_json_cache) |cache| {
            owned_out.* = null;
            return cache.getOrParse(self.io, dir_path, self.inputs);
        }
        owned_out.* = pkg_json.parseTracked(self.filesystem, self.allocator, self.io, dir_path, self.inputs) catch |err| switch (err) {
            error.FileNotFound => return error.FileNotFound,
            error.IoError => return error.IoError,
            error.JsonParseError => return error.JsonParseError,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return &owned_out.*.?;
    }

    /// 디렉토리 내 package.json에서 module/main 필드를 읽어 resolve 시도.
    /// fp-ts 등에서 사용하는 서브패스 package.json 패턴 지원.
    fn tryDirectoryPackageJson(self: *Resolver, dir_path: []const u8) ResolveError!?ResolveResult {
        var pj_owned: ?pkg_json.ParsedPackageJson = null;
        defer if (pj_owned) |*o| o.deinit();
        const parsed = self.getPackageJson(dir_path, &pj_owned) catch return null;
        return self.resolveByMainFields(parsed, dir_path);
    }

    /// package.json의 main_fields 또는 기본 순서(module → main)로 엔트리포인트를 찾는다.
    /// resolvePackage와 tryDirectoryPackageJson에서 공용.
    fn resolveByMainFields(self: *Resolver, parsed: *pkg_json.ParsedPackageJson, base_dir: []const u8) ResolveError!?ResolveResult {
        if (self.main_fields.len > 0) {
            const obj = parsed.parsed.value.object;
            for (self.main_fields) |field| {
                const value = pkg_json.getStr(obj, field) orelse continue;
                if (try self.tryEntryPath(base_dir, value)) |found| {
                    var result = found;
                    result.is_module_field = std.mem.eql(u8, field, "module");
                    return result;
                }
            }
        } else {
            const pkg = &parsed.pkg;
            if (pkg.module) |mod| {
                if (try self.tryEntryPath(base_dir, mod)) |found| {
                    var result = found;
                    result.is_module_field = true;
                    return result;
                }
            }
            if (pkg.main) |main| {
                if (try self.tryEntryPath(base_dir, main)) |result| return result;
            }
        }

        return null;
    }

    /// What a field of package.json names: a file, with or without its extension, or a folder with an
    /// index file. As in Node, a package.json in that folder counts for nothing.
    fn tryEntryPath(self: *Resolver, base_dir: []const u8, value: []const u8) ResolveError!?ResolveResult {
        const path = std.fs.path.resolve(self.allocator, &.{ base_dir, value }) catch return error.OutOfMemory;
        defer self.allocator.free(path);
        var dir = DirEntryCache.Directory.parentOf(path);
        const stem = std.fs.path.basename(path);
        const is_file = self.fileExistsIn(&dir, stem);
        const is_dir = self.dirExistsIn(&dir, stem, path) and (!is_file or blk: {
            // The listing of a folder has a link as both, because it does not say where that leads.
            const stat = self.filesystem.statFile(self.io, path) catch break :blk false;
            break :blk stat.is_dir;
        });
        if (is_file and !is_dir) return self.makeResultIn(path, &dir);
        if (try self.tryExtensionsIn(&dir, stem, path)) |result| return result;
        if (is_dir) {
            if (try self.tryIndexFiles(path)) |result| return result;
        }
        try self.noteMissing(path, .main_field);
        return null;
    }

    /// bare specifier를 node_modules에서 탐색한다.
    /// source_dir에서 시작하여 상위 디렉토리로 올라가며 node_modules/<pkg>를 찾는다.
    /// NODE_PATH 폴백은 caller (`resolveNodeModulesFromNodePaths`) 가 실패 후 별도로
    /// 실행한다 — `resolve_symlink_siblings` 보다 나중에 동작해 real package 옆
    /// peer dependency 가 전역 .pnpm/node_modules 의 다른 버전보다 우선되게 한다.
    fn resolveNodeModules(self: *Resolver, source_dir: []const u8, specifier: []const u8) ResolveError!ResolveResult {
        // 패키지 이름과 서브패스 분리: "@scope/pkg/utils" → ("@scope/pkg", "./utils")
        const split = splitBareSpecifier(specifier);
        const pkg_name = split.pkg_name;
        const subpath = split.subpath;

        if (try self.resolveSelf(source_dir, pkg_name, subpath)) |result| return result;

        // Reuse the path while walking up the tree. The resolver and the
        // watch sets own any paths that survive the current probe.
        var storage: [512]u8 = undefined;
        var scratch = std.heap.BufferFirstAllocator.init(&storage, self.allocator);
        const temp = scratch.allocator();
        var candidate = try std.ArrayList(u8).initCapacity(temp, storage.len);
        defer candidate.deinit(temp);

        // Cache only the absent prefix of a search. A nearer package may
        // satisfy a different subpath, and a different scope has its own
        // directory. Watchers and failed-lookup replay need every probe.
        const cache = if (std.fs.path.sep == '/' and self.missing == null and
            !self.disable_hierarchical_lookup and std.fs.path.isAbsolute(source_dir) and
            self.dir_cache != null and !self.dir_cache.?.keeps_absent) self.dir_cache else null;
        var first_missing: ?*DirEntryCache.EntrySet = null;
        var current_dir = source_dir;
        while (true) {
            candidate.clearRetainingCapacity();
            try std.fs.path.resolveAppend(temp, &candidate, &.{ current_dir, "node_modules", pkg_name });
            const pkg_dir_path = candidate.items;

            const exists = probe: {
                // Prefix lengths are interchangeable only for normalized
                // paths. Leave dot segments and root joining to dirExists.
                if (cache == null or pkg_dir_path.len != current_dir.len + "/node_modules/".len + pkg_name.len or
                    !std.mem.startsWith(u8, pkg_dir_path, current_dir))
                {
                    first_missing = null;
                    break :probe self.dirExists(pkg_dir_path);
                }
                const parent = std.fs.path.dirname(pkg_dir_path).?;
                const listing = cache.?.load(self.io, parent, true);
                if (listing) |set| if (set.not_found) {
                    const next = set.next_search.load(.monotonic);
                    if (next != 0) {
                        std.debug.assert(next < current_dir.len and current_dir[next] == '/');
                        current_dir = current_dir[0..next];
                        continue;
                    }
                    if (first_missing == null) first_missing = set;
                    break :probe false;
                };
                // Stop even on an inconclusive probe. The recorded prefix
                // ends before this directory, so it will always be retried.
                if (first_missing) |start| start.next_search.store(current_dir.len, .monotonic);
                first_missing = null;
                break :probe if (listing) |set| set.dirs.contains(std.fs.path.basename(pkg_dir_path)) else false;
            };
            if (exists) {
                if (try self.resolvePackage(pkg_dir_path, subpath)) |result| {
                    return result;
                }
            } else if (self.missing) |set| try set.add(pkg_dir_path);

            // hierarchical lookup 차단 시 첫 dir 만 탐색.
            if (self.disable_hierarchical_lookup) break;
            // 상위 디렉토리로 이동
            const parent = std.fs.path.dirname(current_dir) orelse break;
            if (std.mem.eql(u8, parent, current_dir)) break; // 루트 도달
            current_dir = parent;
        }

        return error.ModuleNotFound;
    }

    /// `exports` 가 있는 패키지는 자기 이름으로 자기 파일을 import 할 수 있고, 설치된 같은 이름의
    /// 패키지보다 앞선다. 이름은 가장 가까운 package.json 에서만 읽는다.
    fn resolveSelf(self: *Resolver, source_dir: []const u8, pkg_name: []const u8, subpath: []const u8) ResolveError!?ResolveResult {
        var dir = source_dir;
        while (!std.mem.eql(u8, std.fs.path.basename(dir), "node_modules")) {
            var owned: ?pkg_json.ParsedPackageJson = null;
            defer if (owned) |*o| o.deinit();
            if (self.getPackageJson(dir, &owned)) |parsed| {
                if (parsed.pkg.exports == null or !std.mem.eql(u8, parsed.pkg.name orelse return null, pkg_name)) return null;
                return self.resolvePackage(dir, subpath);
            } else |err| switch (err) {
                error.FileNotFound => {},
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            }
            dir = std.fs.path.dirname(dir) orelse return null;
        }
        return null;
    }

    fn resolveNodeModulesFromNodePaths(self: *Resolver, specifier: []const u8) ResolveError!ResolveResult {
        const split = splitBareSpecifier(specifier);
        return self.resolveNodeModulesInNodePaths(split.pkg_name, split.subpath);
    }

    fn resolveNodeModulesInNodePaths(self: *Resolver, pkg_name: []const u8, subpath: []const u8) ResolveError!ResolveResult {
        for (self.node_paths) |np| {
            const pkg_dir_path = std.fs.path.resolve(self.allocator, &.{ np, pkg_name }) catch
                return error.OutOfMemory;
            defer self.allocator.free(pkg_dir_path);

            if (self.dirExists(pkg_dir_path)) {
                if (try self.resolvePackage(pkg_dir_path, subpath)) |result| {
                    return result;
                }
            } else if (self.missing) |set| try set.add(pkg_dir_path);
        }

        return error.ModuleNotFound;
    }

    fn resolveNodeModulesFromRealpath(self: *Resolver, source_dir: []const u8, specifier: []const u8) ResolveError!ResolveResult {
        // pnpm 처럼 `app/node_modules/pkg` 자체가 symlink 인 경우를 풀어야 한다 —
        // 디렉토리 단위 realpath 캐시는 dirname/basename 분리로 작동하기 때문에
        // 마지막 segment 의 symlink 를 따라가지 않는다. 그래서 캐시를 우회하고 full realpath.
        const real_source_dir = blk: {
            var realpath_scope = profile.begin(.resolve_realpath);
            defer realpath_scope.end();
            break :blk self.filesystem.realpath(self.io, self.allocator, source_dir) catch
                self.allocator.dupe(u8, source_dir) catch return error.OutOfMemory;
        };
        defer self.allocator.free(real_source_dir);
        if (std.mem.eql(u8, real_source_dir, source_dir)) return error.ModuleNotFound;
        return self.resolveNodeModules(real_source_dir, specifier);
    }

    /// 패키지 디렉토리에서 엔트리포인트를 해석한다.
    /// 우선순위: exports → module → main → index 파일
    fn resolvePackage(self: *Resolver, pkg_dir_path: []const u8, subpath: []const u8) ResolveError!?ResolveResult {
        // package.json 파싱 시도 (캐시 통과)
        var pj_owned: ?pkg_json.ParsedPackageJson = null;
        defer if (pj_owned) |*o| o.deinit();
        const parsed = self.getPackageJson(pkg_dir_path, &pj_owned) catch |err| switch (err) {
            // package.json 없으면 index 파일 탐색
            error.FileNotFound => return self.tryDirectoryIndex(pkg_dir_path),
            else => return null,
        };

        const pkg = &parsed.pkg;

        // 1. exports 필드 (D064)
        if (pkg.exports) |exports| {
            // subpath: "." 또는 "/sub" → exports 매칭용 "." 또는 "./sub"
            const allocated_subpath: ?[]const u8 = if (std.mem.eql(u8, subpath, "."))
                null
            else
                std.mem.concat(self.allocator, u8, &.{ ".", subpath }) catch return error.OutOfMemory;
            defer if (allocated_subpath) |buf| self.allocator.free(buf);
            const exports_subpath = allocated_subpath orelse subpath;

            const exports_match = blk: {
                var ex_scope = profile.begin(.resolve_resolver_exports);
                defer ex_scope.end();
                break :blk pkg_json.resolveExports(self.allocator, exports, exports_subpath, self.conditions);
            };
            if (exports_match) |exports_result| {
                // (#3981) 매칭된 조건/패턴 target 이 명시적 null → 해석 차단.
                // main fields/index 폴백 없이 not-found (Node ERR_PACKAGE_PATH_NOT_EXPORTED).
                if (exports_result.blocked) return null;
                defer if (exports_result.allocated) self.allocator.free(exports_result.path);
                const abs_path = std.fs.path.resolve(self.allocator, &.{ pkg_dir_path, exports_result.path }) catch
                    return error.OutOfMemory;
                defer self.allocator.free(abs_path);

                if (try self.tryFileOrExtensions(abs_path)) |result| return result;
                try self.noteMissing(abs_path, .exports);
            }
            // exports가 있는데 매칭 안 되면 다른 필드로 폴백하지 않음 (Node.js 스펙)
            if (!std.mem.eql(u8, subpath, ".")) return null;
        }

        // 서브패스가 있으면 패키지 내부 파일 직접 해석
        // subpath는 "/shams" 형태 (leading /) — resolve()는 절대 경로로 취급하므로
        // leading /를 제거하여 상대 경로로 만든다.
        if (!std.mem.eql(u8, subpath, ".")) {
            const relative_subpath = if (subpath.len > 0 and subpath[0] == '/') subpath[1..] else subpath;
            const sub_file = std.fs.path.resolve(self.allocator, &.{ pkg_dir_path, relative_subpath }) catch
                return error.OutOfMemory;
            defer self.allocator.free(sub_file);

            if (try self.tryFileOrExtensions(sub_file)) |result| return result;
            if (try self.tryTsExtensionMapping(sub_file)) |result| return result;
            if (try self.tryDirectoryIndex(sub_file)) |result| return result;
            try self.noteMissing(sub_file, .path);
            return null;
        }

        if (try self.resolveByMainFields(parsed, pkg_dir_path)) |result| return result;

        // 4. index 파일 폴백
        if (try self.tryDirectoryIndex(pkg_dir_path)) |result| return result;
        try self.noteMissing(pkg_dir_path, .path);
        return null;
    }

    /// Node.js subpath imports: `#specifier`를 package.json "imports" 필드에서 해석한다.
    /// source_dir에서 시작하여 상위 디렉토리로 올라가며 "imports" 필드가 있는 package.json을 찾는다.
    /// https://nodejs.org/api/packages.html#subpath-imports
    fn resolveSubpathImports(self: *Resolver, source_dir: []const u8, specifier: []const u8) ResolveError!ResolveResult {
        var current_dir = source_dir;
        while (true) {
            if (pkg_json.parseTracked(self.filesystem, self.allocator, self.io, current_dir, self.inputs)) |*parsed_result| {
                var parsed = parsed_result.*;
                defer parsed.deinit();

                if (parsed.pkg.imports) |imports| {
                    if (pkg_json.resolveImports(self.allocator, imports, specifier, self.conditions)) |imports_result| {
                        // (#3981) 매칭된 imports 조건 target 이 null → 차단(not-found).
                        if (imports_result.blocked) return error.ModuleNotFound;
                        defer if (imports_result.allocated) self.allocator.free(imports_result.path);

                        // imports 결과는 패키지 디렉토리 기준 상대 경로
                        const abs_path = std.fs.path.resolve(self.allocator, &.{ current_dir, imports_result.path }) catch
                            return error.OutOfMemory;
                        defer self.allocator.free(abs_path);

                        if (try self.tryFileOrExtensions(abs_path)) |result| return result;
                        if (try self.tryTsExtensionMapping(abs_path)) |result| return result;
                        if (try self.tryDirectoryIndex(abs_path)) |result| return result;
                        try self.noteMissing(abs_path, .path);
                    }
                }
            } else |_| {}

            // 상위 디렉토리로 이동
            const parent = std.fs.path.dirname(current_dir) orelse break;
            if (std.mem.eql(u8, parent, current_dir)) break;
            current_dir = parent;
        }

        return error.ModuleNotFound;
    }

    fn makeResult(self: *Resolver, path: []const u8) ResolveError!?ResolveResult {
        return self.makeResultIn(path, null);
    }

    fn makeResultIn(self: *Resolver, path: []const u8, folder: ?*const DirEntryCache.Directory) ResolveError!?ResolveResult {
        // preserve_symlinks=true → 기본은 link path 를 module identity 와 1차 resolve
        // 기준으로 그대로 사용한다. 단 RN/pnpm 에서는 같은 실제 패키지가
        // app/node_modules/<pkg> 와 .pnpm/<peer>/node_modules/<pkg> 두 symlink 로
        // 들어오며 native module init 이 중복될 수 있다. Metro 는 이 케이스를 실제
        // .pnpm package path 하나로 보므로, pnpm package symlink 로 확인되는 경우만
        // identity 를 realpath 로 정규화한다. workspace symlink 는 real target 이
        // .pnpm package root 가 아니므로 logical path 를 유지한다.
        // false → bun(.bun/) / pnpm(.pnpm/) 의 symlink 를 realpath 로 해석해 중첩 node_modules
        // 탐색이 올바른 계층에서 동작하게 한다.
        var resolved = blk: {
            var realpath_scope = profile.begin(.resolve_realpath);
            defer realpath_scope.end();
            if (self.preserve_symlinks) {
                if (self.resolve_symlink_siblings and std.mem.indexOf(u8, path, "node_modules") != null) {
                    const real_path = if (self.realpath_cache) |cache|
                        cache.resolveIn(self.io, path, self.dir_cache, folder) catch return error.OutOfMemory
                    else
                        self.filesystem.realpath(self.io, self.allocator, path) catch
                            self.allocator.dupe(u8, path) catch return error.OutOfMemory;

                    if (shouldCanonicalizePnpmPackageSymlink(path, real_path)) {
                        break :blk real_path;
                    }
                    self.allocator.free(real_path);
                }
                break :blk self.allocator.dupe(u8, path) catch return error.OutOfMemory;
            }
            if (self.realpath_cache) |cache| {
                break :blk cache.resolveIn(self.io, path, self.dir_cache, folder) catch
                    self.allocator.dupe(u8, path) catch return error.OutOfMemory;
            }
            break :blk self.filesystem.realpath(self.io, self.allocator, path) catch
                self.allocator.dupe(u8, path) catch return error.OutOfMemory;
        };
        errdefer self.allocator.free(resolved);
        if (try self.preparedModule(resolved)) |name| {
            self.allocator.free(resolved);
            resolved = name;
        }
        const resolve_dir = if (self.preserve_symlinks and
            self.resolve_symlink_siblings and
            shouldUseRealResolveDirForLogicalPath(path))
            try self.realResolveDirForLogicalPath(path, resolved)
        else
            null;
        errdefer if (resolve_dir) |dir| self.allocator.free(dir);
        const ext = std.fs.path.extension(resolved);
        return .{
            .path = resolved,
            .module_type = ModuleType.fromExtension(ext),
            .resolve_dir = resolve_dir,
        };
    }

    fn shouldUseRealResolveDirForLogicalPath(path: []const u8) bool {
        return std.mem.indexOf(u8, path, ".pnpm/node_modules/") != null or
            std.mem.indexOf(u8, path, ".pnpm\\node_modules\\") != null;
    }

    fn realResolveDirForLogicalPath(self: *Resolver, path: []const u8, logical_path: []const u8) ResolveError!?[]const u8 {
        const real_path = blk: {
            var realpath_scope = profile.begin(.resolve_realpath);
            defer realpath_scope.end();
            if (self.realpath_cache) |cache| {
                break :blk cache.resolve(self.io, path, self.dir_cache) catch return error.OutOfMemory;
            }
            break :blk self.filesystem.realpath(self.io, self.allocator, path) catch
                self.allocator.dupe(u8, path) catch return error.OutOfMemory;
        };
        defer self.allocator.free(real_path);

        if (std.mem.eql(u8, real_path, logical_path)) return null;
        const real_dir = std.fs.path.dirname(real_path) orelse return null;
        const logical_dir = std.fs.path.dirname(logical_path) orelse return null;
        if (std.mem.eql(u8, real_dir, logical_dir)) return null;
        return self.allocator.dupe(u8, real_dir) catch return error.OutOfMemory;
    }

    fn fileExists(self: *const Resolver, path: []const u8) bool {
        var dir = DirEntryCache.Directory.parentOf(path);
        return self.fileExistsIn(&dir, std.fs.path.basename(path));
    }

    /// `dir_path` 안에 `file_name` 이 있는지. 후보 확장자 탐색 등에서 full path 를 매번
    /// alloc 했다가 `fileExists` 가 다시 dirname/basename 으로 쪼개던 낭비를 피한다 — caller 가
    /// dir + name 을 직접 넘긴다. (DirEntryCache 자체가 dir 단위 readdir 캐시라 이게 자연스럽다.)
    fn fileExistsIn(self: *const Resolver, dir: *DirEntryCache.Directory, file_name: []const u8) bool {
        const dir_path = dir.path;
        var scope = profile.begin(.resolve_file_exists);
        defer scope.end();
        if (file_name.len == 0) return false;
        var audit = self.trace.auditScope(.resolve_audit);
        const result: bool = if (self.dir_cache) |cache|
            cache.hasIn(self.io, dir, .file, file_name)
        else blk: {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const joined = std.fmt.bufPrint(&buf, "{s}{c}{s}", .{ dir_path, std.fs.path.sep, file_name }) catch break :blk false;
            const stat = self.filesystem.statFile(self.io, joined) catch break :blk false;
            break :blk stat.kind == .file;
        };
        if (!result and self.dir_cache == null) if (self.absent) |cache| cache.keepAbsentIn(self.io, dir, .file, file_name);
        // `look.css` can also be what the host has made of `look.scss`.
        const found = result or (std.mem.endsWith(u8, file_name, ".css") and self.isCompiled(dir_path, file_name));
        if (audit.on) self.trace.print(.resolve_audit, "exists cache={d} hit={d} dir_len={d} name_len={d} ns={d}\n", .{ @intFromBool(self.dir_cache != null), @intFromBool(result), dir_path.len, file_name.len, audit.elapsedNs() });
        return found;
    }

    fn isCompiled(self: *const Resolver, dir_path: []const u8, file_name: []const u8) bool {
        if (self.prepared_styles.base.len == 0) return false;
        const path = std.fs.path.join(self.allocator, &.{ dir_path, file_name }) catch return false;
        defer self.allocator.free(path);
        return self.isPrepared(path) catch false;
    }

    fn dirExistsIn(self: *const Resolver, dir: *DirEntryCache.Directory, name: []const u8, path: []const u8) bool {
        if (self.dir_cache) |cache| return name.len > 0 and cache.hasIn(self.io, dir, .dir, name);
        return self.dirExists(path);
    }

    fn dirExists(self: *const Resolver, path: []const u8) bool {
        if (self.dir_cache) |cache| {
            return @constCast(cache).dirExists(self.io, path);
        }
        const stat = self.filesystem.statFile(self.io, path) catch null;
        if (stat) |entry| if (entry.is_dir) return true;
        if (self.absent) |cache| cache.keepAbsent(self.io, std.fs.path.dirname(path) orelse ".", .dir, std.fs.path.basename(path));
        return false;
    }
};

/// 경로가 `node_modules` **세그먼트** 아래인지 (#4607).
///
/// tsconfig `paths` 의 적용 범위를 정하는 데 쓴다. 판정 대상은 importer 의 디렉토리다.
///
/// ⚠️ **이건 순수 함수다 — 부여가 아니라 판정.** 이전 시도는 모듈마다 "program 소속" 을
/// 부여하려 했는데, 그러면 ①모듈이 그래프에 들어오는 모든 입구(진입점·`--inject`·
/// `--run-before-main`·폴리필·플러그인·`emitFile`)마다 부여해야 하고 ②그래프는 모듈당 값을
/// 하나만 들 수 있는데 여러 경로로 도달 가능한 모듈이 있으며 ③그래서 discovery 순서와
/// cold/warm 에 따라 값이 갈렸다. 순수 함수는 이 셋을 전부 비껴간다.
///
/// ⚠️ **여기서 realpath 를 부르지 않는다.** `preserve_symlinks=false`(기본)에서 `makeResult`
/// 가 이미 결과를 canonical 로 만들어 두므로 이 경로는 정규화돼 있다. 시도1 이 무너진 건
/// 규칙이 아니라 그 주변에 쌓은 realpath 캐시·실패 래치·fail-open·캐시 주입 기계였다.
/// 여기엔 syscall 도 캐시도 실패 모드도 없다.
///
/// 세그먼트 단위로 본다 — `my-node_modules-thing/` 같은 이름에 걸리면 안 된다.
const isUnderNodeModules = @import("../../../util/package_path.zig").isUnderNodeModules;

/// 테스트 전용 노출 — 세그먼트 판정은 부분 문자열 오탐이 실제 위험이라 직접 단언한다.
pub fn isUnderNodeModulesForTest(path: []const u8) bool {
    return isUnderNodeModules(path);
}

/// specifier가 상대 경로(`./`, `../`) 또는 절대 경로인지 판별.
pub fn isRelativeOrAbsolute(specifier: []const u8) bool {
    if (specifier.len == 0) return false;
    if (isAbsoluteSpecifier(specifier)) return true;
    // relative 판정은 `Resolver.isRelativePath` 와 **같은 술어**여야 한다.
    // 두 술어가 어긋나면 그 사이에 낀 지정자(예: Windows 표기 `.\x`)가 ts_paths 도 못 타고
    // source_dir 결합도 못 받아 **bare 패키지 이름으로 취급**돼 엉뚱하게 해석된다.
    return Resolver.isRelativePath(specifier);
}

/// 절대 경로 지정자인지. POSIX `/…` 에 더해 **Windows 드라이브 경로**(`C:\…`, `C:/…`) 와
/// UNC(`\\server\share`) 도 포함한다.
///
/// `/` 만 보면 `--alias`/`--fallback` 의 target 으로 넘어온 `C:\proj\shim.js` 가 bare 패키지
/// 이름으로 분류돼 `node_modules\C:\…` 를 뒤진다 — 문서가 "절대 경로를 쓰라" 고 권장하는
/// 바로 그 입력이 Windows 에서만 실패한다.
pub fn isAbsoluteSpecifier(specifier: []const u8) bool {
    if (specifier.len == 0) return false;
    if (specifier[0] == '/') return true;
    // ⚠️ **타겟 OS 기준**이어야 한다. `isAbsoluteWindows` 를 무조건 쓰면 POSIX 빌드에서도
    // `\assets\logo.png` 같은 Windows 표기가 절대 경로로 분류돼, URL 상대 참조로 처리되던
    // CSS/worker 지정자가 드라이브 루트 기준으로 해석되며 자산이 방출되지 않는다.
    return std.fs.path.isAbsolute(specifier);
}

test isAbsoluteSpecifier {
    // POSIX 절대는 어디서나 절대.
    for ([_][]const u8{ "/x", "/" }) |sp| try std.testing.expect(isAbsoluteSpecifier(sp));
    // 구분자가 없거나 스킴이면 절대가 아니다 (패키지 이름일 수 있다).
    // ⚠️ URL 형태(`https://…`)가 드라이브로 오인되지 않는지 고정한다.
    for ([_][]const u8{ "", "x", "./x", "C:", "C:x", "@scope/pkg", "node:fs", "https://cdn/x.js", "data:text/js," }) |sp| {
        try std.testing.expect(!isAbsoluteSpecifier(sp));
    }
    // Windows 표기는 **Windows 타겟에서만** 절대다. POSIX 빌드에서 절대로 보면
    // `\assets\logo.png` 같은 CSS/worker 지정자가 URL 상대 처리를 잃는다.
    const win = @import("builtin").os.tag == .windows;
    for ([_][]const u8{ "C:\\proj\\shim.js", "c:/proj/shim.js", "\\\\srv\\share\\a", "\\proj\\x" }) |sp| {
        try std.testing.expectEqual(win, isAbsoluteSpecifier(sp));
    }
}

/// bare specifier를 패키지 이름과 서브패스로 분리한다.
/// "react" → ("react", ".")
/// "react/jsx-runtime" → ("react", "./jsx-runtime")
/// "@mui/material" → ("@mui/material", ".")
/// "@mui/material/Button" → ("@mui/material", "./Button")
const BareSpecifierSplit = struct {
    pkg_name: []const u8,
    subpath: []const u8,
};

pub fn splitBareSpecifier(specifier: []const u8) BareSpecifierSplit {
    if (specifier.len == 0) return .{ .pkg_name = specifier, .subpath = "." };

    // scoped package: @scope/name/subpath
    if (specifier[0] == '@') {
        if (std.mem.indexOfScalar(u8, specifier, '/')) |first_slash| {
            // 두 번째 / 를 찾으면 그 뒤가 서브패스
            if (std.mem.indexOfScalarPos(u8, specifier, first_slash + 1, '/')) |second_slash| {
                if (second_slash == specifier.len - 1) {
                    return .{
                        .pkg_name = specifier[0..second_slash],
                        .subpath = ".",
                    };
                }
                return .{
                    .pkg_name = specifier[0..second_slash],
                    .subpath = specifier[second_slash..],
                };
            }
        }
        return .{ .pkg_name = specifier, .subpath = "." };
    }

    // 일반 패키지: name/subpath
    if (std.mem.indexOfScalar(u8, specifier, '/')) |slash| {
        if (slash == specifier.len - 1) {
            return .{
                .pkg_name = specifier[0..slash],
                .subpath = ".",
            };
        }
        return .{
            .pkg_name = specifier[0..slash],
            .subpath = specifier[slash..],
        };
    }

    return .{ .pkg_name = specifier, .subpath = "." };
}

test "realpath directory slots keep canonical answers across collisions and map growth" {
    const t = std.testing;
    var cache = RealpathCache.init(t.allocator, @import("../../tests/test_helpers.zig").filesystem);
    defer cache.deinit();

    const key = StringKey.init("logical");
    const shard = &cache.shards[key.index(RealpathCache.num_shards)];
    const slot = shard.slot(key);
    var storage: [64]u8 = undefined;
    const first = blk: {
        shard.mutex.lock();
        defer shard.mutex.unlock();
        const canonical = try t.allocator.dupe(u8, "physical");
        errdefer t.allocator.free(canonical);
        const borrowed = try std.fmt.bufPrint(&storage, "{s}", .{key.bytes});
        break :blk try shard.insertLocked(t.allocator, .init(borrowed), canonical);
    };
    const old_capacity = shard.cache.capacity();
    try t.expect(slot.load(.acquire).? == first);

    var collisions: usize = 0;
    for (0..20000) |i| {
        const other = StringKey.init(try std.fmt.bufPrint(&storage, "sibling-{d}", .{i}));
        if (other.index(RealpathCache.num_shards) != key.index(RealpathCache.num_shards) or shard.slot(other) != slot) continue;
        try t.expect(shard.find(other) == null);
        const inserted = blk: {
            shard.mutex.lock();
            defer shard.mutex.unlock();
            const owned = try t.allocator.dupe(u8, other.bytes);
            errdefer t.allocator.free(owned);
            break :blk try shard.insertLocked(t.allocator, other, owned);
        };
        try t.expect(slot.load(.acquire).? == inserted);
        try t.expect(shard.find(other).? == inserted);
        collisions += 1;
        if (collisions == 48) break;
    }
    try t.expectEqual(48, collisions);
    try t.expect(shard.cache.capacity() > old_capacity);
    // A reader may still hold the original pointer after a slot replacement.
    try t.expectEqualStrings("logical", first.key);
    try t.expectEqualStrings("physical", first.canonical.?);
    const found = try cache.resolve(t.io, "logical" ++ std.fs.path.sep_str ++ "file.js", null);
    defer t.allocator.free(found);
    try t.expectEqualStrings("physical" ++ std.fs.path.sep_str ++ "file.js", found);
    try t.expect(slot.load(.acquire).? == first);
}

test "realpath directory reuse preserves native join semantics and output ownership" {
    const t = std.testing;
    const sep = std.fs.path.sep_str;
    for ([_][]const u8{
        "src" ++ sep ++ "app.ts",
        "src" ++ sep ++ sep ++ "app.ts",
        "src" ++ sep ++ "app.ts" ++ sep,
        sep ++ "main.ts",
        "src/child/app.ts",
    }) |path| {
        const dir = std.fs.path.dirname(path).?;
        const name = std.fs.path.basename(path);
        const expected = try std.fs.path.join(t.allocator, &.{ dir, name });
        defer t.allocator.free(expected);
        const same = RealpathCache.Shard.Directory{ .key = dir, .canonical = null };
        const actual = try same.join(t.allocator, path, name);
        defer t.allocator.free(actual);
        try t.expect(actual.ptr != path.ptr);
        try t.expectEqualStrings(expected, actual);
    }
}

test "realpath directory slots publish only successful inserts and own their bytes after a failed join" {
    const Check = struct {
        fn run(a: std.mem.Allocator, name: []const u8) !void {
            var cache = RealpathCache.init(a, @import("../../tests/test_helpers.zig").filesystem);
            defer cache.deinit();
            const key = StringKey.init("src");
            const shard = &cache.shards[key.index(RealpathCache.num_shards)];
            const entry = blk: {
                shard.mutex.lock();
                defer shard.mutex.unlock();
                const canonical = try a.dupe(u8, name);
                errdefer a.free(canonical);
                break :blk shard.insertLocked(a, key, canonical) catch |err| {
                    try std.testing.expect(shard.slot(key).load(.acquire) == null);
                    return err;
                };
            };
            const owned = entry.join(a, "src" ++ std.fs.path.sep_str ++ "file", "file") catch |err| {
                try std.testing.expect(shard.find(key).? == entry);
                try std.testing.expectEqualStrings(name, entry.canonical orelse entry.key);
                return err;
            };
            defer a.free(owned);
        }
    };
    for ([_][]const u8{ "src", "canonical" }) |name|
        try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{name});
}

test "directory listing slots preserve borrowed probes, collisions and watch refreshes" {
    const t = std.testing;
    const a = t.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "base/first.ts", "");
    const base = try helpers.absPath(&tmp, "base");
    defer a.free(base);
    var cache = DirEntryCache.init(a, helpers.filesystem);
    defer cache.deinit();
    cache.keeps_absent = true;

    const query = StringKey.init(base);
    const index = query.index(cache.recent.len);
    const probe = try a.dupe(u8, base);
    defer a.free(probe);
    try t.expect(cache.hasFile(t.io, probe, "first.ts"));
    @memset(probe, '?');
    try t.expectEqualStrings(base, cache.recent[index].load(.acquire).?.key.bytes);
    try t.expect(cache.lookup(.{ .bytes = "unrelated", .hash_value = query.hash_value }) == null);

    // Exercise real slot eviction and continuing to resolve both directories.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const other = blk: {
        for (0..10000) |i| {
            const path = try std.fmt.bufPrint(&buf, "{s}{c}other{d}", .{ std.fs.path.dirname(base).?, std.fs.path.sep, i });
            if (StringKey.init(path).index(cache.recent.len) == index) break :blk path;
        }
        return error.NoCollision;
    };
    const file = try std.fs.path.join(a, &.{ std.fs.path.basename(other), "second.ts" });
    defer a.free(file);
    try helpers.writeFile(tmp.dir, file, "");
    try t.expect(cache.hasFile(t.io, other, "second.ts"));
    try t.expect(!cache.hasFile(t.io, other, "first.ts"));
    try t.expect(cache.hasFile(t.io, base, "first.ts"));
    try t.expect(!cache.hasFile(t.io, base, "later.ts"));

    try helpers.writeFile(tmp.dir, "base/later.ts", "");
    try t.expect(!cache.hasFile(t.io, base, "later.ts"));
    var list: std.ArrayList([]const u8) = .empty;
    defer {
        for (list.items) |path| a.free(path);
        list.deinit(a);
    }
    try cache.reread(t.io, base, a, &list);
    try t.expectEqual(1, list.items.len);
    try t.expectEqualStrings("later.ts", std.fs.path.basename(list.items[0]));
    try t.expect(cache.hasFile(t.io, base, "later.ts"));
    try t.expect(cache.hasFile(t.io, other, "second.ts"));
}

test "extension candidates keep missing names and allocate only the short result path" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const filesystem = @import("../../tests/test_helpers.zig").filesystem;
    var cache = DirEntryCache.init(allocator, filesystem);
    defer cache.deinit();
    cache.keeps_absent = true;

    const sep = std.fs.path.sep_str;
    const component = @as([128]u8, @splat('d')) ++ sep;
    const long = component ++ component ++ component ++ component ++ "project";
    inline for (.{ "project", long }) |dir| {
        const entries = try allocator.create(DirEntryCache.EntrySet);
        entries.* = .{ .key = .init(dir) };
        try cache.cache.put(allocator, try allocator.dupe(u8, dir), entries);
        try entries.dirs.put(allocator, try allocator.dupe(u8, "item"), {});
        try entries.files.put(allocator, try allocator.dupe(u8, "item.tsx"), {});

        var counting = testing.FailingAllocator.init(allocator, .{});
        var resolver = Resolver.init(counting.allocator(), filesystem);
        resolver.io = testing.io;
        resolver.dir_cache = &cache;
        resolver.preserve_symlinks = true;
        resolver.custom_extensions = &.{ ".js", ".ts", ".tsx", ".json" };
        const result = (try resolver.tryResolvePathLike(dir ++ sep ++ "item")).?;
        defer resolver.allocator.free(result.path);
        try testing.expectEqualStrings(dir ++ sep ++ "item.tsx", result.path);
        try testing.expectEqual(ModuleType.tsx, result.module_type);
        for ([_][]const u8{ "item", "item.js", "item.ts" }) |name| {
            try testing.expect(entries.absent.contains(DirEntryCache.EntrySet.hash(.file, name)));
        }
        try testing.expectEqual(3, entries.absent.count());
        if (dir.len == "project".len) try testing.expectEqual(1, counting.allocations);

        const joined = (try resolver.tryJoinedPath(dir, "./folder/../item")).?;
        defer resolver.allocator.free(joined.path);
        try testing.expectEqualStrings(result.path, joined.path);
        if (dir.len == "project".len) try testing.expectEqual(2, counting.allocations);
    }
}

test "extension candidates remember a missing folder and watch its parent" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var cache = DirEntryCache.init(allocator, @import("../../tests/test_helpers.zig").filesystem);
    defer cache.deinit();
    cache.keeps_absent = true;
    const parent = try allocator.create(DirEntryCache.EntrySet);
    parent.* = .{ .key = .init("project") };
    try cache.cache.put(allocator, try allocator.dupe(u8, "project"), parent);
    var dir = DirEntryCache.Directory{ .path = "project" ++ std.fs.path.sep_str ++ "new" };
    try cache.cache.put(allocator, try allocator.dupe(u8, dir.path), null);

    try testing.expect(!cache.hasIn(testing.io, &dir, .file, "item.ts"));
    try testing.expect(dir.listing != null and dir.listing.? == null);
    try testing.expect(!cache.hasIn(testing.io, &dir, .file, "item.js"));
    try testing.expectEqual(1, parent.absent.count());
    try testing.expect(parent.absent.contains(DirEntryCache.EntrySet.hash(.dir, "new")));
}

test "node_modules probes retain every missing scoped path after reusing short and long buffers" {
    const t = std.testing;
    const a = t.allocator;
    const filesystem = @import("../../tests/test_helpers.zig").filesystem;
    const sep = std.fs.path.sep_str;
    const component = @as([128]u8, @splat('d')) ++ sep;
    const long = component ++ component ++ component ++ component ++ "src";
    inline for (.{ "app" ++ sep ++ "src", long }) |source| {
        var dirs = DirEntryCache.init(a, filesystem);
        defer dirs.deinit();
        var manifests = pkg_json.PackageJsonCache.init(a, filesystem);
        defer manifests.deinit();
        var missing = InputSet{ .allocator = a };
        defer missing.deinit();

        // Preload misses so the test measures only candidate construction,
        // independent of host path limits and the working directory.
        var parent: []const u8 = source;
        while (true) {
            try manifests.cache.put(a, try a.dupe(u8, parent), .file_not_found);
            const scope = try std.fs.path.resolve(a, &.{ parent, "node_modules", "@scope" });
            try dirs.cache.put(a, scope, null);
            parent = std.fs.path.dirname(parent) orelse break;
        }

        var counting = t.FailingAllocator.init(a, .{});
        var resolver = Resolver.init(counting.allocator(), filesystem);
        resolver.io = t.io;
        resolver.dir_cache = &dirs;
        resolver.pkg_json_cache = &manifests;
        resolver.missing = &missing;
        try t.expectError(error.ModuleNotFound, resolver.resolveNodeModules(source, "@scope/pkg/feature"));
        try t.expectEqual(@as(usize, @intFromBool(source.len > 512)), counting.allocations);
        try t.expectEqual(dirs.cache.count(), (try missing.ordered()).len);
        parent = source;
        while (true) {
            const expected = try std.fs.path.resolve(a, &.{ parent, "node_modules", "@scope/pkg" });
            defer a.free(expected);
            try t.expect(missing.contains(expected));
            parent = std.fs.path.dirname(parent) orelse break;
        }
    }
}

test "node_modules skips only consecutive missing directories in the same scope" {
    if (std.fs.path.sep != '/') return error.SkipZigTest;
    const t = std.testing;
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "src/a/b/entry.js", "");
    try helpers.writeFile(tmp.dir, "src/node_modules/@one/near/index.js", "");
    try helpers.writeFile(tmp.dir, "src/a/node_modules/@two/other/index.js", "");
    try helpers.writeFile(tmp.dir, "src/a/node_modules/plain/index.js", "");
    try helpers.writeFile(tmp.dir, "node_modules/@one/far/index.js", "");
    const dir = try helpers.absPath(&tmp, "src/a/b");
    defer t.allocator.free(dir);
    const local = try helpers.absPath(&tmp, "src");
    defer t.allocator.free(local);
    var dirs = DirEntryCache.init(t.allocator, helpers.filesystem);
    defer dirs.deinit();
    var resolver = Resolver.init(t.allocator, helpers.filesystem);
    resolver.dir_cache = &dirs;
    resolver.preserve_symlinks = true;

    const far = try resolver.resolve(t.io, dir, "@one/far");
    defer t.allocator.free(far.path);
    try t.expect(std.mem.endsWith(u8, far.path, "/node_modules/@one/far/index.js"));
    const first = try std.fs.path.join(t.allocator, &.{ dir, "node_modules/@one" });
    defer t.allocator.free(first);
    const miss = dirs.lookup(.init(first)).?.?;
    try t.expectEqual(local.len, miss.next_search.load(.monotonic));
    try t.expect(dirs.getOrLoad(t.io, first) == null);

    for ([_][]const u8{ "@one/near", "@two/other", "plain" }, [_][]const u8{
        "src/node_modules/@one/near/index.js", "src/a/node_modules/@two/other/index.js", "src/a/node_modules/plain/index.js",
    }) |name, suffix| {
        const found = try resolver.resolve(t.io, dir, name);
        defer t.allocator.free(found.path);
        try t.expect(std.mem.endsWith(u8, found.path, suffix));
    }

    resolver.disable_hierarchical_lookup = true;
    try t.expectError(error.ModuleNotFound, resolver.resolve(t.io, dir, "@one/near"));
    resolver.disable_hierarchical_lookup = false;
    var missing = InputSet{ .allocator = t.allocator };
    defer missing.deinit();
    resolver.missing = &missing;
    try t.expectError(error.ModuleNotFound, resolver.resolve(t.io, dir, "@one/missing"));
    const between = try std.fs.path.join(t.allocator, &.{ local, "a/node_modules/@one/missing" });
    defer t.allocator.free(between);
    try t.expect(missing.contains(between));
}

test "node_modules probes follow the filesystem's case and symlink rules" {
    if (std.fs.path.sep != '/') return error.SkipZigTest;
    const t = std.testing;
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "app/src/deep/entry.js", "");
    try helpers.writeFile(tmp.dir, "installed/pkg/index.js", "");
    try helpers.writeFile(tmp.dir, "node_modules/pkg/index.js", "");
    tmp.dir.symLink(t.io, "../installed", "app/Node_Modules", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    const dir = try helpers.absPath(&tmp, "app/src/deep");
    defer t.allocator.free(dir);
    const expected: []const u8 = if (tmp.dir.access(t.io, "app/node_modules/pkg", .{})) |_| "/installed/pkg/index.js" else |_| "/node_modules/pkg/index.js";
    var dirs = DirEntryCache.init(t.allocator, helpers.filesystem);
    defer dirs.deinit();
    var resolver = Resolver.init(t.allocator, helpers.filesystem);
    resolver.dir_cache = &dirs;
    for (0..2) |_| {
        const result = try resolver.resolve(t.io, dir, "pkg");
        defer t.allocator.free(result.path);
        try t.expect(std.mem.endsWith(u8, result.path, expected));
    }
}

test "node_modules probes preserve import extension priority and exact require targets" {
    const t = std.testing;
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "src/nested/app.js", "");
    try helpers.writeFile(tmp.dir, "node_modules/@scope/pkg/package.json",
        \\{"exports":{"import":"./esm","require":"./common.cjs"}}
    );
    for ([_][]const u8{ "esm.ts", "esm.js", "common.cjs", "common.cjs.ts" }) |name| {
        const path = try std.fs.path.join(t.allocator, &.{ "node_modules/@scope/pkg", name });
        defer t.allocator.free(path);
        try helpers.writeFile(tmp.dir, path, "");
    }
    const dir = try helpers.absPath(&tmp, "src/nested");
    defer t.allocator.free(dir);
    var dirs = DirEntryCache.init(t.allocator, helpers.filesystem);
    defer dirs.deinit();
    var paths = RealpathCache.init(t.allocator, helpers.filesystem);
    defer paths.deinit();
    var resolver = Resolver.init(t.allocator, helpers.filesystem);
    resolver.dir_cache = &dirs;
    resolver.realpath_cache = &paths;
    const esm = try resolver.resolve(t.io, dir, "@scope/pkg");
    defer t.allocator.free(esm.path);
    resolver.conditions = &.{ "require", "default" };
    const cjs = try resolver.resolve(t.io, dir, "@scope/pkg");
    defer t.allocator.free(cjs.path);
    try t.expectEqualStrings("esm.ts", std.fs.path.basename(esm.path));
    try t.expectEqualStrings("common.cjs", std.fs.path.basename(cjs.path));
}

test "real paths of folders in a known parent are the ones the system reports" {
    const t = std.testing;
    const a = t.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "real/app/one/a.ts", "");
    try helpers.writeFile(tmp.dir, "real/app/two/b.ts", "");
    try helpers.writeFile(tmp.dir, "real/app/main.ts", "");
    try helpers.writeFile(tmp.dir, "real/lib/c.ts", "");
    tmp.dir.symLink(t.io, "real", "link", .{ .is_directory = true }) catch return error.SkipZigTest;
    try tmp.dir.symLink(t.io, "../lib", "real/app/lib", .{ .is_directory = true });
    const root = try helpers.absPath(&tmp, ".");
    defer a.free(root);

    // The parent comes first, as for a file that imports from the folders beside it.
    const names = [_][]const u8{ "link/app/main.ts", "link/app/one/a.ts", "link/app/two/b.ts", "link/app/lib/c.ts", "real/app/main.ts", "real/app/one/a.ts" };
    const derived = [_]bool{ false, true, true, false, false, true };
    var dirs = DirEntryCache.init(a, helpers.filesystem);
    defer dirs.deinit();
    var cache = RealpathCache.init(a, helpers.filesystem);
    defer cache.deinit();
    for (names, derived) |name, expected| {
        const path = try std.fs.path.join(a, &.{ root, name });
        defer a.free(path);
        const own = try cache.inKnownParent(std.fs.path.dirname(path).?, &dirs);
        defer if (own) |text| a.free(text);
        try t.expectEqual(expected, own != null);
        const actual = try cache.resolve(t.io, path, &dirs);
        defer a.free(actual);
        const real = try helpers.filesystem.realpath(t.io, a, path);
        defer a.free(real);
        try t.expectEqualStrings(real, actual);
    }
}
