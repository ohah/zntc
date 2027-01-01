//! 모듈 파싱 캐시 — 증분 빌드용
//!
//! 변경 안 된 모듈의 파싱 결과(AST, semantic, import_records 등)를
//! 빌드 간 보존하여 재파싱을 스킵한다.
//! Module.parse_arena가 데이터를 소유하므로, arena 소유권 이전으로 캐시를 구현.

const std = @import("std");
const Module_mod = @import("module.zig");
const Module = Module_mod.Module;
const PathRef = Module_mod.PathRef;
const CachedResolvedDep = Module_mod.CachedResolvedDep;
const types = @import("../types.zig");

/// (#3755) putModule clone OOM rollback helper. 이미 .owned 로 변환된 partial
/// slot 들의 alloc 을 free + shared backing 이 graph 쪽 module 과 공유라는 점을 고려해
/// .specifier="" (PathRef.deinit no-op variant) 로 sanitize. 그렇지 않으면 graph
/// 쪽 module.deinit 가 같은 freed slice 를 또 free → double-free.
///
/// **Caller invariant**: `transferModulesToStore` (유일한 caller) 는 putModule 호출
/// 후 module.resolved_deps 를 다시 사용하지 않는다 (loop 다음은 graph.deinit). 그러므로
/// sanitize 된 .specifier="" 가 caller-visible silent corruption 으로 표면화하지 않음.
fn rollbackOomCloned(items: []CachedResolvedDep, allocator: std.mem.Allocator) void {
    for (items) |*dep| {
        dep.path.deinit(allocator);
        if (dep.resolve_dir) |rd| rd.deinit(allocator);
        dep.path = .{ .specifier = "" };
        dep.resolve_dir = null;
    }
}

/// PR #3749 Phase 3 (C): cache-borrowed PathRef 를 store-owned 로 clone.
/// - `.interned`: path_pool (cache) 소유 — cache deinit 시 dangling 위험 → clone.
/// - `.specifier`: parse_arena 소유 — parse_arena 가 store 로 양도되어 store 와 같은
///   lifetime → clone 안 함.
/// - `.owned`: 이미 자체 owner → clone 안 함.
/// **명시 enumeration** (M3): 새 PathRef variant 추가 시 compile error 로 결정 강제.
/// 새 variant default 정책: lifetime < store 면 clone, lifetime >= store 면 pass-through.
fn clonePathRefIfNeeded(allocator: std.mem.Allocator, ref: PathRef) !PathRef {
    return switch (ref) {
        .interned => |s| .{ .owned = try allocator.dupe(u8, s) },
        .specifier, .owned => ref,
    };
}

