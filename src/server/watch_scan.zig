//! watchFolders 루트를 재귀 스캔하는 공통 walker.
//!
//! CLI watch(mtime 폴링)와 NAPI watch(TrackedFileSet) 두 구현이 같은 필터링 규칙을
//! 쓰기 위해 여기로 추출. 저장소 타입이 달라 실제 "어디에 저장할지"는 visitor 콜백에
//! 위임한다.

const std = @import("std");
const bundler = @import("../bundler/mod.zig");
const matchGlob = bundler.resolve_cache.matchGlob;

/// Resolve the existing prefix even for future roots. This keeps relative
/// roots and symlinked parents in the same namespace as graph and disk paths.
pub fn resolveRoot(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (path.len == 0) return error.NotFound;
    var prefix = path;
    while (true) {
        const real = bundler.fs.realpath(io, allocator, if (prefix.len == 0) "." else prefix) catch |err| {
            if (prefix.len == 0 or (err != error.NotFound and err != error.NotDirectory)) return err;
            prefix = std.fs.path.dirname(prefix) orelse if (std.fs.path.isAbsolute(prefix)) return err else "";
            continue;
        };
        if (prefix.len == path.len) return real;
        defer allocator.free(real);
        const separators = if (std.fs.path.sep == '/') "/" else "/\\";
        const suffix = std.mem.trimStart(u8, path[prefix.len..], separators);
        return std.fs.path.resolveAlloc(allocator, &.{ real, suffix });
    }
}

/// Only explicit folder subscriptions exclude the watcher's own writes and
/// paths owned by the host's restart logic.
/// Graph inputs always retain their subscriptions, including failed outputs.
pub const Outputs = struct {
    paths: std.StringHashMapUnmanaged(void) = .empty,
    allocator: std.mem.Allocator,
    /// Contents and state of the files the last builds wrote.
    kept: bundler.DiskOutput.Kept,

    pub fn init(allocator: std.mem.Allocator) Outputs {
        return .{ .allocator = allocator, .kept = .{ .allocator = allocator } };
    }

    pub fn deinit(self: *Outputs) void {
        self.kept.deinit();
        var it = self.paths.keyIterator();
        while (it.next()) |name| self.allocator.free(name.*);
        self.paths.deinit(self.allocator);
    }

    pub fn record(self: *Outputs, io: std.Io, name: []const u8) void {
        self.exclude(bundler.fs.realpath(io, self.allocator, name) catch return);
    }

    pub fn excludeRestartInput(self: *Outputs, io: std.Io, name: []const u8) void {
        self.exclude(resolveRoot(io, self.allocator, name) catch return);
    }

    fn exclude(self: *Outputs, path: []const u8) void {
        const slot = self.paths.getOrPut(self.allocator, path) catch {
            self.allocator.free(path);
            return;
        };
        if (slot.found_existing) self.allocator.free(path);
    }

    pub fn recordWrites(self: *Outputs, disk: *const bundler.DiskOutput) void {
        for (disk.files.items[0..disk.written_count]) |file| self.record(disk.io, file.name);
    }
};

pub const Filter = struct {
    /// 지정되면 최소 하나와 매칭되어야 통과. 비어있으면 모두 통과.
    include: []const []const u8 = &.{},
    /// 하나라도 매칭되면 제외.
    exclude: []const []const u8 = &.{},
};

/// 경로 세그먼트가 node_modules/.git인 경우 true. 부분문자열 아닌 '/' 경계 매칭.
pub fn hasSkippedSegment(rel: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "node_modules")) return true;
        if (std.mem.eql(u8, seg, ".git") or std.mem.startsWith(u8, seg, ".zntc-")) return true;
    }
    return false;
}

pub fn passesFilter(rel: []const u8, filter: Filter) bool {
    if (filter.include.len > 0) {
        var any = false;
        for (filter.include) |pat| if (matchGlob(pat, rel)) {
            any = true;
            break;
        };
        if (!any) return false;
    }
    for (filter.exclude) |pat| if (matchGlob(pat, rel)) return false;
    return true;
}

