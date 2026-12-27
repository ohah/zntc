//! Incremental builds for CLI watch, native bindings and the development server.
//! One session owns the compiler state. The delivered HMR baseline is separate
//! because a successful build can still fail during publication.

const std = @import("std");
const BundleResult = @import("build.zig").BundleResult;
const ResolveCache = @import("../domain/dependency/resolve_cache.zig").ResolveCache;
const module_store = @import("../domain/graph/module_store.zig");
const FileStat = @import("../ports/filesystem.zig").FileStat;
const HotImporters = @import("../domain/emission/hot_importers.zig").HotImporters;
const CompiledOutputCache = @import("../domain/cache/compiled_cache.zig").CompiledOutputCache;
const ModuleGraph = @import("../domain/graph/graph.zig").ModuleGraph;
const PreservedRenames = @import("../domain/symbol/symbol.zig").PreservedRenames;
const wyhash = @import("../../util/wyhash.zig");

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
        /// The stylesheets among them.
        last_styles: ?[]const []const u8 = null,
        /// 전체 재빌드가 필요한지 (첫 빌드 또는 그래프 변경)
        needs_full_rebuild: bool = true,

        /// 모듈 파싱 캐시 (장기 보존). 변경 안 된 모듈의 AST/semantic을 빌드 간 재사용.
        persistent_store: module_store.PersistentModuleStore,
        /// resolve 캐시 (장기 보존). dir_cache 포함.
        resolve_cache: ?ResolveCache = null,
        /// Compiled output cache — 변경 안 된 모듈의 emit 결과를 빌드 간 보존.
        /// 첫 빌드 시엔 mtime 이 아직 Module 에 주입되지 않아 miss 만 발생 (B3 에서 확장).
        compiled_cache: CompiledOutputCache,
        /// Outlives the caches: the code of the last build is compared with the next one.
        module_numbers: @import("../domain/graph/module_numbers.zig").ModuleNumbers = .{},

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
        // The request slices belong to the host and may disappear as soon as
        // build returns. Keep the paths of the graph we successfully built.
        last_lazy_requests: ?[]const []const u8 = null,
        preserved_renames: ?PreservedRenames = null,

        /// Disk output always requires concatenation and eager source maps.
        output: Output = .live,
        allow_delta: bool = true,
        /// Decision for the last build, including inputs dropped from the new graph.
        full_reload: bool = true,
        /// Updates do not fit what the consumer runs: it has no output yet, did not get the last
        /// one, or auxiliary inputs changed since. Decided by the last build.
        start_over: bool = true,
        /// The same for the next build, whatever changes. Every build is complete until then.
        behind: bool = false,
        /// The last build failed, so the consumer still runs the output in front of it.
        build_failed: bool = false,
        auxiliary: std.StringArrayHashMapUnmanaged(?FileStat) = .empty,

        pub const Output = enum { disk, live };

        const CachedModule = struct {
            id: []const u8,
            code: []const u8,
            passed_exports: u64 = 0,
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
            self.module_numbers.deinit(self.allocator);
            if (self.preserved_renames) |*pr| pr.deinit();
        }

        fn sameLazyRequests(self: *const IncrementalBundler, requested: []const []const u8) bool {
            const previous = self.last_lazy_requests orelse return false;
            if (previous.len != requested.len) return false;
            // The watch host appends requests. A reordered list may miss
            // reuse, but duplicates must never hide a removed path.
            for (previous, requested) |old, new| if (!std.mem.eql(u8, old, new)) return false;
            return true;
        }

        fn forgetLazyRequests(self: *IncrementalBundler) void {
            if (self.last_lazy_requests) |paths| freePaths(self.allocator, paths);
            self.last_lazy_requests = null;
        }

        fn dropGraphAndResolver(self: *IncrementalBundler) void {
            self.forgetLazyRequests();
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
            self.build_failed = false;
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

            self.forgetPaths();
        }

        pub const Request = struct {
            /// Borrowed hints for graph discovery. A polling host can omit these.
            changed_files: ?*const std.StringHashMapUnmanaged(void) = null,
            /// Actual changes after filtering, including deleted files.
            changed_paths: ?[]const []const u8 = null,
            lazy_force_parse: ?[]const []const u8 = null,
        };

        pub fn isAuxiliary(self: *const IncrementalBundler, path: []const u8) bool {
            return self.auxiliary.contains(path);
        }

        /// Whether `path` is a folder the last build listed, and it still holds the same names.
        /// Its time also moves when an editor replaces a file in it, which is reported as such.
        pub fn sameFolder(self: *const IncrementalBundler, io: std.Io, path: []const u8) bool {
            const before = (self.auxiliary.get(path) orelse return false) orelse return false;
            return before.is_dir and std.meta.eql(before, self.observe(io, path) orelse return false);
        }

        /// The state of an auxiliary input. A folder counts as its list of names.
        fn observe(self: *const IncrementalBundler, io: std.Io, path: []const u8) ?FileStat {
            const filesystem = self.options.filesystem;
            var stat = filesystem.statFile(io, path) catch return null;
            if (!stat.is_dir) return stat;
            const entries = filesystem.listDir(io, self.allocator, path) catch return stat;
            defer {
                for (entries) |entry| self.allocator.free(entry.name);
                self.allocator.free(entries);
            }
            stat.size = entries.len;
            stat.mtime = 0;
            for (entries) |entry| stat.mtime += wyhash.hashU64(entry.name);
            return stat;
        }

        fn touchedAuxiliary(self: *const IncrementalBundler, io: std.Io, request: Request) bool {
            if (request.changed_paths) |paths| {
                for (paths) |path| if (self.isAuxiliary(path) and !self.sameFolder(io, path)) return true;
            } else if (request.changed_files) |files| {
                var it = files.keyIterator();
                while (it.next()) |path| if (self.isAuxiliary(path.*) and !self.sameFolder(io, path.*)) return true;
            }
            return false;
        }

        fn auxiliaryChanged(self: *const IncrementalBundler, io: std.Io, request: Request) bool {
            if (request.changed_paths != null or request.changed_files != null)
                return self.touchedAuxiliary(io, request);
            // Null means unknown. Include previously absent resolution candidates.
            for (self.auxiliary.keys(), self.auxiliary.values()) |path, stat| {
                if (!std.meta.eql(stat, self.observe(io, path))) return true;
            }
            return false;
        }

        /// Imports of a deleted file have to be resolved again. They may find another one, or none.
        fn inputRemoved(self: *const IncrementalBundler, io: std.Io, request: Request) bool {
            for (request.changed_paths orelse return false) |path| {
                _ = self.options.filesystem.statFile(io, path) catch |err| if (err == error.NotFound) return true;
            }
            return false;
        }

        /// Whether a change of `path` says that something came or went in a folder where imports look
        /// for files. Hosts ask `arrivals` then and do not pass the folder on.
        pub fn followsFolder(self: *const IncrementalBundler, path: []const u8) bool {
            // For import.meta.glob the folder is an input itself, and its change starts over.
            if (self.isAuxiliary(path)) return false;
            const cache = if (self.resolve_cache) |*rc| &rc.dir_cache else return false;
            return cache.follows(path);
        }

        /// New files in a followed folder that an import would find now. The caller owns the paths.
        pub fn arrivals(self: *IncrementalBundler, io: std.Io, folder: []const u8, allocator: std.mem.Allocator, list: *std.ArrayList([]const u8)) !void {
            const cache = if (self.resolve_cache) |*rc| &rc.dir_cache else return;
            try cache.reread(io, folder, allocator, list);
        }

        /// The imports that missed a file have to be resolved again once it is there.
        fn inputArrived(self: *IncrementalBundler, io: std.Io, request: Request) !bool {
            const cache = if (self.resolve_cache) |*rc| &rc.dir_cache else return false;
            if (request.changed_paths) |paths| for (paths) |path| if (cache.missed(io, path)) return true;
            if (request.changed_files) |files| {
                var it = files.keyIterator();
                while (it.next()) |path| if (cache.missed(io, path.*)) return true;
            }
            if (request.changed_paths != null or request.changed_files != null) return false;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            var found: std.ArrayList([]const u8) = .empty;
            for (try cache.followedFolders(arena.allocator())) |folder| try cache.reread(io, folder, arena.allocator(), &found);
            return found.items.len > 0;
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
                try self.auxiliary.putNoClobber(self.allocator, copy, self.observe(io, path));
            }
        }

        fn failed(self: *IncrementalBundler) void {
            // Keep the failed graph available for diagnostics until the next
            // attempt. Never inject one of its snapshots on a retry.
            self.needs_full_rebuild = true;
            self.forgetLazyRequests();
            self.dropRenames();
        }

        fn buildFailed(self: *IncrementalBundler) void {
            self.failed();
            self.build_failed = true;
            self.behind = self.start_over;
        }

        /// The caller owns the returned result, including diagnostics. Reuse
        /// state is advanced here, independently of host delivery and callbacks.
        pub fn build(self: *IncrementalBundler, io: std.Io, request: Request) !BundleResult {
            const started = std.Io.Timestamp.now(io, .real).toNanoseconds();
            // A new backend may have identical paths and mtimes. Require an
            // explicit reset before reusing any incremental state with it.
            if (self.resolve_cache) |*rc| {
                if (!rc.usesFilesystem(self.options.filesystem)) return error.FilesystemOwnerMismatch;
                if (self.persistent_graph) |*g| {
                    if (g.resolve_cache != rc) return error.ResolveCacheOwnerMismatch;
                    if (!self.options.filesystem.sameBackend(g.filesystem)) return error.FilesystemOwnerMismatch;
                }
            }
            const other_inputs = self.auxiliaryChanged(io, request);
            const cold = self.needs_full_rebuild or other_inputs or self.inputRemoved(io, request) or try self.inputArrived(io, request);
            self.start_over = self.behind or other_inputs or (self.needs_full_rebuild and !self.build_failed);
            errdefer self.buildFailed();
            const periodic = self.rebuild_reset_interval > 0 and self.rebuild_count >= self.rebuild_reset_interval;
            if (cold or periodic) {
                if (self.resolve_cache != null) self.resetCompiler();
                self.clearAuxiliary();
            }
            self.full_reload = cold or self.start_over;
            if (self.resolve_cache == null) {
                self.resolve_cache = Bundler.initResolveCacheFromOptions(self.allocator, self.options);
                self.resolve_cache.?.dir_cache.keeps_absent = true;
            }

            var opts = self.options;
            if (request.lazy_force_parse) |paths| opts.lazy_force_parse = paths;
            if (self.output == .live) {
                opts.compiled_cache = &self.compiled_cache;
                if (opts.dev_mode and opts.sourcemap.enable) opts.sourcemap.lazy = true;
            }
            // Serving a fresh full file on every edit still permits guarded
            // reuse of the linker names. Only delta consumers may omit the file.
            opts.reuse_renames = self.output == .live and opts.dev_mode and opts.collect_module_codes;
            opts.skip_bundle_output = self.allow_delta and opts.reuse_renames and !self.full_reload;
            opts.module_numbers = &self.module_numbers;
            opts.preserved_renames = if (self.full_reload) null else if (self.preserved_renames) |*pr| pr else null;
            opts.changed_files = if (cold or periodic) null else request.changed_files;
            opts.module_store = if (!cold or self.enable_persistence) &self.persistent_store else null;
            opts.preserve_topology = self.enable_persistence;
            const lazy_watch = self.enable_persistence and self.output == .live and opts.platform == .browser and
                opts.dev_mode and opts.code_splitting and opts.lazy_compilation and !opts.preserve_modules;
            const same_requests = lazy_watch and !self.full_reload and self.sameLazyRequests(opts.lazy_force_parse);
            var bundler = blk: {
                if (!self.enable_persistence) break :blk Bundler.initWithResolveCache(self.allocator, opts, &self.resolve_cache.?);
                if (self.persistent_graph == null)
                    self.persistent_graph = ModuleGraph.init(self.allocator, &self.resolve_cache.?);
                self.persistent_graph.?.same_lazy_requests = same_requests;
                break :blk Bundler.initWithGraph(self.allocator, opts, &self.resolve_cache.?, &self.persistent_graph.?);
            };
            defer bundler.deinit();
            var result = try bundler.bundle(io);
            errdefer result.deinit(self.allocator);
            result.started = started;
            // Disk-cache bootstrap is for the first CLI build only.
            if (self.output == .disk) self.options.disk_cache_dir = null;
            try self.rememberAuxiliary(io, result.full_reload_inputs);
            result.followed_folders = try self.resolve_cache.?.dir_cache.followedFolders(self.allocator);
            // An auxiliary path can enter or leave the graph on this build.
            self.start_over = self.start_over or self.touchedAuxiliary(io, request);
            self.full_reload = self.full_reload or self.start_over;
            if (result.hasErrors()) {
                self.buildFailed();
                return result;
            }
            self.build_failed = false;
            self.behind = false;
            if (!same_requests) {
                self.forgetLazyRequests();
                if (lazy_watch) self.last_lazy_requests = dupePaths(self.allocator, opts.lazy_force_parse) catch null;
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

        /// How a consumer catches up with the last build.
        pub const Delivery = struct {
            /// It has to start over: a first output, or one that updates cannot lead to.
            full: bool = true,
            /// Modules were added or dropped, and the updates account for them.
            other_modules: bool = false,
            /// Modules to replace or add in place. Null without module codes, or with `full`.
            updates: ?[]const BundleResult.ModuleDevCode = null,

            pub fn deinit(self: Delivery, allocator: std.mem.Allocator) void {
                if (self.updates) |updates| BundleResult.ModuleDevCode.freeAll(updates, allocator);
            }
        };

        pub const Policy = struct {
            /// Leave out modules only the emitter changed, for a client that reloads on every
            /// module nobody accepts.
            reparsed_only: bool = false,
            /// Start over for a new or dropped input that is no module, a stylesheet for example.
            any_input: bool = false,
        };

        /// Compare a published result with what the consumer has. `settle` has to follow.
        pub fn deliver(self: *IncrementalBundler, result: *const BundleResult, policy: Policy) !Delivery {
            var full = self.start_over;
            const modules = result.module_dev_codes;
            const other_modules = if (modules) |codes| self.moduleSetChanged(codes) else false;
            if (policy.any_input) {
                const other_styles = !try samePaths(self.allocator, self.last_styles, result.css_module_paths);
                const other_paths = !try samePaths(self.allocator, self.last_paths, result.module_paths);
                try self.rememberPaths(result);
                // A new module comes with new lookups.
                const other_inputs = other_styles or (other_paths and !other_modules);
                if (other_inputs and !full) self.compiled_cache.clear();
                full = full or other_inputs;
            }
            const codes = modules orelse return .{ .full = full };
            if (full or (other_modules and self.lostCode(codes))) return .{};
            // New modules shift the names in files that nobody touched. Those still run as they are.
            const reparsed = if (policy.reparsed_only or other_modules) result.reparsed_paths else null;
            return .{ .full = false, .other_modules = other_modules, .updates = try self.copyChanges(codes, reparsed, result.hot_importers) };
        }

        /// Record whether the consumer got the output. `result` is its new baseline for
        /// updates, null when it takes complete output only.
        pub fn settle(self: *IncrementalBundler, result: ?*const BundleResult, delivered: bool) void {
            if (!delivered) {
                // A failed build replaced nothing. Its repair can be an update.
                if (!self.build_failed) self.behind = true;
                return;
            }
            const codes = (result orelse return).module_dev_codes orelse return;
            // Without a complete baseline the next delivery has to be complete as well.
            self.storeOutput(codes) catch self.failed();
        }

        /// 빌드 결과의 모듈 경로 집합이 캐시와 동일한지 비교 (#951).
        /// 카운트만 비교하면 빌드 경로 차이로 false positive가 발생할 수 있다.
        fn samePaths(allocator: std.mem.Allocator, old_opt: ?[]const []const u8, new_opt: ?[]const []const u8) !bool {
            const old = old_opt orelse return new_opt == null;
            const new = new_opt orelse return false;
            if (old.len != new.len) return false;
            var set: std.StringHashMapUnmanaged(void) = .empty;
            defer set.deinit(allocator);
            try set.ensureTotalCapacity(allocator, @intCast(old.len));
            for (old) |p| set.putAssumeCapacity(p, {});
            for (new) |p| if (!set.contains(p)) return false;
            return true;
        }

        fn rememberPaths(self: *IncrementalBundler, result: *const BundleResult) !void {
            const paths = if (result.module_paths) |paths| try dupePaths(self.allocator, paths) else null;
            errdefer if (paths) |copy| freePaths(self.allocator, copy);
            const styles = try dupePaths(self.allocator, result.css_module_paths);
            self.forgetPaths();
            self.last_paths = paths;
            self.last_styles = styles;
        }

        fn forgetPaths(self: *IncrementalBundler) void {
            if (self.last_paths) |paths| freePaths(self.allocator, paths);
            if (self.last_styles) |paths| freePaths(self.allocator, paths);
            self.last_paths = null;
            self.last_styles = null;
        }

        fn dupePaths(allocator: std.mem.Allocator, paths: []const []const u8) ![]const []const u8 {
            const copied = try allocator.alloc([]const u8, paths.len);
            errdefer allocator.free(copied);
            var filled: usize = 0;
            errdefer for (copied[0..filled]) |path| allocator.free(path);
            for (paths, copied) |path, *copy| {
                copy.* = try allocator.dupe(u8, path);
                filled += 1;
            }
            return copied;
        }

        fn freePaths(allocator: std.mem.Allocator, paths: []const []const u8) void {
            for (paths) |path| allocator.free(path);
            allocator.free(paths);
        }

        fn moduleSetChanged(self: *const IncrementalBundler, codes: []const BundleResult.ModuleDevCode) bool {
            if (codes.len != self.module_cache.count()) return true;
            for (codes) |code| if (!self.module_cache.contains(code.id)) return true;
            return false;
        }

        /// A module that comes back unchanged is a cache hit, and those carry no code.
        fn lostCode(self: *const IncrementalBundler, codes: []const BundleResult.ModuleDevCode) bool {
            for (codes) |code| if (!code.changed and !self.module_cache.contains(code.id)) return true;
            return false;
        }

        fn codeChanged(self: *const IncrementalBundler, code: BundleResult.ModuleDevCode) bool {
            // An emit cache hit carries only the module ID.
            if (!code.changed) return false;
            const old = self.module_cache.get(code.id) orelse return true;
            return !std.mem.eql(u8, old.code, code.code);
        }

        fn copyChanges(
            self: *const IncrementalBundler,
            codes: []const BundleResult.ModuleDevCode,
            reparsed_paths: ?[]const []const u8,
            hot_importers: ?HotImporters,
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
            var positions: std.ArrayList(u32) = .empty;
            defer positions.deinit(self.allocator);
            for (codes, 0..) |code, position| {
                // The code of a file that nobody saved can differ all the same: names of the bundle get
                // other numbers when a file comes or goes. Only what it takes from other files counts.
                if (self.module_cache.get(code.id)) |old| if (reparsed.count() > 0 and !reparsed.contains(code.id) and
                    code.passed_exports == old.passed_exports) continue;
                if (!self.codeChanged(code)) continue;
                const id = try self.allocator.dupe(u8, code.id);
                errdefer self.allocator.free(id);
                const bytes = try self.allocator.dupe(u8, code.code);
                errdefer self.allocator.free(bytes);
                const map = if (code.map) |m| try self.allocator.dupe(u8, m) else null;
                errdefer if (map) |m| self.allocator.free(m);
                try positions.append(self.allocator, @intCast(position));
                try updates.append(self.allocator, .{ .id = id, .code = bytes, .map = map });
            }
            if (updates.items.len > 0) if (hot_importers) |importers| {
                const statement = try importers.allocStatement(self.allocator, codes, positions.items);
                defer self.allocator.free(statement);
                // Behind the code, where it moves no line of the source map.
                const last = &updates.items[updates.items.len - 1];
                const joined = try std.mem.concat(self.allocator, u8, &.{ last.code, statement });
                self.allocator.free(last.code);
                last.code = joined;
            };
            return updates.toOwnedSlice(self.allocator);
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
                try self.compiled_cache.dropUnused();
            }
            for (codes) |code| {
                if (self.module_cache.getPtr(code.id)) |old| {
                    if (!code.changed) continue;
                    old.passed_exports = code.passed_exports;
                    if (std.mem.eql(u8, old.code, code.code)) continue;
                    const replacement = try self.allocator.dupe(u8, code.code);
                    self.allocator.free(old.code);
                    old.code = replacement;
                } else {
                    const id = try self.allocator.dupe(u8, code.id);
                    errdefer self.allocator.free(id);
                    const bytes = try self.allocator.dupe(u8, code.code);
                    errdefer self.allocator.free(bytes);
                    try self.module_cache.put(self.allocator, id, .{ .id = id, .code = bytes, .passed_exports = code.passed_exports });
                }
            }
        }
    };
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
            session.settle(&result, true);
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
    session.settle(&repaired, false);
    const retry = try session.build(t.io, .{});
    defer retry.deinit(t.allocator);
    try t.expect(session.full_reload and !retry.module_delta);
    try t.expectEqual(2, session.rebuild_count);
}

