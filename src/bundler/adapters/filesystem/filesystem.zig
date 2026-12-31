//! Bundler input filesystem. CLI and N-API use RealFS, WASM uses the
//! host's VirtualFS. Module resolution and auxiliary inputs share the
//! same implementation, error vocabulary and allocation rules.

const std = @import("std");
const builtin = @import("builtin");
const profile = @import("../../../profile.zig");
const Trace = @import("../../ports/runtime.zig").Trace;

const is_wasm_build = builtin.target.cpu.arch == .wasm32;

const port = @import("../../ports/filesystem.zig");
pub const Namespace = port.Namespace;
pub const LoadedModule = port.LoadedModule;
pub const LoadedModuleWithStat = port.LoadedModuleWithStat;
pub const DirEntry = port.DirEntry;
pub const EntryKind = port.EntryKind;
pub const FileStat = port.FileStat;
pub const FsError = port.FsError;
pub const FileSystem = port.FileSystem;
pub const ReadFileCache = port.ReadFileCache;
pub const Implementation = if (is_wasm_build) VirtualFS else RealFS;
const default_backend = Implementation.init();
pub const system = FileSystem.init(&default_backend);

/// Convenience for CLI path normalization before a build exists.
pub fn realpath(io: std.Io, alloc: std.mem.Allocator, path: []const u8) FsError![]const u8 {
    return system.realpath(io, alloc, path);
}

// Parallel openat calls contend in the macOS kernel. Three simultaneous
// opens with direct handoff kept readers busy without making all scan
// workers race for the next permit. Leave other Darwin hosts unchanged.
const max_opening: ?usize = if (builtin.os.tag == .macos) 3 else if (builtin.os.tag.isDarwin()) 4 else null;
const OpenLimit = if (builtin.os.tag == .macos) OpenQueue else std.Io.Semaphore;

// Once the limit is reached, give the next opening directly to the oldest
// waiter. A new arrival cannot take a permit belonging to a waking thread.
const OpenQueue = struct {
    const Waiter = struct {
        next: ?*Waiter = null,
        ready: std.Io.Event = .unset,
    };

    permits: usize,
    mutex: std.Io.Mutex = .init,
    head: ?*Waiter = null,
    tail: ?*Waiter = null,

    fn waitUncancelable(self: *OpenQueue, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        if (self.permits > 0) {
            self.permits -= 1;
            self.mutex.unlock(io);
            return;
        }
        // The wait cannot be canceled, so the queue may borrow this stack
        // slot until post removes it. An early signal is remembered.
        var waiter: Waiter = .{};
        if (self.tail) |last| last.next = &waiter else self.head = &waiter;
        self.tail = &waiter;
        self.mutex.unlock(io);

        waiter.ready.waitUncancelable(io);
        // The event can become visible before set finishes waking us.
        // Wait for post to stop using the event before its storage expires.
        self.mutex.lockUncancelable(io);
        self.mutex.unlock(io);
    }

    fn post(self: *OpenQueue, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.head) |waiter| {
            self.head = waiter.next;
            if (self.head == null) self.tail = null;
            waiter.ready.set(io);
        } else self.permits += 1;
    }
};

// Read regular files directly into the module's final allocation. Growing a
// writer first would reserve extra space in every module's long-lived arena.
fn readSourceBytes(file: std.Io.File, io: std.Io, allocator: std.mem.Allocator, max_bytes: usize, size: ?u64) FsError![]u8 {
    var scope = profile.begin(.graph_discover_pm_setup_read_bytes);
    defer scope.end();
    var reader = std.Io.File.Reader.initSize(file, io, &.{}, size);
    const length = reader.getSize() catch {
        // Unknown sizes and non-seekable files still need a bounded stream.
        return reader.interface.allocRemaining(allocator, .limited(max_bytes)) catch |err| return mapFsError(err);
    };
    if (length > max_bytes) return error.IoError;

    const bytes = try allocator.alloc(u8, @intCast(length));
    errdefer allocator.free(bytes);
    const count = reader.interface.readSliceShort(bytes) catch |err| return mapFsError(err);
    // A concurrent truncate may have removed the tail after stat.
    if (count != bytes.len) return allocator.realloc(bytes, count);
    return bytes;
}

