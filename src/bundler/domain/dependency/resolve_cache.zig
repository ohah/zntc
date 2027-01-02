//! ZNTC Bundler — Resolve Cache + External 처리
//!
//! D064 (import kind별 resolver), D069 (external 옵션), D081 (3계층 Layer 2).
//!
//! 역할:
//!   1. external 패턴 매칭 (문자열 + `*` 글롭)
//!   2. resolve 결과 캐싱 (동일 specifier 재해석 방지)
//!   3. 플랫폼별 node 빌트인 자동 external
//!
//! 참고:
//!   - references/rolldown/crates/rolldown_resolver/src/resolver.rs (캐시 + kind별 분리)
//!   - references/esbuild/pkg/api/api.go (External []string)

const std = @import("std");
const spin = @import("../../../util/spin_lock.zig");
const StringKey = @import("../../../util/shard.zig").StringKey;
const resolver_mod = @import("resolver.zig");
const Resolver = resolver_mod.Resolver;
const ResolveResult = resolver_mod.ResolveResult;
const plugin_mod = @import("../../ports/plugin.zig");
const ResolvedModule = plugin_mod.ResolvedModule;
const ResolveError = resolver_mod.ResolveError;
const types = @import("../types.zig");
const ModuleType = types.ModuleType;
const ImportKind = types.ImportKind;
const pkg_json = @import("package_json.zig");
const css_scanner = @import("css_scanner.zig");
const profile = @import("../../../profile.zig");

/// 타겟 플랫폼. codegen.Platform을 번들러 전체에서 공유.
pub const Platform = @import("../../../codegen/codegen.zig").Platform;

/// Node.js 빌트인 모듈 목록 (node: 프리픽스 없이).
/// platform=node일 때 자동 external로 처리.
/// platform=browser일 때 resolve 실패 시 빈 모듈로 대체 (esbuild "(disabled)" 방식).
pub const node_builtins: []const []const u8 = &.{
    "assert",         "async_hooks",         "buffer",     "child_process",
    "cluster",        "console",             "constants",  "crypto",
    "dgram",          "diagnostics_channel", "dns",        "domain",
    "events",         "fs",                  "http",       "http2",
    "https",          "inspector",           "module",     "net",
    "os",             "path",                "perf_hooks", "process",
    "punycode",       "querystring",         "readline",   "repl",
    "stream",         "string_decoder",      "sys",        "timers",
    "tls",            "trace_events",        "tty",        "url",
    "util",           "v8",                  "vm",         "wasi",
    "worker_threads", "zlib",
};

/// 빌트인의 하위 경로는 이것뿐이다. `events/` 나 `buffer/index.js` 는 이름이 같은 npm 패키지다.
const node_builtin_paths: []const []const u8 = &.{
    "assert/strict",      "dns/promises",     "fs/promises",
    "inspector/promises", "path/posix",       "path/win32",
    "readline/promises",  "stream/consumers", "stream/promises",
    "stream/web",         "timers/promises",  "util/types",
};

/// resolve 결과 캐시 샤드 수 (2의 거듭제곱). 병렬 discover 에서 worker 들이 mutex 한 개에
/// 직렬화되던 걸 분산 — `util/shard.zig` 로 샤드를 골라 서로 다른 cache line 을 쓰게 한다.
const num_resolve_cache_shards = 16;

/// Path string interning pool (PR resolve interning, oxc/parcel 패턴).
///
/// 모든 resolve 결과의 path string 을 단일 pool 에 저장. 같은 path 가 여러 cache 엔트리,
/// caller (Module / CachedResolvedDep) 에서 등장해도 *동일 slice 참조*.
///
/// 메모리 lifetime:
/// - `shard.arena` 가 interned bytes 소유. `ResolveCache.deinit` 시 한 번에 free.
/// - 모든 caller 가 *borrow only* — `allocator.free(interned_path)` 호출 금지.
///
/// thread-safety (PR #3750): 16-shard. `util/shard.zig` 로
/// shard 선택 — `cacheShardFor` 와 동일. 같은 path 는 항상 같은 shard 에 landing 하므로
/// uniqueness 보장. single mutex 회귀 회복.
pub const PathInternPool = struct {
    pub const num_shards = 16;

    comptime {
        // num_shards 는 power-of-two — `& (num_shards - 1)` mask 유효성 보장.
        std.debug.assert(@popCount(@as(u32, num_shards)) == 1);
        // sweep review: cache_shards 와 같은 N 유지 — drift 시 hash 분포 invariant 깨짐.
        std.debug.assert(num_shards == num_resolve_cache_shards);
    }

    /// 모든 필드 non-optional — `PathInternPool{}` 직접 초기화를 compile-time 차단,
    /// `init()` 호출 강제. (5-angle review 일치: optional + default 로 두면 첫 intern 에서
    /// null unwrap panic 가능.)
    shards: [num_shards]Shard,
    /// init 시 받은 allocator 영구 보관 — intern/deinit 가 다른 allocator 를 받아 set
    /// 의 bucket 이 mismatched 한 allocator 로 free 되는 footgun 차단 (sweep review).
    parent_allocator: std.mem.Allocator,

    /// `pub` 으로 노출하지 않음 — 외부에서 `PathInternPool.Shard{...}` 직접 생성으로
    /// init() 강제를 우회하는 것을 차단 (sweep review).
    const Shard = struct {
        arena: std.heap.ArenaAllocator,
        /// interned bytes set. key = slice into `arena`. value = void.
        set: std.StringHashMapUnmanaged(void) = .empty,
        mutex: spin.SpinLock = .{},
    };

    pub fn init(parent_allocator: std.mem.Allocator) PathInternPool {
        var pool: PathInternPool = .{
            .shards = undefined,
            .parent_allocator = parent_allocator,
        };
        for (&pool.shards) |*s| {
            s.* = .{
                .arena = std.heap.ArenaAllocator.init(parent_allocator),
                .set = .{},
                .mutex = .{},
            };
        }
        return pool;
    }

    pub fn deinit(self: *PathInternPool) void {
        for (&self.shards) |*s| {
            s.set.deinit(self.parent_allocator);
            s.arena.deinit();
        }
    }

    /// path → shard 선택. `cacheShardFor` 와 동일.
    inline fn shardFor(self: *PathInternPool, key: StringKey) *Shard {
        return &self.shards[key.index(num_shards)];
    }

    /// path 가 pool 에 있으면 그 slice 반환, 없으면 dupe 후 추가.
    /// 반환된 slice 의 lifetime = pool 의 lifetime (= ResolveCache lifetime).
    pub fn intern(self: *PathInternPool, path: []const u8) std.mem.Allocator.Error![]const u8 {
        const key = StringKey.init(path);
        const shard = self.shardFor(key);
        shard.mutex.lock();
        defer shard.mutex.unlock();

        // getOrPut grows a full table even on a hit. Keep hits allocation-free.
        if (shard.set.available == 0) {
            if (shard.set.getKeyAdapted(key, StringKey.Adapter{})) |existing| return existing;
        }
        const slot = try shard.set.getOrPutAdapted(self.parent_allocator, key, StringKey.Adapter{});
        if (!slot.found_existing) {
            // Remove the uninitialized entry before unlocking if the arena is full.
            errdefer shard.set.removeByPtr(slot.key_ptr);
            slot.key_ptr.* = try shard.arena.allocator().dupe(u8, path);
        }
        return slot.key_ptr.*;
    }

    /// 두 path 를 intern. 각각 별도 shard 일 수 있어 두 번 lock. (single-lock atomicity
    /// 의존 없음 — caller 는 즉시 ResolvedModule 구성, OOM 시 input string 만 errdefer
    /// 로 해제. 부분 commit 된 interned bytes 는 pool deinit 시 일괄 reclaim.)
    pub fn internPair(
        self: *PathInternPool,
        path1: []const u8,
        path2: ?[]const u8,
    ) std.mem.Allocator.Error!struct { []const u8, ?[]const u8 } {
        const p1 = try self.intern(path1);
        const p2: ?[]const u8 = if (path2) |p| try self.intern(p) else null;
        return .{ p1, p2 };
    }
};

