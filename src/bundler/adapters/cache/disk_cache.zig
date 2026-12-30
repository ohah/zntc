//! 디스크 캐시 IO 레이어 — #4438. 캐시 키(u64) → 캐시 파일 atomic read/write.
//!
//! codec(module_codec)이 만든 바이트를 실제 디스크에 영속화하는 순수 IO 레이어다.
//!
//! ## 책임
//! - **샤딩 경로**: key(u64)를 16-hex 로 찍어 2-level(`<root>/<ab>/<cdef0123456789>`)로 나눠
//!   한 디렉토리에 파일이 폭증하는 것을 막는다. 앞 2자리를 디렉토리로 쓰는 흔한 샤딩 방식.
//! - **atomic write**: 각 프로세스가 전용 임시 파일에 쓴 뒤 원자적으로 교체한다.
//!   (**의도적 비-fsync**: rename 전 fsync 를 하지 않는다. 전원손실 시 final 이 zero-length/부분
//!   일 수 있으나, get 이 fail-open + codec checksum 으로 miss→재파싱하므로 정확성 안전. 매 write
//!   fsync 는 write 비용만 늘고 정확성 이득 0이라 트레이드오프상 생략 — 손실=엔트리 1건 재파싱.)
//! - **fail-open get**: 캐시 읽기 실패(없음/권한/손상/크기초과)는 전부 cache miss(`null`)로
//!   degrade 해 재파싱하게 한다 — 캐시는 no-cache 보다 빌드를 더 깨뜨리면 안 된다. 시스템 자원
//!   고갈(`OutOfMemory`)만 전파한다.
//!
//! 한 DiskCache 인스턴스를 여러 스레드가 공유해 동시 호출하려면 thread-safe allocator 를
//! 주입해야 한다(put/get 이 self.allocator 로 임시 경로 문자열을 할당).

const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const codec = @import("../../../util/codec_io.zig");

fn publish(io: Io, path: []const u8, bytes: []const u8) !void {
    var tmp = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, bytes);
    try tmp.replace(io);
}