// Darwin promises that the same file with the same non-zero write
// generation has identical bytes. A writable mapping can make it zero.
// Request the returned mask too, since individual volumes can omit fields.
const DarwinRevision = struct {
    const user_access = 0x200000; // ATTR_CMN_USERACCESS
    const access_mask = 0x20000; // ATTR_CMN_ACCESSMASK
    const Request = extern struct {
        count: u16 = 5,
        reserved: u16 = 0,
        // In the order returned by getattrlist (sys/attr.h).
        common: u32 = 0x80000000 | // ATTR_CMN_RETURNED_ATTRS
            0x2 | 0x4 | 0x8 | // DEVID, FSID, OBJTYPE
            0x200 | 0x400 | 0x800 | // CRTIME, MODTIME, CHGTIME
            0x80000 | user_access | 0x2000000, // GEN_COUNT, USERACCESS, FILEID
        volume: u32 = 0,
        directory: u32 = 0,
        file: u32 = 0x200, // ATTR_FILE_DATALENGTH
        fork: u32 = 0,
    };
    const Attributes = extern struct {
        length: u32,
        common: u32,
        volume: u32,
        directory: u32,
        file: u32,
        fork: u32,
        device: u32,
        fsid: [2]u32,
        kind: u32,
        birth: [2]i64,
        modified: [2]i64,
        changed: [2]i64,
        generation: u32,
        access: u32,
        inode: u64,
        size: u64,

        fn complete(v: *const Attributes, request: Request) bool {
            return v.length == @sizeOf(Attributes) and v.common == request.common and v.file == request.file and
                v.volume == 0 and v.directory == 0 and v.fork == 0 and v.kind == 1 and
                v.inode != 0;
        }

        fn usable(v: *const Attributes) bool {
            return v.complete(.{}) and v.generation != 0 and v.access & 4 != 0;
        }

        fn version(v: *const Attributes) port.SourceVersion {
            const start = @offsetOf(Attributes, "device");
            // Permission is checked for this read, never inherited from a
            // previous cache entry. Other access bits are not file identity.
            var normalized = v.*;
            normalized.access = 0;
            return std.mem.asBytes(&normalized)[start..].*;
        }
    };
    const extended = 0x20; // FSOPT_ATTR_CMN_EXTENDED
    extern "c" fn getattrlistat(c_int, [*:0]const u8, *const Request, *Attributes, usize, c_ulong) c_int;
    extern "c" fn fgetattrlist(c_int, *const Request, *Attributes, usize, c_uint) c_int;

    const name_attr = 0x1; // ATTR_CMN_NAME
    const pack_invalid = 0x8; // FSOPT_PACK_INVAL_ATTRS
    const mask_request = Request{ .common = ((Request{}).common & ~@as(u32, user_access)) | access_mask };
    extern "c" fn getattrlistbulk(c_int, *const Request, [*]u8, usize, u64) c_int;

    fn lookup(dir: std.Io.Dir, path: []const u8) ?Attributes {
        return lookupAt(dir, path, true);
    }

    fn lookupAt(dir: std.Io.Dir, path: []const u8, comptime with_access: bool) ?Attributes {
        if (builtin.os.tag != .macos) return null;
        var storage: [std.fs.max_path_bytes]u8 = undefined;
        if (path.len >= storage.len or std.mem.indexOfScalar(u8, path, 0) != null) return null;
        @memcpy(storage[0..path.len], path);
        storage[path.len] = 0;
        const request = if (with_access) Request{} else mask_request;
        var v: Attributes = undefined;
        if (getattrlistat(dir.handle, storage[0..path.len :0], &request, &v, @sizeOf(Attributes), extended) != 0) return null;
        if (!with_access) return maskedVersion(v);
        return if (v.usable()) v else null;
    }

    // ACCESSMASK precedes GEN_COUNT in the returned list, while USERACCESS
    // follows it. Only normalize the pair after checking the returned mask.
    // This form describes identity alone. It cannot grant read permission.
    fn maskedVersion(raw: Attributes) ?Attributes {
        if (!raw.complete(mask_request)) return null;
        var v = raw;
        v.generation = v.access;
        v.access = 0;
        return if (v.generation != 0) v else null;
    }

    fn opened(file: std.Io.File) ?Attributes {
        if (builtin.os.tag != .macos) return null;
        var v: Attributes = undefined;
        if (fgetattrlist(file.handle, &mask_request, &v, @sizeOf(Attributes), extended) != 0) return null;
        return maskedVersion(v);
    }

    // The directory cursor is shared, but its results never are. A fresh
    // call asks for USERACCESS and the write generation together. Only the
    // requested name may be used, even when siblings were returned with it.
    const Cursor = struct {
        mutex: std.Io.Mutex = .init,
        skip_fd: c_int = -1,

        fn read(self: *Cursor, io: std.Io, dir: std.Io.Dir, buf: []u8) ?usize {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.skip_fd == dir.handle) return null;
            if (std.c.lseek(dir.handle, 0, std.c.SEEK.SET) != 0) return null;
            const request = Request{ .common = (Request{}).common | name_attr };
            const count = getattrlistbulk(dir.handle, &request, buf.ptr, buf.len, extended | pack_invalid);
            // Avoid repeatedly scanning the first page of a large directory.
            // A collision can only cause another probe. No identity or access
            // information is associated with the descriptor number.
            if (count <= 0 or count >= 24) self.skip_fd = dir.handle;
            return if (count > 0) @intCast(count) else null;
        }
    };

    fn findEntry(buf: []const u8, count: usize, name: []const u8) ?Attributes {
        // ATTR_CMN_NAME adds an attrreference_t just after the returned masks.
        // Its signed displacement is relative to the reference itself. Names
        // must follow the fixed fields, so negative offsets are rejected too.
        const prefix = @offsetOf(Attributes, "device");
        const fixed = @sizeOf(Attributes) + 8;
        var rest = buf;
        for (0..count) |_| {
            if (rest.len < fixed) return null;
            const len = std.mem.bytesToValue(u32, rest[0..4]);
            if (len < fixed or len > rest.len) return null;
            const record = rest[0..len];
            rest = rest[len..];
            var v: Attributes = undefined;
            @memcpy(std.mem.asBytes(&v)[0..prefix], record[0..prefix]);
            if (v.common != ((Request{}).common | name_attr) or v.file != (Request{}).file or
                v.volume != 0 or v.directory != 0 or v.fork != 0) continue;
            const offset = std.mem.bytesToValue(u32, record[prefix..][0..4]);
            const n = std.mem.bytesToValue(u32, record[prefix + 4 ..][0..4]);
            if (n == 0 or n - 1 != name.len or offset < fixed - prefix or offset > len - prefix or n > len - prefix - offset) continue;
            const bytes = record[prefix + offset ..][0..n];
            if (bytes[n - 1] != 0 or !std.mem.eql(u8, name, bytes[0 .. n - 1])) continue;
            @memcpy(std.mem.asBytes(&v)[prefix..], record[prefix + 8 .. fixed]);
            v.common &= ~@as(u32, name_attr);
            v.length = @sizeOf(Attributes);
            return if (v.usable()) v else null;
        }
        return null;
    }

    fn matches(file: std.Io.File, before: port.SourceVersion) bool {
        const after = opened(file) orelse return false;
        return std.mem.eql(u8, &before, &after.version());
    }
};