test "a repair updates what runs, unless other inputs changed as well" {
    const Session = @import("../composition.zig").incremental.IncrementalBundler;
    const helpers = @import("../tests/test_helpers.zig");
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.js", "import { word } from './dep'; console.log(word);");
    try helpers.writeFile(tmp.dir, "init.js", "globalThis.marker=1;");
    const entry = try helpers.absPath(&tmp, "entry.js");
    defer t.allocator.free(entry);
    const polyfill = try helpers.absPath(&tmp, "init.js");
    defer t.allocator.free(polyfill);
    const dep = try helpers.absPath(&tmp, "dep.js");
    defer t.allocator.free(dep);
    var session = Session.initWatch(t.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
        .polyfills = &.{polyfill},
    }, .live);
    defer session.deinit();
    const Round = struct { text: []const u8, polyfill: ?[]const u8 = null, full: bool = false, updates: usize = 0 };
    for ([_]Round{
        .{ .text = "export const word = 'one';", .full = true },
        .{ .text = "export const word = ;" },
        .{ .text = "export const word = 'one';" },
        .{ .text = "export const word = ;" },
        .{ .text = "export const word = ; // twice" },
        .{ .text = "export const word = 'two';", .updates = 1 },
        // What runs has the old polyfill, also after the build that saw the change failed.
        .{ .text = "export const word = ;", .polyfill = "globalThis.marker='OTHER';" },
        .{ .text = "export const word = 'two';", .full = true },
        .{ .text = "export const word = 'three';", .updates = 1 },
    }) |round| {
        try helpers.writeFile(tmp.dir, "dep.js", round.text);
        if (round.polyfill) |text| try helpers.writeFile(tmp.dir, "init.js", text);
        const changed: []const []const u8 = if (round.polyfill == null) &.{dep} else &.{ dep, polyfill };
        const result = try session.build(t.io, .{ .changed_paths = changed });
        defer result.deinit(t.allocator);
        const broken = std.mem.indexOf(u8, round.text, "= ;") != null;
        try t.expectEqual(broken, result.hasErrors());
        if (broken) {
            session.settle(&result, false);
            continue;
        }
        const delivery = try session.deliver(&result, .{});
        defer delivery.deinit(t.allocator);
        try t.expectEqual(round.full, delivery.full);
        try t.expectEqual(round.updates, if (delivery.updates) |updates| updates.len else 0);
        session.settle(&result, true);
    }
}

