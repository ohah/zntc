//! Module registration and dependency-link helpers for ModuleGraph.

const std = @import("std");
const graph_mod = @import("graph.zig");
const ModuleGraph = graph_mod.ModuleGraph;
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const ModuleType = types.ModuleType;
const module_mod = @import("module.zig");
const Module = module_mod.Module;
const plugin_mod = @import("../../ports/plugin.zig");
const graph_parse_helpers = @import("parse_helpers.zig");
const moduleTypeForLoader = graph_parse_helpers.moduleTypeForLoader;
const profile = @import("../../../profile.zig");

/// 확장자에 대한 로더를 결정한다.
/// --loader 오버라이드가 있으면 우선 사용, 없으면 확장자 기본값.
///
/// `explicit` 은 "사용자가 --loader 로 직접 지정했다" 는 뜻 — inline-limit 이
/// 이 값을 보고 비켜난다 (#4466). 명시 지정이 암묵 기본값보다 항상 우선한다.
pub fn resolveLoader(self: *const ModuleGraph, ext: []const u8) types.ParsedLoader {
    for (self.loader_overrides) |override| {
        if (std.mem.eql(u8, override.ext, ext)) {
            return .{ .loader = override.loader, .module_type = override.module_type, .explicit = true };
        }
    }
    return types.ParsedLoader.fromExtension(ext);
}

/// vue/svelte SFC 의 sub-import (예: `App.vue?vue&type=style&lang.css`) 처럼
/// query/fragment 가 붙은 가상 specifier 에서 loader 결정용 확장자를 추출한다.
/// `?` 위치를 한 번만 scan 해 두 검사를 모두 처리 — query 가 없는 일반 경로
/// (대부분) 에서도 hot path 비용을 한 번으로 묶는다. (#3022)
///
/// 1. query 의 마지막 토큰이 `lang.X` 형식이면 그 `.X` 를 반환 — vite SFC 관례.
/// 2. 아니면 query/fragment 제거한 base path 의 표준 extension 을 반환.
fn loaderExtensionFor(abs_path: []const u8) []const u8 {
    const q_opt = std.mem.indexOfScalar(u8, abs_path, '?');
    const h_opt = std.mem.indexOfScalar(u8, abs_path, '#');

    if (q_opt) |q| {
        const query_end = if (h_opt) |h| @min(h, abs_path.len) else abs_path.len;
        const query = abs_path[q + 1 .. query_end];
        var it = std.mem.tokenizeScalar(u8, query, '&');
        while (it.next()) |token| {
            if (std.mem.startsWith(u8, token, "lang.")) {
                return token[4..]; // ".X" — leading dot 포함
            }
        }
        return std.fs.path.extension(abs_path[0..q]);
    }
    if (h_opt) |h| return std.fs.path.extension(abs_path[0..h]);
    return std.fs.path.extension(abs_path);
}

pub fn discardResolvedModule(self: *ModuleGraph, resolved: plugin_mod.ResolvedModule) void {
    // PR resolve interning: 모든 ResolvedModule.path 는 ResolveCache.path_pool 소유.
    // caller borrow only — free 호출 금지. discard 는 no-op (cache lifetime 으로 자동 reclaim).
    _ = self;
    _ = resolved;
}

pub fn markRecordLazyResolved(self: *ModuleGraph, mod_idx: usize, rec_i: usize) void {
    if (mod_idx >= self.modules.count()) return;
    const m = self.modules.at(mod_idx);
    if (rec_i >= m.import_records.len) return;
    m.import_records[rec_i].is_lazy_resolved = true;
}

/// The id of the module that `with { type: "…" }` asks for: the file itself if it is read
/// that way anyway. Owned by the pool of paths.
pub fn attributedPath(self: *ModuleGraph, path: []const u8, attribute: types.PathAttribute.Type) ![]const u8 {
    const query = types.ViteQuery.fromPath(path);
    const usual = (if (query) |q| q.loader() else null) orelse resolveLoader(self, loaderExtensionFor(path)).loader;
    if (attribute != .css and usual == types.PathAttribute.loader(attribute)) return path;
    const id = try types.PathAttribute.append(self.allocator, path, attribute);
    defer self.allocator.free(id);
    return self.resolve_cache.path_pool.intern(id);
}