pub const RealReadFileCache = struct {
    // The first reader opens the directory. Other readers of the same
    // directory share its handle until the graph releases this cache.
    // Block only readers in that shard while openDir is in progress.
    const Shard = struct {
        dirs: std.StringHashMapUnmanaged(std.Io.Dir) = .empty,
        mutex: std.Io.Mutex = .init,
        io: std.Io = undefined,

        const Key = struct {
            bytes: []const u8,
            digest: u64,

            // Shard selection and bucket selection use the same string hash.
            // The map still owns and compares the complete directory name.
            const Context = struct {
                pub fn hash(_: @This(), key: Key) u64 {
                    return key.digest;
                }
                pub fn eql(_: @This(), key: Key, path: []const u8) bool {
                    return std.mem.eql(u8, key.bytes, path);
                }
            };
        };

        fn get(self: *Shard, io: std.Io, allocator: std.mem.Allocator, path: Key, limit: usize, opening: *OpenLimit) !?Lookup {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.dirs.getAdapted(path, Key.Context{})) |dir| return .{ .dir = dir, .hit = true };

            if (self.dirs.count() >= limit) return null;
            // Reserve everything before opening. A failed open is retryable.
            try self.dirs.ensureUnusedCapacity(allocator, 1);
            const key = try allocator.dupe(u8, path.bytes);
            errdefer allocator.free(key);
            // Never wait on a directory shard while holding an open permit.
            // Only the reader that installs a new handle needs one here.
            if (max_opening != null) opening.waitUncancelable(io);
            defer if (max_opening != null) opening.post(io);
            const dir = try std.Io.Dir.cwd().openDir(io, path.bytes, .{ .iterate = builtin.os.tag == .macos });
            self.io = io;
            self.dirs.putAssumeCapacityNoClobber(key, dir);
            return .{ .dir = dir, .hit = false };
        }
    };

    const Lookup = struct { dir: std.Io.Dir, hit: bool };
    const shard_count = 32;
    shards: [shard_count]Shard = @splat(.{}),
    max_dirs_per_shard: usize = std.math.maxInt(usize),
    cursors: [if (builtin.os.tag == .macos) 256 else 0]DarwinRevision.Cursor = @splat(.{}),
    opening: OpenLimit = .{ .permits = max_opening orelse 0 },

    // Directory handles stay open for the life of the graph. Leave at
    // least half the process limit for the host, files and other workers.
    // A full shard still serves hits. Other files use their original path.
    fn directoryLimit() usize {
        if (std.posix.rlimit_resource == void) return std.math.maxInt(usize);
        const limit = std.posix.getrlimit(.NOFILE) catch return 0;
        return @intCast(@min(std.math.maxInt(usize), limit.cur / 2 / shard_count));
    }

    fn getOrOpenDir(self: *RealReadFileCache, io: std.Io, allocator: std.mem.Allocator, path: []const u8) !?Lookup {
        // The map uses the low bits to index its buckets.
        const key: Shard.Key = .{ .bytes = path, .digest = std.hash_map.hashString(path) };
        const index = (key.digest >> 32) % self.shards.len;
        return self.shards[@intCast(index)].get(io, allocator, key, self.max_dirs_per_shard, &self.opening);
    }

    pub fn deinit(self: *RealReadFileCache, allocator: std.mem.Allocator) void {
        for (&self.shards) |*shard| {
            var it = shard.dirs.iterator();
            while (it.next()) |entry| {
                entry.value_ptr.close(shard.io);
                allocator.free(entry.key_ptr.*);
            }
            shard.dirs.deinit(allocator);
        }
    }

    /// mtime 이 필요 없는 fresh build 에서 사용.
    /// dir-fd cache (`openFile`) 는 그대로 활용해 path lookup 비용 절감.
    pub fn readFile(
        self: *RealReadFileCache,
        io: std.Io,
        cache_allocator: std.mem.Allocator,
        content_allocator: std.mem.Allocator,
        path: []const u8,
        max_bytes: usize,
        trace: *const Trace,
    ) FsError!LoadedModule {
        return self.readOriginal(io, cache_allocator, content_allocator, path, max_bytes, trace, null);
    }

    pub fn readVersioned(
        self: *RealReadFileCache,
        io: std.Io,
        cache_allocator: std.mem.Allocator,
        content_allocator: std.mem.Allocator,
        path: []const u8,
        max_bytes: usize,
        trace: *const Trace,
        hint: ?port.SourceSnapshot,
        observed: *?port.SourceVersion,
    ) FsError!LoadedModule {
        observed.* = null;
        if (hint) |row| {
            if (row.bytes.len <= max_bytes) {
                if (self.lookupVersion(io, cache_allocator, path)) |v| {
                    if (row.bytes.len == v.size and std.mem.eql(u8, &row.version, &v.version())) {
                        // Discovery closes the pack before emitting the module.
                        return .{ .contents = try content_allocator.dupe(u8, row.bytes), .path = path };
                    }
                }
            }
        }
        return self.readOriginal(io, cache_allocator, content_allocator, path, max_bytes, trace, observed);
    }

    pub fn matchesVersion(self: *RealReadFileCache, io: std.Io, allocator: std.mem.Allocator, path: []const u8, version: port.SourceVersion) bool {
        const v = self.lookupVersion(io, allocator, path) orelse return false;
        return std.mem.eql(u8, &version, &v.version());
    }

    // Directory enumeration can see names without search permission. Also,
    // the cached directory may have been moved. Resolve the original path
    // independently and require the same complete version before accepting
    // the readable directory entry. Any ambiguity takes the single-file path.
    fn directoryVersion(self: *RealReadFileCache, io: std.Io, allocator: std.mem.Allocator, dir: []const u8, leaf: []const u8, parent: std.Io.Dir, name: []const u8) ?DarwinRevision.Attributes {
        const cached = (self.getOrOpenDir(io, allocator, dir) catch return null) orelse return null;
        const cursor = &self.cursors[@as(usize, @intCast(cached.dir.handle)) % self.cursors.len];
        var buf: [4096]u8 align(8) = undefined;
        const count = cursor.read(io, cached.dir, &buf) orelse return null;
        const entry = DarwinRevision.findEntry(&buf, count, leaf) orelse return null;
        const current = DarwinRevision.lookupAt(parent, name, false) orelse return null;
        return if (std.mem.eql(u8, &entry.version(), &current.version())) entry else null;
    }

    // A single-file USERACCESS request competes with openat for the same kernel resources. Take
    // a permit only for the lookup and release it before any miss can open.
    fn lookupVersion(self: *RealReadFileCache, io: std.Io, allocator: std.mem.Allocator, path: []const u8) ?DarwinRevision.Attributes {
        if (builtin.os.tag != .macos) return null;
        var parent = std.Io.Dir.cwd();
        var name = path;
        const dir = std.fs.path.dirname(path) orelse ".";
        const leaf = std.fs.path.basename(path);
        if (sharedParent(path, dir, leaf)) |base| {
            const cached = self.getOrOpenDir(io, allocator, base) catch null;
            if (cached) |entry| {
                parent = entry.dir;
                name = path[base.len + 1 ..];
                // With very few slots, keep them for the shared ancestors.
                if (self.max_dirs_per_shard > 4) {
                    if (self.directoryVersion(io, allocator, dir, leaf, parent, name)) |version| return version;
                }
            }
        }
        self.opening.waitUncancelable(io);
        defer self.opening.post(io);
        return DarwinRevision.lookup(parent, name);
    }

    fn readOriginal(
        self: *RealReadFileCache,
        io: std.Io,
        cache_allocator: std.mem.Allocator,
        content_allocator: std.mem.Allocator,
        path: []const u8,
        max_bytes: usize,
        trace: *const Trace,
        observed: ?*?port.SourceVersion,
    ) FsError!LoadedModule {
        const file = blk: {
            var scope = profile.begin(.graph_discover_pm_setup_read_open);
            defer scope.end();
            break :blk self.openFile(io, cache_allocator, path, trace) catch |err| return mapFsError(err);
        };
        defer {
            var close_scope = profile.begin(.graph_discover_pm_setup_read_close);
            defer close_scope.end();
            file.close(io);
        }

        // A miss needs no path probe. Both snapshots must describe the
        // same open file and bracket the entire read, even across a rename.
        const before = if (observed != null) DarwinRevision.opened(file) else null;
        // The first descriptor snapshot already contains a regular file's
        // length. Use it for the read as well as the validation below.
        const bytes = try readSourceBytes(file, io, content_allocator, max_bytes, if (before) |v| v.size else null);
        if (before) |v| {
            if (bytes.len == v.size and DarwinRevision.matches(file, v.version())) {
                observed.?.* = v.version();
            }
        }

        return .{
            .contents = bytes,
            .path = path,
            .namespace = .file,
        };
    }

    pub fn readFileWithStat(
        self: *RealReadFileCache,
        io: std.Io,
        cache_allocator: std.mem.Allocator,
        content_allocator: std.mem.Allocator,
        path: []const u8,
        max_bytes: usize,
        trace: *const Trace,
    ) FsError!LoadedModuleWithStat {
        var with_stat_scope = profile.begin(.graph_discover_pm_setup_read_with_stat);
        defer with_stat_scope.end();

        const file = blk: {
            var scope = profile.begin(.graph_discover_pm_setup_read_open);
            defer scope.end();
            break :blk self.openFile(io, cache_allocator, path, trace) catch |err| return mapFsError(err);
        };
        defer {
            var close_scope = profile.begin(.graph_discover_pm_setup_read_close);
            defer close_scope.end();
            file.close(io);
        }

        const stat = blk: {
            var scope = profile.begin(.graph_discover_pm_setup_read_stat);
            defer scope.end();
            break :blk file.stat(io) catch |err| return mapFsError(err);
        };
        const bytes = try readSourceBytes(file, io, content_allocator, max_bytes, if (stat.kind == .file) stat.size else null);
        const kind = mapEntryKind(stat.kind);

        return .{
            .loaded = .{
                .contents = bytes,
                .path = path,
                .namespace = .file,
            },
            .stat = .{
                .size = stat.size,
                .is_dir = kind == .directory,
                .mtime = stat.mtime.toNanoseconds(),
                .kind = kind,
            },
        };
    }

    // Neighboring package directories often contain just one source file.
    // Cache their shared parent and keep the child name in the openat path.
    fn sharedParent(path: []const u8, dir_path: []const u8, file_name: []const u8) ?[]const u8 {
        if (path.len == 0 or path.len >= std.Io.Dir.max_path_bytes or path[0] != '/' or
            path.len != dir_path.len + 1 + file_name.len) return null;
        const parent = std.fs.path.dirnamePosix(dir_path) orelse return null;
        if (parent.len <= 1) return null;
        // A repeated separator here would turn the suffix into an absolute path.
        const child = dir_path[parent.len + 1 ..];
        if (child[0] == '/' or std.mem.eql(u8, child, ".") or std.mem.eql(u8, child, "..")) return null;
        return parent;
    }

    const CachedFile = struct { file: std.Io.File, hit: bool };

    fn openRelative(self: *RealReadFileCache, io: std.Io, allocator: std.mem.Allocator, dir: []const u8, name: []const u8) !?CachedFile {
        const lookup = try self.getOrOpenDir(io, allocator, dir) orelse return null;
        if (max_opening != null) self.opening.waitUncancelable(io);
        defer if (max_opening != null) self.opening.post(io);
        return .{ .file = try lookup.dir.openFile(io, name, .{}), .hit = lookup.hit };
    }

    fn openFile(self: *RealReadFileCache, io: std.Io, allocator: std.mem.Allocator, path: []const u8, trace: *const Trace) !std.Io.File {
        const dir_path = std.fs.path.dirname(path) orelse ".";
        const file_name = std.fs.path.basename(path);
        if (file_name.len == 0) return error.FileNotFound;

        const audit = trace.auditScope(.graph_io_audit);
        const hit, const f = blk: {
            const parent = if (builtin.os.tag == .macos) sharedParent(path, dir_path, file_name) else null;
            const cached = if (parent) |base|
                self.openRelative(io, allocator, base, path[base.len + 1 ..]) catch |err| switch (err) {
                    // A searchable ancestor need not be readable. Resolving two
                    // components together may also exceed path or symlink limits.
                    error.AccessDenied, error.PermissionDenied, error.SymLinkLoop, error.NameTooLong => try self.openRelative(io, allocator, dir_path, file_name),
                    else => return err,
                }
            else
                try self.openRelative(io, allocator, dir_path, file_name);
            if (cached) |opened| break :blk .{ opened.hit, opened.file };

            if (max_opening != null) self.opening.waitUncancelable(io);
            defer if (max_opening != null) self.opening.post(io);
            // An otherwise usable directory and basename can exceed the
            // platform's path limit when joined. Borrow one transient handle.
            if (path.len >= std.Io.Dir.max_path_bytes) {
                const dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
                defer dir.close(io);
                break :blk .{ false, try dir.openFile(io, file_name, .{}) };
            }
            break :blk .{ false, try std.Io.Dir.cwd().openFile(io, path, .{}) };
        };
        if (audit.on) trace.print(.graph_io_audit, "open path_len={d} dir_cache_hit={d} ns={d}\n", .{ path.len, @intFromBool(hit), audit.elapsedNs() });
        return f;
    }
};