pub const PersistentModuleStore = struct {
    allocator: std.mem.Allocator,
    /// 절대 경로 → 캐시된 모듈. 경로 키는 store allocator 소유.
    modules: std.StringHashMapUnmanaged(CachedModule) = .empty,

    /// Current semantic prepass contract; null preserves standalone store callers.
    pm_cjs_module_environments: ?bool = null,

    /// `injected_imports.Names.hash`. A module depends on it like on its own source.
    injected_names: u64 = 0,

    pub const CachedModule = struct {
        pm_cjs_module_environments: ?bool = null,
        injected_names: u64 = 0,
        /// 캐싱 시점의 파일 mtime (i128 나노초)
        mtime: i128,
        /// Module 구조체. parse_arena 포함.
        /// store가 소유 — graph에 주입 시 parse_arena 소유권을 이전하고 null로 설정.
        /// module.path 는 별도 할당 없이 map key를 borrow한다.
        module: Module,
        /// import specifier 목록 (store allocator 소유). import 변경 감지용.
        import_specifiers: []const []const u8,
        /// (#4557 B-precise) 이 모듈이 bake 한 cross-module const 의 provider 경로 목록
        /// (store allocator 소유 — import_specifiers 미러). 비어있으면(non-baked) warm
        /// invalidation 대상이 아니다. 채워져 있으면 warm 시작 시 provider 변경 감지로 evict.
        const_providers: []const []const u8,
    };

    pub fn init(allocator: std.mem.Allocator) PersistentModuleStore {
        return .{
            .allocator = allocator,
            .modules = .empty,
        };
    }

    pub fn deinit(self: *PersistentModuleStore) void {
        var it = self.modules.iterator();
        while (it.next()) |entry| {
            self.freeCachedModule(entry.value_ptr);
            self.allocator.free(entry.key_ptr.*);
        }
        self.modules.deinit(self.allocator);
    }

    fn freeCachedModule(self: *PersistentModuleStore, cached: *CachedModule) void {
        for (cached.module.import_records) |record| {
            if (record.kind == .require_context) {
                if (record.context_matches) |matches| {
                    for (matches) |s| self.allocator.free(s);
                    self.allocator.free(matches);
                }
            }
        }
        // parse_arena / alias_table 가 아직 store 에 있으면 해제.
        if (cached.module.parse_arena) |arena| Module_mod.destroyParseArena(self.allocator, arena);
        if (cached.module.codegen_output_domain) |domain| domain.destroy();
        if (cached.module.alias_table) |*t| t.deinit();
        if (cached.module.export_index_by_name) |*m| m.deinit(self.allocator);
        // dependencies/importers/dynamic_imports/dynamic_importers ArrayList 해제
        cached.module.dependencies.deinit(self.allocator);
        cached.module.importers.deinit(self.allocator);
        cached.module.dynamic_imports.deinit(self.allocator);
        cached.module.dynamic_importers.deinit(self.allocator);
        if (cached.module.resolve_dir) |dir| self.allocator.free(dir);
        if (cached.module.prepared_path) |path| self.allocator.free(path);
        for (cached.module.resolved_deps.items) |dep| {
            dep.path.deinit(self.allocator);
            if (dep.resolve_dir) |dir| dir.deinit(self.allocator);
        }
        cached.module.resolved_deps.deinit(self.allocator);
        // import_specifiers 해제
        for (cached.import_specifiers) |s| self.allocator.free(s);
        self.allocator.free(cached.import_specifiers);
        // (#4557) const_providers 해제 (import_specifiers 미러)
        for (cached.const_providers) |s| self.allocator.free(s);
        self.allocator.free(cached.const_providers);
    }

    /// A cache hit moves the parse arena into the graph. If a build aborts
    /// before transferModulesToStore, the remaining record owns only metadata.
    /// Never replay its borrowed AST or semantic pointers, even at the same mtime.
    pub fn getIfFresh(self: *PersistentModuleStore, path: []const u8, current_mtime: i128) ?*CachedModule {
        const cached = self.modules.getPtr(path) orelse return null;
        if (cached.module.parse_arena == null or cached.pm_cjs_module_environments != self.pm_cjs_module_environments or
            cached.injected_names != self.injected_names)
        {
            self.evict(path);
            return null;
        }
        if (cached.mtime != current_mtime) return null;
        return cached;
    }

    /// (#4544) 경로의 캐시 엔트리를 제거(내용 free + key free). 엔트리가 없으면 no-op.
    /// cross-module const 를 bake 한 모듈을 캐시에서 빼(그리고 과거 non-baked 엔트리도 지워)
    /// 다음 warm 빌드가 clean reparse 하도록 강제하는 데 쓴다.
    pub fn evict(self: *PersistentModuleStore, path: []const u8) void {
        const entry = self.modules.fetchRemove(path) orelse return;
        self.allocator.free(entry.key);
        var cached = entry.value;
        self.freeCachedModule(&cached);
    }

    /// (#4557 B-precise) warm 빌드 시작 시 baked 소비자 정밀 무효화.
    /// `changed_files` (watcher 보고 절대경로 set) 로 시작해 전이적 fixpoint 로 baked 소비자를
    /// evict 한다: 어떤 cached module C 의 `const_providers` 중 하나라도 dirty 에 있으면 evict 하고
    /// C.path 를 dirty 에 추가(전이 — a→b→c 체인에서 a 변경이 b, 그 다음 c 를 evict). provider 가
    /// 안 바뀐 baked 소비자는 store 에 남아 cache-hit(reparse 0) → crude-b(#4544 무조건 evict)의 perf
    /// 회귀를 해소.
    ///
    /// `changed_files == null`(변경 정보 없음: initial-after-warm / CLI)이면 어떤 provider 가
    /// 바뀌었는지 알 수 없으므로 모든 baked 소비자(const_providers.len>0)를 evict = crude-b 와
    /// 동일한 보수적 correctness (절대 stale 안 남김, perf 는 non-null 경로에서만 회복).
    ///
    /// **도메인 정합(#4557 [2])**: `const_providers` 와 dirty 는 모두 **diskPath**(query strip)
    /// 도메인이다 — changed_files 는 build_flow 가 `diskPath()` 로 매칭하고, const_providers 는
    /// materialize 가 `diskPath()` 로 수집한다. 전이 확장(dirty += 소비자)도 소비자의 **diskPath**
    /// (`cm.module.diskPath()`)를 넣어 도메인을 맞춘다. evict 자체는 store key(=m.path, query 포함)로.
    ///
    /// **순회 안전(HashMap 수정)**: evict 대상을 먼저 수집 후 일괄 evict — iterator 무효화 회피.
    /// **OOM 견고성(#4557 [4])**: 정밀 경로가 alloc 실패하면 under-evict(stale) 대신 보수적 전량
    /// evict(alloc-free)로 폴백. null(변경 정보 없음)도 동일 전량 evict.
    pub fn evictConstConsumers(self: *PersistentModuleStore, changed_files: ?*const std.StringHashMapUnmanaged(void)) void {
        // fast path: baked 소비자가 하나도 없으면 즉시 반환(비-tree-shake/dev 빌드 = 대부분).
        // (O(M) 스캔 — store-level baked_count 로 O(1) 화는 [7] deferred, 절대비용 무시가능.)
        if (!self.hasBakedConsumer()) return;

        if (changed_files) |cf| {
            // 정밀 전이 evict. OOM 이면 보수적 전량 evict 로 폴백([4]) — 절대 under-evict(stale) 금지.
            self.evictConstConsumersPrecise(cf) catch self.evictAllBakedConsumers();
        } else {
            // 변경 정보 없음(initial-after-warm / CLI) → 보수적 전량 evict (crude-b 동형).
            self.evictAllBakedConsumers();
        }
    }

    fn hasBakedConsumer(self: *PersistentModuleStore) bool {
        var it = self.modules.valueIterator();
        while (it.next()) |cm| {
            if (cm.const_providers.len > 0) return true;
        }
        return false;
    }

    /// alloc-free 전량 evict: baked 소비자(const_providers.len>0)를 스캔-후-evict 반복. null 경로 +
    /// 정밀 경로 OOM 폴백 공용. O(baked²) 지만 **alloc 0** 이라 OOM 상황에서도 안전(추가 실패 없음).
    fn evictAllBakedConsumers(self: *PersistentModuleStore) void {
        while (true) {
            var victim: ?[]const u8 = null;
            var it = self.modules.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.const_providers.len > 0) {
                    victim = e.key_ptr.*;
                    break;
                }
            }
            const v = victim orelse break;
            self.evict(v); // v 는 삭제될 key 를 alias — fetchRemove 가 값 읽은 뒤 free, 이후 미사용.
        }
    }

    /// 정밀 전이 fixpoint evict. 모든 alloc 은 `try` — 실패 시 error 전파해 caller 가 전량 폴백.
    fn evictConstConsumersPrecise(self: *PersistentModuleStore, cf: *const std.StringHashMapUnmanaged(void)) !void {
        // dirty(diskPath 도메인): changed_files 키(borrowed) + evict 된 소비자 diskPath(dupe, self 소유).
        var dirty: std.StringHashMapUnmanaged(void) = .empty;
        var owned: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            dirty.deinit(self.allocator);
            for (owned.items) |s| self.allocator.free(s);
            owned.deinit(self.allocator);
        }
        var cit = cf.iterator();
        while (cit.next()) |e| try dirty.put(self.allocator, e.key_ptr.*, {});

        // 전이 fixpoint: 매 pass 마다 provider 가 dirty 에 있는 baked 소비자를 수집→일괄 evict.
        // evict 된 소비자의 diskPath 를 dirty 에 추가해 다음 pass 가 그 소비자를 provider 로 삼는
        // 모듈까지 잡게 한다(a→b→c). 생산적 pass 마다 map 이 줄어 유한 종료.
        const Target = struct { key: []const u8, disk: []const u8 };
        var changed_any = true;
        while (changed_any) {
            changed_any = false;
            var targets: std.ArrayListUnmanaged(Target) = .empty;
            defer targets.deinit(self.allocator);
            var it = self.modules.iterator();
            while (it.next()) |e| {
                const cm = e.value_ptr;
                if (cm.const_providers.len == 0) continue;
                for (cm.const_providers) |p| {
                    if (dirty.contains(p)) {
                        // key(evict 용) + diskPath(dirty 확장용, 도메인 일치 [2]) 동시 캡처.
                        try targets.append(self.allocator, .{ .key = e.key_ptr.*, .disk = cm.module.diskPath() });
                        break;
                    }
                }
            }
            for (targets.items) |t| {
                // evict 전에 diskPath 를 dupe 해 dirty 에 추가(evict 가 module/key backing 을 free 하므로).
                const dup = try self.allocator.dupe(u8, t.disk);
                try owned.append(self.allocator, dup);
                try dirty.put(self.allocator, dup, {});
                self.evict(t.key);
                changed_any = true;
            }
        }
    }

    /// 빌드 완료 후 모듈을 캐시에 저장.
    /// Module의 parse_arena 소유권을 store로 이전 (Module.parse_arena = null 설정).
    pub fn putModule(self: *PersistentModuleStore, path: []const u8, module: *Module, mtime: i128) void {
        // A missing worker can appear without changing this importer. Retain
        // its source owner in the graph, but never cache the failed resolution
        // ledger (including an older cached copy under the same key).
        for (module.resolved_deps.items) |dep| if (dep.target == .worker_failure) {
            self.evict(path);
            return;
        };
        // import specifiers 복제 (store allocator 소유)
        const specs = self.extractImportSpecifiers(module) catch return;
        // (#4557) const_providers 복제 (store allocator 소유). 실패 시 specs 누수 차단 후 return.
        const providers = self.extractConstProviders(module) catch {
            for (specs) |s| self.allocator.free(s);
            self.allocator.free(specs);
            return;
        };
        // 기존 캐시가 있으면 제거. (#3755 sweep) freeCachedModule 가 contents 만 free
        // 하므로 entry 자체는 그대로 — 다음 단계에서 *값* 만 update.
        // OOM rollback 으로 put 에 도달 못하면 entry 가 dangling 으로 남기 때문에
        // rollback 분기에서 반드시 `modules.remove(path)` 호출 필요.
        const existing = self.modules.getEntry(path);
        const had_existing = existing != null;
        if (existing) |entry| self.freeCachedModule(entry.value_ptr);

        // Module 복사 — parse_arena 소유권 이전
        var cached_module = module.*;
        // Installed source authority is local to the original Module owner.
        cached_module.runtime_helper_cache_source = null;
        cached_module.self_namespace_source_receipt = null;
        // dependencies/importers/dynamic_imports/dynamic_importers를 빈 상태로 —
        // graph deinit에서 원본이 해제되므로 store에 shallow copy를 남기면 안 된다.
        cached_module.dependencies = .empty;
        cached_module.importers = .empty;
        cached_module.dynamic_imports = .empty;
        cached_module.dynamic_importers = .empty;

        // PR #3749 Phase 3 (C): cache-borrowed path 를 store-owned 로 clone.
        // - .interned: cache (path_pool) 가 build 종료 시 deinit (per-build Bundler) →
        //   store 가 *자체 owner* 가 되어야 dangling 안 됨.
        // - .specifier (parse_arena), .owned (자체) 는 store 와 같은 lifetime → clone 안 함.
        // (plugin 경로의 .plugin variant 는 #3761 후 production 미사용 → 본 PR 에서 제거.)
        //
        // H1 fix: OOM 시 swallow 금지. rollback 은 (1) partial-cloned slot sanitize
        // (rollbackOomCloned) + (2) had_existing dangling map entry 제거 + specs leak
        // 차단 (abortPutModule).
        // (#3755) shared backing 주의: `cached_module = module.*` shallow copy 라
        // `cached_module.resolved_deps.items` 가 `module.resolved_deps.items` 와 같은
        // 백킹을 가리킨다. clone 루프가 `dep.path = new_path` 로 element 를 mutate 하면
        // graph 쪽 module 도 함께 .owned 로 바뀐다. OOM 시 rollback 가 그 .owned 를 free
        // 해도 graph 쪽 module 에 그대로 dangling 으로 남아 graph.deinit 가 같은 슬라이스
        // 를 또 free → double-free.
        //
        // Fix: rollback 시 해당 슬롯을 `.specifier = ""` (PathRef.deinit no-op variant)
        // 로 sanitize. graph 쪽 module.deinit 의 `dep.path.deinit(allocator)` 는 .specifier
        // 분기라 free 안 함. resolve_dir 도 null 로.
        for (cached_module.resolved_deps.items, 0..) |*dep, i| {
            const new_path = clonePathRefIfNeeded(self.allocator, dep.path) catch {
                rollbackOomCloned(cached_module.resolved_deps.items[0..i], self.allocator);
                self.abortPutModule(path, had_existing, specs, providers);
                return;
            };
            const new_rd = if (dep.resolve_dir) |rd|
                clonePathRefIfNeeded(self.allocator, rd) catch {
                    // An existing .owned path still belongs to the graph.
                    if (dep.path == .interned) new_path.deinit(self.allocator);
                    rollbackOomCloned(cached_module.resolved_deps.items[0..i], self.allocator);
                    self.abortPutModule(path, had_existing, specs, providers);
                    return;
                }
            else
                null;
            dep.path = new_path;
            dep.resolve_dir = new_rd;
        }
        if (module.prepared_path) |prepared| cached_module.prepared_path = self.allocator.dupe(u8, prepared) catch {
            rollbackOomCloned(cached_module.resolved_deps.items, self.allocator);
            self.abortPutModule(path, had_existing, specs, providers);
            return;
        };
        // #3664: implicitlyLoadedAfterOneOf 양방향 관계 리스트도 ModuleIndex ArrayList backing 을
        // graph module 과 공유 → 위 4개와 동일하게 store 복사본은 빈 상태로(graph deinit 이 원본
        // 해제, store 가 dangling 안 되도록). 다음 rebuild 의 injectEmittedChunks 가 재구성.
        cached_module.implicitly_loaded_after_one_of = .empty;
        cached_module.implicitly_loaded_before = .empty;

        // The graph still reads arena-backed strings after putModule. Finish
        // all fallible work before moving the arena, even on a new map entry.
        cached_module.path = if (existing) |entry| entry.key_ptr.* else self.prepareNewKey(path) catch {
            if (cached_module.prepared_path) |prepared| self.allocator.free(prepared);
            rollbackOomCloned(cached_module.resolved_deps.items, self.allocator);
            self.abortPutModule(path, false, specs, providers);
            return;
        };

        // parse_arena / alias_table 소유권 이전: module → store.
        // alias_table 은 AliasTable struct (ArrayList backing) 로 graph module 과
        // store 가 shallow copy 로 backing 을 공유한다. graph.deinit 이 먼저 free 하면
        // store 의 복사본이 dangling pointer 로 남고, 다음 rebuild cache-hit 에서
        // 그 포인터를 통해 setCanonicalName 이 uaf 쓰기를 해 임의의 heap 영역
        // (특히 nested_name_sets HashMap backing 의 Header.capacity) 을 덮어쓴다.
        module.runtime_helper_cache_source = null;
        module.self_namespace_source_receipt = null;
        module.parse_arena = null;
        module.codegen_output_domain = null;
        module.resolve_dir = null;
        module.alias_table = null;
        // export_index_by_name (PR-Y1) 도 alias_table 와 동일 ownership 이전 패턴 —
        // shallow copy 라 양쪽이 같은 HashMap backing 가리킴, graph.deinit 이 free 하면
        // store 쪽 dangling. ownership 을 store 로 이전 (graph 쪽 nullify).
        module.export_index_by_name = null;
        // PR #3738: namespace_access_index 도 동일 — parse_arena 안 HashMap backing 이라
        // arena 양도 시 store 쪽이 (arena, index) 짝 소유. graph 쪽 dangling 방지.
        module.namespace_access_index = null;
        module.import_records = &.{};
        module.resolved_deps = .empty;

        const cached: CachedModule = .{
            .pm_cjs_module_environments = self.pm_cjs_module_environments,
            .injected_names = self.injected_names,
            .mtime = mtime,
            .module = cached_module,
            .import_specifiers = specs,
            .const_providers = providers,
        };
        if (existing) |entry| {
            entry.value_ptr.* = cached;
        } else {
            self.modules.putAssumeCapacityNoClobber(cached_module.path, cached);
        }
    }

    fn prepareNewKey(self: *PersistentModuleStore, path: []const u8) ![]const u8 {
        const key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(key);
        try self.modules.ensureUnusedCapacity(self.allocator, 1);
        return key;
    }

    /// (#3755 sweep) putModule rollback 통합 cleanup. 다음 두 P0 시나리오 차단:
    /// 1) had_existing 케이스에서 freeCachedModule(old) 만 했고 map.remove 안 했으면
    ///    dangling CachedModule entry — 다음 getIfFresh UAF + 다음 putModule 의 freeCachedModule 가
    ///    이미 freed 메모리 또 free → double-free. fetchRemove 로 key 까지 회수.
    /// 2) specs (extractImportSpecifiers 결과) 가 N dupe + 1 slice alloc 인데 rollback
    ///    early return 으로 free 안 됨 → 매 OOM 마다 누적 leak. (#4557) providers 도 동형.
    fn abortPutModule(self: *PersistentModuleStore, path: []const u8, had_existing: bool, specs: []const []const u8, providers: []const []const u8) void {
        if (had_existing) {
            if (self.modules.fetchRemove(path)) |kv| {
                self.allocator.free(kv.key);
            }
        }
        for (specs) |s| self.allocator.free(s);
        self.allocator.free(specs);
        for (providers) |s| self.allocator.free(s);
        self.allocator.free(providers);
    }

    /// (#4557 cleanup [5]) 문자열 슬라이스 각 원소를 store allocator 로 dupe 해 owned 슬라이스 반환.
    /// import_specifiers / const_providers 복제 공용. OOM 시 부분 dupe 를 errdefer 로 회수.
    fn dupeStringSlice(self: *PersistentModuleStore, src: []const []const u8) ![]const []const u8 {
        var list: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer {
            for (list.items) |s| self.allocator.free(s);
            list.deinit(self.allocator);
        }
        try list.ensureTotalCapacityPrecise(self.allocator, src.len);
        for (src) |s| list.appendAssumeCapacity(try self.allocator.dupe(u8, s));
        return try list.toOwnedSlice(self.allocator);
    }

    fn extractImportSpecifiers(self: *PersistentModuleStore, module: *const Module) ![]const []const u8 {
        // import_records 의 specifier 만 뽑아 store-owned dupe. (record 구조를 순회하므로 별도 loop.)
        var list: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer {
            for (list.items) |s| self.allocator.free(s);
            list.deinit(self.allocator);
        }
        try list.ensureTotalCapacityPrecise(self.allocator, module.import_records.len);
        for (module.import_records) |rec| list.appendAssumeCapacity(try self.allocator.dupe(u8, rec.specifier));
        return try list.toOwnedSlice(self.allocator);
    }

    /// (#4557 B-precise) module.const_providers(parse_arena 소유, diskPath)를 store allocator 로 dupe.
    /// parse_arena 가 store 로 양도된 후에도 evictConstConsumers 가 provider 경로를 안전히 참조하도록
    /// store-owned 사본을 둔다. non-baked(또는 crude-b 폴백) 모듈은 빈 슬라이스.
    fn extractConstProviders(self: *PersistentModuleStore, module: *const Module) ![]const []const u8 {
        return self.dupeStringSlice(module.const_providers);
    }

    /// 캐시된 모듈의 import specifiers가 새 모듈과 동일한지 확인.
    pub fn importsChanged(_: *const PersistentModuleStore, cached: *const CachedModule, new_module: *const Module) bool {
        if (cached.import_specifiers.len != new_module.import_records.len) return true;
        for (cached.import_specifiers, new_module.import_records) |old_spec, new_rec| {
            if (!std.mem.eql(u8, old_spec, new_rec.specifier)) return true;
        }
        return false;
    }
};

