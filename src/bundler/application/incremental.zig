//! Incremental builds for CLI watch, native bindings and the development server.
//! One session owns the compiler state. The delivered HMR baseline is separate
//! because a successful build can still fail during publication.

const std = @import("std");
const BundleResult = @import("build.zig").BundleResult;
const ResolveCache = @import("../domain/dependency/resolve_cache.zig").ResolveCache;
const module_store = @import("../domain/graph/module_store.zig");
const FileStat = @import("../ports/filesystem.zig").FileStat;
const CompiledOutputCache = @import("../domain/cache/compiled_cache.zig").CompiledOutputCache;
const ModuleGraph = @import("../domain/graph/graph.zig").ModuleGraph;
const PreservedRenames = @import("../domain/symbol/symbol.zig").PreservedRenames;

/// JSON 문자열 값 내부의 특수 문자를 이스케이프한다 (RFC 8259 준수).
fn writeJsonEscaped(writer: anytype, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => if (c < 0x20) {
                try writer.print("\\u{x:0>4}", .{@as(u16, c)});
            } else {
                try writer.writeByte(c);
            },
        }
    }
}

/// BundleResult의 에러 진단을 dev overlay 가 받는 JSON 문자열로 변환한다.
pub fn buildErrorJson(allocator: std.mem.Allocator, result: *const BundleResult) ?[]const u8 {
    const diags = result.getDiagnostics();
    // 0.16: ArrayList.writer 제거 → Io.Writer.Allocating. catch-return-null 경로라
    // errdefer 가 동작 안 하므로 defer deinit + buffered() dupe.
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;

    w.print("{{\"type\":\"error\",\"errors\":[", .{}) catch return null;
    var first = true;
    for (diags) |d| {
        if (d.severity != .@"error") continue;
        if (!first) w.print(",", .{}) catch return null;
        first = false;
        w.print("{{\"file\":\"", .{}) catch return null;
        writeJsonEscaped(w, d.file_path) catch return null;
        if (d.line) |line| w.print(":{d}:{d}", .{ line, (d.column orelse 0) + 1 }) catch return null;
        w.print("\",\"message\":\"", .{}) catch return null;
        writeJsonEscaped(w, d.message) catch return null;
        if (d.suggestion) |s| {
            w.writeAll(" (") catch return null;
            writeJsonEscaped(w, s) catch return null;
            w.writeAll(")") catch return null;
        }
        w.print("\"}}", .{}) catch return null;
    }
    w.print("]}}", .{}) catch return null;
    return allocator.dupe(u8, aw.writer.buffered()) catch null;
}