/// 호스트 OS 의 std.fs.cwd() 를 wrapping. NAPI / CLI 빌드의 default 구현.
pub const RealFS = struct {
    pub fn newCache(_: RealFS, a: std.mem.Allocator) ?ReadFileCache {
        var cache = ReadFileCache.createInitialized(a, RealReadFileCache{
            .max_dirs_per_shard = RealReadFileCache.directoryLimit(),
        }) catch return null;
        // Darwin version lookups already share three open permits. A fourth
        // reader can check directory listings while those permits are busy.
        // More readers contend on the same directories during page replay.
        if (builtin.os.tag == .macos) {
            cache.validation_parallelism = 4;
            cache.source_readers = max_opening.?;
        }
        return cache;
    }

    pub fn init() RealFS {
        return .{};
    }

    pub fn readFile(_: RealFS, io: std.Io, allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) FsError!LoadedModule {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(max_bytes)) catch |err| return mapFsError(err);
        return .{
            .contents = bytes,
            .path = path,
            .namespace = .file,
        };
    }

    pub fn readFileWithStat(_: RealFS, io: std.Io, allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) FsError!LoadedModuleWithStat {
        var with_stat_scope = profile.begin(.graph_discover_pm_setup_read_with_stat);
        defer with_stat_scope.end();

        const file = blk: {
            var scope = profile.begin(.graph_discover_pm_setup_read_open);
            defer scope.end();
            break :blk std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return mapFsError(err);
        };
        defer file.close(io);

        const stat = blk: {
            var scope = profile.begin(.graph_discover_pm_setup_read_stat);
            defer scope.end();
            break :blk file.stat(io) catch |err| return mapFsError(err);
        };
        const bytes = try readSourceBytes(file, io, allocator, max_bytes, if (stat.kind == .file) stat.size else null);
        const kind = mapEntryKind(stat.kind);

        return .{
            .loaded = .{
                .contents = bytes,
                .path = path,
                .namespace = .file,
            },
            .stat = .{
                .size = stat.size,
                .is_dir = kind == .directory,
                .mtime = stat.mtime.toNanoseconds(),
                .kind = kind,
            },
        };
    }

    pub fn statFile(_: RealFS, io: std.Io, path: []const u8) FsError!FileStat {
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| return mapFsError(err);
        const kind = mapEntryKind(stat.kind);
        return .{
            .size = stat.size,
            .is_dir = kind == .directory,
            .mtime = stat.mtime.toNanoseconds(),
            .kind = kind,
        };
    }

    pub fn access(_: RealFS, io: std.Io, path: []const u8) FsError!void {
        std.Io.Dir.cwd().access(io, path, .{}) catch |err| return mapFsError(err);
    }

    /// symlink 정규화. resolver 의 preserve_symlinks=false 경로에 사용 (bun/.bun, pnpm/.pnpm).
    /// caller 가 반환 slice 의 메모리 소유.
    pub fn realpath(_: RealFS, io: std.Io, allocator: std.mem.Allocator, path: []const u8) FsError![]const u8 {
        // The port returns an owned slice without a sentinel. Resolve on
        // the stack and allocate only the bytes that cross the boundary.
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = std.Io.Dir.cwd().realPathFile(io, path, &path_buf) catch |err| return mapFsError(err);
        return allocator.dupe(u8, path_buf[0..len]);
    }

    /// 디렉토리 항목을 ArrayList 에 모아 반환. caller 가 메모리 소유.
    /// resolver 의 typical use case = 전체 항목 한 번에 보고 매칭.
    pub fn listDir(_: RealFS, io: std.Io, allocator: std.mem.Allocator, path: []const u8) FsError![]DirEntry {
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| return mapFsError(err);
        defer dir.close(io);

        var list: std.ArrayList(DirEntry) = .empty;
        errdefer {
            for (list.items) |item| allocator.free(item.name);
            list.deinit(allocator);
        }

        var it = dir.iterate();
        while (it.next(io) catch return FsError.IoError) |entry| {
            const name_copy = allocator.dupe(u8, entry.name) catch return FsError.OutOfMemory;
            errdefer allocator.free(name_copy);
            list.append(allocator, .{
                .name = name_copy,
                .kind = mapEntryKind(entry.kind),
            }) catch return FsError.OutOfMemory;
        }
        return list.toOwnedSlice(allocator) catch FsError.OutOfMemory;
    }
};