test "added modules are sent, also one that comes back, and modules nobody touched are not" {
    const Session = @import("../composition.zig").incremental.IncrementalBundler;
    const helpers = @import("../tests/test_helpers.zig");
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // All of them declare the same name, so every new module shifts the names of the others.
    try helpers.writeFile(tmp.dir, "a.js", "export const word = 'a';");
    try helpers.writeFile(tmp.dir, "b.js", "export const word = 'b';");
    try helpers.writeFile(tmp.dir, "page.css", "body { margin: 0 }");
    const with_a = "import { word } from './a'; console.log(word);";
    const with_b = "import { word } from './a'; import { word as b } from './b'; console.log(word, b);";
    try helpers.writeFile(tmp.dir, "entry.js", with_a);
    const entry = try helpers.absPath(&tmp, "entry.js");
    defer t.allocator.free(entry);
    var session = Session.initWatch(t.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    }, .live);
    defer session.deinit();
    const Round = struct { entry: []const u8, full: bool = false, others: bool = true, sent: []const []const u8 = &.{} };
    for ([_]Round{
        .{ .entry = with_a, .full = true },
        .{ .entry = with_b, .sent = &.{ "b.js", "entry.js" } },
        .{ .entry = with_a, .sent = &.{"entry.js"} },
        .{ .entry = with_b, .sent = &.{ "b.js", "entry.js" } },
        .{ .entry = with_b ++ "// edit\nconsole.log(1);", .others = false, .sent = &.{"entry.js"} },
        // A page has no link for its first stylesheet.
        .{ .entry = "import './page.css';" ++ with_b, .full = true },
        .{ .entry = "import './page.css';" ++ with_a, .sent = &.{"entry.js"} },
    }) |round| {
        try helpers.writeFile(tmp.dir, "entry.js", round.entry);
        const result = try session.build(t.io, .{ .changed_paths = &.{entry} });
        defer result.deinit(t.allocator);
        try t.expect(!result.hasErrors());
        const delivery = try session.deliver(&result, .{ .any_input = true });
        defer delivery.deinit(t.allocator);
        try t.expectEqual(round.full, delivery.full);
        try t.expectEqual(round.others and !round.full, delivery.other_modules);
        const updates = delivery.updates orelse &.{};
        try t.expectEqual(round.sent.len, updates.len);
        for (round.sent) |name| {
            for (updates) |update| {
                if (!std.mem.endsWith(u8, update.id, name)) continue;
                try t.expect(update.code.len > 0);
                break;
            } else return error.MissingUpdate;
        }
        session.settle(&result, true);
    }
}