// ── tests ─────────────────────────────────────────────────────

const symbol_mod = @import("../symbol/symbol.zig");

// Regression: `putModule` 이 `module.alias_table = null` 로 ownership 을 store
// 로 넘기고, cache-hit 시 graph 가 ownership 을 가져간 뒤 다시 putModule 로 돌아오는
// 왕복에서 double-free / UAF 가 없어야 한다.
//
// 과거 버그: graph 쪽 `Module.deinit` 이 `alias_table.deinit` 을 호출한 뒤에도
// store 측 `cached_module.alias_table` 이 같은 backing 을 가리켜 dangling pointer
// 발생 → 다음 rebuild 의 `setCanonicalName` 이 해제된 메모리에 쓰면서 heap 오염
// (nested_name_sets HashMap Header.capacity 를 덮어써 `Linker.deinit` 에서 malloc
// abort). GPA 의 double-free 검출로 이 테스트는 수정 전 반드시 실패한다.
test "PersistentModuleStore: alias_table ownership 왕복 (rebuild 2회)" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = PersistentModuleStore.init(allocator);
    defer store.deinit();

    // build 1: graph 가 새 module 을 만든다
    var module = Module.init(@fromBackingInt(@intCast(0)), "/virtual/mod.ts");
    module.parse_arena = Module_mod.createParseArena(allocator) orelse return error.OutOfMemory;
    module.alias_table = symbol_mod.AliasTable.init(allocator);
    _ = try module.alias_table.?.declare("foo");
    _ = try module.alias_table.?.declare("bar");
    try module.dynamic_importers.append(allocator, @fromBackingInt(@intCast(1)));

    // build 1 end: store 로 소유권 이전.
    store.putModule("/virtual/mod.ts", &module, 1);
    try testing.expect(module.alias_table == null); // graph 는 더이상 소유하지 않음
    try testing.expectEqual(@as(usize, 0), store.modules.getPtr("/virtual/mod.ts").?.module.dynamic_importers.items.len);

    // graph.deinit 시뮬레이션 — alias_table 이 null 이므로 deinit 이 no-op 이어야 함.
    module.deinit(allocator);

    // build 2: cache-hit — store 에서 graph 로 소유권 환원.
    const cached = store.getIfFresh("/virtual/mod.ts", 1) orelse return error.CacheMiss;
    var mod2 = Module.init(@fromBackingInt(@intCast(0)), "/virtual/mod.ts");
    const saved_deps = mod2.dependencies;
    const saved_importers = mod2.importers;
    const saved_dynamic = mod2.dynamic_imports;
    const saved_dynamic_importers = mod2.dynamic_importers;
    mod2 = cached.module;
    mod2.dependencies = saved_deps;
    mod2.importers = saved_importers;
    mod2.dynamic_imports = saved_dynamic;
    mod2.dynamic_importers = saved_dynamic_importers;
    cached.module.parse_arena = null;
    cached.module.alias_table = null;
    try testing.expect(mod2.alias_table != null);
    try testing.expectEqual(@as(u32, 2), mod2.alias_table.?.count());

    // build 2 에서 alias_table 을 조작 (과거 버그는 여기서 UAF 쓰기 발생).
    const id = try mod2.alias_table.?.declare("baz");
    mod2.alias_table.?.setCanonicalName(id, "baz$2");

    // build 2 end: 다시 store 로 이전.
    store.putModule("/virtual/mod.ts", &mod2, 2);
    try testing.expect(mod2.alias_table == null);

    mod2.deinit(allocator);

    // 재조회해 데이터가 살아있는지 확인.
    const cached2 = store.getIfFresh("/virtual/mod.ts", 2) orelse return error.CacheMiss;
    try testing.expect(cached2.module.alias_table != null);
    try testing.expectEqual(@as(u32, 3), cached2.module.alias_table.?.count());
}