pub const ResolveCache = struct {
    allocator: std.mem.Allocator,
    resolver: Resolver,
    builtins: @import("../../ports/plugin.zig").Builtins,
    /// 병렬 resolve 결과 캐시 — `num_resolve_cache_shards` 개의 (mutex + map) 로 샤딩.
    cache_shards: [num_resolve_cache_shards]CacheShard,
    /// PR resolve interning: 모든 resolved path 의 single-source-of-truth pool.
    /// caller 는 *borrow only*, free 안 함. `deinit` 시 일괄 reclaim.
    path_pool: PathInternPool,
    /// (deferred 5) `.dataurl.data` 전용 arena. data 가 base64 큰 메모리라 path_pool
    /// (StringHashMap dedup) 부적합 — 별도 arena 로 caller-borrow 일관성 확보 + ""
    /// placeholder 위험 제거. dedup 없음 (data 가 모듈마다 다르고 hash 매칭 거의 없음).
    ///
    /// **Memory bound**: monotonic 증가. `IncrementalBundler` 의 N rebuild 마다 ResolveCache
    /// 재생성 (PR #3756) 으로 자동 reclaim — watch mode 무한 누적 방지.
    ///
    /// **Lock order** (ResolveCache 의 모든 mutex):
    ///   1. `cache_shards[i].mutex` (resolve cache shard)
    ///   2. `path_pool.shards[i].mutex` (path intern shard)
    ///   3. `realpath_cache.shards[i].mutex` (realpath dir cache shard) — R2 (#3745)
    ///   4. `dataurl_arena_mutex` (this)
    ///   5. `browser_cache_mutex`
    /// 잠금 시 *반드시 위 순서* — 역순/중첩 잠금 금지 (deadlock). 현재 코드는 각 mutex
    /// 가 짧은 critical section 안에서만 잠겨 상호배제 영향 없지만 future 추가 시 enforce.
    dataurl_arena: std.heap.ArenaAllocator,
    dataurl_arena_mutex: spin.SpinLock = .{},
    external_patterns: []const []const u8,
    /// external 방출 시 지정자를 바꾸는 매핑 (#4616). 해석에는 관여하지 않는다.
    external_alias: []const resolver_mod.AliasEntry = &.{},
    platform: Platform,
    packages_external: bool = false,

    /// 디렉토리 엔트리 캐시 — readdir() 결과를 메모리에 보관하여 stat() syscall 대폭 감소.
    dir_cache: resolver_mod.DirEntryCache,
    realpath_cache: resolver_mod.RealpathCache,
    /// package.json 파싱 캐시 — 디렉토리당 1회 read+parse (importer 디렉토리마다 재파싱 방지).
    pkg_json_cache: pkg_json.PackageJsonCache,
    // Cache hits replay decisions without repeating the underlying reads.
    // Keep their dependencies until the same cache is invalidated.
    inputs: @import("input_set.zig").InputSet,
    /// Missing candidates, including those skipped in favor of a fallback. Creating one invalidates this cache,
    /// but unlike `inputs` they were never read and do not restrict outputs.
    missing: @import("input_set.zig").InputSet,

    /// 패키지 디렉토리별 browser 필드 override 캐시 (disabled + string remap).
    /// pkg_dir_path → BrowserOverrides (null 이면 browser 필드 없음).
    browser_overrides_cache: std.StringHashMapUnmanaged(?BrowserOverrides) = .empty,
    /// `browser_overrides_cache` 접근 보호 — `getBareModuleOverride` 는 어떤 락도 안 쥐고
    /// 호출되므로(`resolveInner` 의 pre-resolve 분기) 두 worker 가 같은 패키지를 처음
    /// 만나면 `.put` 이 동시에 일어나 HashMap 이 깨질 수 있다.
    browser_cache_mutex: spin.SpinLock = .{},
    /// 커스텀 조건이 병합된 조건 배열 (import용, require용).
    conditions_import: []const []const u8 = &.{},
    conditions_require: []const []const u8 = &.{},
    conditions_allocated: bool = false,

    const CacheShard = struct {
        mutex: spin.SpinLock = .{},
        map: std.StringHashMapUnmanaged(CachedResult) = .empty,
    };

    fn cacheShardFor(self: *ResolveCache, cache_key: StringKey) *CacheShard {
        return &self.cache_shards[cache_key.index(num_resolve_cache_shards)];
    }

    /// browser 필드 override — 4 축 분리 (path-key / module-key) × (disabled / remap).
    /// path_* : 키가 "./..." 로 시작 — 패키지 루트 상대 경로 매칭.
    /// module_*: 키가 bare name ("fs", "module-a") — specifier 직접 매칭, resolve 전.
    /// [spec: package-browser-field-spec] (#1530).
    const BrowserOverrides = struct {
        path_disabled: std.StringHashMapUnmanaged(void) = .empty,
        path_remap: std.StringHashMapUnmanaged([]const u8) = .empty,
        module_disabled: std.StringHashMapUnmanaged(void) = .empty,
        module_remap: std.StringHashMapUnmanaged([]const u8) = .empty,

        fn deinit(self: *BrowserOverrides, allocator: std.mem.Allocator) void {
            inline for (&[_]*std.StringHashMapUnmanaged(void){ &self.path_disabled, &self.module_disabled }) |s| {
                var ki = s.keyIterator();
                while (ki.next()) |k| allocator.free(k.*);
                s.deinit(allocator);
            }
            inline for (&[_]*std.StringHashMapUnmanaged([]const u8){ &self.path_remap, &self.module_remap }) |r| {
                var it = r.iterator();
                while (it.next()) |e| {
                    allocator.free(e.key_ptr.*);
                    allocator.free(e.value_ptr.*);
                }
                r.deinit(allocator);
            }
        }

        fn isEmpty(self: *const BrowserOverrides) bool {
            return self.path_disabled.count() == 0 and self.path_remap.count() == 0 and
                self.module_disabled.count() == 0 and self.module_remap.count() == 0;
        }
    };

    /// browser override 결과 — path-key 와 bare-module-key 양쪽에서 공용.
    /// remap 의 의미는 caller 문맥 결정: path-key 조회면 pkg-root 상대 경로, bare-module 조회면 replacement specifier.
    const OverrideKind = union(enum) {
        none,
        disabled,
        remap: []const u8,
    };

    /// Remap chain cycle 방어 — depth 3 이상이면 원본 경로로 fallback (#1530).
    const MAX_REMAP_DEPTH: u8 = 3;

    /// Cache 의 internal storage. external 모듈은 isExternal 이 즉시 null 반환하므로
    /// 별도 variant 불필요.
    const CachedResult = union(enum) {
        resolved: ResolvedModule,
        not_found,
        /// `--alias`/`--fallback` 대상 해석 실패 (#4606) — 캐시 적중에서도 같은 사실을 돌려준다.
        mapped_not_found,
    };

    /// 플랫폼 + import kind에 따른 기본 조건 세트.
    fn baseConditionsFor(platform: Platform, kind: ImportKind) []const []const u8 {
        const c = pkg_json.condition;
        return switch (kind) {
            .require => switch (platform) {
                .node => &.{ c.require, c.node, c.default },
                // `module` as for `import`: two conditions would bring a package in twice.
                .browser => &.{ c.require, c.browser, c.module, c.default },
                .neutral => &.{ c.require, c.module, c.default },
                // Metro: `unstable_conditionNames: ["react-native"]` + 리졸버가
                // importer 시점에 `require` / `default` 를 자동 추가
                // (`references/metro/packages/metro-resolver/src/utils/matchSubpathFromExportsLike.js`).
                // ESM 패키지가 react-native 조건 없이 require/default 만 노출해도
                // Metro 는 `require` 매칭으로 정상 해석함 → `require` 를 살려야 한다.
                .react_native => &.{ c.react_native, c.require, c.default },
            },
            else => switch (platform) {
                .node => &.{ c.node, c.import, c.module, c.default },
                .browser => &.{ c.browser, c.import, c.module, c.default },
                .neutral => &.{ c.import, c.module, c.default },
                // Metro: `unstable_conditionNames: ["react-native"]` + 리졸버가
                // ESM importer 에서 `import` / `default` 를 자동 추가.
                // ESM-only 패키지가 react-native 조건 없이 `import`/`default` 만
                // 노출하는 경우에도 Metro 는 `./dist/index.js` 같은 import 분기를
                // 정상 해석한다. `module` 은 RN 표준 main field 가 아니므로 미포함.
                .react_native => &.{ c.react_native, c.import, c.default },
            },
        };
    }

    /// 플랫폼별 기본 main_fields 순서. 사용자가 --main-fields를 지정하지 않으면 적용.
    /// Rspack/Webpack-style ESM-friendly 기본값: `module` 필드를 `main`보다 우선한다.
    /// browser는 "browser" 필드(string)로 main을 교체해야 debug 같은 패키지가 올바르게
    /// 브라우저 빌드로 해석된다.
    fn defaultMainFieldsFor(platform: Platform) []const []const u8 {
        const f = pkg_json.field;
        return switch (platform) {
            .browser => &.{ f.browser, f.module, f.main },
            .node => &.{ f.module, f.main },
            .neutral => &.{ f.module, f.main },
            .react_native => &.{ f.react_native, f.browser, f.main },
        };
    }

    /// 기본 조건에 커스텀 조건을 병합한 배열을 생성한다.
    /// 커스텀 조건은 "default" 앞에 삽입 (esbuild 동작: 커스텀 조건이 default보다 우선).
    fn buildConditions(allocator: std.mem.Allocator, base: []const []const u8, custom: []const []const u8) ![]const []const u8 {
        if (custom.len == 0) return base;
        var result = try std.ArrayList([]const u8).initCapacity(allocator, base.len + custom.len);
        // "default" 앞에 커스텀 조건 삽입
        for (base) |cond| {
            if (std.mem.eql(u8, cond, "default")) {
                for (custom) |c| result.appendAssumeCapacity(c);
            }
            result.appendAssumeCapacity(cond);
        }
        return result.toOwnedSlice(allocator);
    }

    fn conditionsFor(self: *const ResolveCache, kind: ImportKind) []const []const u8 {
        return switch (kind) {
            .require => self.conditions_require,
            else => self.conditions_import,
        };
    }

    pub const InitOptions = struct {
        inputs: @import("../../ports/inputs.zig").Inputs,
        platform: Platform = .browser,
        external_patterns: []const []const u8 = &.{},
        external_alias: []const resolver_mod.AliasEntry = &.{},
        custom_conditions: []const []const u8 = &.{},
        preserve_symlinks: bool = false,
        /// 일반 node_modules 탐색 실패 시 source_dir 의 realpath 디렉토리로 한 번 더 탐색.
        resolve_symlink_siblings: bool = false,
        /// Metro `resolver.disableHierarchicalLookup` 호환 — parent dir walk-up 차단.
        disable_hierarchical_lookup: bool = false,
        alias: []const resolver_mod.AliasEntry = &.{},
        /// tsconfig `paths` (절대 경로로 정규화됨).
        /// ⚠️ **alias 가 먼저**다 — `--alias` 가 치환하면 이 블록은 통째로 건너뛴다.
        /// 매칭되는 엔트리 중 **가장 구체적인 것 하나**만 쓰고(exact > 최장 prefix > 최장 suffix),
        /// 그 엔트리의 targets 만 순서대로 시도한다. 덜 구체적인 엔트리가 구제하지 않는다.
        /// 상대 specifier 와 의존 패키지 안의 importer 에는 적용되지 않는다.
        ts_paths: []const @import("../../../config.zig").TsConfig.PathEntry = &.{},
        prepared_styles: types.PreparedStyles = .{},
        /// webpack resolve.fallback / Metro extraNodeModules 호환.
        fallback: []const resolver_mod.FallbackEntry = &.{},
        /// Metro resolver.blockList 호환 — 해석 차단 패턴.
        block_list: []const []const u8 = &.{},
        resolve_extensions: []const []const u8 = &.{},
        main_fields: []const []const u8 = &.{},
        /// --packages=external: 모든 bare import를 external 처리
        packages_external: bool = false,
        /// --node-paths: NODE_PATH 추가 탐색 경로
        node_paths: []const []const u8 = &.{},
    };

    /// Reused caches must read every kind of input from the same backend.
    pub fn usesFilesystem(self: *const ResolveCache, filesystem: @import("../../ports/filesystem.zig").FileSystem) bool {
        return filesystem.sameBackend(self.resolver.filesystem) and
            filesystem.sameBackend(self.dir_cache.filesystem) and
            filesystem.sameBackend(self.realpath_cache.filesystem) and
            filesystem.sameBackend(self.pkg_json_cache.filesystem);
    }

    pub fn init(
        allocator: std.mem.Allocator,
        options: InitOptions,
    ) ResolveCache {
        const platform = options.platform;
        const external_patterns = options.external_patterns;
        const custom_conditions = options.custom_conditions;
        const preserve_symlinks = options.preserve_symlinks;
        const alias = options.alias;
        var r = Resolver.init(allocator, options.inputs.filesystem);
        r.preserve_symlinks = preserve_symlinks;
        r.resolve_symlink_siblings = options.resolve_symlink_siblings;
        r.disable_hierarchical_lookup = options.disable_hierarchical_lookup;
        r.alias = alias;
        r.ts_paths = options.ts_paths;
        r.prepared_styles = options.prepared_styles;
        r.fallback = options.fallback;
        r.block_list = options.block_list;
        r.custom_extensions = options.resolve_extensions;
        r.main_fields = if (options.main_fields.len == 0) defaultMainFieldsFor(platform) else options.main_fields;
        r.node_paths = options.node_paths;
        r.react_native_asset_scale_fallback = platform == .react_native;
        const has_custom = custom_conditions.len > 0;
        const cond_import = if (has_custom)
            buildConditions(allocator, baseConditionsFor(platform, .static_import), custom_conditions) catch baseConditionsFor(platform, .static_import)
        else
            baseConditionsFor(platform, .static_import);
        const cond_require = if (has_custom)
            buildConditions(allocator, baseConditionsFor(platform, .require), custom_conditions) catch baseConditionsFor(platform, .require)
        else
            baseConditionsFor(platform, .require);
        r.conditions = cond_import;
        var cache_shards: [num_resolve_cache_shards]CacheShard = undefined;
        for (&cache_shards) |*s| s.* = .{ .map = .empty };
        const rc = ResolveCache{
            .allocator = allocator,
            .resolver = r,
            .builtins = options.inputs.builtins,
            .cache_shards = cache_shards,
            .path_pool = PathInternPool.init(allocator),
            .dataurl_arena = std.heap.ArenaAllocator.init(allocator),
            .external_patterns = external_patterns,
            .external_alias = options.external_alias,
            .platform = platform,
            .packages_external = options.packages_external,
            .dir_cache = resolver_mod.DirEntryCache.init(allocator, options.inputs.filesystem),
            .realpath_cache = resolver_mod.RealpathCache.init(allocator, options.inputs.filesystem),
            .inputs = .{ .allocator = allocator },
            .missing = .{ .allocator = allocator },
            .pkg_json_cache = pkg_json.PackageJsonCache.init(allocator, options.inputs.filesystem),
            .browser_overrides_cache = .empty,
            .conditions_import = cond_import,
            .conditions_require = cond_require,
            .conditions_allocated = has_custom,
        };
        return rc;
    }

    /// Copy effective import/require policies into a fresh child cache. Only
    /// the two containers are child-owned; condition strings borrow the parent
    /// during its synchronous subbuild. Publish neither policy on OOM.
    pub fn cloneEffectiveConditionsFrom(self: *ResolveCache, parent: *const ResolveCache) !void {
        const import_conditions = try self.allocator.dupe([]const u8, parent.conditions_import);
        errdefer self.allocator.free(import_conditions);
        const require_conditions = try self.allocator.dupe([]const u8, parent.conditions_require);
        if (self.conditions_allocated) {
            self.allocator.free(self.conditions_import);
            self.allocator.free(self.conditions_require);
        }
        self.conditions_import = import_conditions;
        self.conditions_require = require_conditions;
        self.conditions_allocated = true;
        self.resolver.conditions = import_conditions;
    }

    pub fn deinit(self: *ResolveCache) void {
        self.dir_cache.deinit();
        self.realpath_cache.deinit();
        self.pkg_json_cache.deinit();
        self.inputs.deinit();
        self.missing.deinit();

        // 캐시된 cache_key 만 free — value 의 path/resolve_dir 는 path_pool 소유 (자동 reclaim).
        for (&self.cache_shards) |*shard| {
            var it = shard.map.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
            }
            shard.map.deinit(self.allocator);
        }

        // PR resolve interning: path pool 일괄 reclaim.
        self.path_pool.deinit();
        // (deferred 5) dataurl.data arena 일괄 reclaim.
        self.dataurl_arena.deinit();

        // browser overrides 캐시 해제
        var bd_it = self.browser_overrides_cache.iterator();
        while (bd_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            // ⚠️ 슬롯을 **직접** 가리켜야 한다. `if (entry.value_ptr.*) |*overrides|` 형태로
            // 두면 browser map 을 가진 패키지마다 3 allocation 이 샌다 (zig 0.16.0 에서 A/B
            // 측정 — 이 줄만 되돌리면 GPA 가 leak 을 잡는다). 원인은 언어 의미론이 아니라
            // 이 자리에서 관측된 사실로만 적는다.
            if (entry.value_ptr.* != null) entry.value_ptr.*.?.deinit(self.allocator);
        }
        self.browser_overrides_cache.deinit(self.allocator);
        if (self.conditions_allocated) {
            self.allocator.free(self.conditions_import);
            self.allocator.free(self.conditions_require);
        }
    }

    /// specifier를 해석한다. 캐시 히트 시 캐시에서 반환하고, 없으면 디스크를 새로 본다.
    /// 다른 스레드가 스캔하는 동안에도 불린다 (늦게 해석하는 barrel 의 import).
    /// 결과는 `ResolvedModule` (union(enum)) — caller 가 variant 분기 처리.
    /// Phase 1 단계에선 file/disabled variant 만 반환.
    pub fn resolve(
        self: *ResolveCache,
        io: std.Io,
        source_dir: []const u8,
        specifier: []const u8,
        kind: ImportKind,
    ) ResolveError!?ResolvedModule {
        return self.resolveInner(.new, io, source_dir, specifier, kind);
    }

    /// Whether the files it finds are named by their real paths.
    pub fn followsLinks(self: *const ResolveCache) bool {
        return !self.resolver.preserve_symlinks;
    }

    /// 스캔 스레드용. 디렉터리 목록과 package.json 도 이 빌드의 캐시에서 읽는다.
    pub fn resolveThreadSafe(
        self: *ResolveCache,
        io: std.Io,
        source_dir: []const u8,
        specifier: []const u8,
        kind: ImportKind,
    ) ResolveError!?ResolvedModule {
        return self.resolveInner(.cached, io, source_dir, specifier, kind);
    }

    /// resolve 공통 구현. 결과 캐시는 언제나 샤드의 mutex 로 보호한다. `stats` 는 파일이 있는지를
    /// 새로 볼지 빌드의 캐시에서 읽을지를 정한다.
    ///
    /// URL 상대 참조(worker #4483 / CSS `url()` #4485)는 지정자 철자를 **바꾸지 않고**
    /// `Resolver.url_relative` 플래그로 처리한다 (#4604). 이전엔 `"./" ++ spec` 을 만들어
    /// resolve 를 한 번 더 돌렸는데, 그러면 alias·`--fallback`·패키지 `browser` 필드·external
    /// 패턴·캐시 키가 전부 다른 철자를 보게 돼 각각 어긋났다.
    ///
    /// import record 의 원문 specifier 도 **절대 건드리지 않는다**: bundler 의 worker_map 키와
    /// codegen 의 조회 키가 둘 다 소스 원문이라, 스캔 시점에 고쳐 놓으면 lookup 이 어긋나
    /// 원문 emit (= 404) 으로 돌아간다. CSS 도 같다 — css_emitter 는 record 의 span/suffix 로
    /// 원문 구간을 치환한다.
    fn resolveInner(
        self: *ResolveCache,
        comptime stats: enum { new, cached },
        io: std.Io,
        source_dir: []const u8,
        specifier: []const u8,
        kind: ImportKind,
    ) ResolveError!?ResolvedModule {
        var scope = profile.begin(.resolve);
        defer scope.end();

        {
            var external_scope = profile.begin(.resolve_external);
            defer external_scope.end();
            if (self.isExternalForKind(specifier, kind)) return null;
            // external 패턴은 **alias 치환 전** 이름으로만 검사한다 — 치환 후 이름으로
            // external 을 판정하려면 emit 이 그 이름을 써야 하는데 지금은 record 의 원문
            // specifier 를 쓴다. alias × external 조합은 #4605 에서 다룬다.
        }

        // 스택 버퍼로 캐시 키 생성 (alloc/free 제거)
        var key_buf: [8192]u8 = undefined;
        const kind_str = @tagName(kind);
        const key_len = source_dir.len + 1 + specifier.len + 1 + kind_str.len;
        const key_bytes = blk: {
            var key_scope = profile.begin(.resolve_cache_key);
            defer key_scope.end();
            break :blk if (key_len <= key_buf.len) stack_key: {
                var pos: usize = 0;
                @memcpy(key_buf[pos .. pos + source_dir.len], source_dir);
                pos += source_dir.len;
                key_buf[pos] = 0;
                pos += 1;
                @memcpy(key_buf[pos .. pos + specifier.len], specifier);
                pos += specifier.len;
                key_buf[pos] = 0;
                pos += 1;
                @memcpy(key_buf[pos .. pos + kind_str.len], kind_str);
                pos += kind_str.len;
                break :stack_key key_buf[0..pos];
            } else self.makeCacheKey(source_dir, specifier, kind) catch
                return error.OutOfMemory;
        };
        defer if (key_len > key_buf.len) self.allocator.free(key_bytes);

        // 이 키가 속한 캐시 샤드 — lookup/store/putCache 모두 이 샤드의 mutex 로 보호.
        const cache_key = StringKey.init(key_bytes);
        const cache_shard = self.cacheShardFor(cache_key);

        // Only a failed worker URL is retried: its file may have been created
        // while the importer and this persistent cache remain unchanged.
        var retry_worker_negative = false;
        // 캐시 조회
        {
            var lookup_scope = profile.begin(.resolve_cache_lookup);
            defer lookup_scope.end();
            cache_shard.mutex.lock();
            defer cache_shard.mutex.unlock();
            if (cache_shard.map.getAdapted(cache_key, StringKey.Adapter{})) |cached| {
                switch (cached) {
                    // PR resolve interning: cache 의 path/resolve_dir 는 *interned* — caller 가
                    // borrow only. dupe 회피.
                    .resolved => |m| return switch (m) {
                        .file => |f| fileResult(f.path, f.resolve_dir, f.module_type, f.is_module_field),
                        .disabled => |d| disabledResult(d.path, d.module_type),
                        .virtual, .dataurl, .external, .custom => unreachable,
                    },
                    .not_found => if (kind == .worker) {
                        retry_worker_negative = true;
                    } else return error.ModuleNotFound,
                    .mapped_not_found => if (kind == .worker) {
                        retry_worker_negative = true;
                    } else return error.MappedTargetNotFound,
                }
            }
        }

        // browser 필드 bare module intercept — resolve 전 specifier 자체를 치환 / disable (#1530).
        // source_dir 이 node_modules/<pkg> 내부일 때만 적용 (pkg 의 browser 필드가 pkg 내부 import 에 적용).
        // cycle 방어: remap chain 은 최대 MAX_REMAP_DEPTH 회까지만 반복.
        var effective_spec = specifier;
        var remap_buf: [MAX_REMAP_DEPTH][]const u8 = undefined;
        var remap_depth: u8 = 0;
        {
            var browser_scope = profile.begin(.resolve_browser_override);
            defer browser_scope.end();
            if (self.platform.isBrowserLike()) {
                while (remap_depth < MAX_REMAP_DEPTH) : (remap_depth += 1) {
                    // 동일 specifier 로 self-remap 이면 즉시 종료 (recursive-module fixture).
                    if (remap_depth > 0 and std.mem.eql(u8, effective_spec, remap_buf[remap_depth - 1])) break;
                    switch (self.getBareModuleOverride(io, source_dir, effective_spec)) {
                        .disabled => {
                            const disabled_path = std.fmt.allocPrint(self.allocator, "(disabled):{s}", .{effective_spec}) catch return error.OutOfMemory;
                            // interning: pool 에 store + 원본 free. cache + caller 둘 다 interned.
                            const result = try self.internDisabled(disabled_path, .js, .owned);
                            var store_scope = profile.begin(.resolve_cache_store);
                            defer store_scope.end();
                            self.putCache(cache_key, .{ .resolved = result }) catch {};
                            return result;
                        },
                        .remap => |rep| {
                            remap_buf[remap_depth] = effective_spec;
                            effective_spec = rep;
                            continue;
                        },
                        .none => break,
                    }
                }
            }
        }

        // 실제 resolve — resolver를 스택 복사하여 conditions 수정 방지
        var local_resolver = self.resolver;
        local_resolver.conditions = self.conditionsFor(kind);
        // 지정자가 모듈 이름이 아니라 URL 상대 참조인지 (#4604) — resolver 가 형제 파일을
        // paths·node_modules 보다 먼저 보게 한다.
        //
        // ⚠️ **원문 철자와 넘기는 철자가 같을 때만** 켠다. 위 루프에서 패키지 `browser` 필드가
        // remap 했다면 `effective_spec` 은 사용자가 쓴 적 없는 이름이고, 그건 `--alias` 와
        // 마찬가지로 **명시적 재작성**이라 동명 형제로 뒤집히면 안 된다 (resolver 쪽 alias
        // carve-out 과 같은 이유). 켜 두면 remap 대상 패키지가 패키지 내부의 동명 디렉토리에
        // 가려져 엉뚱한 자산이 방출된다.
        // `url_kind` 는 **철자와 무관하게 kind 만** 본다 — `url(./x)` 도 URL 참조라
        // 디렉토리가 대상이 될 수 없다. `url_relative`(탐색 순서) 와 축이 다르다.
        local_resolver.url_kind = isUrlRelativeKind(kind);
        local_resolver.track_stylesheet_url = kind == .css_url or kind == .css_import;
        local_resolver.stylesheet_import = kind == .css_import;
        local_resolver.url_relative = std.mem.eql(u8, effective_spec, specifier) and
            urlRelativeFor(kind, specifier) and
            !self.hasFallbackDisable(specifier);
        // Use a local resolver even on the linking thread. It must see fresh
        // stats, but every read must be attributed to the same cache owner.
        local_resolver.inputs = &self.inputs;
        local_resolver.pending_inputs = &self.missing;
        if (self.dir_cache.keeps_absent) local_resolver.absent = &self.dir_cache;
        if (stats == .cached or retry_worker_negative) {
            if (!retry_worker_negative) local_resolver.dir_cache = &self.dir_cache;
            local_resolver.realpath_cache = &self.realpath_cache;
            local_resolver.pkg_json_cache = &self.pkg_json_cache;
        }
        const resolve_ptr = &local_resolver;

        const result = blk: {
            var resolver_scope = profile.begin(.resolve_resolver);
            defer resolver_scope.end();
            var audit = self.resolver.trace.auditScope(.resolve_audit);
            defer if (audit.on) self.resolver.trace.print(.resolve_audit, "resolve bare={d} spec_len={d} src_len={d} ns={d}\n", .{ @intFromBool(!resolver_mod.isRelativeOrAbsolute(effective_spec)), effective_spec.len, source_dir.len, audit.elapsedNs() });
            break :blk resolve_ptr.resolve(io, source_dir, effective_spec) catch |err| switch (err) {
                error.ModuleNotFound, error.MappedTargetNotFound => {
                    // An empty module replaces these on a browser either way.
                    const stubbed = err == error.ModuleNotFound and self.platform.isBrowserLike() and isNodeBuiltin(effective_spec);
                    if (!stubbed and effective_spec.len > 0) {
                        // Failures are rare: repeat the lookup instead of
                        // recording every name a successful one skipped.
                        resolve_ptr.missing = &self.missing;
                        if (resolve_ptr.resolve(io, source_dir, effective_spec)) |found| {
                            self.allocator.free(found.path);
                            if (found.resolve_dir) |dir| self.allocator.free(dir);
                        } else |again| if (again == error.OutOfMemory) return again;
                    }
                    var store_scope = profile.begin(.resolve_cache_store);
                    defer store_scope.end();
                    self.putCache(cache_key, if (err == error.MappedTargetNotFound) .mapped_not_found else .not_found) catch {};
                    return err;
                },
                else => return err,
            };
        };

        // browser override 체크 + 캐시 저장 (disabled / remap / normal). `putCache` 만 락을 잡는다 —
        // 여기서 package.json 을 읽거나 다시 해석할 수 있어 그동안 다른 스레드를 세우면 안 된다.

        // resolver 가 `--fallback:NAME=false` (또는 다른 disabled 경로) 로 빈 모듈을
        // 반환한 경우 — disabled variant 로 캐싱 + 반환. 이 분기 없이는 `.file` 로
        // cache 되어 graph 단계에서 일반 파싱 시도 → "No loader configured" 에러.
        if (result.disabled) {
            // interning: result.path free + pool intern + cache & caller borrow.
            const disabled = try self.internDisabled(result.path, result.module_type, .owned);
            if (result.resolve_dir) |dir| self.allocator.free(dir);
            var store_scope = profile.begin(.resolve_cache_store);
            defer store_scope.end();
            self.putCache(cache_key, .{ .resolved = disabled }) catch {};
            return disabled;
        }

        if (self.platform.isBrowserLike()) {
            var browser_scope = profile.begin(.resolve_browser_override);
            defer browser_scope.end();
            const override = self.getBrowserOverride(io, result.path);
            switch (override) {
                .disabled => {
                    const disabled = try self.internDisabled(result.path, result.module_type, .owned);
                    if (result.resolve_dir) |dir| self.allocator.free(dir);
                    var store_scope = profile.begin(.resolve_cache_store);
                    defer store_scope.end();
                    self.putCache(cache_key, .{ .resolved = disabled }) catch {};
                    return disabled;
                },
                .remap => |rep| {
                    // rep 는 package-root 상대. Resolver.resolve(pkg_root, "./rep") 로
                    // 확장자 / directory index 등 정상 resolve path 재사용. 성공 시 대체 결과 반환.
                    if (findPackageDirPath(result.path)) |pkg_root| {
                        const spec_buf = std.fmt.allocPrint(self.allocator, "./{s}", .{rep}) catch {
                            // fallthrough — interning: result intern + cache store.
                            const file_result = try self.internAndFreeFile(result);
                            var store_scope = profile.begin(.resolve_cache_store);
                            defer store_scope.end();
                            self.putCache(cache_key, .{ .resolved = file_result }) catch {};
                            return file_result;
                        };
                        defer self.allocator.free(spec_buf);
                        // 0.16: resolve() 진입부가 self.io 를 쓰므로, 공유 self.resolver 대신
                        // worker-local 사본(resolve_ptr)을 써 동시쓰기 data race 제거(+ dir/
                        // realpath/pkg_json 캐시가 wired 된 사본이라 비캐시 fallback 도 제거).
                        const maybe_replaced = resolve_ptr.resolve(io, pkg_root, spec_buf);
                        if (maybe_replaced) |replaced| {
                            // 원본 result free — replaced 가 새 owner.
                            self.allocator.free(result.path);
                            if (result.resolve_dir) |dir| self.allocator.free(dir);
                            const file_result = try self.internAndFreeFile(replaced);
                            var store_scope = profile.begin(.resolve_cache_store);
                            defer store_scope.end();
                            self.putCache(cache_key, .{ .resolved = file_result }) catch {};
                            return file_result;
                        } else |_| {
                            // fallthrough — replacement 해결 실패 시 원본 사용.
                        }
                    }
                },
                .none => {},
            }
        }

        const file_result = try self.internAndFreeFile(result);
        {
            var store_scope = profile.begin(.resolve_cache_store);
            defer store_scope.end();
            self.putCache(cache_key, .{ .resolved = file_result }) catch {};
        }
        return file_result;
    }

    /// path 는 *interned* (path_pool 소유). caller 는 borrow only — free 안 함.
    /// `.borrowed` 명시로 caller-borrow 시맨틱 type-level 표명.
    fn fileResult(path: []const u8, resolve_dir: ?[]const u8, module_type: ModuleType, is_module_field: bool) ResolvedModule {
        return .{ .file = .{
            .path = path,
            .resolve_dir = resolve_dir,
            .module_type = module_type,
            .is_module_field = is_module_field,
            .owner = .borrowed,
        } };
    }

    fn disabledResult(path: []const u8, module_type: ModuleType) ResolvedModule {
        return .{ .disabled = .{ .path = path, .module_type = module_type, .owner = .borrowed } };
    }

    /// PR resolve interning helper — resolver 가 alloc 한 path 를 intern + 원본 free.
    /// 반환된 ResolvedModule 의 path 는 path_pool 소유 (caller borrow only).
    /// **OOM 시 input 도 free** (errdefer) — single-owner invariant 일관.
    fn internAndFreeFile(self: *ResolveCache, result: resolver_mod.ResolveResult) error{OutOfMemory}!ResolvedModule {
        errdefer {
            self.allocator.free(result.path);
            if (result.resolve_dir) |dir| self.allocator.free(dir);
        }
        const paths = try self.path_pool.internPair(result.path, result.resolve_dir);
        // resolver 원본 free — pool 이 단일 owner.
        self.allocator.free(result.path);
        if (result.resolve_dir) |dir| self.allocator.free(dir);
        return .{ .file = .{
            .path = paths[0],
            .resolve_dir = paths[1],
            .module_type = result.module_type,
            .is_module_field = result.is_module_field,
            .owner = .borrowed,
        } };
    }

    /// disabled variant 용 — path 단일 intern. `owner.isOwned()` 면 원본 free.
    /// **OOM 시 input 도 free** (errdefer) — single-owner invariant 일관.
    fn internDisabled(self: *ResolveCache, path: []const u8, module_type: ModuleType, owner: plugin_mod.Owner) error{OutOfMemory}!ResolvedModule {
        errdefer if (owner.isOwned()) self.allocator.free(path);
        const interned = try self.path_pool.intern(path);
        if (owner.isOwned()) self.allocator.free(path);
        return .{ .disabled = .{ .path = interned, .module_type = module_type, .owner = .borrowed } };
    }

    /// Copy before locking. Another worker may have stored the same key since
    /// lookup. In that case keep its owned bytes and update only the result.
    fn putCache(self: *ResolveCache, cache_key: StringKey, value: CachedResult) !void {
        const owned = try self.allocator.dupe(u8, cache_key.bytes);
        errdefer self.allocator.free(owned);
        const shard = self.cacheShardFor(cache_key);
        shard.mutex.lock();
        defer shard.mutex.unlock();
        const slot = try shard.map.getOrPutAdapted(self.allocator, cache_key, StringKey.Adapter{});
        if (slot.found_existing) self.allocator.free(owned) else slot.key_ptr.* = owned;
        slot.value_ptr.* = value;
    }

    /// 해석된 절대 경로가 package.json "browser" 필드에서 override (disabled / remap) 되었는지 판별.
    /// node_modules 내 파일만 대상. 결과는 패키지 디렉토리별로 캐싱 (반복 파싱 방지).
    /// remap 의 value 는 BrowserOverrides 가 소유 — caller 는 외부 저장 금지.
    fn getBrowserOverride(self: *ResolveCache, io: std.Io, resolved_path: []const u8) OverrideKind {
        // node_modules 내 파일만 대상
        const nm = "node_modules" ++ std.fs.path.sep_str;
        const nm_pos = std.mem.lastIndexOf(u8, resolved_path, nm) orelse return .none;
        const after_nm = resolved_path[nm_pos + nm.len ..];

        // 패키지 디렉토리 찾기: @scope/pkg 또는 pkg
        var pkg_end: usize = 0;
        if (after_nm.len > 0 and after_nm[0] == '@') {
            // scoped: @scope/pkg
            if (std.mem.indexOf(u8, after_nm, std.fs.path.sep_str)) |first_slash| {
                if (std.mem.indexOfPos(u8, after_nm, first_slash + 1, std.fs.path.sep_str)) |second_slash| {
                    pkg_end = second_slash;
                } else {
                    return .none;
                }
            } else {
                return .none;
            }
        } else {
            // unscoped: pkg
            pkg_end = std.mem.indexOf(u8, after_nm, std.fs.path.sep_str) orelse return .none;
        }

        const pkg_dir_path = resolved_path[0 .. nm_pos + nm.len + pkg_end];

        const overrides = self.getOrBuildBrowserOverrides(io, pkg_dir_path) orelse return .none;

        // resolved_path 에서 패키지 루트 이후의 상대 경로 추출
        const relative_in_pkg = resolved_path[nm_pos + nm.len + pkg_end ..];
        const dot_relative = if (relative_in_pkg.len > 0 and relative_in_pkg[0] == std.fs.path.sep)
            relative_in_pkg[1..]
        else
            relative_in_pkg;

        // 정확한 매칭 (확장자 원형) + 확장자 제거형 둘 다 조회 (path-key 만).
        if (overrides.path_disabled.contains(dot_relative)) return .disabled;
        if (overrides.path_remap.get(dot_relative)) |rep| return .{ .remap = rep };
        const ext = std.fs.path.extension(dot_relative);
        if (ext.len > 0) {
            const without_ext = dot_relative[0 .. dot_relative.len - ext.len];
            if (overrides.path_disabled.contains(without_ext)) return .disabled;
            if (overrides.path_remap.get(without_ext)) |rep| return .{ .remap = rep };
        }

        return .none;
    }

    /// source_dir 의 패키지 browser 필드에서 specifier (bare module name) 매칭 조회.
    /// `import "fs"` / `import "module-a"` 형태를 resolve 전에 intercept 하기 위한 진입점 (#1530).
    /// browser 필드 remap value 는 BrowserOverrides 소유 — caller 외부 저장 금지.
    fn getBareModuleOverride(self: *ResolveCache, io: std.Io, source_dir: []const u8, specifier: []const u8) OverrideKind {
        // source_dir 이 node_modules/<pkg> 내부이면 해당 pkg 의 browser 필드 조회.
        const pkg_dir_path = findPackageDirPath(source_dir) orelse return .none;

        const overrides = self.getOrBuildBrowserOverrides(io, pkg_dir_path) orelse return .none;

        if (overrides.module_disabled.contains(specifier)) return .disabled;
        if (overrides.module_remap.get(specifier)) |rep| return .{ .remap = rep };
        return .none;
    }

    /// 패키지의 browser override 를 캐시에서 가져오거나 (없으면) 빌드해 넣는다. thread-safe.
    /// 빌드(package.json 파싱)는 락 밖에서 하고, 다 만든 뒤 짧게 락 잡아 삽입 — 그 사이 다른
    /// 스레드가 먼저 넣었으면 내가 만든 건 폐기 (DirEntryCache 와 동일 패턴).
    /// 반환값은 캐시 map 과 무관한 by-value 복사라 락 밖에서 읽어도 안전 (BrowserOverrides 의
    /// 내부 map 들은 빌드 후 불변, 그 버킷은 deinit 전까지 안 풀린다).
    fn getOrBuildBrowserOverrides(self: *ResolveCache, io: std.Io, pkg_dir_path: []const u8) ?BrowserOverrides {
        {
            self.browser_cache_mutex.lock();
            defer self.browser_cache_mutex.unlock();
            if (self.browser_overrides_cache.get(pkg_dir_path)) |cached| return cached;
        }

        var built = self.buildBrowserOverrides(io, pkg_dir_path);

        self.browser_cache_mutex.lock();
        defer self.browser_cache_mutex.unlock();
        if (self.browser_overrides_cache.get(pkg_dir_path)) |existing| {
            if (built) |*b| b.deinit(self.allocator);
            return existing;
        }
        const key_owned = self.allocator.dupe(u8, pkg_dir_path) catch {
            if (built) |*b| b.deinit(self.allocator);
            return null;
        };
        self.browser_overrides_cache.put(self.allocator, key_owned, built) catch {
            self.allocator.free(key_owned);
            if (built) |*b| b.deinit(self.allocator);
            return null;
        };
        return built;
    }

    /// package.json 의 browser 필드를 4 축 (path/module × disabled/remap) 으로 수집.
    /// 키 prefix 로 분류: "./foo" → path-key, 나머지는 bare module key (#1530).
    fn buildBrowserOverrides(self: *ResolveCache, io: std.Io, pkg_dir_path: []const u8) ?BrowserOverrides {
        // pkg_json_cache 가 소유 — 여기서 deinit 하지 않는다 (디렉토리당 1회 parse 재사용).
        const parsed = self.pkg_json_cache.getOrParse(io, pkg_dir_path, &self.inputs) catch return null;
        const browser_map = parsed.pkg.browser_map orelse return null;
        const browser_obj = browser_map.object;

        var overrides = BrowserOverrides{
            .path_disabled = .empty,
            .path_remap = .empty,
            .module_disabled = .empty,
            .module_remap = .empty,
        };

        var kit = browser_obj.iterator();
        while (kit.next()) |entry| {
            const key = entry.key_ptr.*;
            const val = entry.value_ptr.*;

            const is_relative_path = std.mem.startsWith(u8, key, "./");
            const normalized_key = if (is_relative_path) key[2..] else key;

            switch (val) {
                .bool => |b| {
                    if (!b) {
                        const owned_key = self.allocator.dupe(u8, normalized_key) catch continue;
                        const target = if (is_relative_path) &overrides.path_disabled else &overrides.module_disabled;
                        target.put(self.allocator, owned_key, {}) catch self.allocator.free(owned_key);
                    }
                },
                .string => |s| {
                    // path-key 값은 "./" prefix 제거 후 저장. module-key 값은 원형 유지 (specifier).
                    const val_normalized = if (is_relative_path and std.mem.startsWith(u8, s, "./"))
                        s[2..]
                    else
                        s;
                    const owned_key = self.allocator.dupe(u8, normalized_key) catch continue;
                    const owned_val = self.allocator.dupe(u8, val_normalized) catch {
                        self.allocator.free(owned_key);
                        continue;
                    };
                    const target = if (is_relative_path) &overrides.path_remap else &overrides.module_remap;
                    target.put(self.allocator, owned_key, owned_val) catch {
                        self.allocator.free(owned_key);
                        self.allocator.free(owned_val);
                    };
                },
                else => continue,
            }
        }

        if (overrides.isEmpty()) {
            overrides.deinit(self.allocator);
            return null;
        }

        return overrides;
    }

    /// Intern the answer of a plugin. Its configuration names original sources,
    /// just like an alias does.
    pub fn internPluginResult(self: *ResolveCache, io: std.Io, m: ResolvedModule) !ResolvedModule {
        const interned = try self.internResolvedModule(m);
        if (interned != .file) return interned;
        var resolver = self.resolver;
        resolver.io = io;
        resolver.pending_inputs = &self.missing;
        const prepared = try resolver.preparedModule(interned.file.path) orelse return interned;
        defer self.allocator.free(prepared);
        var file = interned.file;
        file.path = try self.path_pool.intern(prepared);
        return .{ .file = file };
    }

    /// specifier가 external인지 판별.
    /// exact match + `*` 글롭 매칭 (D069).
    /// external 패턴 슬라이스 교체(#3318 ④). `external_patterns` 는
    /// init 시 borrow 저장만 되고 실제 소비는 `isExternal`(resolve 단계
    /// lazy)이라, resolve 시작 *전* 에 교체하면 init 무변경으로 무손실.
    /// 슬라이스는 여전히 **borrow**(소유모델 불변) — 호출자(Bundler)가
    /// combined 버퍼 소유·해제. MF seam 을 옵션 레이어가 아닌 번들러
    /// 단일 지점에서 주입하는 데 사용.
    /// PR resolve interning: 외부 (plugin) ResolvedModule 의 path 를 pool 로 옮김.
    /// 원본 path / resolve_dir 는 free, pool 의 interned slice 가리키는 ResolvedModule 반환.
    /// plugin runner 가 alloc 한 결과를 caller-borrow invariant 에 맞춤.
    ///
    /// **interning 적용 variant**: 모든 variant — Owner discriminator 로 borrow vs owned 분기.
    /// `.dataurl` 는 mime 은 path_pool, data 는 별도 `dataurl_arena` 에 dupe (deferred 5) —
    /// data 가 base64 큰 메모리라 dedup 부적합이지만 cache lifetime 동안 valid 보장.
    ///
    /// owner ambiguity 해소 — Owner enum discriminator:
    /// - `.file/.disabled/.external/.custom` default true (native resolver / NAPI bridge dupe)
    /// - `.virtual` default false (runtime_helper borrow 가 더 흔함)
    /// - ``.owned`` 면 intern + 원본 free
    /// - ``.borrowed`` 면 intern 만 (caller 가 owner 유지)
    ///
    /// 반환된 ResolvedModule 의 path 는 항상 path_pool 의 interned slice (caller borrow
    /// only) — `.borrowed` 로 명시.
    pub fn internResolvedModule(self: *ResolveCache, m: ResolvedModule) !ResolvedModule {
        return switch (m) {
            .file => |f| blk: {
                // errdefer 와 explicit free 분리 — sub-scope 로 errdefer 영역 격리.
                const paths = pool: {
                    errdefer if (f.owner.isOwned()) {
                        self.allocator.free(f.path);
                        if (f.resolve_dir) |d| self.allocator.free(d);
                    };
                    break :pool try self.path_pool.internPair(f.path, f.resolve_dir);
                };
                if (f.owner.isOwned()) {
                    self.allocator.free(f.path);
                    if (f.resolve_dir) |d| self.allocator.free(d);
                }
                break :blk .{ .file = .{
                    .path = paths[0],
                    .resolve_dir = paths[1],
                    .module_type = f.module_type,
                    .is_module_field = f.is_module_field,
                    .owner = .borrowed,
                } };
            },
            // .disabled — internDisabled helper 가 동일 errdefer + sub-scope-equivalent
            // 패턴 보유 (line 670-675). 다른 variant 의 inline blk 패턴과 다르지만 동작 동일.
            .disabled => |d| try self.internDisabled(d.path, d.module_type, d.owner),
            // (이하 .virtual/.external/.custom) inline sub-scope 패턴:
            // owner ambiguity 해소 — `.owned` 만 free.
            // intern 실패 시 errdefer 가 free, 성공 시 explicit free 후 break — explicit
            // free 와 errdefer 가 같은 slice 를 노리지 않도록 errdefer 는 intern 호출
            // 영역만 감싼다 (sub-scope blk 로 격리).
            .virtual => |v| blk: {
                const interned = pool: {
                    errdefer if (v.owner.isOwned()) self.allocator.free(v.path);
                    break :pool try self.path_pool.intern(v.path);
                };
                if (v.owner.isOwned()) self.allocator.free(v.path);
                break :blk .{ .virtual = .{ .path = interned, .plugin_data = v.plugin_data, .owner = .borrowed } };
            },
            // (#3763 후속) .external/.custom 도 .virtual 와 같은 Owner 패턴 — intern +
            // 조건부 free. 현재 resolve_imports.zig:349 가 unreachable 라 도달 안 함이지만,
            // future plugin layer 활성화 시 dangling/leak 방지 가능.
            .external => |e| blk: {
                const interned = pool: {
                    errdefer if (e.owner.isOwned()) self.allocator.free(e.path);
                    break :pool try self.path_pool.intern(e.path);
                };
                if (e.owner.isOwned()) self.allocator.free(e.path);
                break :blk .{ .external = .{ .path = interned, .owner = .borrowed } };
            },
            .custom => |c| blk: {
                // (retro review P0) name + path 둘 다 같은 owner 가정 (Owner 단일).
                // c.name.ptr == c.path.ptr (aliasing) + `.owned` 면 free 두 번 →
                // double-free. invariant: caller 가 동일 slice 를 둘 다 가리키지 않게 하거나
                // `.borrowed` 로 borrow 명시. mixed owner 케이스는 future RFC (owner_name +
                // owner_path 분리).
                if (c.owner.isOwned()) std.debug.assert(c.name.ptr != c.path.ptr);
                const paths = pool: {
                    errdefer if (c.owner.isOwned()) {
                        self.allocator.free(c.name);
                        self.allocator.free(c.path);
                    };
                    break :pool try self.path_pool.internPair(c.name, c.path);
                };
                if (c.owner.isOwned()) {
                    self.allocator.free(c.name);
                    self.allocator.free(c.path);
                }
                break :blk .{ .custom = .{
                    .name = paths[0],
                    .path = paths[1].?,
                    .plugin_data = c.plugin_data,
                    .owner = .borrowed,
                } };
            },
            // (deferred 2 + 5) .dataurl: mime 은 path_pool intern (짧고 재사용 가능),
            // data 는 별도 `dataurl_arena` 에 dupe (base64 큰 메모리라 path_pool dedup
            // 부적합, 그러나 cache lifetime 유지 위해 자체 arena 필요).
            // - `.owned`: mime + data 원본 free (intern/dupe 후 store 가 owner)
            // - `.borrowed`: caller-borrow 유지하되, dataurl_arena 에 dupe 해 cache lifetime
            //   동안 valid 보장 (caller 가 그 사이 free 해도 안전).
            //
            // ★ 일관성: 모든 variant 가 반환 시 cache-owned slice → caller 가 borrow
            //   하기만 하면 됨. 이전 PR (#3767) 의 "" placeholder 위험 제거.
            //
            // (review finding) `.custom` 처럼 mime.ptr == data.ptr aliasing 시 double-free
            // → debug assert 로 차단.
            .dataurl => |du| blk: {
                if (du.owner.isOwned()) std.debug.assert(du.mime.ptr != du.data.ptr);
                const interned_mime = pool: {
                    errdefer if (du.owner.isOwned()) {
                        self.allocator.free(du.mime);
                        self.allocator.free(du.data);
                    };
                    break :pool try self.path_pool.intern(du.mime);
                };
                const interned_data = data_blk: {
                    errdefer if (du.owner.isOwned()) {
                        self.allocator.free(du.mime);
                        self.allocator.free(du.data);
                    };
                    self.dataurl_arena_mutex.lock();
                    defer self.dataurl_arena_mutex.unlock();
                    break :data_blk try self.dataurl_arena.allocator().dupe(u8, du.data);
                };
                if (du.owner.isOwned()) {
                    self.allocator.free(du.mime);
                    self.allocator.free(du.data);
                }
                break :blk .{
                    .dataurl = .{
                        .mime = interned_mime,
                        .data = interned_data, // cache-owned (dataurl_arena, dedup 없음)
                        .owner = .borrowed,
                    },
                };
            },
        };
    }

    pub fn setExternalPatterns(self: *ResolveCache, patterns: []const []const u8) void {
        self.external_patterns = patterns;
    }

    /// `kind` 를 모르는 호출자용 (기존 API 유지 — 테스트/도구).
    /// external 로 방출할 때 쓸 대체 지정자 (#4616). 없으면 null.
    ///
    /// ⚠️ **정확 일치만** 본다. `--alias` 는 prefix 치환이지만 이건 rollup `output.paths` /
    /// webpack object-form `externals` 대응이라 키가 지정자 전체다. prefix 로 하면
    /// `react` 매핑이 `react-dom` 까지 잡는다.
    pub fn externalAliasFor(self: *const ResolveCache, specifier: []const u8) ?[]const u8 {
        for (self.external_alias) |e| {
            if (std.mem.eql(u8, specifier, e.from)) return e.to;
        }
        return null;
    }

    pub fn isExternal(self: *const ResolveCache, specifier: []const u8) bool {
        return self.isExternalForKind(specifier, .static_import);
    }

    pub fn isExternalForKind(self: *const ResolveCache, specifier: []const u8, kind: ImportKind) bool {
        // node: 프리픽스는 platform과 무관하게 항상 external
        if (std.mem.startsWith(u8, specifier, "node:")) return true;

        const is_path = resolver_mod.isRelativeOrAbsolute(specifier);

        // worker / css_url 의 지정자는 **URL 상대 참조**지 모듈 지정자가 아니다 → Node builtin
        // 판정을 적용하면 안 된다 (#4483 / #4485). 이름이 builtin 과 같은 파일이
        // `--platform=node` 에서 external 로 빠져 원문 방출(= 404) 된다. CSS 의 `url()` 이 `require("path")` 를 가리킬 리는 없다.
        const is_url_relative_kind = kind == .worker or kind.isAssetUrl();

        // 상대/절대 경로는 Node builtin 이 될 수 없으므로 builtin 목록 선형 탐색을 피한다.
        if (self.platform == .node and !is_path and !is_url_relative_kind and isNodeBuiltin(specifier)) return true;

        // --packages=external: 모든 bare import를 external 처리.
        // 단 worker 는 제외한다 (#4483) — `new URL(spec, import.meta.url)` 의 spec 은 URL
        // 상대 참조지 npm 패키지 이름이 아니다. 여기서 삼키면 `--packages=external` 을 켠
        // 순간 형제 worker 파일이 통째로 external 로 빠져 404 가 된다.
        // (사용자가 명시한 `--external:` 패턴은 아래에서 그대로 존중한다.)
        //
        // `.css_url` 은 **일부러 제외하지 않는다** (#4485 알려진 한계). worker 와 달리 CSS 의
        // bare url() 은 이 플래그 하에서 지금도 external 로 빠져 원문 방출되고 있고
        // (`url(imgpkg/pic.png)`), 여기서 carve-out 하면 그게 갑자기 node_modules 자산으로
        // **해석·방출**된다 — `--packages=external` 로 의존성을 미해석 상태로 두려는 라이브러리
        // 빌드가 의존성 자산 **사본**을 dist 에 싣게 되고, 소비자 쪽 사본이 안 쓰여 버전 간
        // 발산한다 (#4604 에서 실제로 그렇게 만들었다가 되돌렸다).
        // 그래서 `--packages=external` + `url(logo.png)` 는 여전히 external 로 빠져
        // 원문 그대로 방출된다 (재작성하려면 `url(./logo.png)` 로 쓴다).
        if (self.packages_external and !is_path and kind != .worker) return true;

        for (self.external_patterns) |pattern| {
            if (matchGlob(pattern, specifier)) return true;
            if (matchPackageSubPath(pattern, specifier)) return true;
        }
        return false;
    }

    /// `--fallback:K=false` (webpack `resolve.fallback` 의 `false`) 로 **비활성화**된 지정자인지.
    ///
    /// 그런 지정자는 형제 우선 탐색을 끈다 (#4604). 형제가 있으면 정상 해석이 되어
    /// `applyFallback` 에 도달하지 못하고, 사용자가 라이선스·용량·별도 파이프라인 때문에
    /// 일부러 뺀 자산이 그대로 번들·방출된다. `=false` 는 "이 이름은 쓰지 마라" 는 명시적
    /// 지시라 파일 존재 여부로 뒤집히면 안 된다.
    ///
    /// 재작성 형태(`=V`)는 여기서 보지 않는다 — 그건 "정상 해석 실패 시" 계약이고 형제는
    /// 정상 해석이다.
    fn hasFallbackDisable(self: *const ResolveCache, specifier: []const u8) bool {
        for (self.resolver.fallback) |entry| {
            if (entry.to == null and std.mem.eql(u8, specifier, entry.from)) return true;
        }
        return false;
    }

    fn makeCacheKey(self: *ResolveCache, source_dir: []const u8, specifier: []const u8, kind: ImportKind) ![]const u8 {
        const kind_str = @tagName(kind);
        return std.mem.concat(self.allocator, u8, &.{ source_dir, "\x00", specifier, "\x00", kind_str });
    }
};