/// The id of the file that `new URL(…, import.meta.url)` names. It is always emitted as a file,
/// also a small one or a script, so it is another module than an import of the same file.
pub fn urlAssetPath(self: *ModuleGraph, path: []const u8) ![]const u8 {
    if (types.ViteQuery.fromPath(path) != null) return path;
    const id = try std.mem.concat(self.allocator, u8, &.{ path, "?url" });
    defer self.allocator.free(id);
    return self.resolve_cache.path_pool.intern(id);
}

/// 모듈을 그래프에 추가하고 파싱한다.
/// 이미 존재하면 기존 인덱스를 반환.
pub fn addModule(self: *ModuleGraph, io: std.Io, abs_path: []const u8) !ModuleIndex {
    return self.addModuleWithResolveDir(io, abs_path, null);
}

pub fn addModuleWithResolveDir(self: *ModuleGraph, io: std.Io, abs_path: []const u8, resolve_dir: ?[]const u8) !ModuleIndex {
    // 중복 체크
    var s_dedup = profile.begin(.graph_discover_incr_add_module_dedup);
    const existing_opt = self.path_to_module.get(abs_path);
    s_dedup.end();
    if (existing_opt) |existing| {
        if (resolve_dir) |dir| {
            const existing_module = self.modules.at(@backingInt(existing));
            if (existing_module.resolve_dir == null) {
                existing_module.resolve_dir = try self.allocator.dupe(u8, dir);
            }
        }
        return existing;
    }

    // 새 모듈 슬롯 할당 — PR-Z4: path 만 path_arena (Module.deinit/store transfer 안전).
    // resolve_dir 은 Module.deinit 가 graph_allocator 로 free 하므로 그대로 유지.
    var s_alloc = profile.begin(.graph_discover_incr_add_module_alloc);
    const index: ModuleIndex = @fromBackingInt(@intCast(@as(u32, @intCast(self.modules.count()))));
    var ownership_transferred = false;
    const path_owned = try self.path_arena.allocator().dupe(u8, abs_path);
    const resolve_dir_owned = if (resolve_dir) |dir| try self.allocator.dupe(u8, dir) else null;
    errdefer if (!ownership_transferred) if (resolve_dir_owned) |dir| self.allocator.free(dir);

    var module = Module.init(index, path_owned);
    module.prepared_path = try preparedPath(self, io, types.stripPathQuery(path_owned));
    module.resolve_dir = resolve_dir_owned;
    const ext_for_loader = loaderExtensionFor(abs_path);
    module.module_type = ModuleType.fromExtension(ext_for_loader);
    // 로더 결정: --loader 오버라이드 → 확장자 기본값
    const parsed_loader = resolveLoader(self, ext_for_loader);
    module.loader = parsed_loader.loader;
    module.loader_explicit = parsed_loader.explicit;
    module.module_type = parsed_loader.module_type orelse moduleTypeForLoader(module.module_type, module.loader);

    // Vite query-suffix (`?raw` / `?url` / `?inline`) 가 로더를 강제한다 (#4467).
    // 사용자가 명시적으로 요구한 것이므로 `loader_explicit` 로 표시 — `?url` 이
    // inline-limit 에 먹혀 data URL 이 되면 요청과 어긋난다.
    // `?worker` 는 로더가 아니라 별도 가상 모듈이라 여기서 처리하지 않는다
    // (parse 단계의 parseWorkerWrapperModule).
    if (types.ViteQuery.fromPath(abs_path)) |vq| {
        if (vq.loader()) |l| {
            module.loader = l;
            module.loader_explicit = true;
            module.module_type = moduleTypeForLoader(module.module_type, l);
        }
    }
    if (types.PathAttribute.fromPath(abs_path)) |attribute| {
        module.loader = types.PathAttribute.loader(attribute);
        module.loader_explicit = true;
        module.module_type = moduleTypeForLoader(module.module_type, module.loader);
    }
    s_alloc.end();

    var s_put = profile.begin(.graph_discover_incr_add_module_put);
    try self.modules.append(self.allocator, module);
    ownership_transferred = true;
    try self.path_to_module.put(self.allocator, path_owned, index);
    s_put.end();

    // 신규 모듈 path 의 dir 를 source_read_cache 에 pre-warm — readModuleSource 단계의
    // dir-fd cache MISS (avg 70μs) 를 graph BFS 시점에 미리 처리. virtual path
    // (disabled / optional missing 등) 는 disabled_path 전용 함수에서 처리되므로
    // 여기 들어오는 abs_path 는 fs file path. openDir 실패는 preopenDir 가 swallow.
    var s_pre = profile.begin(.graph_discover_incr_add_module_preopen);
    defer s_pre.end();
    if (std.fs.path.dirname(abs_path)) |dir_path| {
        if (self.source_read_cache) |cache| cache.preopenDir(io, self.allocator, dir_path);
    }

    // 파싱은 build()의 배치 루프에서 수행
    return index;
}

