//! Borrowed per-build filesystem. Backends are shared by resolver and graph workers.
//! All returned bytes, paths and directory entries belong to the caller's allocator.
const std = @import("std");
const types = @import("../domain/types.zig");
const Allocator = std.mem.Allocator;
const Trace = @import("runtime.zig").Trace;

/// `plugin.ResolvedModule` (union(enum)) 의 tag 로 사용되는 namespace 분류.
///
/// 파일시스템은 file만 직접 읽는다. 다른 값은 resolver와 plugin이
/// LoadedModule을 전달할 때 쓰는 동일한 분류다.
pub const Namespace = enum {
    /// fs 가 직접 읽음 (RealFS) 또는 host VirtualFS (WASM)
    file,
    /// plugin 의 메모리 모듈
    virtual,
    /// data: URL — 인라인 base64 asset
    dataurl,
    /// 번들 미포함 — 런타임 import 유지
    external,
    /// browser 필드 false 매핑 — 빈 CJS 로 대체 (esbuild "(disabled)" 호환)
    disabled,
    /// 사용자 plugin 의 자유 namespace
    custom,
};

/// fs.readFile 또는 plugin.load 의 결과.
pub const LoadedModule = struct {
    contents: []const u8,
    path: []const u8,
    namespace: Namespace = .file,
    /// caller 가 확장자 / shebang / 내용으로 결정.
    /// fs 계층은 `unknown` 으로 반환 — graph 가 `ModuleType.fromExtension` 호출.
    module_type: types.ModuleType = .unknown,
};

pub const LoadedModuleWithStat = struct {
    loaded: LoadedModule,
    stat: FileStat,
};

pub const DirEntry = struct {
    name: []const u8,
    kind: EntryKind,
};

pub const EntryKind = enum {
    file,
    directory,
    symlink,
    other,
};

/// VirtualFS (WASM) 가 호스트로부터 받을 수 있는 최소 정보만 노출.
/// std.fs.File.Stat 의 inode/mode_t 같은 OS-dependent 필드는 의도적 제외.
/// mtime 은 HMR 의 cache key (#1894) 에 사용 — RealFS 는 항상 stat.mtime 으로 채우고,
/// VirtualFS 는 host 가 mtime 미제공 시 0 으로 두면 HMR 의 mtime=0 virtual 분기로 자연 fallback.
/// kind 는 file / directory / symlink 정확 분류 — symlink-to-file 과 file 을 구분해야 하는
/// resolver 의 fileExists 같은 use case 에서 필요.
pub const FileStat = struct {
    size: u64,
    is_dir: bool,
    mtime: i128,
    kind: EntryKind,
};

pub const FsError = error{
    NotFound,
    PermissionDenied,
    NotDirectory,
    IsDirectory,
    OutOfMemory,
    IoError,
};

/// Opaque identity of an open, readable file and its contents. Only the
/// filesystem that issued a version may validate it against a path.
pub const SourceVersion = [88]u8;
pub const SourceSnapshot = struct {
    version: SourceVersion,
    bytes: []const u8,
};