// Regression #2694: 가상 모듈 (mtime=0) 이 cache-hit 으로 store ↔ graph 왕복할 때
// 다음 rebuild 의 첫 alloc 이 panic 하지 않아야 한다. 과거에는 `parse_arena` 가
// `?ArenaAllocator` (value) 라 putModule/getIfFresh 의 struct copy 가 buffer_list 의
// first BufNode 를 두 위치에서 공유해 한쪽 deinit 이후 다른 쪽이 dangling 포인터로
// alloc 시 `start index 16 is larger than end index 0` panic.
test "PersistentModuleStore: parse_arena ownership 왕복 후 alloc 정상 (#2694)" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = PersistentModuleStore.init(allocator);
    defer store.deinit();

    var module = Module.init(@fromBackingInt(@intCast(0)), "\x00zntc:runtime/extends");
    module.parse_arena = Module_mod.createParseArena(allocator) orelse return error.OutOfMemory;
    // 첫 빌드에서 arena 에 alloc — buffer_list 에 BufNode 등록.
    _ = try module.parse_arena.?.allocator().alloc(u8, 256);

    store.putModule("\x00zntc:runtime/extends", &module, 1);
    try testing.expect(module.parse_arena == null);
    module.deinit(allocator);

    // build 2: cache-hit. graph 가 ownership 환수.
    const cached = store.getIfFresh("\x00zntc:runtime/extends", 1) orelse return error.CacheMiss;
    var mod2 = Module.init(@fromBackingInt(@intCast(0)), "\x00zntc:runtime/extends");
    const saved_deps = mod2.dependencies;
    const saved_importers = mod2.importers;
    mod2 = cached.module;
    mod2.dependencies = saved_deps;
    mod2.importers = saved_importers;
    cached.module.parse_arena = null;
    cached.module.alias_table = null;

    // 두 번째 빌드 emit 단계의 fold pass 가 ast.allocator (= parse_arena) 로 새 노드
    // 푸시하는 시나리오. 과거에는 buffer_list 의 first 가 dangling 이라 panic.
    try testing.expect(mod2.parse_arena != null);
    const buf2 = try mod2.parse_arena.?.allocator().alloc(u8, 512);
    try testing.expectEqual(@as(usize, 512), buf2.len);

    store.putModule("\x00zntc:runtime/extends", &mod2, 2);
    mod2.deinit(allocator);
}