/// WASM host import. JS 측 `zntc_fs` namespace 에 fn 들 노출 — wasm_entry 가
/// instantiate 시 imports 로 주입. comptime 분기로 NAPI 빌드는 link 영향 X.
///
/// ABI:
/// - readFile(path_ptr, path_len, max_bytes) → packed u64: (data_ptr<<32) | data_len.
///   Like Dir.readFileAlloc, reject size >= max_bytes without truncating.
///   0 = error (NotFound/IoError 통합). caller (Zig) 가 데이터 dupe 후 hostFreeBytes 호출.
/// - statFile(path_ptr, path_len, out_size, out_kind, out_mtime_lo, out_mtime_hi) → status u32.
///   0 = ok. EntryKind: 0=file, 1=directory, 2=symlink, 3=other.
/// - access(path_ptr, path_len) → status u32 (0=ok, 1=NotFound, 2=PermissionDenied, 3=IoError).
/// - realpath(path_ptr, path_len) → packed u64 (data_ptr<<32 | data_len), 0=error.
/// - listDir(path_ptr, path_len) → packed u64 (json_ptr<<32 | json_len), 0=error.
///   JSON: `[{"name":"a","kind":0}, ...]`.
/// - hostFreeBytes(ptr, len) — host 가 alloc 한 버퍼 해제.
const wasm_imports = if (is_wasm_build) struct {
    extern "zntc_fs" fn readFile(path_ptr: u32, path_len: u32, max_bytes: u32) u64;
    extern "zntc_fs" fn statFile(path_ptr: u32, path_len: u32, out_size: *u64, out_kind: *u8, out_mtime_lo: *u64, out_mtime_hi: *u64) u32;
    extern "zntc_fs" fn access(path_ptr: u32, path_len: u32) u32;
    extern "zntc_fs" fn realpath(path_ptr: u32, path_len: u32) u64;
    extern "zntc_fs" fn listDir(path_ptr: u32, path_len: u32) u64;
    extern "zntc_fs" fn hostFreeBytes(ptr: u32, len: u32) void;
} else struct {};

/// host 반환의 packed (ptr<<32 | len) 디코드 — 0 = error sentinel.
inline fn decodePacked(packed_val: u64) ?struct { ptr: u32, len: u32 } {
    if (packed_val == 0) return null;
    return .{
        .ptr = @intCast(packed_val >> 32),
        .len = @intCast(packed_val & 0xffff_ffff),
    };
}

/// host packed bytes → caller 소유 dupe + hostFreeBytes. readFile/realpath 공통.
fn readPackedBytes(allocator: std.mem.Allocator, packed_val: u64, limit: ?usize) FsError![]u8 {
    const decoded = decodePacked(packed_val) orelse return FsError.NotFound;
    defer wasm_imports.hostFreeBytes(decoded.ptr, decoded.len);
    // Older or third-party hosts can ignore max_bytes. Release their buffer
    // even on rejection, before copying any oversized input into the arena.
    if (limit) |max_bytes| {
        if (decoded.len >= max_bytes) return FsError.IoError;
    }
    const bytes_ptr: [*]u8 = @ptrFromInt(decoded.ptr);
    return allocator.dupe(u8, bytes_ptr[0..decoded.len]) catch FsError.OutOfMemory;
}

/// WASM 빌드의 fs 구현. host JS callback (zntc_fs namespace) 위임.
pub const VirtualFS = struct {
    pub fn init() VirtualFS {
        return .{};
    }

    // io 는 host callback 위임이라 미사용 — RealFS 와 comptime 시그니처 일치를 위해 받는다.
    pub fn readFile(self: VirtualFS, io: std.Io, allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) FsError!LoadedModule {
        const packed_result = wasm_imports.readFile(@intCast(@intFromPtr(path.ptr)), @intCast(path.len), @intCast(max_bytes));
        // The existing ABI uses 0 for both missing and unreadable files. Only a
        // missing package.json permits resolving index.js, so distinguish them
        // on failure without an extra host call for successful reads.
        if (packed_result == 0) {
            try self.access(io, path);
            return FsError.IoError;
        }
        const dupe = try readPackedBytes(allocator, packed_result, max_bytes);
        return .{
            .contents = dupe,
            .path = path,
            .namespace = .file,
        };
    }

    pub fn readFileWithStat(self: VirtualFS, io: std.Io, allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) FsError!LoadedModuleWithStat {
        // RealFS.readFileWithStat also uses Reader.allocRemaining.
        const loaded = try self.readFile(io, allocator, path, max_bytes +| 1);
        errdefer allocator.free(loaded.contents);
        return .{
            .loaded = loaded,
            .stat = try self.statFile(io, path),
        };
    }

    pub fn statFile(_: VirtualFS, _: std.Io, path: []const u8) FsError!FileStat {
        var size: u64 = 0;
        var kind: u8 = 0;
        var mtime_lo: u64 = 0;
        var mtime_hi: u64 = 0;
        const status = wasm_imports.statFile(@intCast(@intFromPtr(path.ptr)), @intCast(path.len), &size, &kind, &mtime_lo, &mtime_hi);
        if (status != 0) return mapStatusError(status);
        return .{
            .size = size,
            .is_dir = kind == 1,
            .mtime = (@as(i128, @intCast(mtime_hi)) << 64) | @as(i128, @intCast(mtime_lo)),
            .kind = mapStatusKind(kind),
        };
    }

    pub fn access(_: VirtualFS, _: std.Io, path: []const u8) FsError!void {
        const status = wasm_imports.access(@intCast(@intFromPtr(path.ptr)), @intCast(path.len));
        if (status != 0) return mapStatusError(status);
    }

    pub fn realpath(_: VirtualFS, _: std.Io, allocator: std.mem.Allocator, path: []const u8) FsError![]const u8 {
        const packed_result = wasm_imports.realpath(@intCast(@intFromPtr(path.ptr)), @intCast(path.len));
        return readPackedBytes(allocator, packed_result, null);
    }

    /// host 의 `zntc_fs.listDir` JSON (`[{"name":"a","kind":0}, ...]`) 을 DirEntry 로.
    ///
    /// ⚠️ 여기서 빈 slice 를 반환하면 **모듈 해석 전체가 조용히 죽는다** (#4645).
    /// resolver 의 `fileExists`/`dirExists` 는 `DirEntryCache` 를 거치는데, 이 캐시는
    /// 오직 `listDir` 결과로만 채워진다 — 후보 경로마다 `access`/`statFile` 을 부르지
    /// 않는다. 그래서 listDir 이 항상 빈 목록이면 relative import 후보가 하나도 존재하지
    /// 않는 것으로 판정돼 entry 만 담긴 번들이 나온다.
    pub fn listDir(_: VirtualFS, _: std.Io, allocator: std.mem.Allocator, path: []const u8) FsError![]DirEntry {
        const packed_result = wasm_imports.listDir(@intCast(@intFromPtr(path.ptr)), @intCast(path.len));
        // host 0 = 디렉토리 없음. RealFS 의 openDir 실패와 같은 NotFound 로 맞춘다.
        const json = try readPackedBytes(allocator, packed_result, null);
        defer allocator.free(json);

        const HostEntry = struct { name: []const u8, kind: u8 };
        const parsed = std.json.parseFromSlice(
            []const HostEntry,
            allocator,
            json,
            .{ .ignore_unknown_fields = true },
        ) catch return FsError.IoError;
        defer parsed.deinit();

        var list: std.ArrayList(DirEntry) = .empty;
        errdefer {
            for (list.items) |item| allocator.free(item.name);
            list.deinit(allocator);
        }

        for (parsed.value) |entry| {
            if (entry.name.len == 0) continue;
            const name_copy = allocator.dupe(u8, entry.name) catch return FsError.OutOfMemory;
            errdefer allocator.free(name_copy);
            list.append(allocator, .{
                .name = name_copy,
                .kind = mapStatusKind(entry.kind),
            }) catch return FsError.OutOfMemory;
        }
        return list.toOwnedSlice(allocator) catch FsError.OutOfMemory;
    }
};