/// 증분 번들러. 모듈별 코드를 캐싱하여 변경 시 부분 재빌드.
/// 파싱 캐시(PersistentModuleStore)와 resolve 캐시(ResolveCache)를 빌드 간 보존하여
/// 변경되지 않은 모듈의 재파싱을 스킵한다.
pub fn Incremental(comptime Bundler: type, comptime BundleOptions: type) type {
    return struct {
        const IncrementalBundler = @This();
        allocator: std.mem.Allocator,
        options: BundleOptions,

        /// 캐시된 모듈별 dev code (module_id → __zntc_register code)
        module_cache: std.StringHashMapUnmanaged(CachedModule) = .empty,
        /// 마지막 번들의 모듈 경로 목록
        last_paths: ?[]const []const u8 = null,
        /// 전체 재빌드가 필요한지 (첫 빌드 또는 그래프 변경)
        needs_full_rebuild: bool = true,

        /// 모듈 파싱 캐시 (장기 보존). 변경 안 된 모듈의 AST/semantic을 빌드 간 재사용.
        persistent_store: module_store.PersistentModuleStore,
        /// resolve 캐시 (장기 보존). dir_cache 포함.
        resolve_cache: ?ResolveCache = null,
        /// Compiled output cache — 변경 안 된 모듈의 emit 결과를 빌드 간 보존.
        /// 첫 빌드 시엔 mtime 이 아직 Module 에 주입되지 않아 miss 만 발생 (B3 에서 확장).
        compiled_cache: CompiledOutputCache,

        /// (#3751) `rebuild_reset_interval` 마다 `resolve_cache` 를 deinit + 재생성.
        /// `PathInternPool.arena` 가 monotonic — file rename / 임시 .ts→.tsx / dynamic
        /// import 패턴 → 옛 path 가 영원히 arena 에 남아 장기 watch (30+ 분) 후 RSS 단방향
        /// 증가. Phase 3 (#3749) 후 `PersistentModuleStore` 가 `PathRef.owned` 으로
        /// self-clone 하므로 reset 안전.
        rebuild_count: usize = 0,
        /// reset 주기. test 가 override 가능. 0 = reset 비활성.
        rebuild_reset_interval: usize = 100,

        /// Keep the graph as sole owner of parse arenas across builds.
        enable_persistence: bool = false,
        persistent_graph: ?ModuleGraph = null,
        preserved_renames: ?PreservedRenames = null,

        /// Disk output always requires concatenation and eager source maps.
        output: Output = .live,
        allow_delta: bool = true,
        /// Decision for the last build, including inputs dropped from the new graph.
        full_reload: bool = true,
        auxiliary: std.StringArrayHashMapUnmanaged(?FileStat) = .empty,

        pub const Output = enum { disk, live };

        const CachedModule = struct {
            id: []const u8,
            code: []const u8,
        };

        pub fn init(allocator: std.mem.Allocator, options: BundleOptions) IncrementalBundler {
            return .{
                .allocator = allocator,
                .options = options,
                .module_cache = .empty,
                .persistent_store = module_store.PersistentModuleStore.init(allocator),
                .compiled_cache = CompiledOutputCache.init(allocator),
            };
        }

        /// Both watch hosts need module codes for comparisons, even when the
        /// consumer requires a complete bundle on every rebuild.
        pub fn initWatch(allocator: std.mem.Allocator, options: BundleOptions, output: Output) IncrementalBundler {
            var session = init(allocator, options);
            session.output = output;
            session.allow_delta = output == .live and options.collect_module_codes;
            session.enable_persistence = output == .live;
            session.options.collect_module_codes = options.dev_mode;
            if (output == .live and options.dev_mode and options.sourcemap.enable)
                session.options.sourcemap.lazy = true;
            return session;
        }

        pub fn deinit(self: *IncrementalBundler) void {
            self.clearCache();
            self.module_cache.deinit(self.allocator);
            self.clearAuxiliary();
            self.auxiliary.deinit(self.allocator);
            self.dropGraphAndResolver();
            self.persistent_store.deinit();
            self.compiled_cache.deinit();
            if (self.preserved_renames) |*pr| pr.deinit();
        }

        fn dropGraphAndResolver(self: *IncrementalBundler) void {
            // The graph borrows both the resolver and paths interned by it.
            if (self.persistent_graph) |*g| g.deinit();
            self.persistent_graph = null;
            if (self.resolve_cache) |*rc| rc.deinit();
            self.resolve_cache = null;
        }

        fn dropRenames(self: *IncrementalBundler) void {
            if (self.preserved_renames) |*snapshot| snapshot.deinit();
            self.preserved_renames = null;
        }

        // The store carries resolved edges. They cannot be replayed after
        // replacing the resolver or its package/auxiliary input observations.
        fn resetCompiler(self: *IncrementalBundler) void {
            self.dropGraphAndResolver();
            self.persistent_store.deinit();
            self.persistent_store = module_store.PersistentModuleStore.init(self.allocator);
            self.compiled_cache.deinit();
            self.compiled_cache = CompiledOutputCache.init(self.allocator);
            self.dropRenames();
            self.rebuild_count = 0;
        }

        /// Release compiler state borrowing the old options before the host
        /// replaces its configuration storage. Retain the delivered baseline
        /// until the new build and publication both succeed.
        pub fn reconfigure(self: *IncrementalBundler, options: BundleOptions) void {
            self.clearAuxiliary();
            self.resetCompiler();
            self.options = options;
            self.needs_full_rebuild = true;
            self.full_reload = true;
        }

        pub fn reset(self: *IncrementalBundler) void {
            self.clearCache();
            self.reconfigure(self.options);
        }

        fn clearAuxiliary(self: *IncrementalBundler) void {
            for (self.auxiliary.keys()) |path| self.allocator.free(path);
            self.auxiliary.clearRetainingCapacity();
        }

        fn clearCache(self: *IncrementalBundler) void {
            var it = self.module_cache.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.value_ptr.id);
                self.allocator.free(entry.value_ptr.code);
            }
            self.module_cache.clearRetainingCapacity();

            if (self.last_paths) |paths| {
                for (paths) |p| self.allocator.free(p);
                self.allocator.free(paths);
            }
            self.last_paths = null;
        }

        pub const Request = struct {
            /// Borrowed hints for graph discovery. A polling host can omit these.
            changed_files: ?*const std.StringHashMapUnmanaged(void) = null,
            /// Actual changes after filtering, including deleted files.
            changed_paths: ?[]const []const u8 = null,
            lazy_force_parse: ?[]const []const u8 = null,
            retry_output: bool = false,
        };

        pub fn isAuxiliary(self: *const IncrementalBundler, path: []const u8) bool {
            return self.auxiliary.contains(path);
        }

        fn touchedAuxiliary(self: *const IncrementalBundler, request: Request) bool {
            if (request.changed_paths) |paths| {
                for (paths) |path| if (self.isAuxiliary(path)) return true;
            } else if (request.changed_files) |files| {
                var it = files.keyIterator();
                while (it.next()) |path| if (self.isAuxiliary(path.*)) return true;
            }
            return false;
        }

        fn auxiliaryChanged(self: *const IncrementalBundler, io: std.Io, request: Request) bool {
            if (request.changed_paths != null or request.changed_files != null)
                return self.touchedAuxiliary(request);
            // Null means unknown. Include previously absent resolution candidates.
            for (self.auxiliary.keys(), self.auxiliary.values()) |path, stat| {
                const now = self.options.filesystem.statFile(io, path) catch null;
                if (!std.meta.eql(stat, now)) return true;
            }
            return false;
        }

        fn rememberAuxiliary(self: *IncrementalBundler, io: std.Io, paths: []const []const u8) !void {
            if (self.auxiliary.count() == paths.len) {
                for (self.auxiliary.keys(), paths) |previous, path| {
                    if (!std.mem.eql(u8, previous, path)) break;
                } else return;
            }
            self.clearAuxiliary();
            try self.auxiliary.ensureTotalCapacity(self.allocator, paths.len);
            for (paths) |path| {
                if (self.isAuxiliary(path)) continue;
                const copy = try self.allocator.dupe(u8, path);
                errdefer self.allocator.free(copy);
                const stat = self.options.filesystem.statFile(io, path) catch null;
                try self.auxiliary.putNoClobber(self.allocator, copy, stat);
            }
        }

        fn failed(self: *IncrementalBundler) void {
            // Keep the failed graph available for diagnostics until the next
            // attempt. Never inject one of its snapshots on a retry.
            self.needs_full_rebuild = true;
            self.dropRenames();
        }

        /// The caller owns the returned result, including diagnostics. Reuse
        /// state is advanced here, independently of host delivery and callbacks.
        pub fn build(self: *IncrementalBundler, io: std.Io, request: Request) !BundleResult {
            // A new backend may have identical paths and mtimes. Require an
            // explicit reset before reusing any incremental state with it.
            if (self.resolve_cache) |*rc| {
                if (!rc.usesFilesystem(self.options.filesystem)) return error.FilesystemOwnerMismatch;
                if (self.persistent_graph) |*g| {
                    if (g.resolve_cache != rc) return error.ResolveCacheOwnerMismatch;
                    if (!self.options.filesystem.sameBackend(g.filesystem)) return error.FilesystemOwnerMismatch;
                }
            }
            errdefer self.failed();
            const cold = self.needs_full_rebuild or self.auxiliaryChanged(io, request);
            const periodic = self.rebuild_reset_interval > 0 and self.rebuild_count >= self.rebuild_reset_interval;
            if (cold or periodic) {
                if (self.resolve_cache != null) self.resetCompiler();
                self.clearAuxiliary();
            }
            self.full_reload = cold or request.retry_output;
            if (self.resolve_cache == null)
                self.resolve_cache = Bundler.initResolveCacheFromOptions(self.allocator, self.options);

            var opts = self.options;
            if (request.lazy_force_parse) |paths| opts.lazy_force_parse = paths;
            if (self.output == .live) {
                opts.compiled_cache = &self.compiled_cache;
                if (opts.dev_mode and opts.sourcemap.enable) opts.sourcemap.lazy = true;
            }
            opts.reuse_renames = self.allow_delta and opts.dev_mode and opts.collect_module_codes;
            opts.skip_bundle_output = opts.reuse_renames and !self.full_reload;
            opts.preserved_renames = if (self.preserved_renames) |*pr| pr else null;
            opts.changed_files = if (cold or periodic) null else request.changed_files;
            opts.module_store = if (!cold or self.enable_persistence) &self.persistent_store else null;
            opts.preserve_topology = self.enable_persistence;
            var bundler = blk: {
                if (!self.enable_persistence) break :blk Bundler.initWithResolveCache(self.allocator, opts, &self.resolve_cache.?);
                if (self.persistent_graph == null)
                    self.persistent_graph = ModuleGraph.init(self.allocator, &self.resolve_cache.?);
                break :blk Bundler.initWithGraph(self.allocator, opts, &self.resolve_cache.?, &self.persistent_graph.?);
            };
            defer bundler.deinit();
            var result = try bundler.bundle(io);
            errdefer result.deinit(self.allocator);
            // Disk-cache bootstrap is for the first CLI build only.
            if (self.output == .disk) self.options.disk_cache_dir = null;
            try self.rememberAuxiliary(io, result.full_reload_inputs);
            // An auxiliary path can enter or leave the graph on this build.
            self.full_reload = self.full_reload or self.touchedAuxiliary(request);
            if (result.hasErrors()) {
                self.failed();
                return result;
            }

            // A null snapshot indicates reuse unless capture explicitly failed.
            if (result.rename_snapshot) |snapshot| {
                self.dropRenames();
                self.preserved_renames = snapshot;
                result.rename_snapshot = null;
            } else if (result.rename_snapshot_invalidated) self.dropRenames();

            self.needs_full_rebuild = false;
            self.rebuild_count += 1;
            if (self.output == .live) self.compiled_cache.logStats(self.options.runtime.traceForBuild(self.options.debug), if (cold) "first=true " else "first=false ");
            return result;
        }

        pub fn rebuild(self: *IncrementalBundler, io: std.Io) !RebuildResult {
            return self.rebuildWithChanges(io, null);
        }

        /// Server facade. Only this consumer needs copied paths and diagnostics
        /// together with the profile snapshot and owned module updates.
        pub fn rebuildWithChanges(
            self: *IncrementalBundler,
            io: std.Io,
            changed_files: ?*const std.StringHashMapUnmanaged(void),
        ) !RebuildResult {
            const profile = @import("../../profile.zig");
            const profiling = profile.anyEnabled();
            defer if (profiling) profile.resetCounters();
            const result = self.build(io, .{ .changed_files = changed_files }) catch |err| switch (err) {
                error.FilesystemOwnerMismatch, error.ResolveCacheOwnerMismatch => return err,
                else => return .fatal,
            };
            defer result.deinit(self.allocator);
            errdefer self.failed();
            const profile_snapshot = if (profiling) profile.takeSnapshot() else null;
            const graph_changed = self.full_reload or !self.pathSetsEqual(result.module_paths);
            try self.updatePaths(&result);
            if (result.hasErrors()) {
                const message = buildErrorJson(self.allocator, &result) orelse return .fatal;
                return .{ .build_error = message };
            }
            if (graph_changed and !self.full_reload) self.compiled_cache.clear();

            const changed: []const BundleResult.ModuleDevCode = if (result.module_dev_codes) |codes| blk: {
                // Reload policy and the diff against the last delivered output
                // are independent. A manifest and a module can change together.
                const updates: []const BundleResult.ModuleDevCode = if (self.module_cache.count() == 0)
                    &.{}
                else
                    try self.copyChanges(codes, null);
                self.acceptOutput(codes);
                break :blk updates;
            } else &.{};

            return .{
                .success = .{
                    .paths = self.last_paths orelse &.{},
                    .changed_modules = changed,
                    .graph_changed = graph_changed,
                    .profile_snapshot = profile_snapshot,
                },
            };
        }

        /// 빌드 결과의 모듈 경로 집합이 캐시와 동일한지 비교 (#951).
        /// 카운트만 비교하면 빌드 경로 차이로 false positive가 발생할 수 있다.
        fn pathSetsEqual(self: *const IncrementalBundler, new_paths_opt: ?[]const []const u8) bool {
            const old_paths = self.last_paths orelse return new_paths_opt == null;
            const new_paths = new_paths_opt orelse return false;

            if (old_paths.len != new_paths.len) return false;

            // old_paths를 해시셋에 넣고 new_paths 전부가 존재하는지 확인
            var set: std.StringHashMapUnmanaged(void) = .empty;
            defer set.deinit(self.allocator);
            set.ensureTotalCapacity(self.allocator, @intCast(old_paths.len)) catch return false;
            for (old_paths) |p| {
                set.putAssumeCapacity(p, {});
            }
            for (new_paths) |p| {
                if (!set.contains(p)) return false;
            }
            return true;
        }

        fn updatePaths(self: *IncrementalBundler, result: *const BundleResult) !void {
            const paths = result.module_paths orelse &.{};
            const copied = try self.allocator.alloc([]const u8, paths.len);
            errdefer self.allocator.free(copied);
            var filled: usize = 0;
            errdefer for (copied[0..filled]) |path| self.allocator.free(path);
            for (paths, copied) |path, *copy| {
                copy.* = try self.allocator.dupe(u8, path);
                filled += 1;
            }
            if (self.last_paths) |old| {
                for (old) |path| self.allocator.free(path);
                self.allocator.free(old);
            }
            self.last_paths = if (result.module_paths == null) null else copied;
        }

        pub fn moduleSetChanged(self: *const IncrementalBundler, codes: []const BundleResult.ModuleDevCode) bool {
            if (codes.len != self.module_cache.count()) return true;
            for (codes) |code| if (!self.module_cache.contains(code.id)) return true;
            return false;
        }

        pub fn codeChanged(self: *const IncrementalBundler, code: BundleResult.ModuleDevCode) bool {
            // An emit cache hit carries only the module ID.
            if (!code.changed) return false;
            const old = self.module_cache.get(code.id) orelse return true;
            return !std.mem.eql(u8, old.code, code.code);
        }

        /// Owned updates for asynchronous consumers. A reparse filter is
        /// optional because not every host can ignore emitter-only changes.
        pub fn copyChanges(
            self: *const IncrementalBundler,
            codes: []const BundleResult.ModuleDevCode,
            reparsed_paths: ?[]const []const u8,
        ) ![]const BundleResult.ModuleDevCode {
            var reparsed: std.StringHashMapUnmanaged(void) = .empty;
            defer reparsed.deinit(self.allocator);
            if (reparsed_paths) |paths| {
                try reparsed.ensureTotalCapacity(self.allocator, @intCast(paths.len));
                for (paths) |path| reparsed.putAssumeCapacity(path, {});
            }

            var updates: std.ArrayList(BundleResult.ModuleDevCode) = .empty;
            defer updates.deinit(self.allocator);
            errdefer BundleResult.ModuleDevCode.freeItems(updates.items, self.allocator);
            for (codes) |code| {
                if (reparsed.count() > 0 and !reparsed.contains(code.id)) continue;
                if (!self.codeChanged(code)) continue;
                const id = try self.allocator.dupe(u8, code.id);
                errdefer self.allocator.free(id);
                const bytes = try self.allocator.dupe(u8, code.code);
                errdefer self.allocator.free(bytes);
                const map = if (code.map) |m| try self.allocator.dupe(u8, m) else null;
                errdefer if (map) |m| self.allocator.free(m);
                try updates.append(self.allocator, .{ .id = id, .code = bytes, .map = map });
            }
            return updates.toOwnedSlice(self.allocator);
        }

        /// Commit a successfully published HMR baseline. A failed allocation
        /// must force a complete delivery before any subsequent delta.
        pub fn acceptOutput(self: *IncrementalBundler, codes: []const BundleResult.ModuleDevCode) void {
            self.storeOutput(codes) catch self.failed();
        }

        fn storeOutput(self: *IncrementalBundler, codes: []const BundleResult.ModuleDevCode) !void {
            if (self.module_cache.count() > 0 and self.moduleSetChanged(codes)) {
                var live: std.StringHashMapUnmanaged(void) = .empty;
                defer live.deinit(self.allocator);
                try live.ensureTotalCapacity(self.allocator, @intCast(codes.len));
                for (codes) |code| live.putAssumeCapacity(code.id, {});
                var stale: std.ArrayList([]const u8) = .empty;
                defer stale.deinit(self.allocator);
                var it = self.module_cache.keyIterator();
                while (it.next()) |key| {
                    if (!live.contains(key.*)) try stale.append(self.allocator, key.*);
                }
                for (stale.items) |key| {
                    const old = self.module_cache.fetchRemove(key).?.value;
                    self.allocator.free(old.id);
                    self.allocator.free(old.code);
                }
            }
            for (codes) |code| {
                if (self.module_cache.getPtr(code.id)) |old| {
                    if (!code.changed or std.mem.eql(u8, old.code, code.code)) continue;
                    const replacement = try self.allocator.dupe(u8, code.code);
                    self.allocator.free(old.code);
                    old.code = replacement;
                } else {
                    const id = try self.allocator.dupe(u8, code.id);
                    errdefer self.allocator.free(id);
                    const bytes = try self.allocator.dupe(u8, code.code);
                    errdefer self.allocator.free(bytes);
                    try self.module_cache.put(self.allocator, id, .{ .id = id, .code = bytes });
                }
            }
        }

        pub const RebuildSuccess = struct {
            paths: []const []const u8,
            /// Ownership 은 caller 에게 이전 — 각 엔트리의 `id`/`code`/`map` 은
            /// `allocator.dupe` 복사본이므로 `BundleResult.ModuleDevCode.freeAll(_, allocator)`
            /// 로 정리해야 한다. 단순히 slice 만 free 하면 leak.
            changed_modules: []const BundleResult.ModuleDevCode,
            graph_changed: bool,
            /// RFC #3940 Sub-PR-L.0b — bundle 직후 profile snapshot. `ZNTC_PROFILE` 활성 시
            /// 만 채워짐 (`anyEnabled()` true 일 때). caller (dev_server) 가 SSE event 의
            /// `profile` 필드 또는 NAPI watch callback payload 에 포함. null 이면 미측정.
            /// 측정 효율: snapshot 자체는 cheap (atomic load × num_categories).
            profile_snapshot: ?@import("../../profile.zig").ProfileSnapshot = null,
        };

        pub const RebuildResult = union(enum) {
            success: RebuildSuccess,
            build_error: []const u8,
            fatal,
        };
    };
}