pub const DiskCache = struct {
    allocator: std.mem.Allocator,
    /// 캐시 루트 디렉토리(`Dir.cwd()` 기준 상대 또는 절대). init 에서 dupe 해 소유.
    root: []const u8,

    pub fn init(allocator: std.mem.Allocator, root_dir: []const u8) std.mem.Allocator.Error!DiskCache {
        return .{ .allocator = allocator, .root = try allocator.dupe(u8, root_dir) };
    }

    /// `root_dir/<build_id:016x>` 를 실제 캐시 루트로 쓴다(컴파일러 버전별 격리). 동시에 같은
    /// `root_dir` 안의 **다른** build_id 디렉토리(16-hex 이름)를 best-effort 삭제(GC). 컴파일러
    /// 버전이 바뀌면 옛 캐시는 키가 달라 영영 안 읽혀 누적되므로(디스크 bloat) 새 버전 init 때
    /// 정리한다. 삭제는 16-hex 디렉토리 이름으로만 게이트(사용자 파일 오삭제 방지)+best-effort.
    /// 동일 바이너리 재빌드는 같은 build_id → 같은 subdir → load hit 유지.
    pub fn initVersioned(allocator: std.mem.Allocator, io: std.Io, root_dir: []const u8, build_id: u64) std.mem.Allocator.Error!DiskCache {
        var hex: [16]u8 = undefined;
        _ = std.fmt.bufPrint(&hex, "{x:0>16}", .{build_id}) catch unreachable; // 16자리 고정
        pruneOtherVersions(io, root_dir, hex[0..]);
        const versioned = try std.fs.path.join(allocator, &[_][]const u8{ root_dir, hex[0..] });
        defer allocator.free(versioned);
        return init(allocator, versioned);
    }

    pub fn deinit(self: *DiskCache) void {
        self.allocator.free(self.root);
    }

    /// key → "<root>/<ab>/<cdef0123456789>" (2-level hex 샤딩). caller 가 free.
    fn pathFor(self: *const DiskCache, allocator: std.mem.Allocator, key: u64) ![]u8 {
        var hex: [16]u8 = undefined;
        _ = std.fmt.bufPrint(&hex, "{x:0>16}", .{key}) catch unreachable; // 16자리 고정
        return std.fs.path.join(allocator, &.{ self.root, hex[0..2], hex[2..16] });
    }

    /// `bytes` 를 key 에 atomic 하게 쓴다(샤드 디렉토리 생성 → 유니크 tmp 쓰기 → rename).
    pub fn put(self: *const DiskCache, io: std.Io, key: u64, bytes: []const u8) !void {
        // final 경로는 get 과 동일하게 pathFor 로 계산(샤딩 로직 단일 소스 — 분기 시 silent miss 방지).
        const final = try self.pathFor(self.allocator, key);
        defer self.allocator.free(final);

        // 샤드 디렉토리 = final 의 부모(`<root>/<ab>`). pathFor 가 항상 shard/name 2-component 라 non-null.
        const shard_dir = std.fs.path.dirname(final) orelse ".";
        try std.Io.Dir.cwd().createDirPath(io, shard_dir); // 멱등(이미 있으면 통과)

        try publish(io, final, bytes);
    }

    pub fn get(self: *const DiskCache, io: std.Io, allocator: std.mem.Allocator, key: u64, max_bytes: usize) !?[]u8 {
        const path = try self.pathFor(self.allocator, key);
        defer self.allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(max_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return err, // 자원 고갈은 캐시 문제 아님 → 전파
            else => null, // 그 외 모든 read 실패는 cache miss → 재파싱
        };
    }

    // The input manifest and output files are replaced independently.
    // A reader checks each key before allocating the corresponding payload.
    const bundle_dir = "bundle";
    const bundle: Slot = .{ .file = "latest-v1", .limit = 128 * 1024 * 1024 };
    const page_inputs: Slot = .{ .file = "inputs-v1", .limit = 64 * 1024 * 1024 };
    const Header = extern struct { key: [32]u8, checksum: [32]u8 };

    const Slot = struct {
        file: []const u8,
        limit: u64,

        fn validLength(self: Slot, len: u64) bool {
            return len != 0 and len <= self.limit;
        }
    };

    fn bundleChecksum(key: [32]u8, bytes: []const u8) [32]u8 {
        var digest: [32]u8 = undefined;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(&key);
        hash.update(bytes);
        hash.final(&digest);
        return digest;
    }

    fn openBundleDir(self: *const DiskCache, io: Io, create: bool) !Io.Dir {
        if (create) try Io.Dir.cwd().createDirPath(io, self.root);
        const root = try Io.Dir.cwd().openDir(io, self.root, .{ .follow_symlinks = false });
        defer root.close(io);
        if (create) root.createDir(io, bundle_dir, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        return root.openDir(io, bundle_dir, .{ .follow_symlinks = false });
    }

    pub fn storeBundle(self: *const DiskCache, io: Io, key: [32]u8, payload: anytype) !void {
        return self.storeSlot(io, bundle, key, payload);
    }

    pub fn storePageInputs(self: *const DiskCache, io: Io, key: [32]u8, payload: anytype) !void {
        return self.storeSlot(io, page_inputs, key, payload);
    }

    fn storeSlot(self: *const DiskCache, io: Io, slot: Slot, key: [32]u8, payload: anytype) !void {
        const dir = try self.openBundleDir(io, true);
        defer dir.close(io);
        var tmp = try dir.createFileAtomic(io, slot.file, .{ .replace = true });
        defer tmp.deinit(io);
        // Write the header last. A partial encode never replaces the old
        // slot, and no allocation is proportional to the size of the page.
        var file = tmp.file.writer(io, &.{});
        file.pos = @sizeOf(Header);
        var buffer: [16 * 1024]u8 = undefined;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(&key);
        var sink = file.interface.hashed(hash, &buffer);
        try payload.writeTo(&sink.writer);
        try sink.writer.flush();
        try file.interface.flush();
        if (!slot.validLength(file.pos - @sizeOf(Header))) return;
        const header: Header = .{ .key = key, .checksum = sink.hasher.finalResult() };
        try tmp.file.writePositionalAll(io, std.mem.asBytes(&header), 0);
        try tmp.replace(io);
    }

    pub fn loadBundle(self: *const DiskCache, io: Io, allocator: Allocator, key: [32]u8) !?[]u8 {
        return self.loadSlot(io, bundle, allocator, key);
    }

    pub fn loadPageInputs(self: *const DiskCache, io: Io, allocator: Allocator, key: [32]u8) !?[]u8 {
        return self.loadSlot(io, page_inputs, allocator, key);
    }

    fn loadSlot(self: *const DiskCache, io: Io, slot: Slot, allocator: Allocator, key: [32]u8) !?[]u8 {
        const dir = try self.openBundleDir(io, false);
        defer dir.close(io);
        // Avoid opening a pipe or following a link in a damaged slot.
        if ((try dir.statFile(io, slot.file, .{ .follow_symlinks = false })).kind != .file) return null;
        const file = try dir.openFile(io, slot.file, .{ .allow_directory = false, .follow_symlinks = false });
        defer file.close(io);
        // The slot can be replaced at any point. Use only this open file
        // for its size, header and payload, including during concurrent writes.
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.size < @sizeOf(Header)) return null;
        const len = stat.size - @sizeOf(Header);
        if (!slot.validLength(len)) return null;
        var header: Header = undefined;
        if (try file.readPositionalAll(io, std.mem.asBytes(&header), 0) != @sizeOf(Header)) return null;
        if (!std.mem.eql(u8, &header.key, &key)) return null;
        const bytes = try allocator.alloc(u8, @intCast(len));
        errdefer allocator.free(bytes);
        if (try file.readPositionalAll(io, bytes, @sizeOf(Header)) != bytes.len or
            !std.mem.eql(u8, &header.checksum, &bundleChecksum(key, bytes)))
        {
            allocator.free(bytes);
            return null;
        }
        return bytes;
    }

    test "disk_cache: bundle slots reject corrupt keys, checksums and payloads, including truncation" {
        const t = std.testing;
        const io = t.io;
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
        defer t.allocator.free(root);
        var cache = try DiskCache.init(t.allocator, root);
        defer cache.deinit();
        try t.expectEqual(128 * 1024 * 1024, bundle.limit);
        try t.expectEqual(64 * 1024 * 1024, page_inputs.limit);
        for ([_]Slot{ bundle, page_inputs }) |slot| try cache.checkCorruptSlot(io, slot);
    }

    fn checkCorruptSlot(cache: *const DiskCache, io: Io, slot: Slot) !void {
        const t = std.testing;
        try t.expect(!slot.validLength(0));
        try t.expect(slot.validLength(slot.limit));
        try t.expect(!slot.validLength(slot.limit + 1));
        try t.expect(!slot.validLength(std.math.maxInt(u64)));

        const key: [32]u8 = @splat(9);
        const Payload = struct {
            fail: bool,
            pub fn writeTo(self: @This(), w: *Io.Writer) !void {
                if (self.fail) {
                    try w.writeAll("new incomplete content");
                    try w.flush();
                    return error.Interrupted;
                }
                try w.writeAll("content");
            }
        };
        try cache.storeSlot(io, slot, key, Payload{ .fail = false });
        try t.expectError(error.Interrupted, cache.storeSlot(io, slot, key, Payload{ .fail = true }));
        const preserved = (try cache.loadSlot(io, slot, t.allocator, key)).?;
        defer t.allocator.free(preserved);
        try t.expectEqualStrings("content", preserved);
        const dir = try cache.openBundleDir(io, false);
        defer dir.close(io);
        const file = try dir.openFile(io, slot.file, .{ .mode = .read_write });
        defer file.close(io);
        for ([_]u64{ @offsetOf(Header, "key"), @offsetOf(Header, "checksum"), @sizeOf(Header) }) |offset| {
            var byte: [1]u8 = undefined;
            try t.expectEqual(1, try file.readPositionalAll(io, &byte, offset));
            try file.writePositionalAll(io, &.{byte[0] ^ 1}, offset);
            var requested = key;
            if (offset == 0) requested[0] ^= 1;
            try t.expect((try cache.loadSlot(io, slot, t.allocator, requested)) == null);
            try file.writePositionalAll(io, &byte, offset);
        }
        try file.setLength(io, @sizeOf(Header) + 2);
        try t.expect((try cache.loadSlot(io, slot, t.allocator, key)) == null);
        try file.setLength(io, @sizeOf(Header) - 1);
        try t.expect((try cache.loadSlot(io, slot, t.allocator, key)) == null);
    }
};