// host ABI status code: 0=ok, 1=NotFound, 2=PermissionDenied, 3+=IoError
fn mapStatusError(status: u32) FsError {
    return switch (status) {
        1 => FsError.NotFound,
        2 => FsError.PermissionDenied,
        else => FsError.IoError,
    };
}

// host ABI kind code: 0=file, 1=directory, 2=symlink, 3+=other
fn mapStatusKind(kind: u8) EntryKind {
    return switch (kind) {
        0 => .file,
        1 => .directory,
        2 => .symlink,
        else => .other,
    };
}

/// std.fs 의 OS error 를 fs 도메인 error 로 통일 매핑.
/// readFile/statFile/access/openDir 공통.
fn mapFsError(err: anyerror) FsError {
    return switch (err) {
        error.FileNotFound => FsError.NotFound,
        error.AccessDenied, error.PermissionDenied => FsError.PermissionDenied,
        error.NotDir => FsError.NotDirectory,
        error.IsDir => FsError.IsDirectory,
        error.OutOfMemory => FsError.OutOfMemory,
        else => FsError.IoError,
    };
}

fn mapEntryKind(kind: std.Io.File.Kind) EntryKind {
    return switch (kind) {
        .file => .file,
        .directory => .directory,
        .sym_link => .symlink,
        else => .other,
    };
}

test "module source bytes fit an exact allocation and reject oversize before allocating" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = "export const a = 42;";
    try tmp.dir.writeFile(io, .{ .sub_path = "entry.js", .data = text });
    const file = try tmp.dir.openFile(io, "entry.js", .{});
    defer file.close(io);
    const stat = try file.stat(io);
    for ([_]?u64{ null, stat.size }) |snapshot| {
        var bytes: [text.len]u8 = undefined;
        var storage = std.heap.FixedBufferAllocator.init(&bytes);
        const actual = try readSourceBytes(file, io, storage.allocator(), bytes.len, snapshot);
        try std.testing.expectEqualStrings(text, actual);
        try std.testing.expect(actual.ptr == &bytes);
        try std.testing.expectError(error.IoError, readSourceBytes(file, io, std.testing.failing_allocator, bytes.len - 1, snapshot));
        try std.testing.expectError(error.OutOfMemory, readSourceBytes(file, io, std.testing.failing_allocator, bytes.len, snapshot));
    }
}

test "module source bytes honor the descriptor size and validate later growth" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "entry.js", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "abc", 0);
    const before = DarwinRevision.opened(file) orelse return error.SkipZigTest;
    try file.writePositionalAll(io, "def", before.size);
    const bytes = try readSourceBytes(file, io, std.testing.allocator, 3, before.size);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("abc", bytes);
    try std.testing.expect(!DarwinRevision.matches(file, before.version()));
    try std.testing.expectError(error.IoError, readSourceBytes(file, io, std.testing.failing_allocator, 3, null));
}

test "module source bytes shrink to the actual length after a concurrent truncate" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "entry.js", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "export default 42;", 0);
    const snapshot = try file.stat(io);
    for ([_]usize{ 7, 0 }) |length| {
        try file.setLength(io, length);
        const actual = try readSourceBytes(file, io, a, 1024, snapshot.size);
        defer a.free(actual);
        try std.testing.expectEqualStrings("export default 42;"[0..length], actual);
    }
}

test "module source bytes preserve read limits and the stat snapshot" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cache: RealReadFileCache = .{};
    defer cache.deinit(a);
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    const file = try std.fs.path.join(a, &.{ path, "input.js" });
    defer a.free(file);

    const large = try a.alloc(u8, 65539);
    defer a.free(large);
    @memset(large, 'x');
    large[large.len - 1] = 'y';
    for ([_][]const u8{ "", "export default 1", large }) |source| {
        try tmp.dir.writeFile(io, .{ .sub_path = "input.js", .data = source });
        const fresh = try cache.readFile(io, a, a, file, source.len, &.{});
        defer a.free(fresh.contents);
        const warm = try cache.readFileWithStat(io, a, a, file, source.len, &.{});
        defer a.free(warm.loaded.contents);
        try std.testing.expectEqualStrings(source, fresh.contents);
        try std.testing.expectEqualStrings(source, warm.loaded.contents);
        try std.testing.expectEqual(source.len, warm.stat.size);
        if (source.len != 0) {
            try std.testing.expectError(error.IoError, cache.readFile(io, a, a, file, source.len - 1, &.{}));
            try std.testing.expectError(error.IoError, cache.readFileWithStat(io, a, a, file, source.len - 1, &.{}));
        }
    }
}

test "source directory cache checks the path even on a matching hash and releases permits after errors" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var cache: RealReadFileCache = .{};
    defer cache.deinit(a);
    const opened = (try cache.getOrOpenDir(io, a, root)).?;
    try std.testing.expect(!opened.hit);
    const digest = std.hash_map.hashString(root);
    const shard = &cache.shards[(digest >> 32) % cache.shards.len];
    // A full shard may serve only actual hits. A collision must fall back.
    const collision = try shard.get(io, a, .{ .bytes = "another-directory", .digest = digest }, 1, &cache.opening);
    try std.testing.expect(collision == null);
    try std.testing.expect((try cache.getOrOpenDir(io, a, root)).?.hit);
    try std.testing.expectError(error.FileNotFound, cache.openRelative(io, a, root, "missing.js"));
    const missing = try std.fs.path.join(a, &.{ root, "missing" });
    defer a.free(missing);
    try std.testing.expectError(error.FileNotFound, cache.getOrOpenDir(io, a, missing));
    if (max_opening) |limit| try std.testing.expectEqual(limit, cache.opening.permits);
}

test "concurrent source readers share the first directory open and retry missing paths" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "late", "input.js" });
    defer a.free(path);
    var cache: RealReadFileCache = .{};
    defer cache.deinit(a);
    try std.testing.expectError(error.NotFound, cache.readFile(io, a, a, path, 64, &.{}));
    if (max_opening) |limit| try std.testing.expectEqual(limit, cache.opening.permits);
    try tmp.dir.createDir(io, "late", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "late/input.js", .data = "export default 3;" });

    const Result = struct {
        opened: bool = false,
        ok: bool = false,
        fn run(self: *@This(), shared: *RealReadFileCache, file: []const u8) void {
            const lookup = shared.getOrOpenDir(std.testing.io, std.testing.allocator, std.fs.path.dirname(file).?) catch return;
            self.opened = !(lookup orelse return).hit;
            const source = shared.readFile(std.testing.io, std.testing.allocator, std.testing.allocator, file, 64, &.{}) catch return;
            defer std.testing.allocator.free(source.contents);
            self.ok = std.mem.eql(u8, source.contents, "export default 3;");
        }
    };
    var results: [16]Result = @splat(.{});
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (&results) |*result| group.async(io, Result.run, .{ result, &cache, path });
    try group.await(io);
    var opened: usize = 0;
    for (results) |result| {
        try std.testing.expect(result.ok);
        opened += @intFromBool(result.opened);
    }
    try std.testing.expectEqual(1, opened);
}