/// Where a host has put the contents of the stylesheet `path`, or null.
fn preparedPath(self: *ModuleGraph, io: std.Io, path: []const u8) !?[]const u8 {
    const place = try self.resolve_cache.resolver.prepared_styles.place(self.path_arena.allocator(), path) orelse return null;
    const stat = self.filesystem.statFile(io, place) catch return null;
    return if (stat.kind == .file) place else null;
}

/// platform=browser에서 Node 빌트인 모듈을 빈 CJS 모듈로 등록 (esbuild "(disabled)" 방식).
/// AST 없이 wrap_kind=.cjs, is_disabled=true로 설정.
/// DFS가 이 모듈을 방문하여 exec_index를 부여하고, emitter가 빈 __commonJS wrapper를 출력.
pub fn addDisabledModule(self: *ModuleGraph, specifier: []const u8) !ModuleIndex {
    // 가상 경로: "(disabled):specifier" (esbuild 형식).
    // specifier 기준으로 중복 체크 — 여러 모듈이 같은 빌트인을 require해도 하나만 생성.
    return addDisabledModuleWithMode(self, module_mod.DISABLED_MODULE_PREFIX, specifier, false);
}

/// try/catch 안의 unresolved optional dependency 를 등록한다.
/// 빈 모듈을 반환하면 destructuring/default access 가 catch 로 넘어가지 않으므로,
/// require 되는 순간 Node/Metro처럼 MODULE_NOT_FOUND 를 던지는 CJS wrapper 를 출력한다.
pub fn addOptionalMissingModule(self: *ModuleGraph, specifier: []const u8) !ModuleIndex {
    return addDisabledModuleWithMode(self, module_mod.OPTIONAL_MISSING_MODULE_PREFIX, specifier, true);
}

fn addDisabledModuleWithMode(
    self: *ModuleGraph,
    prefix: []const u8,
    specifier: []const u8,
    throw_on_require: bool,
) !ModuleIndex {
    // PR-Z4: path_arena 에 alloc — graph 일괄 해제.
    const disabled_path = try std.mem.concat(self.path_arena.allocator(), u8, &.{ prefix, specifier });

    // 중복 체크 (arena 에 buffer 남지만 graph deinit 시 일괄 해제, leak 아님)
    if (self.path_to_module.get(disabled_path)) |existing| {
        return existing;
    }

    const index: ModuleIndex = @fromBackingInt(@intCast(@as(u32, @intCast(self.modules.count()))));
    var module = Module.init(index, disabled_path);
    module.module_type = .js;
    module.exports_kind = .commonjs;
    module.wrap_kind = .cjs;
    module.is_disabled = true;
    module.disabled_throw_on_require = throw_on_require;
    module.side_effects = false;
    module.state = .ready;
    try self.modules.append(self.allocator, module);
    try self.path_to_module.put(self.allocator, disabled_path, index);

    return index;
}

/// `external` 패턴 매칭된 specifier 를 phantom Module 로 graph 에 등록.
/// 같은 specifier 의 여러 import 는 한 Module 을 공유 — Rollup `getModuleInfo("react")`
/// 동일 식별자 의미. AST/source 없음, chunk/emit/tree-shake 에선 별도 가드로 제외.
pub fn addExternalModule(self: *ModuleGraph, specifier: []const u8) !ModuleIndex {
    if (self.path_to_module.get(specifier)) |existing| return existing;

    const index: ModuleIndex = @fromBackingInt(@intCast(@as(u32, @intCast(self.modules.count()))));
    // PR-Z4: path_arena 에서 alloc — graph 일괄 해제.
    const path_owned = try self.path_arena.allocator().dupe(u8, specifier);
    var module = Module.init(index, path_owned);
    module.is_external = true;
    module.module_type = .js;
    module.exports_kind = .esm;
    module.side_effects = true;
    module.state = .ready;
    try self.modules.append(self.allocator, module);
    try self.path_to_module.put(self.allocator, path_owned, index);
    return index;
}