/// A cache is owned by a graph and its implementation comes from the same
/// filesystem that resolves paths. Absence of a cache never selects the OS.
pub const ReadFileCache = struct {
    context: *anyopaque,
    /// If nonzero, let this many readers supply the graph's automatic scan workers.
    source_readers: usize = 0,
    /// Bound concurrent metadata checks independently of module reads and transforms.
    validation_parallelism: usize = std.math.maxInt(usize),
    /// Check the original path and read permission without loading a source pack.
    matchesVersionFn: ?*const fn (*anyopaque, std.Io, Allocator, []const u8, SourceVersion) bool = null,
    /// Returns caller-owned bytes. Only a stable disk read sets observed.
    readVersionedFn: ?*const fn (*anyopaque, std.Io, Allocator, Allocator, []const u8, usize, *const Trace, ?SourceSnapshot, *?SourceVersion) FsError!LoadedModule = null,
    destroyFn: *const fn (*anyopaque, Allocator) void,
    readFn: *const fn (*anyopaque, std.Io, Allocator, Allocator, []const u8, usize, *const Trace) FsError!LoadedModule,
    readStatFn: *const fn (*anyopaque, std.Io, Allocator, Allocator, []const u8, usize, *const Trace) FsError!LoadedModuleWithStat,

    pub fn deinit(self: ReadFileCache, allocator: Allocator) void {
        self.destroyFn(self.context, allocator);
    }
    pub fn readFile(self: ReadFileCache, io: std.Io, a: Allocator, contents: Allocator, path: []const u8, limit: usize, trace: *const Trace) FsError!LoadedModule {
        return self.readFn(self.context, io, a, contents, path, limit, trace);
    }
    pub fn readFileWithStat(self: ReadFileCache, io: std.Io, a: Allocator, contents: Allocator, path: []const u8, limit: usize, trace: *const Trace) FsError!LoadedModuleWithStat {
        return self.readStatFn(self.context, io, a, contents, path, limit, trace);
    }

    pub fn create(comptime Cache: type, allocator: Allocator) !ReadFileCache {
        return createInitialized(allocator, Cache{});
    }

    pub fn createInitialized(allocator: Allocator, initial: anytype) !ReadFileCache {
        const Cache = @TypeOf(initial);
        const Bridge = struct {
            fn get(ctx: *anyopaque) *Cache {
                return @ptrCast(@alignCast(ctx));
            }
            fn destroy(ctx: *anyopaque, a: Allocator) void {
                get(ctx).deinit(a);
                a.destroy(get(ctx));
            }
            fn read(ctx: *anyopaque, io: std.Io, a: Allocator, contents: Allocator, path: []const u8, limit: usize, trace: *const Trace) FsError!LoadedModule {
                return get(ctx).readFile(io, a, contents, path, limit, trace);
            }
            fn readVersioned(ctx: *anyopaque, io: std.Io, a: Allocator, contents: Allocator, path: []const u8, limit: usize, trace: *const Trace, hint: ?SourceSnapshot, observed: *?SourceVersion) FsError!LoadedModule {
                return get(ctx).readVersioned(io, a, contents, path, limit, trace, hint, observed);
            }
            fn matchesVersion(ctx: *anyopaque, io: std.Io, a: Allocator, path: []const u8, version: SourceVersion) bool {
                return get(ctx).matchesVersion(io, a, path, version);
            }
            fn readStat(ctx: *anyopaque, io: std.Io, a: Allocator, contents: Allocator, path: []const u8, limit: usize, trace: *const Trace) FsError!LoadedModuleWithStat {
                return get(ctx).readFileWithStat(io, a, contents, path, limit, trace);
            }
        };
        const cache = try allocator.create(Cache);
        cache.* = initial;
        return .{
            .context = cache,
            .destroyFn = Bridge.destroy,
            .matchesVersionFn = if (@hasDecl(Cache, "matchesVersion")) Bridge.matchesVersion else null,
            .readVersionedFn = if (@hasDecl(Cache, "readVersioned")) Bridge.readVersioned else null,
            .readFn = Bridge.read,
            .readStatFn = Bridge.readStat,
        };
    }
};