test "a new file sends no barrel whose names stay the same" {
    const Session = @import("../composition.zig").incremental.IncrementalBundler;
    const helpers = @import("../tests/test_helpers.zig");
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // Every file has a default export, so the bundle numbers them, and a new file moves the numbers.
    try helpers.writeFile(tmp.dir, "leaf.js", "export const one = 1; export default () => 1;");
    try helpers.writeFile(tmp.dir, "barrel.js", "export * from './leaf'; import inner from './leaf'; export default () => inner();");
    try helpers.writeFile(tmp.dir, "added.js", "export const one = 7; export default () => 7;");
    try helpers.writeFile(tmp.dir, "entry.js", "import outer, { one } from './barrel'; console.log(outer(), one);");
    const entry = try helpers.absPath(&tmp, "entry.js");
    defer t.allocator.free(entry);
    var session = Session.initWatch(t.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    }, .live);
    defer session.deinit();
    for ([_]?[]const u8{ null, "import added from './added'; import outer, { one } from './barrel'; console.log(added(), outer(), one);" }) |text| {
        if (text) |code| try helpers.writeFile(tmp.dir, "entry.js", code);
        const result = try session.build(t.io, .{ .changed_paths = &.{entry} });
        defer result.deinit(t.allocator);
        try t.expect(!result.hasErrors());
        const delivery = try session.deliver(&result, .{ .any_input = true });
        defer delivery.deinit(t.allocator);
        if (text != null) {
            const updates = delivery.updates orelse &.{};
            for (updates) |update| try t.expect(!std.mem.endsWith(u8, update.id, "barrel.js"));
            try t.expectEqual(@as(usize, 2), updates.len);
        }
        session.settle(&result, true);
    }
}