/// 경로에서 `.../node_modules/<pkg>` 또는 `.../node_modules/@scope/<pkg>` 패키지 루트 slice 반환.
/// 파일 경로 / 패키지 루트 dir / trailing slash 포함 dir 모두 매칭. graph.zig 및 resolve_cache 내에서 공용.
pub fn findPackageDirPath(path: []const u8) ?[]const u8 {
    const nm = "node_modules" ++ std.fs.path.sep_str;
    const nm_pos = std.mem.lastIndexOf(u8, path, nm) orelse return null;
    const after_nm = path[nm_pos + nm.len ..];

    var pkg_end: usize = 0;
    if (after_nm.len > 0 and after_nm[0] == '@') {
        const first_slash = std.mem.indexOf(u8, after_nm, std.fs.path.sep_str) orelse return null;
        pkg_end = std.mem.indexOfPos(u8, after_nm, first_slash + 1, std.fs.path.sep_str) orelse after_nm.len;
    } else {
        pkg_end = std.mem.indexOf(u8, after_nm, std.fs.path.sep_str) orelse after_nm.len;
    }

    if (pkg_end == 0) return null;
    return path[0 .. nm_pos + nm.len + pkg_end];
}

/// Failed runtime URL references are not missing local worker files.
/// This is separate from urlRelativeFor, which only selects bare sibling lookup.
/// Node absolute paths retain the resolver's existing filesystem contract.
pub fn workerFailureIsLocal(platform: Platform, specifier: []const u8) bool {
    if (css_scanner.hasUriScheme(specifier)) return false;
    if (std.mem.startsWith(u8, specifier, "//")) return false;
    if (std.mem.startsWith(u8, specifier, "/") and platform != .node) return false;
    return true;
}