pub const FileSystem = struct {
    context: *const anyopaque,
    table: *const VTable,
    const VTable = struct {
        newCache: *const fn (*const anyopaque, Allocator) ?ReadFileCache,
        readFile: *const fn (*const anyopaque, std.Io, Allocator, []const u8, usize) FsError!LoadedModule,
        readFileWithStat: *const fn (*const anyopaque, std.Io, Allocator, []const u8, usize) FsError!LoadedModuleWithStat,
        statFile: *const fn (*const anyopaque, std.Io, []const u8) FsError!FileStat,
        access: *const fn (*const anyopaque, std.Io, []const u8) FsError!void,
        realpath: *const fn (*const anyopaque, std.Io, Allocator, []const u8) FsError![]const u8,
        listDir: *const fn (*const anyopaque, std.Io, Allocator, []const u8) FsError![]DirEntry,
    };

    /// A stable backend object must outlive all caches and workers using it.
    pub fn init(backend: anytype) FileSystem {
        const Backend = @typeInfo(@TypeOf(backend)).pointer.child;
        const Adapter = struct {
            fn get(ctx: *const anyopaque) *const Backend {
                return @ptrCast(@alignCast(ctx));
            }
            fn newCache(ctx: *const anyopaque, a: Allocator) ?ReadFileCache {
                return if (@hasDecl(Backend, "newCache")) get(ctx).newCache(a) else null;
            }
            fn readFile(ctx: *const anyopaque, io: std.Io, alloc: Allocator, path: []const u8, limit: usize) FsError!LoadedModule {
                return get(ctx).readFile(io, alloc, path, limit);
            }
            fn readFileWithStat(ctx: *const anyopaque, io: std.Io, alloc: Allocator, path: []const u8, limit: usize) FsError!LoadedModuleWithStat {
                return get(ctx).readFileWithStat(io, alloc, path, limit);
            }
            fn statFile(ctx: *const anyopaque, io: std.Io, path: []const u8) FsError!FileStat {
                return get(ctx).statFile(io, path);
            }
            fn access(ctx: *const anyopaque, io: std.Io, path: []const u8) FsError!void {
                return get(ctx).access(io, path);
            }
            fn realpath(ctx: *const anyopaque, io: std.Io, alloc: Allocator, path: []const u8) FsError![]const u8 {
                return get(ctx).realpath(io, alloc, path);
            }
            fn listDir(ctx: *const anyopaque, io: std.Io, alloc: Allocator, path: []const u8) FsError![]DirEntry {
                return get(ctx).listDir(io, alloc, path);
            }
            const vtable = VTable{ .newCache = @This().newCache, .readFile = @This().readFile, .readFileWithStat = @This().readFileWithStat, .statFile = @This().statFile, .access = @This().access, .realpath = @This().realpath, .listDir = @This().listDir };
        };
        return .{ .context = @ptrCast(backend), .table = &Adapter.vtable };
    }
    pub fn sameBackend(self: FileSystem, other: FileSystem) bool {
        return self.context == other.context and self.table == other.table;
    }
    pub fn newCache(self: FileSystem, a: Allocator) ?ReadFileCache {
        return self.table.newCache(self.context, a);
    }
    pub fn readBytes(self: FileSystem, io: std.Io, alloc: Allocator, path: []const u8, limit: usize) FsError![]const u8 {
        return (try self.readFile(io, alloc, path, limit)).contents;
    }
    pub fn readFile(self: FileSystem, io: std.Io, alloc: Allocator, path: []const u8, limit: usize) FsError!LoadedModule {
        return self.table.readFile(self.context, io, alloc, path, limit);
    }
    pub fn readFileWithStat(self: FileSystem, io: std.Io, alloc: Allocator, path: []const u8, limit: usize) FsError!LoadedModuleWithStat {
        return self.table.readFileWithStat(self.context, io, alloc, path, limit);
    }
    pub fn statFile(self: FileSystem, io: std.Io, path: []const u8) FsError!FileStat {
        return self.table.statFile(self.context, io, path);
    }
    pub fn access(self: FileSystem, io: std.Io, path: []const u8) FsError!void {
        return self.table.access(self.context, io, path);
    }
    pub fn realpath(self: FileSystem, io: std.Io, alloc: Allocator, path: []const u8) FsError![]const u8 {
        return self.table.realpath(self.context, io, alloc, path);
    }
    pub fn listDir(self: FileSystem, io: std.Io, alloc: Allocator, path: []const u8) FsError![]DirEntry {
        return self.table.listDir(self.context, io, alloc, path);
    }
};