test "a barrel is sent when the files behind it export something else, and only then" {
    const Session = @import("../composition.zig").incremental.IncrementalBundler;
    const helpers = @import("../tests/test_helpers.zig");
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "leaf.js", "export const one = 1;");
    try helpers.writeFile(tmp.dir, "barrel.js", "export * from './leaf';");
    try helpers.writeFile(tmp.dir, "top.js", "export * from './barrel'; export * from './top';");
    try helpers.writeFile(tmp.dir, "named.js", "export { one } from './leaf';");
    try helpers.writeFile(tmp.dir, "entry.js", "import * as top from './top'; import { one } from './named'; console.log(top, one);");
    const entry = try helpers.absPath(&tmp, "entry.js");
    defer t.allocator.free(entry);
    const leaf = try helpers.absPath(&tmp, "leaf.js");
    defer t.allocator.free(leaf);
    var session = Session.initWatch(t.allocator, .{
        .entry_points = &.{entry},
        .dev_mode = true,
        .collect_module_codes = true,
    }, .live);
    defer session.deinit();
    const Round = struct { leaf: []const u8, sent: []const []const u8 };
    for ([_]Round{
        .{ .leaf = "export const one = 1;", .sent = &.{} },
        .{ .leaf = "export const one = 2;", .sent = &.{"leaf.js"} },
        .{ .leaf = "export const one = 2; export const more = 3;", .sent = &.{ "leaf.js", "barrel.js", "top.js" } },
        .{ .leaf = "export const one = 2; export const more = 4;", .sent = &.{"leaf.js"} },
        .{ .leaf = "export const one = 2; export const other = 4;", .sent = &.{ "leaf.js", "barrel.js", "top.js" } },
        .{ .leaf = "export const one = 2;", .sent = &.{ "leaf.js", "barrel.js", "top.js" } },
    }, 0..) |round, i| {
        try helpers.writeFile(tmp.dir, "leaf.js", round.leaf);
        const result = try session.build(t.io, .{ .changed_paths = &.{leaf} });
        defer result.deinit(t.allocator);
        try t.expect(!result.hasErrors());
        const delivery = try session.deliver(&result, .{ .any_input = true });
        defer delivery.deinit(t.allocator);
        if (i > 0) {
            try t.expect(!delivery.full);
            const updates = delivery.updates orelse &.{};
            try t.expectEqual(round.sent.len, updates.len);
            for (round.sent, updates) |name, update| {
                var found = false;
                for (updates) |other| found = found or std.mem.endsWith(u8, other.id, name);
                try t.expect(found and update.code.len > 0);
            }
        }
        session.settle(&result, true);
    }
}