// ── writeJsonEscaped 유닛 테스트 ──

test "writeJsonEscaped: 특수문자 이스케이프" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const w = &aw.writer;

    try writeJsonEscaped(w, "he said \"hello\"\nnew\\line\ttab");
    try std.testing.expectEqualStrings(
        "he said \\\"hello\\\"\\nnew\\\\line\\ttab",
        aw.writer.buffered(),
    );
}

test "writeJsonEscaped: 빈 문자열" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const w = &aw.writer;

    try writeJsonEscaped(w, "");
    try std.testing.expectEqual(@as(usize, 0), aw.writer.buffered().len);
}

test "writeJsonEscaped: 일반 텍스트" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const w = &aw.writer;

    try writeJsonEscaped(w, "hello world 123");
    try std.testing.expectEqualStrings("hello world 123", aw.writer.buffered());
}

test "watch session re-resolves package entry changes in both graph ownership modes" {
    const Session = @import("../composition.zig").incremental.IncrementalBundler;
    const helpers = @import("../tests/test_helpers.zig");
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const manifest = "node_modules/choice/package.json";
    try helpers.writeFile(tmp.dir, "entry.js", "import { marker } from 'choice'; console.log(marker);");
    try helpers.writeFile(tmp.dir, "node_modules/choice/a.js", "export const marker='CHOICE_ONE';");
    try helpers.writeFile(tmp.dir, "node_modules/choice/b.js", "export const marker='CHOICE_TWO';");
    const entry = try helpers.absPath(&tmp, "entry.js");
    defer t.allocator.free(entry);
    const path = try helpers.absPath(&tmp, manifest);
    defer t.allocator.free(path);
    for ([_]Session.Output{ .disk, .live }) |output| {
        try helpers.writeFile(tmp.dir, manifest, "{\"main\":\"a.js\"}");
        var session = Session.initWatch(t.allocator, .{
            .entry_points = &.{entry},
            .dev_mode = true,
            .collect_module_codes = true,
        }, output);
        defer session.deinit();
        session.rebuild_reset_interval = 2;
        for (0..3) |n| {
            const result = try session.build(t.io, .{});
            defer result.deinit(t.allocator);
            try t.expect(!result.hasErrors());
            try t.expectEqual(n == 0, session.full_reload);
            try t.expect(session.isAuxiliary(path));
            try t.expectEqual(output == .live, session.persistent_graph != null);
            if (n == 0) try t.expect(std.mem.indexOf(u8, result.output, "CHOICE_ONE") != null);
            if (result.module_dev_codes) |codes| session.acceptOutput(codes);
        }
        try t.expectEqual(1, session.rebuild_count);

        // A same-size edit is authoritative even if timestamps are identical
        // and the graph hint set misses an event (e.g. a deleted file).
        try helpers.writeFile(tmp.dir, manifest, "{\"main\":\"b.js\"}");
        const empty: std.StringHashMapUnmanaged(void) = .empty;
        const switched = try session.build(t.io, .{ .changed_files = &empty, .changed_paths = &.{path} });
        defer switched.deinit(t.allocator);
        try t.expect(!switched.hasErrors());
        try t.expect(session.full_reload and !switched.module_delta);
        try t.expect(std.mem.indexOf(u8, switched.output, "CHOICE_TWO") != null);
        try t.expect(std.mem.indexOf(u8, switched.output, "CHOICE_ONE") == null);
        try t.expectEqual(1, session.rebuild_count);
    }
}

