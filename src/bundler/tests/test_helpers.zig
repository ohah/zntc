const std = @import("std");
pub const inputs = @import("../composition.zig").default_inputs;
pub const filesystem = inputs.filesystem;
const spin = @import("../../util/spin_lock.zig");
const Bundler = @import("../composition.zig").Bundler;
const BundleResult = @import("../composition.zig").BundleResult;
const BundleOptions = @import("../composition.zig").BundleOptions;
const IncrementalBundler = @import("../composition.zig").incremental.IncrementalBundler;
const profile = @import("../../profile.zig");
const resolve_cache_mod = @import("../domain/dependency/resolve_cache.zig");
const OutputFile = @import("../domain/emission/emitter.zig").OutputFile;

/// 테스트용 번들 결과 wrapper: arena 가 linker 관련 로컬 할당의 수명을 보장.
pub const Bundled = struct {
    arena: std.heap.ArenaAllocator,
    result: BundleResult,

    pub fn code(self: *const Bundled) []const u8 {
        return self.result.output;
    }

    pub fn deinit(self: *Bundled) void {
        self.result.deinit(self.arena.child_allocator);
        self.arena.deinit();
    }
};

/// Keep the graph with its output to check calls to private wrappers by
/// the exact module that owns them. The fixtures use unminified names.
pub const GraphBundle = struct {
    cache: resolve_cache_mod.ResolveCache,
    graph: @import("../domain/graph/graph.zig").ModuleGraph,
    result: BundleResult,

    pub fn build(self: *GraphBundle, options: BundleOptions) ![]const u8 {
        const a = std.testing.allocator;
        self.cache = Bundler.initResolveCacheFromOptions(a, options);
        errdefer self.cache.deinit();
        self.graph = .init(a, &self.cache);
        errdefer self.graph.deinit();
        var b = Bundler.initWithGraph(a, options, &self.cache, &self.graph);
        defer b.deinit();
        self.result = try b.bundle(std.testing.io);
        errdefer self.result.deinit(a);
        try std.testing.expect(!self.result.hasErrors());
        return self.result.output;
    }

    pub fn deinit(self: *GraphBundle) void {
        self.result.deinit(std.testing.allocator);
        self.graph.deinit();
        self.cache.deinit();
    }

    pub fn module(self: *const GraphBundle, tmp: *std.testing.TmpDir, rel: []const u8) !*const @import("../domain/graph/module.zig").Module {
        const path = try absPath(tmp, rel);
        defer std.testing.allocator.free(path);
        const index = self.graph.path_to_module.get(path) orelse return error.MissingModule;
        return self.graph.getModule(index) orelse error.MissingModule;
    }
};

/// A short private name can also be the suffix of a different identifier.
pub fn countWrapperCalls(output: []const u8, name: []const u8) usize {
    std.debug.assert(name.len != 0);
    var count: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, output, at, name)) |start| {
        at = start + name.len;
        if (start != 0) {
            const prev = output[start - 1];
            if (std.ascii.isAlphanumeric(prev) or prev == '_' or prev == '$') continue;
        }
        if (std.mem.startsWith(u8, output[at..], "()")) count += 1;
    }
    return count;
}

/// tmpDir 의 entry 파일을 IIFE 로 번들링. `extra` 로 scope_hoist / tree_shaking 등 추가 옵션 전달.
/// `entry_points` / `format` 은 헬퍼가 강제로 채우므로 caller 는 나머지 필드만 명시.
pub fn bundleEntry(
    backing: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    entry_name: []const u8,
    extra: anytype,
) !Bundled {
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const arena_alloc = arena.allocator();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena_alloc);
    const entry = try std.fs.path.resolve(arena_alloc, &.{ dp, entry_name });

    var cache = resolve_cache_mod.ResolveCache.init(backing, .{
        .inputs = @import("test_helpers.zig").inputs,
    });
    defer cache.deinit();

    const entries: []const []const u8 = &.{entry};
    var opts: BundleOptions = .{ .entry_points = entries, .format = .iife };
    inline for (@typeInfo(@TypeOf(extra)).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "entry_points")) continue;
        if (comptime std.mem.eql(u8, name, "format")) continue;
        @field(opts, name) = @field(extra, name);
    }

    var bundler = Bundler.initWithResolveCache(backing, opts, &cache);
    defer bundler.deinit();

    const result = try bundler.bundle(std.testing.io);
    return .{ .arena = arena, .result = result };
}

/// 테스트용 헬퍼: tmpDir에 파일 생성 + 내용 쓰기 (부모 디렉토리 자동 생성)
pub fn writeFile(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        dir.createDirPath(std.testing.io, parent) catch {};
    }
    try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

/// 테스트용 헬퍼: tmpDir 상대 경로를 절대 경로로 변환 (caller가 free 해야 함)
/// What the code of a development bundle calls the module with this id.
pub fn devNumber(output: []const u8, id: []const u8) !u32 {
    const close = "\n}, ";
    const name = std.mem.indexOf(u8, output, id) orelse return error.MissingModule;
    const at = (std.mem.indexOfPos(u8, output, name, close) orelse return error.MissingModule) + close.len;
    const end = std.mem.indexOfNonePos(u8, output, at, "0123456789") orelse output.len;
    return std.fmt.parseInt(u32, output[at..end], 10);
}