/// resolver 의 형제-우선 탐색을 켤지 — kind 와 지정자 철자를 함께 본다 (#4604).
/// 테스트도 이 함수를 그대로 써야 프로덕션 게이트가 바뀔 때 같이 깨진다.
pub fn urlRelativeFor(kind: ImportKind, specifier: []const u8) bool {
    return isUrlRelativeKind(kind) and isBareUrlRelativeSpecifier(specifier);
}

/// 지정자가 모듈 이름이 아니라 **URL 상대 참조**인 kind 인지.
/// `new URL(spec, import.meta.url)` (#4483) 과 CSS `url(spec)` (#4485) — 둘 다 base 가
/// 참조하는 파일 자신의 URL 이다. `.static_import`/`.require`/`.dynamic_import` 의 bare 는
/// 진짜 npm 패키지 이름이라 해당하지 않는다 (`import "react"` 가 형제로 가면 안 된다).
fn isUrlRelativeKind(kind: ImportKind) bool {
    return switch (kind) {
        // `.css_import` = CSS 의 `@import` (#4611). base 가 스타일시트 자신의 URL 이라
        // `url()` 과 같은 축이다. JS 의 `import "normalize.css"`(`.side_effect`)는 진짜
        // 패키지 지정자라 여기 들어오면 안 된다 — 그래서 kind 를 나눴다.
        .worker, .css_url, .css_import, .asset_url => true,
        else => false,
    };
}