/// A file can be owned both by the graph and by an explicit watch folder.
/// Losing its last graph edge must not discard the folder subscription.
pub fn includesPath(root: []const u8, path: []const u8, filter: Filter) bool {
    const prefix = std.mem.trimEnd(u8, root, "/\\");
    if (path.len <= prefix.len or !std.mem.startsWith(u8, path, prefix)) return false;
    if (path[prefix.len] != '/' and path[prefix.len] != '\\') return false;
    const rel = path[prefix.len + 1 ..];
    return rel.len != 0 and !hasSkippedSegment(rel) and passesFilter(rel, filter);
}

/// Folders a user watches besides the inputs of the graph.
pub const Folders = struct {
    roots: []const []const u8 = &.{},
    filter: Filter = .{},

    /// Whether a file stays watched after the graph dropped it. Our own output never does.
    pub fn own(self: Folders, path: []const u8, outputs: *const Outputs) bool {
        if (outputs.paths.contains(path)) return false;
        for (self.roots) |root| if (includesPath(root, path, self.filter)) return true;
        return false;
    }
};

test "watch folder ownership respects path boundaries and filters" {
    const filter: Filter = .{ .include = &.{"*.json"}, .exclude = &.{"ignored.json"} };
    try std.testing.expect(includesPath("/app/", "/app/a.json", filter));
    try std.testing.expect(!includesPath("/app", "/app/a.js", filter));
    try std.testing.expect(!includesPath("/app", "/app/ignored.json", filter));
    try std.testing.expect(!includesPath("/app", "/app2/a.json", filter));
    try std.testing.expect(!includesPath("/app", "/app/node_modules/a.json", .{}));
}

/// `root` 아래 파일을 재귀 스캔, 폴더와 필터를 통과한 파일마다 `visit(ctx, full_path, kind)` 호출.
/// visitor는 `true` 반환 시 `full_path` 메모리 소유권을 가져간다 (walker는 free 안 함).
/// `false` 반환 시 walker가 즉시 free — transient view로만 사용할 때 유용.
pub fn scanRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    filter: Filter,
    outputs: *const Outputs,
    context: anytype,
    comptime visit: fn (ctx: @TypeOf(context), full_path: []const u8, kind: std.Io.File.Kind) bool,
) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walkSelectively(allocator);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (hasSkippedSegment(entry.basename)) continue;
        if (entry.kind == .directory) {
            try walker.enter(io, entry);
        } else if (entry.kind != .file or !passesFilter(entry.path, filter)) continue;

        const full_path = try std.fs.path.join(allocator, &.{ root, entry.path });
        if (outputs.paths.contains(full_path) or !visit(context, full_path, entry.kind))
            allocator.free(full_path);
    }
}

/// Whether `path` was written at `since` or later, or deleted if it `existed`. In a folder that means
/// that an entry came or went, so a deleted file has changed its folder. A virtual module has none.
pub fn changedSince(io: std.Io, path: []const u8, since: i96, existed: bool) bool {
    if (since == std.math.maxInt(i96)) return false;
    const folder = if (existed) std.fs.path.dirname(path) else null;
    const time = changeTime(io, path) orelse changeTime(io, folder orelse return false) orelse return false;
    return time >= since;
}

fn changeTime(io: std.Io, path: []const u8) ?i96 {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return stat.ctime.toNanoseconds();
}

test "hasSkippedSegment: '/' 경계 매칭" {
    const t = std.testing;
    try t.expect(hasSkippedSegment("a/node_modules/b.js"));
    try t.expect(hasSkippedSegment("node_modules/x.js"));
    try t.expect(hasSkippedSegment(".git/HEAD"));
    try t.expect(!hasSkippedSegment("my_node_modules_doc.txt"));
    try t.expect(!hasSkippedSegment("src/.gitignore"));
    try t.expect(hasSkippedSegment("src/.zntc-temp/file.js"));
    try t.expect(hasSkippedSegment("src\\node_modules\\a.js"));
}

test "passesFilter: include/exclude 조합" {
    const t = std.testing;
    const f1: Filter = .{};
    try t.expect(passesFilter("a.ts", f1));

    const f2: Filter = .{ .include = &.{"*.ts"} };
    try t.expect(passesFilter("a.ts", f2));
    try t.expect(!passesFilter("a.js", f2));

    const f3: Filter = .{ .exclude = &.{"*.test.ts"} };
    try t.expect(passesFilter("a.ts", f3));
    try t.expect(!passesFilter("a.test.ts", f3));
}