/// 양방향 의존성 등록. from → to (dependencies) + to → from (importers) 를 동시에 append.
/// graph 가 양방향 관계 책임을 캡슐화. storage 가 SegmentedList 로 바뀌어도 caller 영향 없음.
///
/// **Phase B (suppress_edge_link)**: 위상 보존 모드의 변경 모듈 재resolve 중에는 no-op.
/// edge(dependencies/importers)는 invalidate 전 스냅샷으로 이미 복원돼 있고, 여기서 다시
/// append 하면 중복 + dep.importers 내 위치 변동(byte-identical 깨짐)이 발생하므로 억제한다.
/// (resolved_deps/import_records[].resolved 재구성은 caller 가 별도로 수행 — link 만 건너뜀.)
pub fn linkDependency(self: *ModuleGraph, from: ModuleIndex, to: ModuleIndex) !void {
    if (to.isNone()) return;
    if (self.suppress_edge_link) return;
    const from_mod = self.moduleAtMut(from) orelse return;
    const to_mod = self.moduleAtMut(to) orelse return;
    try appendEdge(self.allocator, &from_mod.dependencies, &to_mod.importers, from, to);
}

/// 양방향 dynamic import 등록. `linkDependency` 의 dynamic 버전.
pub fn linkDynamicImport(self: *ModuleGraph, from: ModuleIndex, to: ModuleIndex) !void {
    if (to.isNone()) return;
    if (self.suppress_edge_link) return;
    const from_mod = self.moduleAtMut(from) orelse return;
    const to_mod = self.moduleAtMut(to) orelse return;
    try appendEdge(self.allocator, &from_mod.dynamic_imports, &to_mod.dynamic_importers, from, to);
}

// A normal ArrayList growth includes a cache line of spare elements. Most
// modules have only a few neighbours, and a leaf needs no outgoing storage.
// Use a small first allocation and leave subsequent growth to ArrayList.
fn reserveEdge(allocator: std.mem.Allocator, list: *std.ArrayList(ModuleIndex)) !void {
    if (list.capacity == 0) return list.ensureTotalCapacityPrecise(allocator, 4);
    try list.ensureUnusedCapacity(allocator, 1);
}

fn appendEdge(
    allocator: std.mem.Allocator,
    forward: *std.ArrayList(ModuleIndex),
    reverse: *std.ArrayList(ModuleIndex),
    from: ModuleIndex,
    to: ModuleIndex,
) !void {
    // Publish both directions together even if growing the second list fails.
    try reserveEdge(allocator, forward);
    try reserveEdge(allocator, reverse);
    forward.appendAssumeCapacity(to);
    reverse.appendAssumeCapacity(from);
}

test "graph adjacency allocates only the used directions and keeps repeated edges in order" {
    const a = std.testing.allocator;
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = @import("../../tests/test_helpers.zig").inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    const root = try graph.addModule(std.testing.io, "root.js");
    const leaf = try graph.addModule(std.testing.io, "leaf.js");
    const parent = graph.moduleAtMut(root).?;
    const child = graph.moduleAtMut(leaf).?;
    try std.testing.expectEqual(0, parent.dependencies.capacity);
    try std.testing.expectEqual(0, child.importers.capacity);
    try graph.linkDependency(root, leaf);
    try std.testing.expectEqual(4, parent.dependencies.capacity);
    try std.testing.expectEqual(4, child.importers.capacity);
    try graph.linkDynamicImport(root, leaf);
    for (0..32) |i| {
        try graph.linkDependency(root, if (i % 2 == 0) root else leaf);
    }
    try std.testing.expectEqual(33, parent.dependencies.items.len);
    for (parent.dependencies.items, 0..) |dep, i| try std.testing.expectEqual(if (i % 2 == 0) leaf else root, dep);
    try std.testing.expectEqual(17, child.importers.items.len);
    try std.testing.expectEqual(16, parent.importers.items.len);
    try std.testing.expectEqualSlices(ModuleIndex, &.{leaf}, parent.dynamic_imports.items);
    try std.testing.expectEqualSlices(ModuleIndex, &.{root}, child.dynamic_importers.items);
    try std.testing.expectEqual(0, child.dependencies.capacity);
    try std.testing.expectEqual(0, child.dynamic_imports.capacity);
}

test "graph adjacency leaves no half-edge on allocation failure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const a = failing.allocator();
    var forward: std.ArrayList(ModuleIndex) = .empty;
    defer forward.deinit(a);
    var reverse: std.ArrayList(ModuleIndex) = .empty;
    defer reverse.deinit(a);
    try std.testing.expectError(error.OutOfMemory, appendEdge(a, &forward, &reverse, .fromUsize(0), .fromUsize(1)));
    try std.testing.expectEqual(0, forward.items.len);
    try std.testing.expectEqual(0, reverse.items.len);
}