test "a full directory cache reads uncached paths without retaining more handles" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file.js", .data = "abc" });
    const file = try tmp.dir.realPathFileAlloc(io, "file.js", a);
    defer a.free(file);
    var cache: RealReadFileCache = .{ .max_dirs_per_shard = 0 };
    defer cache.deinit(a);
    const first = try cache.readFile(io, a, a, file, 3, &.{});
    defer a.free(first.contents);
    try std.testing.expectEqualStrings("abc", first.contents);
    try tmp.dir.writeFile(io, .{ .sub_path = "file.js", .data = "updated" });
    const second = try cache.readFileWithStat(io, a, a, file, 7, &.{});
    defer a.free(second.loaded.contents);
    try std.testing.expectEqualStrings("updated", second.loaded.contents);
    try std.testing.expectEqual(7, second.stat.size);
    try std.testing.expectError(error.IoError, cache.readFile(io, a, a, file, 6, &.{}));
    for (&cache.shards) |*shard| try std.testing.expectEqual(0, shard.dirs.count());
}

test "macOS source cache keeps relative names under a shared directory" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.createDir(io, "left", .default_dir);
    try tmp.dir.createDir(io, "right", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "left/index.js", .data = "left" });
    try tmp.dir.writeFile(io, .{ .sub_path = "right/index.js", .data = "right" });
    try tmp.dir.symLink(io, "left", "alias", .{ .is_directory = true });

    var cache: RealReadFileCache = .{};
    defer cache.deinit(a);
    for ([_][]const u8{ "left", "right", "alias" }, [_][]const u8{ "left", "right", "left" }) |dir, expected| {
        const file = try std.fs.path.join(a, &.{ root, dir, "index.js" });
        defer a.free(file);
        const result = try cache.readFile(io, a, a, file, 16, &.{});
        defer a.free(result.contents);
        try std.testing.expectEqualStrings(expected, result.contents);
    }
    var handles: usize = 0;
    for (&cache.shards) |*shard| handles += shard.dirs.count();
    try std.testing.expectEqual(1, handles);

    try tmp.dir.deleteFile(io, "alias");
    try tmp.dir.symLink(io, "right", "alias", .{ .is_directory = true });
    const alias = try std.fs.path.join(a, &.{ root, "alias", "index.js" });
    defer a.free(alias);
    const current = try cache.readFileWithStat(io, a, a, alias, 16, &.{});
    defer a.free(current.loaded.contents);
    try std.testing.expectEqualStrings("right", current.loaded.contents);
    try std.testing.expectEqual(5, current.stat.size);
}

test "macOS source cache can traverse a parent without directory read access" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "pkg", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/mod.js", .data = "ok" });
    const file = try tmp.dir.realPathFileAlloc(io, "pkg/mod.js", a);
    defer a.free(file);
    try tmp.dir.setPermissions(io, .fromMode(0o100));
    defer tmp.dir.setPermissions(io, .fromMode(0o700)) catch {};
    var cache: RealReadFileCache = .{};
    defer cache.deinit(a);
    const result = try cache.readFile(io, a, a, file, 2, &.{});
    defer a.free(result.contents);
    try std.testing.expectEqualStrings("ok", result.contents);
}

test "shared source directory rejects non-relative suffixes and keeps long paths split" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const split = RealReadFileCache.sharedParent;
    try std.testing.expectEqualStrings("/src", split("/src/pkg/file", "/src/pkg", "file").?);
    try std.testing.expect(split("/src//pkg/file", "/src//pkg", "file") == null);
    try std.testing.expect(split("/src/pkg/file/", "/src/pkg", "file") == null);
    try std.testing.expect(split("/src/../file", "/src/..", "file") == null);
    try std.testing.expect(split("src/pkg/file", "src/pkg", "file") == null);
    const padding: [std.Io.Dir.max_path_bytes - 10]u8 = @splat('x');
    const dir = "/" ++ padding ++ "/pkg";
    try std.testing.expect(split(dir ++ "/file", dir, "file") == null);
}

test "a new build reads a replaced source parent at the same path" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const file = try std.fs.path.join(a, &.{ root, "current", "pkg", "index.js" });
    defer a.free(file);

    for ([_][]const u8{ "before", "after" }, 0..) |source, i| {
        try tmp.dir.createDir(io, "current", .default_dir);
        try tmp.dir.createDir(io, "current/pkg", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "current/pkg/index.js", .data = source });
        var cache: RealReadFileCache = .{};
        defer cache.deinit(a);
        const result = try cache.readFileWithStat(io, a, a, file, 16, &.{});
        defer a.free(result.loaded.contents);
        try std.testing.expectEqualStrings(source, result.loaded.contents);
        try std.testing.expectEqual(source.len, result.stat.size);
        if (i == 0) try tmp.dir.rename("current", tmp.dir, "previous", io);
    }
}

test "source open permits pass to queued readers before a new arrival" {
    const io = std.testing.io;
    var first: OpenQueue.Waiter = .{};
    var second: OpenQueue.Waiter = .{};
    first.next = &second;
    var queue: OpenQueue = .{ .permits = 0, .head = &first, .tail = &second };
    queue.post(io);
    try std.testing.expect(first.ready.isSet() and !second.ready.isSet());
    try std.testing.expect(queue.head == &second and queue.tail == &second);
    try std.testing.expectEqual(0, queue.permits);
    queue.post(io);
    try std.testing.expect(second.ready.isSet());
    try std.testing.expect(queue.head == null and queue.tail == null);
    try std.testing.expectEqual(0, queue.permits);
    queue.post(io);
    try std.testing.expectEqual(1, queue.permits);
}

test "concurrent source opens keep the limit and return all permits" {
    if (is_wasm_build) return error.SkipZigTest;
    const io = std.testing.io;
    const Readers = struct {
        queue: OpenQueue = .{ .permits = 3 },
        active: std.atomic.Value(usize) = .init(0),
        exceeded: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            for (0..64) |_| {
                self.queue.waitUncancelable(std.testing.io);
                defer self.queue.post(std.testing.io);
                if (self.active.fetchAdd(1, .monotonic) >= 3) self.exceeded.store(true, .monotonic);
                std.Thread.yield() catch {};
                _ = self.active.fetchSub(1, .monotonic);
            }
        }
    };
    var readers: Readers = .{};
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (0..16) |_| group.async(io, Readers.run, .{&readers});
    try group.await(io);
    try std.testing.expect(!readers.exceeded.load(.monotonic));
    try std.testing.expectEqual(3, readers.queue.permits);
    try std.testing.expect(readers.queue.head == null and readers.queue.tail == null);
}

test "source index directory records reject invalid offsets, partial masks and unreadable entries" {
    const t = std.testing;
    const Attr = DarwinRevision.Attributes;
    const prefix = @offsetOf(Attr, "device");
    const fixed = @sizeOf(Attr) + 8;
    const lookup = DarwinRevision.findEntry;
    var v = std.mem.zeroes(Attr);
    v.length = fixed + 4;
    v.common = (DarwinRevision.Request{}).common | DarwinRevision.name_attr;
    v.file = (DarwinRevision.Request{}).file;
    v.kind = 1;
    v.inode = 99;
    v.generation = 2;
    v.access = 4;
    var data: [fixed + 4]u8 = undefined;
    @memcpy(data[0..prefix], std.mem.asBytes(&v)[0..prefix]);
    @memcpy(data[prefix..][0..8], std.mem.asBytes(&[2]u32{ fixed - prefix, 4 }));
    @memcpy(data[prefix + 8 .. fixed], std.mem.asBytes(&v)[prefix..]);
    @memcpy(data[fixed..], "abc\x00");
    try t.expectEqual(v.version(), lookup(&data, 1, "abc").?.version());
    try t.expect(lookup(&data, 1, "ABC") == null);
    for (0..data.len) |len| try t.expect(lookup(data[0..len], 1, "abc") == null);
    for ([_]usize{ 0, 4, 16, prefix, prefix + 4, @offsetOf(Attr, "generation") + 8, @offsetOf(Attr, "access") + 8 }) |at| {
        var bad = data;
        @memset(bad[at..][0..4], 0);
        try t.expect(lookup(&bad, 1, "abc") == null);
    }
    @memset(data[prefix..][0..4], 0xff);
    try t.expect(lookup(&data, 1, "abc") == null);
}