test "a file that an import would find now is asked for by its folder" {
    const Session = @import("../composition.zig").incremental.IncrementalBundler;
    const helpers = @import("../tests/test_helpers.zig");
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.js", "import './ui/button'; import 'package';");
    try helpers.writeFile(tmp.dir, "ui/button.js", "console.log('OLD');");
    try helpers.writeFile(tmp.dir, "node_modules/package/index.js", "import './other';");
    try helpers.writeFile(tmp.dir, "node_modules/package/other.js", "");
    const entry = try helpers.absPath(&tmp, "entry.js");
    defer t.allocator.free(entry);
    const folder = try helpers.absPath(&tmp, "ui");
    defer t.allocator.free(folder);
    var session = Session.initWatch(t.allocator, .{ .entry_points = &.{entry} }, .disk);
    defer session.deinit();
    for (0..4) |round| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var found: std.ArrayList([]const u8) = .empty;
        const added = try std.fs.path.join(arena.allocator(), &.{ folder, "button.ts" });
        switch (round) {
            0 => {},
            1 => {
                try helpers.writeFile(tmp.dir, "ui/button.css", "");
                try session.arrivals(t.io, folder, arena.allocator(), &found);
                try t.expectEqual(0, found.items.len);
                try helpers.writeFile(tmp.dir, "ui/button.ts", "console.log('NEW');");
                try session.arrivals(t.io, folder, arena.allocator(), &found);
                try t.expectEqual(1, found.items.len);
                try t.expectEqualStrings(added, found.items[0]);
            },
            2 => try tmp.dir.deleteFile(t.io, "ui/button.ts"),
            // Without a list of changes the session looks for itself.
            else => try helpers.writeFile(tmp.dir, "ui/button.ts", "console.log('NEW');"),
        }
        const result = try session.build(t.io, .{ .changed_paths = switch (round) {
            0, 3 => null,
            1 => found.items,
            else => &.{added},
        } });
        defer result.deinit(t.allocator);
        try t.expect(!result.hasErrors());
        try t.expect(std.mem.indexOf(u8, result.output, if (round % 2 == 0) "OLD" else "NEW") != null);
        try t.expect(session.followsFolder(folder));
        for (result.followed_folders) |path| try t.expect(std.mem.indexOf(u8, path, "node_modules") == null);
    }
}