/// specifier 가 `./` 가 생략된 bare 상대 참조인지 (#4483 worker / #4485 CSS url).
///
/// URL 의미론상 base 는 참조하는 파일 자신의 URL 이므로 `"x.png"` 와 `"./x.png"` 는 같은
/// 파일을 가리킨다. 반면 resolver 는 `./` 없는 지정자를 npm 패키지 이름으로 보고
/// node_modules 를 뒤진다 → ModuleNotFound. 그래서 여기서 bare 를 골라내 `./` 를 붙여준다.
///
/// 정규화 제외 (원문 그대로 두면 resolve 실패 → warning + 원문 emit, 이게 맞는 동작):
/// - scheme 있는 절대 URL (`https:`, `data:`, `blob:`, `chrome-extension:` …)
/// - `//cdn.example.com/w.js` — protocol-relative
/// - `/abs.js` — root-absolute (origin 기준이라 파일 시스템 상대가 아니다)
/// - `./` / `../` — 이미 명시적 상대 경로
/// - `?query` / `#fragment` 만 있는 참조 — 대상 파일이 자기 자신이다
fn isBareUrlRelativeSpecifier(specifier: []const u8) bool {
    if (specifier.len == 0) return false;
    // query/fragment 가 붙은 지정자는 형제 우선에서 뺀다.
    // - `?worker`/`?sharedworker` 같은 알려진 쿼리를 형제로 해석하면 worker 본문이 아니라
    //   **WorkerWrapper 팩토리** 청크가 잡힌다.
    // - `?v=1` 같은 미지의 쿼리는 resolver 가 벗기지 못해 어차피 못 연다.
    //
    // ⚠️ 근거는 위 두 줄이 전부다. 예전 주석은 "`./x?worker` 와 동작이 같아야 하므로" 라고
    // 적었는데 **그 등가성은 성립하지 않는다** — `./x?worker` 는 상대 경로로 정상 해석되고
    // bare `x?worker` 는 여기서 걸러져 paths·node_modules 로 간다. 즉 #4604 가 없앤 종류의
    // 발산이 `?query` 축에는 남아 있으며, 팩토리 청크를 잡는 것보다는 낫다고 보고 의도적으로
    // 둔 것이다. 근거를 등가성으로 적어 두면 다음 사람이 "등가니까 켜도 된다" 로 뒤집는다.
    //
    // (`.css_url` 은 css_scanner 가 `?query`/`#fragment` 를 `css_url_suffix` 로 미리 떼어
    //  두므로 여기 도달하는 specifier 에 `?#` 가 없다 — 이 가드는 worker 용이다.)
    if (std.mem.indexOfAny(u8, specifier, "?#") != null) return false;
    // `./` `../` 명시적 상대 + `/abs.js` root-absolute + `//cdn/w.js` protocol-relative
    // (셋 다 isRelativeOrAbsolute 가 true).
    if (resolver_mod.isRelativeOrAbsolute(specifier)) return false;
    // `https:` / `data:` / `blob:` … (Windows 드라이브 `C:` 는 scheme 으로 안 침).
    if (css_scanner.hasUriScheme(specifier)) return false;
    return true;
}