/// `root_dir` 안의 16-hex 디렉토리 중 `current_hex` 가 아닌 것을 삭제(다른 컴파일러 버전 캐시 GC).
/// best-effort: 루트 부재/권한/삭제 실패는 전부 무시(캐시 정리가 빌드를 막으면 안 됨). 16-hex
/// 이름 게이트로 사용자 파일/디렉토리는 건드리지 않는다.
fn pruneOtherVersions(io: std.Io, root_dir: []const u8, current_hex: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(io, root_dir, .{ .iterate = true }) catch return; // 루트 없음/권한 → skip
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return) |entry| {
        if (entry.kind != .directory) continue;
        if (!isHex16(entry.name)) continue;
        if (std.mem.eql(u8, entry.name, current_hex)) continue;
        dir.deleteTree(io, entry.name) catch {}; // best-effort
    }
}

/// 정확히 16자리 소문자 hex 인지(캐시 build_id 디렉토리 이름 형식 — 삭제 게이트).
fn isHex16(name: []const u8) bool {
    if (name.len != 16) return false;
    for (name) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

/// Thousands of tiny module reads can cost more than parsing the sources.
/// Workers borrow immutable slices until they join. Publish only changed
/// packs, once per build.
pub const ModulePacks = struct {
    const Packs = @This();
    const Bucket = @import("module_packs.zig");
    const max_item = Bucket.max_item;
    const bucket_count = Bucket.bucket_count;
    const row_header = Bucket.row_header;
    allocator: Allocator,
    root: []const u8,
    // Original files and staged bytes are borrowed through discovery only.
    // Keep their backing independent of the small, resizable index tables.
    payload_allocator: ?Allocator = null,
    prefix: enum { modules, sources } = .modules,
    buckets: [bucket_count]Bucket = @splat(.{}),

    // A miss in a pack only needs an individual file lookup if its
    // two-digit shard can exist. Start conservatively for unindexed stores.
    loose_shards: [256]std.atomic.Value(bool) = @splat(.init(true)),

    /// Called once before sharing the store with workers. An incomplete
    /// listing must not hide any existing shard. Include symlinks and
    /// upper-case names for filesystems with case-insensitive lookup.
    pub fn indexLooseFiles(self: *Packs, io: Io) void {
        var dir = Io.Dir.cwd().openDir(io, self.root, .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound) self.loose_shards = @splat(.init(false));
            return;
        };
        defer dir.close(io);
        var found: [256]std.atomic.Value(bool) = @splat(.init(false));
        var it = dir.iterate();
        while (it.next(io) catch return) |entry| {
            if (entry.name.len != 2) continue;
            const hi = std.fmt.charToDigit(entry.name[0], 16) catch continue;
            const lo = std.fmt.charToDigit(entry.name[1], 16) catch continue;
            found[hi * 16 + lo] = .init(true);
        }
        self.loose_shards = found;
    }

    // A new file from a scan worker becomes visible to its peers as soon
    // as publication finishes. Other processes' additions can wait until
    // the next build, just like additions to packs already opened here.
    pub fn recordLooseFile(self: *Packs, key: u64) void {
        self.loose_shards[@intCast(key >> 56)].store(true, .release);
    }

    pub fn mayHaveLooseFile(self: *const Packs, key: u64) bool {
        return self.loose_shards[@intCast(key >> 56)].load(.acquire);
    }

    fn fileName(self: *const Packs, n: usize, storage: *[std.fs.max_path_bytes]u8) ![]const u8 {
        return std.fmt.bufPrint(storage, "{s}{c}{s}-v1-{x:0>2}", .{ self.root, std.fs.path.sep, @tagName(self.prefix), n });
    }

    fn payloadAllocator(self: *const Packs) Allocator {
        return self.payload_allocator orelse self.allocator;
    }

    fn acquire(self: *Packs, io: Io, key: u64) *Bucket {
        const number: usize = @intCast(key % bucket_count);
        const bucket = &self.buckets[number];
        bucket.mutex.lockUncancelable(io);
        if (!bucket.opened) {
            bucket.opened = true;
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = self.fileName(number, &buf) catch return bucket;
            const backing = self.payloadAllocator();
            const data = Io.Dir.cwd().readFileAlloc(io, path, backing, .limited(Bucket.max_bucket)) catch return bucket;
            bucket.decode(self.allocator, data, number) catch backing.free(data);
        }
        return bucket;
    }

    pub fn get(self: *Packs, io: Io, key: u64) ?[]const u8 {
        const cached = &self.buckets[@intCast(key % bucket_count)];
        if (cached.read_only.load(.acquire)) return cached.disk_rows.get(key);

        const bucket = self.acquire(io, key);
        defer bucket.mutex.unlock(io);
        return bucket.pending.get(key) orelse bucket.disk_rows.get(key);
    }

    /// Large modules and excess entries retain the individual file path.
    pub fn put(self: *Packs, io: Io, key: u64, bytes: []const u8) !bool {
        if (bytes.len == 0 or bytes.len > max_item) return false;
        const bucket = self.acquire(io, key);
        defer bucket.mutex.unlock(io);
        if (bucket.pending.contains(key)) return true;
        const original = bucket.disk_rows.get(key);
        const next_size = if (original) |old| blk: {
            if (std.mem.eql(u8, old, bytes)) return true;
            break :blk bucket.size - old.len + bytes.len;
        } else blk: {
            if (bucket.row_count == Bucket.max_rows) return false;
            break :blk bucket.size + row_header + bytes.len;
        };
        if (next_size > Bucket.max_bucket) return false;

        // A failed repair leaves the original lookup path intact. Never
        // change a published table, even after turning off lock-free reads.
        try bucket.pending.ensureUnusedCapacity(self.allocator, 1);
        const copy = try bucket.stage(self.payloadAllocator(), bytes);
        bucket.pending.putAssumeCapacityNoClobber(key, copy);
        if (original == null) bucket.row_count += 1;
        bucket.size = next_size;
        bucket.dirty = true;
        if (bucket.pending.count() == 1) bucket.read_only.store(false, .release);
        return true;
    }

    /// Discovery has joined all readers and writers. Each dirty bucket
    /// has a distinct filename, and each task owns its encoding buffer.
    pub fn flush(self: *Packs, io: Io) void {
        var dirty: [bucket_count]usize = undefined;
        var count: usize = 0;
        var total: usize = 0;
        for (&self.buckets, 0..) |*bucket, n| {
            if (!bucket.dirty) continue;
            dirty[count] = n;
            count += 1;
            total += bucket.size;
        }
        if (count == 0) return;
        Io.Dir.cwd().createDirPath(io, self.root) catch return;
        if (count < 8 or total < 256 * 1024) {
            for (dirty[0..count]) |n| self.flushOne(io, n, self.allocator);
            return;
        }

        // Limit peak encoding space to four buckets, including the caller.
        // Page-backed temporary storage avoids concurrently touching a
        // caller-supplied allocator and returns the pages before linking.
        const lanes = 4;
        const Task = struct {
            fn run(packs: *Packs, runtime: Io, pending: []const usize, lane: usize) void {
                var i = lane;
                while (i < pending.len) : (i += lanes) {
                    packs.flushOne(runtime, pending[i], std.heap.page_allocator);
                }
            }
        };
        var group: Io.Group = .init;
        for (1..lanes) |lane| group.async(io, Task.run, .{ self, io, dirty[0..count], lane });
        Task.run(self, io, dirty[0..count], 0);
        group.await(io) catch {};
    }

    fn flushOne(self: *Packs, io: Io, n: usize, scratch: Allocator) void {
        const bucket = &self.buckets[n];
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.fileName(n, &buf) catch return;
        const bytes = bucket.encode(scratch) catch return;
        defer scratch.free(bytes);
        publish(io, path, bytes) catch return;
        bucket.dirty = false;
    }

    pub fn deinit(self: *Packs) void {
        for (&self.buckets) |*bucket| bucket.deinit(self.allocator, self.payloadAllocator());
    }

    // Exercise the internal pack lanes with gaps and a single failed write.
    test "workers that publish module packs isolate failures and finish before reopening" {
        const a = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(path);
        var packs: Packs = .{ .allocator = a, .root = path };
        defer packs.deinit();
        var data: [16 * 1024]u8 = undefined;
        for (0..32) |i| {
            @memset(&data, @intCast(i));
            try std.testing.expect(try packs.put(io, 2 * i, &data));
        }
        try tmp.dir.createDir(io, "modules-v1-06", .default_dir);
        packs.flush(io);
        for (&packs.buckets, 0..) |*bucket, i| try std.testing.expectEqual(i == 6, bucket.dirty);
        try tmp.dir.deleteDir(io, "modules-v1-06");
        packs.flush(io);
        var reopened: Packs = .{ .allocator = a, .root = path };
        defer reopened.deinit();
        for (0..32) |i| {
            @memset(&data, @intCast(i));
            try std.testing.expectEqualSlices(u8, &data, reopened.get(io, 2 * i).?);
            try std.testing.expect(reopened.get(io, 2 * i + 1) == null);
        }
    }

    test "disk_cache: module packs keep immutable rows across growth, flush and reopen" {
        const a = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(path);
        {
            var p: Packs = .{ .allocator = a, .root = path };
            defer p.deinit();
            try std.testing.expect(p.get(io, 7) == null);
            try std.testing.expect(try p.put(io, 7, "first"));
            const first = p.get(io, 7).?;
            for (1..100) |i| try std.testing.expect(try p.put(io, 7 + bucket_count * i, "more"));
            try std.testing.expectEqualStrings("first", first);
            try std.testing.expect(p.get(io, 8) == null);
            p.flush(io);
            try std.testing.expect(!p.buckets[7].dirty);
        }
        var p: Packs = .{ .allocator = a, .root = path };
        defer p.deinit();
        try std.testing.expectEqualStrings("first", p.get(io, 7).?);
        try std.testing.expectEqualStrings("more", p.get(io, 7 + 99 * bucket_count).?);
        try std.testing.expect(try p.put(io, 7, "first"));
        try std.testing.expect(!p.buckets[7].dirty);
        try std.testing.expect(p.buckets[7].read_only.load(.acquire));
        const original = p.get(io, 7).?;
        try std.testing.expect(try p.put(io, 7, "reparsed value"));
        try std.testing.expectEqualStrings("first", original);
        try std.testing.expectEqualStrings("reparsed value", p.get(io, 7).?);
        p.flush(io);
        const large = try a.alloc(u8, max_item + 1);
        defer a.free(large);
        @memset(large, 0);
        try std.testing.expect(!try p.put(io, 8, large));
        try std.testing.expect(p.get(io, 8) == null);
    }

    test "disk_cache: concurrent readers keep immutable pack rows through repair and growth" {
        const a = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(path);
        {
            var seed: Packs = .{ .allocator = a, .root = path };
            defer seed.deinit();
            try std.testing.expect(try seed.put(io, 0, "first"));
            try std.testing.expect(try seed.put(io, bucket_count, "untouched"));
            seed.flush(io);
        }

        const Reader = struct {
            started: Io.Event = .unset,
            finished: Io.Event = .unset,
            ok: bool = false,

            fn run(self: *@This(), packs: *Packs) void {
                const first = packs.get(std.testing.io, 0);
                self.started.set(std.testing.io);
                // A lookup racing the writer can observe either complete row.
                for (0..256) |_| {
                    const bytes = packs.get(std.testing.io, 0) orelse return;
                    if (!std.mem.eql(u8, bytes, "first") and !std.mem.eql(u8, bytes, "replacement")) return;
                    if (!std.mem.eql(u8, packs.get(std.testing.io, bucket_count) orelse return, "untouched")) return;
                }
                self.finished.waitUncancelable(std.testing.io);
                // A previously issued slice survives, while a new lookup
                // synchronized with the writer must see the replacement.
                self.ok = std.mem.eql(u8, first orelse return, "first") and
                    std.mem.eql(u8, packs.get(std.testing.io, 0) orelse return, "replacement") and
                    std.mem.eql(u8, packs.get(std.testing.io, 127 * bucket_count) orelse return, "added");
            }
        };
        var p: Packs = .{ .allocator = a, .root = path };
        defer p.deinit();
        var reader: Reader = .{};
        var group: Io.Group = .init;
        defer group.cancel(io);
        defer reader.finished.set(io);
        group.concurrent(io, Reader.run, .{ &reader, &p }) catch return error.SkipZigTest;
        reader.started.waitUncancelable(io);
        const bucket = &p.buckets[0];
        try std.testing.expect(bucket.read_only.load(.acquire));
        try std.testing.expect(try p.put(io, 0, "replacement"));
        try std.testing.expect(!bucket.read_only.load(.acquire));
        for (2..128) |i| try std.testing.expect(try p.put(io, i * bucket_count, "added"));
        reader.finished.set(io);
        try group.await(io);
        try std.testing.expect(reader.ok);
        try std.testing.expectEqualStrings("first", bucket.disk_rows.get(0).?);
        try std.testing.expectEqual(@as(usize, 128), bucket.row_count);
        p.flush(io);
        try std.testing.expect(!bucket.read_only.load(.acquire));
        try std.testing.expectEqualStrings("replacement", p.get(io, 0).?);
        var reopened: Packs = .{ .allocator = a, .root = path };
        defer reopened.deinit();
        try std.testing.expectEqualStrings("replacement", reopened.get(io, 0).?);
        try std.testing.expectEqualStrings("untouched", reopened.get(io, bucket_count).?);
        try std.testing.expectEqualStrings("added", reopened.get(io, 127 * bucket_count).?);
        try std.testing.expectEqual(@as(usize, 128), reopened.buckets[0].row_count);
    }

    test "disk_cache: original and repaired pack bytes return to their payload allocator" {
        const a = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(path);
        {
            var seed: Packs = .{ .allocator = a, .root = path };
            defer seed.deinit();
            try std.testing.expect(try seed.put(io, 0, "original"));
            seed.flush(io);
        }
        var backing = std.testing.FailingAllocator.init(a, .{});
        {
            var p: Packs = .{ .allocator = a, .payload_allocator = backing.allocator(), .root = path };
            defer p.deinit();
            const original = p.get(io, 0).?;
            const live = backing.allocated_bytes - backing.freed_bytes;
            try std.testing.expectEqual(p.buckets[0].original.?.len, live);
            try std.testing.expect(try p.put(io, 0, "replacement"));
            try std.testing.expect(backing.allocated_bytes - backing.freed_bytes > live);
            p.flush(io);
            try std.testing.expectEqualStrings("original", original);
            try std.testing.expectEqualStrings("replacement", p.get(io, 0).?);
        }
        try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);

        // A rejected snapshot is not owned by the bucket, even briefly
        // beyond the lookup. The failed read must release its own bytes.
        try tmp.dir.writeFile(io, .{ .sub_path = "modules-v1-00", .data = "bad checksum" });
        var broken: Packs = .{ .allocator = a, .payload_allocator = backing.allocator(), .root = path };
        defer broken.deinit();
        const before = backing.allocated_bytes;
        try std.testing.expect(broken.get(io, 0) == null);
        try std.testing.expect(backing.allocated_bytes > before);
        try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
    }

    test "disk_cache: failed staging preserves borrowed rows and leaves new keys retryable" {
        const a = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(path);
        {
            var seed: Packs = .{ .allocator = a, .root = path };
            defer seed.deinit();
            try std.testing.expect(try seed.put(io, 7, "original"));
            seed.flush(io);
        }

        var failing = std.testing.FailingAllocator.init(a, .{});
        var p: Packs = .{ .allocator = a, .payload_allocator = failing.allocator(), .root = path };
        defer p.deinit();
        const original = p.get(io, 7).?;
        failing.fail_index = failing.alloc_index;
        const bucket = &p.buckets[7];
        try std.testing.expect(bucket.writes == null);
        const size = bucket.size;
        try std.testing.expectError(error.OutOfMemory, p.put(io, 7, "replacement"));
        try std.testing.expectError(error.OutOfMemory, p.put(io, 7 + bucket_count, "more"));
        try std.testing.expect(p.get(io, 7 + bucket_count) == null);
        try std.testing.expectEqualStrings("original", p.get(io, 7).?);
        try std.testing.expect(!bucket.dirty);
        try std.testing.expect(bucket.read_only.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), bucket.row_count);
        try std.testing.expectEqual(size, bucket.size);

        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expect(try p.put(io, 7, "replacement"));
        const replacement = p.get(io, 7).?;
        var bytes: [1024]u8 = @splat(17);
        for (1..129) |i| {
            bytes[0] = @intCast(i);
            try std.testing.expect(try p.put(io, 7 + bucket_count * i, &bytes));
        }
        @memset(&bytes, 0);
        p.flush(io);
        try std.testing.expect(!bucket.dirty);
        try std.testing.expectEqualStrings("original", original);
        try std.testing.expectEqualStrings("replacement", replacement);
        var reloaded: Packs = .{ .allocator = a, .root = path };
        defer reloaded.deinit();
        try std.testing.expectEqualStrings("replacement", reloaded.get(io, 7).?);
        for (1..129) |i| {
            const value = reloaded.get(io, 7 + bucket_count * i).?;
            try std.testing.expectEqual(@as(u8, @intCast(i)), value[0]);
            try std.testing.expectEqual(@as(u8, 17), value[1023]);
        }
    }

    test "disk_cache: module packs reject damaged keys, invalid lengths and duplicate keys without leaking earlier rows" {
        const a = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(path);
        var storage: [std.fs.max_path_bytes]u8 = undefined;
        const file = try (Packs{ .allocator = a, .root = path }).fileName(0, &storage);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        for (0..3) |case| {
            buf.clearRetainingCapacity();
            try codec.putU64(&buf, a, 0);
            try codec.putU64(&buf, a, 0);
            try codec.putBytes(&buf, a, "a");
            try codec.putU64(&buf, a, if (case == 2) 0 else bucket_count);
            if (case == 1) try codec.putU32(&buf, a, std.math.maxInt(u32)) else try codec.putBytes(&buf, a, "b");
            const digest = std.hash.Wyhash.hash(0, buf.items[Bucket.checksum_len..]);
            @memcpy(buf.items[0..Bucket.checksum_len], std.mem.asBytes(&digest));
            if (case == 0) buf.items[Bucket.checksum_len] ^= bucket_count;
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = buf.items });
            var p: Packs = .{ .allocator = a, .root = path };
            defer p.deinit();
            try std.testing.expect(p.get(io, 0) == null);
            try std.testing.expect(p.get(io, bucket_count) == null);
            try std.testing.expect(!p.buckets[0].read_only.load(.acquire));
            try std.testing.expect(try p.put(io, 0, "recovered"));
            p.flush(io);
            var restored: Packs = .{ .allocator = a, .root = path };
            defer restored.deinit();
            try std.testing.expectEqualStrings("recovered", restored.get(io, 0).?);
        }
    }
};