// (#4544) evict: cross-module const 를 bake 한 모듈을 캐시에서 빼는 경로. store 의 가장
// double-free/UAF 취약한 지점(엔트리 내용 free + key free)을 직접 가드한다.
test "PersistentModuleStore: evict 완전 저장 엔트리 + parse_arena=null dangling + 없는 경로 no-op" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = PersistentModuleStore.init(allocator);
    defer store.deinit();

    // 없는 경로 evict = no-op (crash 없이 반환).
    store.evict("\x00zntc:absent");
    try testing.expect(!store.modules.contains("\x00zntc:absent"));

    // case 1: 완전 저장 엔트리(arena 를 store 가 소유) evict → arena 포함 전체 free, 엔트리 제거.
    var m1 = Module.init(@fromBackingInt(@intCast(0)), "\x00zntc:evict/full");
    m1.parse_arena = Module_mod.createParseArena(allocator) orelse return error.OutOfMemory;
    _ = try m1.parse_arena.?.allocator().alloc(u8, 128);
    store.putModule("\x00zntc:evict/full", &m1, 1);
    m1.deinit(allocator); // graph 쪽 잔여(arena 는 이미 store 로 이전됨)
    try testing.expect(store.modules.contains("\x00zntc:evict/full"));
    store.evict("\x00zntc:evict/full");
    try testing.expect(!store.modules.contains("\x00zntc:evict/full"));

    // case 2: cache-hit 로 arena 를 graph 가 환수해 store 엔트리의 parse_arena=null 인 dangling
    // 상태를 evict — freeCachedModule 이 null arena 를 이중 free 하지 않아야 한다.
    var m2 = Module.init(@fromBackingInt(@intCast(0)), "\x00zntc:evict/dangling");
    m2.parse_arena = Module_mod.createParseArena(allocator) orelse return error.OutOfMemory;
    _ = try m2.parse_arena.?.allocator().alloc(u8, 64);
    store.putModule("\x00zntc:evict/dangling", &m2, 1);
    m2.deinit(allocator);
    const cached = store.getIfFresh("\x00zntc:evict/dangling", 1) orelse return error.CacheMiss;
    // graph 가 arena 소유권 환수(cache-hit replay 시 build_flow 가 하는 것과 동일).
    const arena = cached.module.parse_arena.?;
    cached.module.parse_arena = null;
    store.evict("\x00zntc:evict/dangling"); // null arena → freeCachedModule 이 arena free 안 함
    try testing.expect(!store.modules.contains("\x00zntc:evict/dangling"));
    Module_mod.destroyParseArena(allocator, arena); // graph 가 소유하므로 여기서 해제
}