test "source index directory snapshots check the current pathname, not an old directory handle" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "pkg", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/a.js", .data = "one" });
    const path = try tmp.dir.realPathFileAlloc(io, "pkg/a.js", a);
    defer a.free(path);
    const dir = std.fs.path.dirname(path).?;
    var cache: RealReadFileCache = .{};
    defer cache.deinit(a);
    const before = DarwinRevision.lookup(.cwd(), path) orelse return error.SkipZigTest;
    const first = cache.directoryVersion(io, a, dir, "a.js", .cwd(), path) orelse return error.SkipZigTest;
    try t.expectEqual(before.version(), first.version());
    try tmp.dir.symLink(io, "a.js", "pkg/alias", .{});
    const link = try std.fs.path.join(a, &.{ dir, "alias" });
    defer a.free(link);
    try t.expect(cache.directoryVersion(io, a, dir, "alias", .cwd(), link) == null);
    try t.expectEqual(before.version(), cache.lookupVersion(io, a, link).?.version());

    try tmp.dir.rename("pkg", tmp.dir, "previous", io);
    try tmp.dir.createDir(io, "pkg", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/a.js", .data = "two" });
    try t.expect(cache.directoryVersion(io, a, dir, "a.js", .cwd(), path) == null);
    const after = DarwinRevision.lookup(.cwd(), path).?;
    try t.expect(!std.mem.eql(u8, &before.version(), &after.version()));
    try t.expectEqual(after.version(), cache.lookupVersion(io, a, path).?.version());
}

test "source index directory snapshots serialize cursor rewinds under concurrent reads" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const Reader = struct {
        path: []const u8,
        version: port.SourceVersion,
        passed: bool = false,
        fn run(self: *@This(), cache: *RealReadFileCache) void {
            const dir = std.fs.path.dirname(self.path).?;
            for (0..32) |_| {
                const current = cache.directoryVersion(std.testing.io, std.testing.allocator, dir, std.fs.path.basename(self.path), .cwd(), self.path) orelse return;
                if (!std.mem.eql(u8, &self.version, &current.version())) return;
            }
            self.passed = true;
        }
    };
    var cache: RealReadFileCache = .{};
    defer cache.deinit(t.allocator);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var readers: [8]Reader = undefined;
    for (&readers, 0..) |*reader, i| {
        const filename = try std.fmt.allocPrint(arena.allocator(), "{d}.js", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = "const a = 1;" });
        const path = try tmp.dir.realPathFileAlloc(io, filename, arena.allocator());
        const attr = DarwinRevision.lookup(.cwd(), path) orelse return error.SkipZigTest;
        reader.* = .{ .path = path, .version = attr.version() };
    }
    if (cache.directoryVersion(io, t.allocator, std.fs.path.dirname(readers[0].path).?, "0.js", .cwd(), readers[0].path) == null)
        return error.SkipZigTest;
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (&readers) |*reader| try group.concurrent(io, Reader.run, .{ reader, &cache });
    try group.await(io);
    for (readers) |reader| try t.expect(reader.passed);
}

test "source index requires a complete, readable regular-file write generation" {
    const Attr = DarwinRevision.Attributes;
    var record = std.mem.zeroes(Attr);
    record.length = @sizeOf(Attr);
    record.common = (DarwinRevision.Request{}).common;
    record.file = (DarwinRevision.Request{}).file;
    record.kind = 1;
    record.inode = 42;
    record.access = 4;
    record.generation = 7;
    try std.testing.expect(record.usable());
    const original = record;
    record.generation = 0;
    try std.testing.expect(!record.usable());
    record = original;
    record.access = 2;
    try std.testing.expect(!record.usable());
    record = original;
    record.common ^= 0x80000;
    try std.testing.expect(!record.usable());
    record = original;
    record.kind = 2;
    try std.testing.expect(!record.usable());
    record = original;
    record.length -= 4;
    try std.testing.expect(!record.usable());
    record = original;
    record.generation += 1;
    try std.testing.expect(!std.mem.eql(u8, &record.version(), &original.version()));
}

test "source index preserves the read limit, detects same-size edits with restored mtime, replacements and deletion" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cache: RealReadFileCache = .{};
    defer cache.deinit(a);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.js", .data = "one" });
    const path = try tmp.dir.realPathFileAlloc(io, "a.js", a);
    defer a.free(path);
    var observed: ?port.SourceVersion = null;
    const first = try cache.readVersioned(io, a, a, path, 3, &.{}, null, &observed);
    defer a.free(first.contents);
    try std.testing.expectEqualStrings("one", first.contents);
    if (observed == null) return error.SkipZigTest; // No write generations on this volume.
    const hint = port.SourceSnapshot{ .version = observed.?, .bytes = first.contents };
    const by_path = DarwinRevision.lookup(.cwd(), path) orelse return error.MissingPathAttributes;
    try std.testing.expectEqual(hint.version, by_path.version());
    try std.testing.expect(by_path.access & 4 != 0);
    defer std.debug.assert(cache.opening.permits == max_opening.?);
    // Also exercise the fallback when no directory handles may be held.
    var uncached: RealReadFileCache = .{ .max_dirs_per_shard = 0 };
    defer uncached.deinit(a);
    const direct = try uncached.readVersioned(io, a, a, path, 3, &.{}, hint, &observed);
    defer a.free(direct.contents);
    try std.testing.expect(observed == null);
    try std.testing.expectEqualStrings("one", direct.contents);
    try std.testing.expectEqual(max_opening.?, uncached.opening.permits);
    const warm = try cache.readVersioned(io, a, a, path, 3, &.{}, hint, &observed);
    defer a.free(warm.contents);
    try std.testing.expect(observed == null);
    try std.testing.expectEqualStrings("one", warm.contents);
    try std.testing.expect(warm.contents.ptr != hint.bytes.ptr);
    try std.testing.expectError(error.IoError, cache.readVersioned(io, a, a, path, 2, &.{}, hint, &observed));
    const mtime = (try tmp.dir.statFile(io, "a.js", .{})).mtime;
    {
        const file = try tmp.dir.openFile(io, "a.js", .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, "two", 0);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = mtime } });
        try std.testing.expect(!DarwinRevision.matches(file, hint.version));
    }
    const changed = try cache.readVersioned(io, a, a, path, 3, &.{}, hint, &observed);
    defer a.free(changed.contents);
    try std.testing.expectEqualStrings("two", changed.contents);
    try tmp.dir.writeFile(io, .{ .sub_path = "b.js", .data = "new" });
    try tmp.dir.rename("b.js", tmp.dir, "a.js", io);
    const replaced = try cache.readVersioned(io, a, a, path, 3, &.{}, hint, &observed);
    defer a.free(replaced.contents);
    try std.testing.expectEqualStrings("new", replaced.contents);
    try tmp.dir.deleteFile(io, "a.js");
    try std.testing.expectError(error.NotFound, cache.readVersioned(io, a, a, path, 3, &.{}, hint, &observed));
}