test "watch session detects auxiliary changes without events and keeps a failed build cold until repair" {
    const Session = @import("../composition.zig").incremental.IncrementalBundler;
    const helpers = @import("../tests/test_helpers.zig");
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.js", "console.log(globalThis.marker);");
    try helpers.writeFile(tmp.dir, "init.js", "globalThis.marker=1;");
    const entry = try helpers.absPath(&tmp, "entry.js");
    defer t.allocator.free(entry);
    const path = try helpers.absPath(&tmp, "init.js");
    defer t.allocator.free(path);
    var session = Session.initWatch(t.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
        .polyfills = &.{path},
    }, .live);
    defer session.deinit();
    {
        const result = try session.build(t.io, .{});
        defer result.deinit(t.allocator);
        try t.expect(!result.hasErrors());
        try t.expect(session.isAuxiliary(path));
    }
    {
        const identical = try session.build(t.io, .{});
        defer identical.deinit(t.allocator);
        try t.expect(!session.full_reload);
    }
    try helpers.writeFile(tmp.dir, "init.js", "globalThis.marker='A_DIFFERENT_SIZE';");
    {
        const changed = try session.build(t.io, .{});
        defer changed.deinit(t.allocator);
        try t.expect(session.full_reload and !changed.module_delta);
        try t.expect(std.mem.indexOf(u8, changed.output, "A_DIFFERENT_SIZE") != null);
    }
    try tmp.dir.deleteFile(t.io, "init.js");
    for (0..2) |_| {
        const broken = try session.build(t.io, .{});
        defer broken.deinit(t.allocator);
        try t.expect(broken.hasErrors());
        try t.expect(session.needs_full_rebuild and session.preserved_renames == null);
        try t.expectEqual(0, session.rebuild_count);
        try t.expect(session.isAuxiliary(path));
    }
    try helpers.writeFile(tmp.dir, "init.js", "globalThis.marker=1;");
    const repaired = try session.build(t.io, .{ .changed_paths = &.{} });
    defer repaired.deinit(t.allocator);
    try t.expect(!repaired.hasErrors() and !session.needs_full_rebuild);
    try t.expect(session.full_reload and !repaired.module_delta);
    try t.expectEqual(1, session.rebuild_count);
    const retry = try session.build(t.io, .{ .retry_output = true });
    defer retry.deinit(t.allocator);
    try t.expect(session.full_reload and !retry.module_delta);
    try t.expectEqual(2, session.rebuild_count);
}