// (#4557 B-precise) evictConstConsumers: provider 변경 시에만(전이 fixpoint) baked 소비자 evict.
// helper 로직을 full bundler 없이 직접 계측 — (1) provider 불변 no-op, (2) a→b→c fixpoint,
// (3) null 보수적 전량 evict. store-owned const_providers dupe/free 왕복도 GPA 로 검증(leak 0).
test "PersistentModuleStore: evictConstConsumers 전이 fixpoint + 불변 no-op + null 보수 (#4557)" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var store = PersistentModuleStore.init(allocator);
    defer store.deinit();

    const putBaked = struct {
        fn call(s: *PersistentModuleStore, a: std.mem.Allocator, path: []const u8, providers: []const []const u8) void {
            var m = Module.init(@fromBackingInt(@intCast(0)), path);
            m.const_providers = providers; // borrowed — putModule 이 store allocator 로 dupe.
            s.putModule(path, &m, 1);
            m.deinit(a); // graph 쪽 잔여 해제 (const_providers 는 borrowed 라 free 안 함).
        }
    }.call;

    putBaked(&store, allocator, "/a.js", &.{}); // non-baked provider (const_providers 빈)
    putBaked(&store, allocator, "/b.js", &.{"/a.js"}); // baked: provider a
    putBaked(&store, allocator, "/c.js", &.{"/b.js"}); // baked: provider b (전이)
    putBaked(&store, allocator, "/noise.js", &.{"/other.js"}); // baked: 무관 provider

    // (1) provider 불변(무관 파일만 dirty) → 아무것도 evict 안 함(핵심 perf 경로).
    {
        var dirty: std.StringHashMapUnmanaged(void) = .empty;
        defer dirty.deinit(allocator);
        try dirty.put(allocator, "/unrelated.js", {});
        store.evictConstConsumers(&dirty);
        try testing.expect(store.modules.contains("/b.js"));
        try testing.expect(store.modules.contains("/c.js"));
        try testing.expect(store.modules.contains("/noise.js"));
    }

    // (2) a 변경 → b(provider a) evict → dirty 확장 {a,b} → c(provider b) evict(fixpoint). noise 유지.
    {
        var dirty: std.StringHashMapUnmanaged(void) = .empty;
        defer dirty.deinit(allocator);
        try dirty.put(allocator, "/a.js", {});
        store.evictConstConsumers(&dirty);
        try testing.expect(!store.modules.contains("/b.js"));
        try testing.expect(!store.modules.contains("/c.js"));
        try testing.expect(store.modules.contains("/noise.js")); // provider 무관 → 유지
        try testing.expect(store.modules.contains("/a.js")); // 이 헬퍼는 provider 자신 evict 안 함(mtime 경로 담당)
    }

    // (3) null(변경 정보 없음) → 남은 baked 소비자(noise) 보수적 전량 evict. non-baked(a)는 유지.
    store.evictConstConsumers(null);
    try testing.expect(!store.modules.contains("/noise.js"));
    try testing.expect(store.modules.contains("/a.js"));
}

// #4557 [2] query-suffix 도메인 정합: store key 는 m.path(query 포함)지만 const_providers/dirty 는
// diskPath(query strip). 전이 확장이 evict 된 소비자의 **diskPath** 를 dirty 에 넣어야, 그 소비자를
// provider 로 삼는 하위 모듈이 매칭돼 evict 된다. store key(query 포함)를 넣던 도메인 불일치면 매칭
// 실패 → 하위 소비자 stale.
test "PersistentModuleStore: evictConstConsumers query-suffix 전이 도메인 정합 (#4557 [2])" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var store = PersistentModuleStore.init(allocator);
    defer store.deinit();

    const putBaked = struct {
        fn call(s: *PersistentModuleStore, a: std.mem.Allocator, path: []const u8, providers: []const []const u8) void {
            var m = Module.init(@fromBackingInt(@intCast(0)), path);
            m.const_providers = providers;
            s.putModule(path, &m, 1);
            m.deinit(a);
        }
    }.call;

    // b 의 store key 는 "/b.js?raw"(query) 지만 diskPath 는 "/b.js". c 는 provider 로 diskPath "/b.js" 를 본다.
    putBaked(&store, allocator, "/b.js?raw", &.{"/a.js"});
    putBaked(&store, allocator, "/c.js", &.{"/b.js"});

    var dirty: std.StringHashMapUnmanaged(void) = .empty;
    defer dirty.deinit(allocator);
    try dirty.put(allocator, "/a.js", {}); // diskPath 도메인

    store.evictConstConsumers(&dirty);
    // a 변경 → b(provider a) evict → 전이 dirty += diskPath(b)="/b.js" → c(provider "/b.js") evict.
    // 버그(store key "/b.js?raw" 를 dirty 에 넣음)면 c.provider "/b.js" 와 불일치 → c 잔존(stale).
    try testing.expect(!store.modules.contains("/b.js?raw"));
    try testing.expect(!store.modules.contains("/c.js"));
}