test "a folder of import.meta.glob counts as its list of names" {
    const Session = @import("../composition.zig").incremental.IncrementalBundler;
    const helpers = @import("../tests/test_helpers.zig");
    const t = std.testing;
    for ([_]bool{ false, true }) |reports_paths| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.js", "console.log(import.meta.glob('./pages/*.js',{eager:true,import:'default'}));");
        try helpers.writeFile(tmp.dir, "pages/a.js", "export default 'PAGE_A';");
        const entry = try helpers.absPath(&tmp, "entry.js");
        defer t.allocator.free(entry);
        const folder = try helpers.absPath(&tmp, "pages");
        defer t.allocator.free(folder);
        var session = Session.initWatch(t.allocator, .{ .entry_points = &.{entry}, .dev_mode = true, .collect_module_codes = true }, .live);
        defer session.deinit();
        const events: Session.Request = if (reports_paths) .{ .changed_paths = &.{folder} } else .{};
        {
            const result = try session.build(t.io, .{});
            defer result.deinit(t.allocator);
            try t.expect(!result.hasErrors() and session.isAuxiliary(folder));
            // The output may still be written into the folder.
            for (result.protected_inputs) |path| try t.expect(!std.mem.eql(u8, path, folder));
        }
        // An editor can write a new file and move it over the old one.
        try tmp.dir.deleteFile(t.io, "pages/a.js");
        try helpers.writeFile(tmp.dir, "pages/a.js", "export default 'PAGE_A';");
        try t.expect(session.sameFolder(t.io, folder));
        {
            const result = try session.build(t.io, events);
            defer result.deinit(t.allocator);
            try t.expect(!session.full_reload);
        }
        try helpers.writeFile(tmp.dir, "pages/b.js", "export default 'PAGE_B';");
        try t.expect(!session.sameFolder(t.io, folder));
        {
            const result = try session.build(t.io, events);
            defer result.deinit(t.allocator);
            try t.expect(session.full_reload);
            try t.expect(std.mem.indexOf(u8, result.output, "PAGE_B") != null);
        }
    }
}