/// Whether the bundle has `format` with the number of the module, as in "$_{0d}.name".
pub fn hasDevCode(output: []const u8, comptime format: []const u8, id: []const u8) !bool {
    const code = try std.fmt.allocPrint(std.testing.allocator, format, .{try devNumber(output, id)});
    defer std.testing.allocator.free(code);
    return std.mem.indexOf(u8, output, code) != null;
}

pub fn absPath(tmp: *std.testing.TmpDir, rel: []const u8) ![]const u8 {
    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    return try std.fs.path.resolve(std.testing.allocator, &.{ dp, rel });
}

/// code_splitting=true 번들 결과에서 이름이 포함된 청크 존재 확인.
pub fn hasChunk(outs: []const OutputFile, name: []const u8) bool {
    for (outs) |o| {
        if (std.mem.indexOf(u8, o.path, name) != null) return true;
    }
    return false;
}

/// 특정 marker 문자열이 포함된 청크의 path 반환 (없으면 null).
pub fn chunkContaining(outs: []const OutputFile, marker: []const u8) ?[]const u8 {
    for (outs) |o| {
        if (std.mem.indexOf(u8, o.contents, marker) != null) return o.path;
    }
    return null;
}

/// io-free thread-safe allocator wrapper. 0.16 에서 std.heap.ThreadSafeAllocator 가
/// 제거됐는데(std.Thread.Mutex 의존), alloc/free 임계구역이 짧아 io-free 스핀락으로 충분.
/// 0.15 std.heap.ThreadSafeAllocator 와 동일 API(.allocator()).
pub const ThreadSafeAllocator = struct {
    child_allocator: std.mem.Allocator,
    lock: spin.SpinLock = .{},

    pub fn allocator(self: *ThreadSafeAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.lock.lock();
        defer self.lock.unlock();
        return self.child_allocator.rawAlloc(n, alignment, ra);
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.lock.lock();
        defer self.lock.unlock();
        return self.child_allocator.rawResize(buf, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.lock.lock();
        defer self.lock.unlock();
        return self.child_allocator.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.lock.lock();
        defer self.lock.unlock();
        return self.child_allocator.rawFree(buf, alignment, ret_addr);
    }
};

/// 테스트용 헬퍼: ArenaAllocator 를 ThreadSafeAllocator 로 감싸 worker 동시 alloc 보호.
/// bundler worker 가 self.allocator 로 동시 할당하므로 단일 thread arena 는 race.
/// 프로덕션 (bungae) 은 GPA thread-safe 가 기본이라 영향 없음 — 테스트만의 보호.
/// 사용: `var ts = threadSafeArena(&arena); const alloc = ts.allocator();`
pub fn threadSafeArena(arena: *std.heap.ArenaAllocator) ThreadSafeAllocator {
    return .{ .child_allocator = arena.allocator() };
}

/// Execute emitted bytes as a file; virtual IDs may contain NUL bytes.
pub fn expectOutputRuntime(source: []const u8, expected: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "observed.cjs", source);
    const path = try absPath(&tmp, "observed.cjs");
    defer std.testing.allocator.free(path);
    const actual = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", path } });
    defer std.testing.allocator.free(actual.stdout);
    defer std.testing.allocator.free(actual.stderr);
    std.debug.print("OUTPUT_NODE term={any} expected={s} stdout={s} stderr={s}\n", .{ actual.term, expected, actual.stdout, actual.stderr });
    if (actual.term != .exited or actual.term.exited != 0) std.debug.print("output runtime stderr={s}\n", .{actual.stderr});
    try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
    try std.testing.expectEqualStrings("", actual.stderr);
    try std.testing.expectEqualStrings(expected, actual.stdout);
}

/// What one save means for the page of a dev server, without a server.
pub const Rebuilt = union(enum) {
    success: struct {
        /// Borrowed until the next build.
        paths: []const []const u8,
        changed_modules: []const BundleResult.ModuleDevCode,
        graph_changed: bool,
        profile_snapshot: ?profile.ProfileSnapshot = null,
    },
    build_error: []const u8,
    fatal,
};

pub fn rebuildPage(session: *IncrementalBundler, io: std.Io, changed_files: ?*const std.StringHashMapUnmanaged(void)) !Rebuilt {
    const allocator = std.testing.allocator;
    const profiling = profile.anyEnabled();
    defer if (profiling) profile.resetCounters();
    const result = session.build(io, .{ .changed_files = changed_files }) catch |err| switch (err) {
        error.FilesystemOwnerMismatch, error.ResolveCacheOwnerMismatch => return err,
        else => return .fatal,
    };
    defer result.deinit(allocator);
    const snapshot = if (profiling) profile.takeSnapshot() else null;
    const delivery = try session.deliver(&result, .{ .any_input = true });
    if (result.hasErrors()) {
        delivery.deinit(allocator);
        session.settle(null, false);
        return .{ .build_error = try @import("../application/report.zig").overlay(allocator, &result) };
    }
    session.settle(&result, true);
    return .{ .success = .{
        .paths = session.last_paths orelse &.{},
        .changed_modules = delivery.updates orelse &.{},
        .graph_changed = delivery.full or delivery.other_modules,
        .profile_snapshot = snapshot,
    } };
}