/// specifier가 Node.js 빌트인 모듈인지 판별.
/// "util", "fs", "node:fs", "util/types" 등을 인식.
pub fn isNodeBuiltin(specifier: []const u8) bool {
    const name = if (std.mem.startsWith(u8, specifier, "node:")) specifier["node:".len..] else specifier;
    const has_path = std.mem.indexOfScalar(u8, name, '/') != null;
    for (if (has_path) node_builtin_paths else node_builtins) |builtin| {
        if (std.mem.eql(u8, name, builtin)) return true;
    }
    return false;
}

/// 글롭 패턴 매칭. `*`는 `/` 제외 모든 문자에 매칭 (D069).
/// "react" matches "react"
/// "@mui/*" matches "@mui/material" but not "@mui/icons/filled"
/// "node:*" matches "node:fs", "node:path"
/// #1962 esbuild/rolldown 동등 — external 패키지의 sub-path 자동 매칭.
/// 예) `external: ["react"]` → "react/jsx-runtime", "react/jsx-dev-runtime" 도 external.
/// `*` 보유 패턴 (e.g. `react/*`) 은 사용자가 sub-path 매칭을 직접 작성한 것이므로
/// 자동 확장 안 함 — 명시 의도와 충돌하지 않게.
pub fn matchPackageSubPath(pattern: []const u8, specifier: []const u8) bool {
    if (std.mem.indexOf(u8, pattern, "*") != null) return false;
    if (specifier.len <= pattern.len) return false;
    if (!std.mem.startsWith(u8, specifier, pattern)) return false;
    return specifier[pattern.len] == '/';
}