test "published module baseline preserves cache hits and detects replacements with the same count" {
    const Session = @import("../composition.zig").incremental.IncrementalBundler;
    var session = Session.init(std.testing.allocator, .{ .entry_points = &.{} });
    defer session.deinit();
    const old: BundleResult.ModuleDevCode = .{ .id = "old", .code = "before" };
    const replacement: BundleResult.ModuleDevCode = .{ .id = "new", .code = "after" };
    const hit: BundleResult.ModuleDevCode = .{ .id = "old", .code = "", .changed = false };
    try session.storeOutput(&.{old});
    try std.testing.expect(!session.codeChanged(hit));
    try session.storeOutput(&.{hit});
    try std.testing.expect(!session.codeChanged(old));
    try std.testing.expect(session.moduleSetChanged(&.{replacement}));
    try std.testing.expect(session.codeChanged(.{ .id = "old", .code = "unpublished" }));
    try std.testing.expect(!session.codeChanged(old));
    const emitted: BundleResult.ModuleDevCode = .{ .id = "old", .code = "updated", .map = "{}" };
    const updates = try session.copyChanges(&.{ emitted, replacement }, &.{"old"}, null);
    defer BundleResult.ModuleDevCode.freeAll(updates, std.testing.allocator);
    // The new one is sent although it was not parsed again.
    try std.testing.expectEqual(2, updates.len);
    try std.testing.expectEqualStrings("updated", updates[0].code);
    try std.testing.expectEqualStrings("{}", updates[0].map.?);
    try session.storeOutput(&.{replacement});
    try std.testing.expect(!session.moduleSetChanged(&.{replacement}));
    try std.testing.expect(session.moduleSetChanged(&.{old}));
}