// #4557 [4] OOM 견고성: 정밀 evict 경로가 alloc 실패하면 under-evict(stale) 대신 보수적 전량 evict.
// FailingAllocator 로 dirty seed alloc 을 실패시키면 fallback(evictAllBakedConsumers, alloc-free)이
// 모든 baked 소비자를 evict 해야 한다. changed_files 는 무관 경로라 정밀 경로가 정상 실행되면 0 evict —
// 따라서 b/c 가 모두 사라지면 fallback 이 동작했다는 증거.
test "PersistentModuleStore: evictConstConsumers OOM → 전량 evict 폴백 (#4557 [4])" {
    const testing = std.testing;
    var store = PersistentModuleStore.init(testing.allocator);
    defer store.deinit();

    const putBaked = struct {
        fn call(s: *PersistentModuleStore, a: std.mem.Allocator, path: []const u8, providers: []const []const u8) void {
            var m = Module.init(@fromBackingInt(@intCast(0)), path);
            m.const_providers = providers;
            s.putModule(path, &m, 1);
            m.deinit(a);
        }
    }.call;
    putBaked(&store, testing.allocator, "/b.js", &.{"/a.js"});
    putBaked(&store, testing.allocator, "/c.js", &.{"/b.js"});

    var dirty: std.StringHashMapUnmanaged(void) = .empty;
    defer dirty.deinit(testing.allocator);
    try dirty.put(testing.allocator, "/unrelated.js", {}); // 어떤 provider 와도 무관.

    // FailingAllocator 는 alloc 만 fail injection, free 는 underlying(testing.allocator) passthrough.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const orig = store.allocator;
    store.allocator = failing.allocator();
    // precise 경로의 첫 alloc(dirty seed put)이 OOM → catch → evictAllBakedConsumers(alloc-free).
    store.evictConstConsumers(&dirty);
    store.allocator = orig; // deinit 은 원 allocator 로 일관.

    // fallback 이 전량 evict: b, c 모두 제거. (정밀 경로만 돌았다면 "/unrelated" 무관이라 0 evict.)
    try testing.expect(!store.modules.contains("/b.js"));
    try testing.expect(!store.modules.contains("/c.js"));
}

// Regression #3755: putModule OOM rollback 시 cached_module = module.* shallow copy 의
// resolved_deps shared backing 에 partial-cloned .owned 슬라이스가 남아 graph.deinit
// (= 여기 module.deinit) 에서 double-free.
//
// 시나리오:
//   1) module.resolved_deps 에 .interned variant N 개 등록.
//   2) FailingAllocator 로 N 번째 clone 에서 OOM 유도.
//   3) putModule 의 rollback 이 items[0..K] 의 .owned 를 free.
//   4) 과거 버그: module.resolved_deps.items[0..K] 가 같은 backing 이라 .owned (freed)
//      를 그대로 가리킴 → 이어지는 module.deinit 가 또 .deinit 호출 → double-free.
//   Fix: rollback 시 해당 슬롯을 .specifier="" (no-op variant) 로 덮어 graph 쪽이
//        free 시도하지 않도록 sanitize.
test "PersistentModuleStore: putModule OOM rollback double-free 차단 (#3755)" {
    const testing = std.testing;

    // FailingAllocator — extractImportSpecifiers (import_records 비어 alloc 0) + clone
    // 0/1 성공 후 clone 2 (= 3번째 dupe) 에서 OOM. rollback 가 items[0..1] free.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
    const alloc = failing.allocator();

    var store = PersistentModuleStore.init(alloc);
    defer store.deinit();

    var module = Module.init(@fromBackingInt(@intCast(0)), "/virtual/oom.ts");
    // resolved_deps 3개를 .interned variant 로 등록 — clone 시 .owned 로 변환 시도.
    // FailingAllocator 가 중간에서 OOM → rollback 실행.
    var deps: std.ArrayListUnmanaged(CachedResolvedDep) = .empty;
    defer module.deinit(testing.allocator); // ← 의도된 free path. double-free 면 GPA panic.
    // module 의 backing 은 testing.allocator (graph) 가 책임 — Module.init 의 default
    // ArrayList 는 unmanaged 이므로 caller alloc 선택.
    try deps.append(testing.allocator, .{ .kind = .static_import, .target = .file, .path = .{ .interned = "a/b" } });
    try deps.append(testing.allocator, .{ .kind = .static_import, .target = .file, .path = .{ .interned = "c/d" } });
    try deps.append(testing.allocator, .{ .kind = .static_import, .target = .file, .path = .{ .interned = "e/f" } });
    module.resolved_deps = deps;

    // OOM 가 putModule 안에서 발생해도 panic/crash 없이 return — graph 쪽 deinit 안전.
    store.putModule("/virtual/oom.ts", &module, 1);

    // module.resolved_deps.items 는 sanitize 되어 .specifier 또는 .interned 만 남아
    // module.deinit 의 dep.path.deinit 가 no-op. (.owned 였다면 freed slice 재 free).
    // sweep review: 단순 .owned 부재만이 아닌 *positive content* 검증 — 알로케이터 instrumentation
    // 비의존 회귀 검출.
    try testing.expect(module.resolved_deps.items[0].path == .specifier);
    try testing.expectEqual(@as(usize, 0), module.resolved_deps.items[0].path.specifier.len);
    try testing.expect(module.resolved_deps.items[1].path == .specifier);
    try testing.expectEqual(@as(usize, 0), module.resolved_deps.items[1].path.specifier.len);
    // i=2 슬롯은 clone 이 OOM 으로 mutate 전 → 원본 .interned 그대로 유지.
    try testing.expect(module.resolved_deps.items[2].path == .interned);
    try testing.expectEqualStrings("e/f", module.resolved_deps.items[2].path.interned);
    // module.deinit 는 defer 에서 호출 — double-free 발생 시 testing.allocator 가 패닉.
}