pub fn matchGlob(pattern: []const u8, text: []const u8) bool {
    if (std.mem.indexOfScalar(u8, pattern, '{')) |open| {
        if (std.mem.indexOfScalarPos(u8, pattern, open + 1, '}')) |close| {
            const prefix = pattern[0..open];
            const body = pattern[open + 1 .. close];
            const suffix = pattern[close + 1 ..];
            var rest = body;
            while (true) {
                const comma = std.mem.indexOfScalar(u8, rest, ',');
                const alt = if (comma) |idx| rest[0..idx] else rest;
                const total = prefix.len + alt.len + suffix.len;
                var expanded_buf: [4096]u8 = undefined;
                if (total <= expanded_buf.len) {
                    @memcpy(expanded_buf[0..prefix.len], prefix);
                    @memcpy(expanded_buf[prefix.len .. prefix.len + alt.len], alt);
                    @memcpy(expanded_buf[prefix.len + alt.len .. total], suffix);
                    if (matchGlob(expanded_buf[0..total], text)) return true;
                } else {
                    // 4096 초과(매우 긴 패턴): stack buffer 부족 → heap 으로 정확히 매치. 과거엔 silent
                    // skip 해 긴 alternative 가 매치 안 되는 correctness gap 이었다. matchGlob 은 pure
                    // fn(allocator 인자 없음) + 이 경로는 극히 드물어 page_allocator 사용.
                    const heap = std.heap.page_allocator.alloc(u8, total) catch break;
                    defer std.heap.page_allocator.free(heap);
                    @memcpy(heap[0..prefix.len], prefix);
                    @memcpy(heap[prefix.len .. prefix.len + alt.len], alt);
                    @memcpy(heap[prefix.len + alt.len .. total], suffix);
                    if (matchGlob(heap, text)) return true;
                }
                if (comma) |idx| {
                    rest = rest[idx + 1 ..];
                } else break;
            }
            return false;
        }
    }

    return matchGlobNoBrace(pattern, text);
}