test "published module baseline preserves cache hits and detects replacements with the same count" {
    const Session = @import("../composition.zig").incremental.IncrementalBundler;
    var session = Session.init(std.testing.allocator, .{ .entry_points = &.{} });
    defer session.deinit();
    const old: BundleResult.ModuleDevCode = .{ .id = "old", .code = "before" };
    const replacement: BundleResult.ModuleDevCode = .{ .id = "new", .code = "after" };
    const hit: BundleResult.ModuleDevCode = .{ .id = "old", .code = "", .changed = false };
    session.acceptOutput(&.{old});
    try std.testing.expect(!session.codeChanged(hit));
    session.acceptOutput(&.{hit});
    try std.testing.expect(!session.codeChanged(old));
    try std.testing.expect(session.moduleSetChanged(&.{replacement}));
    try std.testing.expect(session.codeChanged(.{ .id = "old", .code = "unpublished" }));
    try std.testing.expect(!session.codeChanged(old));
    const emitted: BundleResult.ModuleDevCode = .{ .id = "old", .code = "updated", .map = "{}" };
    const updates = try session.copyChanges(&.{ emitted, replacement }, &.{"old"});
    defer BundleResult.ModuleDevCode.freeAll(updates, std.testing.allocator);
    try std.testing.expectEqual(1, updates.len);
    try std.testing.expectEqualStrings("updated", updates[0].code);
    try std.testing.expectEqualStrings("{}", updates[0].map.?);
    session.acceptOutput(&.{replacement});
    try std.testing.expect(!session.moduleSetChanged(&.{replacement}));
    try std.testing.expect(session.moduleSetChanged(&.{old}));
}