// Regression #3755 sweep: had_existing 경로 + clone OOM rollback 조합 시 map 에 dangling
// CachedModule entry 가 남는다. 다음 getIfFresh 가 freed 메모리 반환 → UAF.
test "PersistentModuleStore: putModule had_existing + OOM rollback 시 map entry 제거 (#3755)" {
    const testing = std.testing;

    var store = PersistentModuleStore.init(testing.allocator);
    defer store.deinit();

    // 첫 putModule — 정상 저장 (deps 없이).
    var mod1 = Module.init(@fromBackingInt(@intCast(0)), "/virtual/oom-had-existing.ts");
    defer mod1.deinit(testing.allocator);
    store.putModule("/virtual/oom-had-existing.ts", &mod1, 1);
    try testing.expect(store.modules.contains("/virtual/oom-had-existing.ts"));

    // 두번째 putModule — had_existing=true, clone loop 에서 OOM 유도. FailingAllocator 는
    // alloc 만 fail injection 하고 free 는 underlying (testing.allocator) 로 passthrough
    // 이므로, store.allocator 만 mid-test swap 해도 ledger 일관성 유지.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const orig_alloc = store.allocator;
    store.allocator = failing.allocator();
    defer store.allocator = orig_alloc; // deinit 도 testing.allocator 로 free 일관.

    var mod2 = Module.init(@fromBackingInt(@intCast(0)), "/virtual/oom-had-existing.ts");
    var deps2: std.ArrayListUnmanaged(CachedResolvedDep) = .empty;
    defer mod2.deinit(testing.allocator);
    try deps2.append(testing.allocator, .{ .kind = .static_import, .target = .file, .path = .{ .interned = "x/y" } });
    mod2.resolved_deps = deps2;
    // 이 putModule 안: extractImportSpecifiers (empty import_records → 0 alloc),
    // freeCachedModule(old) (alloc 0, free 만), cached_module = module.* (0 alloc),
    // clone loop 첫 iter dupe → fail_index=0 OOM → rollback 분기 → abortPutModule.
    store.putModule("/virtual/oom-had-existing.ts", &mod2, 2);
    // 핵심 검증: rollback 가 map.remove 를 수행해 dangling entry 제거.
    try testing.expect(!store.modules.contains("/virtual/oom-had-existing.ts"));
}

// H2/.plugin OOM rollback test 들은 `.plugin` variant 제거 (production unused) 와 함께
// 삭제 — `.interned` 케이스는 위 #3755 의 첫 OOM rollback test 가 이미 동일하게 커버.
// rollbackOomCloned 는 PathRef variant 무관 (PathRef.deinit 호출 일관).

test "PersistentModuleStore: putModule OOM keeps arena-backed data alive through new key and map allocation" {
    const testing = std.testing;
    const path = "/virtual/asset.js";
    // Inject failures through the final map growth. The graph still reads
    // arena-backed strings after putModule, even when caching failed.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var store = PersistentModuleStore.init(failing.allocator());
        defer store.deinit();
        var module = Module.init(@fromBackingInt(0), path);
        defer module.deinit(testing.allocator);
        const arena = Module_mod.createParseArena(testing.allocator) orelse return error.OutOfMemory;
        module.parse_arena = arena;
        const specifier = try arena.allocator().dupe(u8, "./icon.png");
        module.import_records = try arena.allocator().alloc(types.ImportRecord, 1);
        module.import_records[0] = .{ .specifier = specifier, .kind = .static_import, .span = .{ .start = 0, .end = 0 } };
        module.const_providers = &.{"/virtual/provider.js"};
        module.prepared_path = "/virtual/prepared.js";
        try module.resolved_deps.ensureUnusedCapacity(testing.allocator, 2);
        module.resolved_deps.appendAssumeCapacity(.{ .kind = .static_import, .target = .file, .path = .{ .interned = "/virtual/icon.png" } });
        // A failed resolve_dir clone must leave a pre-owned path for module.deinit.
        module.resolved_deps.appendAssumeCapacity(.{
            .kind = .static_import,
            .target = .file,
            .path = .{ .owned = try testing.allocator.dupe(u8, "/virtual/provider.js") },
            .resolve_dir = .{ .interned = "/virtual" },
        });

        store.putModule(path, &module, 1);
        if (!failing.has_induced_failure) {
            try testing.expect(module.parse_arena == null);
            const cached = store.getIfFresh(path, 1) orelse return error.CacheMiss;
            try testing.expectEqual(arena, cached.module.parse_arena.?);
            try testing.expectEqualStrings(specifier, cached.import_specifiers[0]);
            try testing.expectEqualStrings(module.const_providers[0], cached.const_providers[0]);
            try testing.expectEqualStrings(module.prepared_path.?, cached.module.prepared_path.?);
            break;
        }
        try testing.expect(!store.modules.contains(path));
        try testing.expect(module.parse_arena == arena);
        try testing.expectEqualStrings("./icon.png", module.import_records[0].specifier);
    }
}

test "PersistentModuleStore: worker failure evicts only its importer without taking graph ownership" {
    const allocator = std.testing.allocator;
    var store = PersistentModuleStore.init(allocator);
    defer store.deinit();
    const failed_path = "/virtual/worker-importer.js";
    var previous = Module.init(@fromBackingInt(0), failed_path);
    defer previous.deinit(allocator);
    previous.parse_arena = Module_mod.createParseArena(allocator) orelse return error.OutOfMemory;
    store.putModule(failed_path, &previous, 1);
    try std.testing.expect(store.modules.contains(failed_path));
    var healthy = Module.init(@fromBackingInt(1), "/virtual/healthy.js");
    defer healthy.deinit(allocator);
    healthy.parse_arena = Module_mod.createParseArena(allocator) orelse return error.OutOfMemory;
    store.putModule(healthy.path, &healthy, 1);
    var failed = Module.init(@fromBackingInt(0), failed_path);
    defer failed.deinit(allocator);
    failed.parse_arena = Module_mod.createParseArena(allocator) orelse return error.OutOfMemory;
    try failed.resolved_deps.append(allocator, .{
        .record_index = 0,
        .kind = .worker,
        .target = .worker_failure,
        .path = .{ .specifier = "./late-worker.js" },
    });
    const arena = failed.parse_arena;
    store.putModule(failed_path, &failed, 1);
    try std.testing.expect(!store.modules.contains(failed_path));
    try std.testing.expect(store.modules.contains(healthy.path));
    try std.testing.expectEqual(arena, failed.parse_arena);
    try std.testing.expectEqual(@as(usize, 1), failed.resolved_deps.items.len);
}