fn matchGlobNoBrace(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) return text.len == 0;

    if (std.mem.startsWith(u8, pattern, "**")) {
        var rest = pattern[2..];
        if (std.mem.startsWith(u8, rest, "/")) {
            rest = rest[1..];
            if (matchGlobNoBrace(rest, text)) return true;
            for (text, 0..) |ch, i| {
                if (ch == '/' and matchGlobNoBrace(rest, text[i + 1 ..])) return true;
            }
            return false;
        }

        var i: usize = 0;
        while (i <= text.len) : (i += 1) {
            if (matchGlobNoBrace(rest, text[i..])) return true;
        }
        return false;
    }

    if (pattern[0] == '*') {
        const rest = pattern[1..];
        var i: usize = 0;
        while (i <= text.len) : (i += 1) {
            if (matchGlobNoBrace(rest, text[i..])) return true;
            if (i == text.len or text[i] == '/') break;
        }
        return false;
    }

    if (pattern[0] == '?') {
        if (text.len == 0 or text[0] == '/') return false;
        return matchGlobNoBrace(pattern[1..], text[1..]);
    }

    if (text.len == 0 or pattern[0] != text[0]) return false;
    return matchGlobNoBrace(pattern[1..], text[1..]);
}

fn checkWorkerEffectiveConditionClone(allocator: std.mem.Allocator) !void {
    var parent = ResolveCache.init(std.testing.allocator, .{ .inputs = @import("../../tests/test_helpers.zig").inputs, .custom_conditions = &.{"worker-custom"} });
    defer parent.deinit();
    var child = ResolveCache.init(allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer child.deinit();
    const old_import = child.conditions_import;
    const old_require = child.conditions_require;
    child.cloneEffectiveConditionsFrom(&parent) catch |err| {
        try std.testing.expectEqual(old_import.ptr, child.conditions_import.ptr);
        try std.testing.expectEqual(old_require.ptr, child.conditions_require.ptr);
        try std.testing.expect(!child.conditions_allocated);
        try std.testing.expectEqual(old_import.ptr, child.resolver.conditions.ptr);
        return err;
    };
    try std.testing.expectEqualSlices([]const u8, parent.conditions_import, child.conditions_import);
    try std.testing.expectEqualSlices([]const u8, parent.conditions_require, child.conditions_require);
    try std.testing.expect(parent.conditions_import.ptr != child.conditions_import.ptr);
    try std.testing.expect(parent.conditions_require.ptr != child.conditions_require.ptr);
    try std.testing.expectEqual(child.conditions_import.ptr, child.resolver.conditions.ptr);
}

test "worker resolver effective conditions clone is atomic and separately owned" {
    try checkWorkerEffectiveConditionClone(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkWorkerEffectiveConditionClone, .{});
    var parent = ResolveCache.init(std.testing.allocator, .{ .inputs = @import("../../tests/test_helpers.zig").inputs, .custom_conditions = &.{"new"} });
    defer parent.deinit();
    var child = ResolveCache.init(std.testing.allocator, .{ .inputs = @import("../../tests/test_helpers.zig").inputs, .custom_conditions = &.{"old"} });
    defer child.deinit();
    try child.cloneEffectiveConditionsFrom(&parent);
    try std.testing.expectEqualSlices([]const u8, parent.conditions_import, child.conditions_import);
    try std.testing.expectEqualSlices([]const u8, parent.conditions_require, child.conditions_require);
}

test "worker negative resolution retries a newly created file without changing ordinary cache entries" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |mapped| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        // Populate the shared directory snapshot before the file appears.
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "present.js", .data = "" });
        const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        defer allocator.free(directory);
        const aliases = [_]resolver_mod.AliasEntry{.{ .from = "late-worker", .to = "./late.js" }};
        var cache = ResolveCache.init(allocator, .{ .inputs = @import("../../tests/test_helpers.zig").inputs, .alias = if (mapped) &aliases else &.{} });
        defer cache.deinit();
        const specifier = if (mapped) "late-worker" else "./late.js";
        const missing = if (mapped) error.MappedTargetNotFound else error.ModuleNotFound;
        try std.testing.expectError(missing, cache.resolveThreadSafe(std.testing.io, directory, specifier, .worker));
        try std.testing.expectError(missing, cache.resolveThreadSafe(std.testing.io, directory, specifier, .static_import));
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "late.js", .data = "postMessage(42);" });
        const resolved = (try cache.resolveThreadSafe(std.testing.io, directory, specifier, .worker)) orelse return error.MissingWorkerResolution;
        try std.testing.expect(resolved == .file);
        try std.testing.expect(std.mem.endsWith(u8, resolved.file.path, "late.js"));
        // A positive worker hit retains the same cache-owned path identity.
        const positive = (try cache.resolveThreadSafe(std.testing.io, directory, specifier, .worker)).?;
        try std.testing.expectEqual(resolved.file.path.ptr, positive.file.path.ptr);
        // The source-kind key is independent: ordinary negative results keep
        // their existing persistent-cache policy.
        try std.testing.expectError(missing, cache.resolveThreadSafe(std.testing.io, directory, specifier, .static_import));
    }
}

test "worker failure classification separates runtime URLs from local filesystem paths" {
    inline for (.{ Platform.browser, Platform.node, Platform.neutral, Platform.react_native }) |platform| {
        for ([_][]const u8{ "https://cdn.example/w.js", "data:text/javascript,0", "blob:https://example/id", "file:///tmp/w.js", "//cdn.example/w.js" }) |url|
            try std.testing.expect(!workerFailureIsLocal(platform, url));
        for ([_][]const u8{ "worker.js", "./worker.js", "../worker.js" }) |path|
            try std.testing.expect(workerFailureIsLocal(platform, path));
        try std.testing.expectEqual(platform == .node, workerFailureIsLocal(platform, "/absolute/worker.js"));
    }
}

test "path interning rolls back a reserved slot on arena failure and never grows on a hit" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var pool = PathInternPool.init(failing.allocator());
    defer pool.deinit();
    const path = "/project/index.tsx";
    const shard = pool.shardFor(StringKey.init(path));
    try shard.set.ensureUnusedCapacity(pool.parent_allocator, 1);
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, pool.intern(path));
    try testing.expectEqual(0, shard.set.count());

    failing.fail_index = std.math.maxInt(usize);
    const stored = try pool.intern(path);
    var buffer: [64]u8 = undefined;
    for (0..2048) |i| {
        if (shard.set.available == 0) break;
        const next = try std.fmt.bufPrint(&buffer, "/project/file-{d}.js", .{i});
        if (pool.shardFor(StringKey.init(next)) == shard) _ = try pool.intern(next);
    }
    try testing.expectEqual(0, shard.set.available);
    const before = failing.allocations;
    const copy = try std.fmt.bufPrint(&buffer, "{s}", .{path});
    try testing.expectEqual(stored.ptr, (try pool.intern(copy)).ptr);
    try testing.expectEqual(before, failing.allocations);

    // Growth rehashes stored slices with the standard map context.
    try shard.set.ensureUnusedCapacity(pool.parent_allocator, 1);
    @memset(&buffer, 0);
    try testing.expectEqual(stored.ptr, shard.set.getKey(path).?.ptr);
    try testing.expectEqual(stored.ptr, (try pool.intern(path)).ptr);
}

test "resolve cache keeps owned keys across replacements and growth for short and long imports" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var cache = ResolveCache.init(allocator, .{ .inputs = @import("../../tests/test_helpers.zig").inputs });
    defer cache.deinit();
    const long: [8192]u8 = @splat('a');
    for ([_][]const u8{ "/project", &long }) |dir| {
        const specifier = "./module";
        const bytes = try cache.makeCacheKey(dir, specifier, .static_import);
        defer allocator.free(bytes);
        const key = StringKey.init(bytes);
        const shard = cache.cacheShardFor(key);
        try cache.putCache(key, .not_found);
        const stored = shard.map.getKey(bytes).?;
        try testing.expect(stored.ptr != bytes.ptr);
        try testing.expectError(error.ModuleNotFound, cache.resolveThreadSafe(testing.io, dir, specifier, .static_import));
        try cache.putCache(key, .mapped_not_found);
        try shard.map.ensureUnusedCapacity(allocator, 64);
        try testing.expectEqual(stored.ptr, shard.map.getKey(bytes).?.ptr);
        try testing.expectError(error.MappedTargetNotFound, cache.resolve(testing.io, dir, specifier, .static_import));
    }
}
