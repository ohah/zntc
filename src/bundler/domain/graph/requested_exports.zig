const std = @import("std");
const Module = @import("module.zig").Module;
const types = @import("../types.zig");
const ImportRecord = types.ImportRecord;
const ModuleIndex = types.ModuleIndex;
const Ast = @import("../../../parser/ast.zig").Ast;
const RequestedExports = @import("state.zig").RequestedExports;
const profile = @import("../../../profile.zig");

/// Called only by the graph owner while it applies resolved edges.
/// Growing the table can move every row. Obtain any source pointer
/// *after* reserving the destination, and do not grow it while borrowed.
fn requestSlot(self: anytype, idx: ModuleIndex) !*RequestedExports {
    var s_om = profile.begin(.graph_discover_incr_req_outer_map);
    defer s_om.end();
    return self.requested_exports.slot(self.allocator, idx.toU32());
}

pub fn requestAll(self: anytype, idx: ModuleIndex) !bool {
    if (idx.isNone()) return false;
    const req = try requestSlot(self, idx);
    return markAll(self.allocator, req);
}

fn markAll(allocator: std.mem.Allocator, req: *RequestedExports) bool {
    if (req.* == .all) return false;
    req.deinit(allocator);
    req.* = .all;
    return true;
}

pub fn requestNamed(self: anytype, idx: ModuleIndex, name: []const u8) !bool {
    if (idx.isNone()) return false;
    const req = try requestSlot(self, idx);
    return markNamed(self.allocator, req, name);
}

fn markNamed(allocator: std.mem.Allocator, req: *RequestedExports, name: []const u8) !bool {
    if (req.* == .all) return false;
    var s_ic = profile.begin(.graph_discover_incr_req_inner_contains);
    const already = req.contains(name);
    s_ic.end();
    if (already) return false;
    var s_ip = profile.begin(.graph_discover_incr_req_inner_put);
    defer s_ip.end();
    try req.appendNew(allocator, name);
    return true;
}

/// 이 모듈이 user-declared `sideEffects:false` 인 *순수 re-export barrel* 인지 —
/// `requested_exports` 에 일치하는 record 만 link 하는 정밀 트리쉐이킹 hint 의 적용 대상.
///
/// 순수 barrel 이 아니라 (a) `export class`/`export const x = …` 같은 local 선언이나
/// (b) pre-pass 가 주입한 runtime helper (`__extends` 등) 가 있는 모듈은 `init_<mod>()`
/// 가 그 body 를 실행하면서 자신의 import 를 (helper virtual import 포함) 참조하므로,
/// import record 를 lazy 로 미루면 `export *` chain 으로 번들에 끌려 들어왔을 때 resolve
/// 가 안 돼 emit 에 raw `require("…")` 가 남아 런타임 크래시한다.
pub fn isLazyBarrelCandidate(self: anytype, m: *const Module) bool {
    if (self.dev_mode or self.preserve_modules) return false;
    if (!(m.side_effects_user_defined and
        !m.side_effects and
        m.exports_kind.isEsm() and
        m.import_records.len > 0 and
        m.export_bindings.len > 0)) return false;
    if (m.transform_cache) |tc| if (tc.runtime_helpers.hasAny()) return false;
    return !m.has_local_export;
}

/// Wrapper-barrel pattern: `import x from './w'; export default x;` 같이 imported
/// binding 을 default 로 re-export 하는 lazy_barrel_candidate 의 부분집합. body 가
/// imported binding 을 mutate 할 가능성이 높아 (lodash-es lodash.default.js 의
/// `lodash.uniq = uniq;` 같은 ~300 개 mutation) lazy 처리하면 mutation reference imports
/// 가 누락되어 runtime ReferenceError 발생. graph 의 `shouldLinkResolvedRecordForModule`
/// 와 tree_shaker 의 시드 게이트 양쪽이 이 함수를 사용해 wrapper-barrel 만 정확히
/// 처리하도록 한다. `Module.is_wrapper_barrel` 캐시를 사용해 hot path 중복 계산 회피.
pub fn isWrapperBarrel(self: anytype, m: *const Module) bool {
    if (!isLazyBarrelCandidate(self, m)) return false;
    return m.is_wrapper_barrel;
}

/// `Module.is_wrapper_barrel` / `has_local_export` 캐시를 한 번의 export_bindings 순회로
/// 채운다. graph build 의 `applySideEffects` 직후, parse 가 끝나 export_bindings 가 final
/// 인 시점에 호출.
pub fn computeBarrelFlags(m: *Module) void {
    var is_wrapper = false;
    var has_local = false;
    var default_named_local = false;
    for (m.export_bindings) |eb| {
        if (eb.isDefaultDirectReExport()) is_wrapper = true;
        if (eb.kind == .local) has_local = true;
        if (eb.isNamedLocalDefault()) default_named_local = true;
    }
    m.is_wrapper_barrel = is_wrapper;
    m.has_local_export = has_local and !forwardsNamespaceOnly(m);
    m.runs_own_code = if (m.ast) |*ast| runsOwnCode(ast) else false;
    m.default_export_named_local = default_named_local;
}

/// A namespace exported as a local still needs its local binding at link
/// time. For discovery only, a pure alias can wait for a request just like
/// `export * as icons from "./icons"`. Require the same semantic symbol at
/// every local export. Never infer this from the spelling of the alias.
fn forwardsNamespaceOnly(m: *const Module) bool {
    if (m.import_bindings.len != 1) return false;
    const ib = m.import_bindings[0];
    if (ib.kind != .namespace or ib.local_role != .import_binding) return false;
    if (ib.import_record_index >= m.import_records.len) return false;
    const record = m.import_records[ib.import_record_index];
    if (record.kind != .static_import or record.ts_elided) return false;
    const ids = (m.semantic orelse return false).symbol_ids;
    const binding = @backingInt(ib.local_symbol_node orelse return false);
    if (binding >= ids.len) return false;
    const id = ids[binding] orelse return false;
    for (m.export_bindings) |eb| {
        if (eb.kind != .local) continue;
        if (eb.source_specifier_node == null) return false;
        const ref = @backingInt(eb.local_symbol_node orelse return false);
        if (ref >= ids.len or ids[ref] != id) return false;
    }
    const ast = if (m.ast) |*tree| tree else return false;
    const root = ast.program() orelse return false;
    for (0..root.data.list.len) |offset| {
        const stmt = ast.getNode(ast.readExtraNode(root.data.list.start, @intCast(offset)));
        switch (stmt.tag) {
            .import_declaration, .empty_statement, .directive => {},
            .export_named_declaration => if (!ast.readExtraNode(stmt.data.extra, 0).isNone()) return false,
            else => return false,
        }
    }
    return true;
}

fn runsOwnCode(ast: *const Ast) bool {
    const root = ast.program() orelse return false;
    for (0..root.data.list.len) |offset| {
        const statement = ast.readExtraNode(root.data.list.start, @intCast(offset));
        if (@import("../tree_shaking/module_effects.zig").readsOnLoad(ast, ast.getNode(statement))) return true;
    }
    return false;
}

/// `exported_name → export_bindings idx` HashMap 을 build. PR-Y1.
/// computeBarrelFlags 와 동일 시점 (parse 끝나 export_bindings final) 에 호출.
///
/// `resyncAfterAstMutation` 처럼 export_bindings 가 재생성되는 경로에서도 안전하도록,
/// 기존 map 이 있으면 **deinit 후 재build** (stale idx 회피 + 누수 회피). cache-hit
/// 경로는 build_flow 가 cached 쪽 포인터를 nullify 해 ownership 만 이전 (재build X).
///
/// ECMAScript spec: 같은 exported_name 의 중복 export 는 parse-time syntax error 라
/// non-star eb 의 exported_name 은 unique 보장 → fallback 불필요. re_export_star
/// (exported_name="") 는 *어떤* name 도 export 가능해 idx 등록 제외 (caller 가 별도 처리).
pub fn populateExportIndexByName(m: *Module, allocator: std.mem.Allocator) !void {
    if (m.export_index_by_name) |*old| {
        old.deinit(allocator);
        m.export_index_by_name = null;
    }
    // findExportBinding scans short lists directly. Only re-exports have
    // another use for the map here, when forwarding requests to a dependency.
    if (m.export_bindings.len < Module.export_lookup_threshold) {
        for (m.export_bindings) |binding| {
            if (binding.kind != .local) break;
        } else return;
    }
    var map: std.StringHashMapUnmanaged(u32) = .empty;
    errdefer map.deinit(allocator);
    try map.ensureTotalCapacity(allocator, @intCast(m.export_bindings.len));
    for (m.export_bindings, 0..) |eb, i| {
        if (eb.kind == .re_export_star) continue;
        try map.put(allocator, eb.exported_name, @intCast(i));
    }
    m.export_index_by_name = map;
}

pub fn nameHasDirectNonStarExport(m: *const Module, name: []const u8) bool {
    // Only non-star bindings enter the index. Small local lists use the scan below.
    if (m.export_index_by_name) |map| return map.contains(name);
    for (m.export_bindings) |eb| {
        if (eb.kind == .re_export_star) continue;
        if (std.mem.eql(u8, eb.exported_name, name)) return true;
    }
    return false;
}

pub fn shouldLinkResolvedRecordForModule(self: anytype, mod_idx: usize, rec_i: usize, record: ImportRecord) bool {
    const m = self.modules.at(mod_idx);
    switch (record.kind) {
        // .css_url: asset 을 찾으려면 resolve 는 반드시 돌아야 한다. JS 의존성
        // 엣지를 만들지 않는 것은 recordResolvedDep 이 따로 처리 (#4466).
        .side_effect, .css_import, .require, .dynamic_import, .worker, .require_context, .css_url, .asset_url => return true,
        .static_import, .re_export => {},
    }
    if (record.ts_elided) return false;

    if (!isLazyBarrelCandidate(self, m)) return true;
    // Wrapper-barrel pattern 은 body mutation 이 imports 에 의존하므로 lazy 비활성화.
    if (isWrapperBarrel(self, m) or m.runs_own_code) return true;

    const key: u32 = @intCast(mod_idx);
    const req = self.requested_exports.getPtr(key) orelse return true;
    if (req.* == .all) return true;
    // Only a forwarded namespace can still have a local binding here.
    // If requested, link the full barrel even when this request arrives
    // later. The linker needs the original namespace and all its aliases.
    if (m.import_bindings.len == 1 and m.import_bindings[0].kind == .namespace) {
        for (req.names()) |name| {
            const eb = m.findExportBinding(name) orelse continue;
            if (eb.kind == .local) return true;
        }
    }
    return reExportRecordMatchesRequest(m, rec_i, req);
}

pub fn shouldResolveRecordForModule(self: anytype, mod_idx: usize, rec_i: usize, record: ImportRecord) bool {
    if (record.resolved != .none or record.asset_path != null or record.is_external or record.resolve_failed) return false;
    return shouldLinkResolvedRecordForModule(self, mod_idx, rec_i, record);
}

pub fn hasDeferredRequestedImports(self: anytype, mod_idx: usize) bool {
    if (mod_idx >= self.modules.count()) return false;
    const m = self.modules.at(mod_idx);
    for (m.import_records, 0..) |record, rec_i| {
        if (shouldResolveRecordForModule(self, mod_idx, rec_i, record)) return true;
    }
    return false;
}

pub fn requestedExportsForReExportRecord(
    self: anytype,
    importer: *const Module,
    rec_i: usize,
    dep_idx: ModuleIndex,
) !bool {
    if (dep_idx.isNone()) return false;
    const target = try requestSlot(self, dep_idx);
    if (target.* == .all) return false;
    var s_entry = profile.begin(.graph_discover_incr_re_export_entry);
    var s_get = profile.begin(.graph_discover_incr_re_export_entry_get);
    const maybe_source = self.requested_exports.getPtr(importer.index.toU32());
    s_get.end();
    if (maybe_source == null or maybe_source.?.* == .all) {
        s_entry.end();
        return markAll(self.allocator, target);
    }

    // An eager importer (e.g. one with local exports) links even a
    // namespace it never uses. A missing row would mean "all" until a
    // second importer asks for just one name.
    if (target.* == .none) target.* = .empty;
    const source = maybe_source.?;
    const name_count = source.names().len;
    if (name_count == 0) {
        s_entry.end();
        return false;
    }
    var changed = false;

    // PR-Y2: 기존 cross-product O(N×M) 를 O(N) 으로. ECMAScript spec 의 non-star unique
    // 보장으로 (name → idx) HashMap lookup 1회 (M4 결과: 47ms warm 의 66% 차지하는 inner
    // loop). re_export_star 의 rec_i 매치는 outer 진입 전 1회 캐싱 후 outer 마다 boolean.
    // A default wrapper links its named re-exports unconditionally. Ask
    // for those names even when the caller only requested the default.
    if (importer.is_wrapper_barrel) {
        var forwarded = false;
        for (importer.export_bindings) |eb| {
            if (eb.kind != .re_export or (eb.import_record_index orelse continue) != rec_i) continue;
            if (!forwarded) s_entry.end();
            forwarded = true;
            changed = (try markNamed(self.allocator, target, eb.local_name)) or changed;
        }
        if (forwarded) return changed;
    }

    var s_star = profile.begin(.graph_discover_incr_re_export_entry_star_scan);
    const has_star_for_rec = hasStarForRecord(importer, rec_i);
    s_star.end();
    s_entry.end();

    var s_outer = profile.begin(.graph_discover_incr_re_export_outer);
    defer s_outer.end();
    // A self re-export can append to its own request list. Retain the
    // original count but read each name from the current allocation.
    for (0..name_count) |i| {
        const requested_name = source.names()[i];
        // Non-star match: 단일 idx lookup. populate 안 된 edge 는 fallback linear.
        if (importer.export_index_by_name) |map| {
            if (map.get(requested_name)) |eb_idx| {
                const eb = importer.export_bindings[eb_idx];
                if (eb.import_record_index) |eb_rec| {
                    if (eb_rec == rec_i) {
                        switch (eb.kind) {
                            .re_export => {
                                changed = (try markNamed(self.allocator, target, eb.local_name)) or changed;
                            },
                            .re_export_namespace => {
                                return markAll(self.allocator, target) or changed;
                            },
                            .local => {},
                            // map 은 non-star 만 포함 → 도달 불가.
                            .re_export_star => unreachable,
                        }
                    }
                }
            }
        } else {
            for (importer.export_bindings) |eb| {
                if (eb.kind == .re_export_star) continue;
                const eb_rec = eb.import_record_index orelse continue;
                if (eb_rec != rec_i) continue;
                if (!std.mem.eql(u8, eb.exported_name, requested_name)) continue;
                switch (eb.kind) {
                    .re_export => {
                        changed = (try markNamed(self.allocator, target, eb.local_name)) or changed;
                    },
                    .re_export_namespace => {
                        return markAll(self.allocator, target) or changed;
                    },
                    .local, .re_export_star => {},
                }
            }
        }

        // Star match: `export * from "./X"` 는 어느 source 가 이 이름을 제공하는지 정적으로
        // 알 수 없다 — name 이 non-star 로 직접 export 가 없으면 dep 전체 요청 (#3136).
        if (has_star_for_rec and !nameHasDirectNonStarExport(importer, requested_name)) {
            return markAll(self.allocator, target) or changed;
        }
    }
    return changed;
}

/// `requestDependencyExports` 의 static_import 경로가 record 마다 `import_bindings` 전체를
/// 선형 스캔하던 것을 제거하기 위한 per-importer CSR 인덱스(record_index → binding 인덱스)를
/// 보장한다. importer 가 바뀔 때만 1회 O(bindings) 재구축하고, `resolveModuleImports` 가 한
/// 모듈의 record 를 연속 처리하므로 전체적으로 O(total bindings) (과거 O(records×bindings)).
/// 각 레코드 안에서는 원래 바인딩 순서를 유지한다.
fn ensureBindingsByRecord(self: anytype, importer_idx: usize, importer: *const Module) !void {
    if (self.rdx_cache_owner) |owner| {
        if (owner == importer_idx) return;
    }
    const num_records = importer.import_records.len;
    // Reserve both arrays before invalidating the previous importer's index.
    try self.rdx_offsets.ensureTotalCapacity(self.allocator, num_records + 1);
    try self.rdx_order.ensureTotalCapacity(self.allocator, importer.import_bindings.len);
    self.rdx_offsets.items.len = num_records + 1;
    const offsets = self.rdx_offsets.items;
    @memset(offsets, 0);
    for (importer.import_bindings) |ib| {
        if (ib.import_record_index < num_records) offsets[ib.import_record_index] += 1;
    }
    // Start with exclusive ends. Scatter backwards to preserve source
    // order and turn those ends into starts without a cursor allocation.
    for (1..num_records + 1) |k| offsets[k] += offsets[k - 1];
    self.rdx_order.items.len = offsets[num_records];
    var i = importer.import_bindings.len;
    while (i != 0) {
        i -= 1;
        const rec = importer.import_bindings[i].import_record_index;
        if (rec >= num_records) continue;
        offsets[rec] -= 1;
        self.rdx_order.items[offsets[rec]] = @intCast(i);
    }
    self.rdx_cache_owner = importer_idx;
}

pub fn requestDependencyExports(
    self: anytype,
    importer_idx: usize,
    rec_i: usize,
    record: ImportRecord,
    dep_idx: ModuleIndex,
) !bool {
    const importer = self.modules.at(importer_idx);
    switch (record.kind) {
        .static_import => {
            var s = profile.begin(.graph_discover_incr_req_static_import);
            defer s.end();
            if (rec_i >= importer.import_records.len) return requestAll(self, dep_idx);
            // Only large binding lists benefit from indexing.
            const order: ?[]const u32 = if (importer.import_bindings.len <= 8 or importer.import_records.len == 1)
                null
            else blk: {
                try ensureBindingsByRecord(self, importer_idx, importer);
                const offsets = self.rdx_offsets.items;
                break :blk self.rdx_order.items[offsets[rec_i]..offsets[rec_i + 1]];
            };
            if (dep_idx.isNone()) return false;
            const len = if (order) |rows| rows.len else importer.import_bindings.len;
            var found = false;
            var changed = false;
            const req = try requestSlot(self, dep_idx);
            if (req.* == .all) return false;
            for (0..len) |pos| {
                const row = if (order) |rows| rows[pos] else pos;
                const ib = &importer.import_bindings[row];
                if (ib.import_record_index != rec_i) continue;
                found = true;
                switch (ib.kind) {
                    .namespace => return markAll(self.allocator, req) or changed,
                    .default, .named => changed = try markNamed(self.allocator, req, ib.imported_name) or changed,
                }
            }
            if (!found) return markAll(self.allocator, req);
            return changed;
        },
        .re_export => {
            var s = profile.begin(.graph_discover_incr_req_re_export);
            defer s.end();
            return requestedExportsForReExportRecord(self, importer, rec_i, dep_idx);
        },
        .side_effect, .css_import, .require, .dynamic_import, .worker, .require_context => {
            var s = profile.begin(.graph_discover_incr_req_simple);
            defer s.end();
            return requestAll(self, dep_idx);
        },
        // CSS url() 이 가리키는 asset 은 JS 그래프 밖에 있다 — 요청할 export 가
        // 없다. requestAll 을 부르면 asset 모듈이 "전 export 필요" 로 표시돼
        // JS 번들 쪽으로 딸려 들어갈 여지를 만든다 (#4466).
        .css_url, .asset_url => return false,
    }
}

fn hasStarForRecord(m: *const Module, rec_i: usize) bool {
    // Only non-star exports enter the index. A full index proves there
    // cannot be a star, avoiding a scan of the barrel for every import.
    if (m.export_index_by_name) |map| {
        if (map.count() == m.export_bindings.len) return false;
    }
    for (m.export_bindings) |eb| {
        if (eb.kind == .re_export_star and (eb.import_record_index orelse continue) == rec_i) return true;
    }
    return false;
}

pub fn reExportRecordMatchesRequest(m: *const Module, rec_i: usize, req: *const RequestedExports) bool {
    if (req.* == .all) return true;
    if (req.names().len == 0) return false;
    // PR-Y2: requestedExportsForReExportRecord 와 동일 패턴 — index lookup O(1) + star check.
    const has_star_for_rec = hasStarForRecord(m, rec_i);

    for (req.names()) |requested_name| {
        if (m.export_index_by_name) |map| {
            if (map.get(requested_name)) |eb_idx| {
                const eb = m.export_bindings[eb_idx];
                if (eb.import_record_index) |eb_rec| {
                    if (eb_rec == rec_i) {
                        switch (eb.kind) {
                            .re_export, .re_export_namespace => return true,
                            .local => {},
                            .re_export_star => unreachable,
                        }
                    }
                }
            }
        } else {
            for (m.export_bindings) |eb| {
                if (eb.kind == .re_export_star) continue;
                const eb_rec = eb.import_record_index orelse continue;
                if (eb_rec != rec_i) continue;
                if (!std.mem.eql(u8, eb.exported_name, requested_name)) continue;
                switch (eb.kind) {
                    .re_export, .re_export_namespace => return true,
                    .local, .re_export_star => {},
                }
            }
        }
        if (has_star_for_rec and !nameHasDirectNonStarExport(m, requested_name)) return true;
    }
    return false;
}

// ── tests ─────────────────────────────────────────────────────

const binding_scanner = @import("../symbol/binding_scanner.zig");
const ExportBinding = binding_scanner.ExportBinding;
const ImportBinding = binding_scanner.ImportBinding;
const Span = @import("../../../lexer/token.zig").Span;

/// `ensureBindingsByRecord` 단위 테스트용 최소 stub — 실제 ModuleGraph 없이
/// CSR 인덱스 필드(+allocator)만 노출. ensureBindingsByRecord 는 self 에서 이 4개와
/// importer 인자만 읽으므로 full graph 불필요.
const RdxStub = struct {
    allocator: std.mem.Allocator,
    rdx_cache_owner: ?usize = null,
    rdx_offsets: std.ArrayListUnmanaged(u32) = .empty,
    rdx_order: std.ArrayListUnmanaged(u32) = .empty,
};

test "ensureBindingsByRecord: record 별 그룹화 + 원래 순서 보존 + 캐시 hit" {
    const testing = std.testing;
    var module = Module.init(@fromBackingInt(@intCast(0)), "idx.ts");
    defer module.deinit(testing.allocator);

    // 4 records — Module.deinit 가 record.kind(.require_context) 만 보므로 zeroes(=.static_import) 안전.
    var recs: [4]ImportRecord = undefined;
    for (&recs) |*r| r.* = std.mem.zeroes(ImportRecord);
    module.import_records = &recs;

    // 6 bindings, record 분포: rec0=1(bi3) · rec1=2(bi0,bi2) · rec2=0 · rec3=3(bi1,bi4,bi5).
    // import_record_index 가 뒤섞여 있어 counting-sort scatter 의 순서 보존을 검증.
    const recmap = [_]u32{ 1, 3, 1, 0, 3, 3 };
    const ibs = try testing.allocator.alloc(ImportBinding, recmap.len);
    defer testing.allocator.free(ibs);
    for (ibs, 0..) |*ib, i| {
        ib.* = .{ .kind = .named, .local_name = "x", .imported_name = "x", .local_span = Span.EMPTY, .import_record_index = recmap[i] };
    }
    module.import_bindings = ibs;

    var stub = RdxStub{ .allocator = testing.allocator };
    defer stub.rdx_offsets.deinit(testing.allocator);
    defer stub.rdx_order.deinit(testing.allocator);

    try ensureBindingsByRecord(&stub, 0, &module);

    try testing.expectEqual(@as(?usize, 0), stub.rdx_cache_owner);
    const off = stub.rdx_offsets.items;
    try testing.expectEqual(@as(usize, 5), off.len); // num_records+1
    try testing.expectEqual(@as(u32, 1), off[1] - off[0]); // rec0
    try testing.expectEqual(@as(u32, 2), off[2] - off[1]); // rec1
    try testing.expectEqual(@as(u32, 0), off[3] - off[2]); // rec2 (binding 없음)
    try testing.expectEqual(@as(u32, 3), off[4] - off[3]); // rec3

    const ord = stub.rdx_order.items;
    try testing.expectEqual(@as(u32, 3), ord[off[0]]); // rec0 → bi3
    try testing.expectEqual(@as(u32, 0), ord[off[1]]); // rec1 → bi0 (작은 인덱스 먼저)
    try testing.expectEqual(@as(u32, 2), ord[off[1] + 1]); // rec1 → bi2
    try testing.expectEqual(@as(u32, 1), ord[off[3]]); // rec3 → bi1
    try testing.expectEqual(@as(u32, 4), ord[off[3] + 1]); // rec3 → bi4
    try testing.expectEqual(@as(u32, 5), ord[off[3] + 2]); // rec3 → bi5

    // 같은 importer 재호출 = 재구축 skip(cache hit): 센티넬이 보존되면 clear 안 된 것.
    try stub.rdx_order.append(testing.allocator, 999);
    try ensureBindingsByRecord(&stub, 0, &module);
    try testing.expectEqual(@as(u32, 999), stub.rdx_order.items[stub.rdx_order.items.len - 1]);

    // importer 변경 = 재구축: owner 갱신 + 센티넬 사라짐.
    try ensureBindingsByRecord(&stub, 1, &module);
    try testing.expectEqual(@as(?usize, 1), stub.rdx_cache_owner);
    try testing.expectEqual(@as(usize, recmap.len), stub.rdx_order.items.len); // 999 제거됨
}

test "populateExportIndexByName scans small local exports without allocating and clears an old index" {
    const testing = std.testing;
    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    const allocator = counting.allocator();
    var module = Module.init(.fromUsize(0), "leaf.ts");
    defer module.deinit(allocator);
    const names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };
    var bindings: [names.len]ExportBinding = undefined;
    for (&bindings, names) |*binding, name| {
        binding.* = .{ .exported_name = name, .local_name = name, .local_span = Span.EMPTY, .kind = .local };
    }
    for (1..bindings.len) |n| {
        module.export_bindings = bindings[0..n];
        try populateExportIndexByName(&module, allocator);
        try testing.expect(module.export_index_by_name == null);
        try testing.expect(module.findExportBinding(names[n - 1]) == &bindings[n - 1]);
        try testing.expect(nameHasDirectNonStarExport(&module, names[n - 1]));
        try testing.expect(!nameHasDirectNonStarExport(&module, names[n]));
    }
    try testing.expectEqual(0, counting.allocations);

    module.export_bindings = &bindings;
    try populateExportIndexByName(&module, allocator);
    try testing.expectEqual(7, module.export_index_by_name.?.get("h").?);
    module.export_bindings = bindings[0..1];
    try populateExportIndexByName(&module, allocator);
    try testing.expect(module.export_index_by_name == null);
    try testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
    try testing.expect(module.findExportBinding("h") == null);
}

test "populateExportIndexByName: 빈 export_bindings 면 null" {
    const testing = std.testing;
    var module = Module.init(@fromBackingInt(@intCast(0)), "empty.ts");
    defer module.deinit(testing.allocator);

    try populateExportIndexByName(&module, testing.allocator);
    try testing.expect(module.export_index_by_name == null);
}

test "populateExportIndexByName: re_export_star 는 제외, 나머지는 idx 등록" {
    const testing = std.testing;
    var module = Module.init(@fromBackingInt(@intCast(0)), "mix.ts");
    defer module.deinit(testing.allocator);

    const ebs = try testing.allocator.alloc(ExportBinding, 3);
    defer testing.allocator.free(ebs);
    ebs[0] = .{ .exported_name = "a", .local_name = "a", .local_span = Span.EMPTY, .kind = .local };
    ebs[1] = .{ .exported_name = "", .local_name = "", .local_span = Span.EMPTY, .kind = .re_export_star };
    ebs[2] = .{ .exported_name = "b", .local_name = "b_local", .local_span = Span.EMPTY, .kind = .local };
    module.export_bindings = ebs;

    try populateExportIndexByName(&module, testing.allocator);
    const map = &module.export_index_by_name.?;
    try testing.expectEqual(@as(u32, 2), map.count());
    try testing.expectEqual(@as(u32, 0), map.get("a").?);
    try testing.expectEqual(@as(u32, 2), map.get("b").?);
    try testing.expect(map.get("") == null); // re_export_star 의 빈 이름은 등록 안 됨
}

test "populateExportIndexByName: resync 시 stale idx 회피 (재build, 누수 없음)" {
    const testing = std.testing;
    var module = Module.init(@fromBackingInt(@intCast(0)), "resync.ts");
    defer module.deinit(testing.allocator);

    // build 1
    var ebs1 = try testing.allocator.alloc(ExportBinding, 2);
    defer testing.allocator.free(ebs1);
    ebs1[0] = .{ .exported_name = "x", .local_name = "x", .local_span = Span.EMPTY, .kind = .re_export, .import_record_index = 0 };
    ebs1[1] = .{ .exported_name = "y", .local_name = "y", .local_span = Span.EMPTY, .kind = .local };
    module.export_bindings = ebs1;
    try populateExportIndexByName(&module, testing.allocator);
    try testing.expectEqual(@as(u32, 0), module.export_index_by_name.?.get("x").?);
    try testing.expectEqual(@as(u32, 1), module.export_index_by_name.?.get("y").?);

    // resync: export_bindings 가 재생성돼 idx 가 바뀌었다고 가정 (x, y 의 순서 swap)
    const ebs2 = try testing.allocator.alloc(ExportBinding, 2);
    defer testing.allocator.free(ebs2);
    ebs2[0] = .{ .exported_name = "y", .local_name = "y", .local_span = Span.EMPTY, .kind = .local };
    ebs2[1] = .{ .exported_name = "x", .local_name = "x", .local_span = Span.EMPTY, .kind = .re_export, .import_record_index = 0 };
    module.export_bindings = ebs2;
    try populateExportIndexByName(&module, testing.allocator);
    // 재build 되어 새 idx 가 반영되어야 함 (stale 0/1 가 아닌 1/0).
    try testing.expectEqual(@as(u32, 1), module.export_index_by_name.?.get("x").?);
    try testing.expectEqual(@as(u32, 0), module.export_index_by_name.?.get("y").?);
}

test "requested exports keep a single borrowed name through moves and failed promotion" {
    const testing = std.testing;
    const Stub = struct {
        allocator: std.mem.Allocator,
        requested_exports: @import("state.zig").ExportRequests = .{},
    };
    var stub: Stub = .{ .allocator = testing.allocator };
    defer stub.requested_exports.deinit(testing.allocator);
    const idx = ModuleIndex.fromUsize(0);
    try stub.requested_exports.ensureLength(testing.allocator, 3);
    var fail = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    stub.allocator = fail.allocator();
    try testing.expect(try requestNamed(&stub, idx, "first"));
    try testing.expect(!try requestNamed(&stub, idx, "first"));
    try testing.expectError(error.OutOfMemory, requestNamed(&stub, idx, "second"));
    stub.allocator = testing.allocator;
    // Force a move of the table after storing the inline name.
    try stub.requested_exports.ensureLength(testing.allocator, 1024);
    const one = stub.requested_exports.getPtr(0).?;
    try testing.expect(one.* == .one);
    try testing.expectEqualStrings("first", one.names()[0]);
    try testing.expect(try requestNamed(&stub, idx, "second"));
    try testing.expect(!try requestNamed(&stub, idx, "first"));
    try testing.expect(try requestNamed(&stub, idx, "third"));
    const many = stub.requested_exports.getPtr(0).?.names();
    try testing.expectEqual(@as(usize, 3), many.len);
    for (many, [_][]const u8{ "first", "second", "third" }) |actual, expected| try testing.expectEqualStrings(expected, actual);
    try testing.expect(try requestAll(&stub, idx));
    try testing.expect(!try requestNamed(&stub, idx, "another"));
    try testing.expect(!try requestAll(&stub, idx));
    try testing.expect(stub.requested_exports.get(0).? == .all);
}

test "request index handles empty records and invalid binding positions without a cursor allocation" {
    const a = std.testing.allocator;
    var m = Module.init(.fromUsize(0), "app.js");
    defer m.deinit(a);
    var records: [5]ImportRecord = @splat(std.mem.zeroes(ImportRecord));
    m.import_records = &records;
    var bindings: [10]ImportBinding = undefined;
    for (&bindings, [_]u32{ 3, 1, 3, 4, 1, 9, 4, 4, 3, 99 }) |*b, index| {
        b.* = .{ .kind = .named, .local_name = "value", .imported_name = "value", .local_span = Span.EMPTY, .import_record_index = index };
    }
    m.import_bindings = &bindings;
    var stub = RdxStub{ .allocator = a };
    defer stub.rdx_offsets.deinit(a);
    defer stub.rdx_order.deinit(a);
    try ensureBindingsByRecord(&stub, 0, &m);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    stub.allocator = failing.allocator();
    try ensureBindingsByRecord(&stub, 1, &m);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 2, 2, 5, 8 }, stub.rdx_offsets.items);
    try std.testing.expectEqualSlices(u32, &.{ 1, 4, 0, 2, 8, 3, 6, 7 }, stub.rdx_order.items);
    m.import_records = &.{};
    try ensureBindingsByRecord(&stub, 2, &m);
    try std.testing.expectEqualSlices(u32, &.{0}, stub.rdx_offsets.items);
    try std.testing.expectEqual(0, stub.rdx_order.items.len);
}

test "request index checks wildcard exports with and without a populated name index" {
    const a = std.testing.allocator;
    var m = Module.init(.fromUsize(0), "barrel.js");
    defer m.deinit(a);
    var exports = [_]ExportBinding{
        .{ .local_name = "x", .exported_name = "x", .local_span = Span.EMPTY, .kind = .re_export, .import_record_index = 0 },
        .{ .local_name = "", .exported_name = "", .local_span = Span.EMPTY, .kind = .re_export_star, .import_record_index = 1 },
    };
    m.export_bindings = &exports;
    const direct = RequestedExports{ .one = "x" };
    const missing = RequestedExports{ .one = "y" };
    for (0..2) |i| {
        if (i == 1) try populateExportIndexByName(&m, a);
        try std.testing.expect(reExportRecordMatchesRequest(&m, 0, &direct));
        try std.testing.expect(!reExportRecordMatchesRequest(&m, 1, &direct));
        try std.testing.expect(reExportRecordMatchesRequest(&m, 1, &missing));
        try std.testing.expect(!reExportRecordMatchesRequest(&m, 0, &missing));
    }
    m.export_bindings = exports[0..1];
    try populateExportIndexByName(&m, a);
    try std.testing.expect(!reExportRecordMatchesRequest(&m, 0, &missing));
}

test "forwarded requests preserve empty, named and namespace demand across row growth" {
    const a = std.testing.allocator;
    var graph = struct {
        allocator: std.mem.Allocator,
        requested_exports: @import("state.zig").ExportRequests = .{},
    }{ .allocator = a };
    defer graph.requested_exports.deinit(a);
    var m = Module.init(.fromUsize(0), "index.js");
    defer m.deinit(a);
    var bindings = [_]ExportBinding{
        .{ .kind = .re_export_namespace, .exported_name = "syntax", .local_name = "*", .local_span = Span.EMPTY, .import_record_index = 0 },
        .{ .kind = .re_export, .exported_name = "read", .local_name = "parse", .local_span = Span.EMPTY, .import_record_index = 1 },
    };
    m.export_bindings = &bindings;
    const dep = ModuleIndex.fromUsize(512);
    try std.testing.expect(try requestNamed(&graph, m.index, "other"));
    try std.testing.expect(!try requestedExportsForReExportRecord(&graph, &m, 0, dep));
    try std.testing.expect(graph.requested_exports.get(dep.toU32()).? == .empty);
    try std.testing.expect(try requestNamed(&graph, m.index, "read"));
    try std.testing.expect(try requestedExportsForReExportRecord(&graph, &m, 1, dep));
    try std.testing.expect(!try requestedExportsForReExportRecord(&graph, &m, 0, dep));
    try std.testing.expectEqualStrings("parse", graph.requested_exports.get(dep.toU32()).?.one);
    try std.testing.expect(try requestNamed(&graph, m.index, "syntax"));
    try std.testing.expect(try requestedExportsForReExportRecord(&graph, &m, 0, dep));
    try std.testing.expect(!try requestedExportsForReExportRecord(&graph, &m, 1, dep));
    try std.testing.expect(graph.requested_exports.get(dep.toU32()).? == .all);
}

test "a self re-export can grow its own request list without snapshot allocations" {
    const a = std.testing.allocator;
    var graph = struct {
        allocator: std.mem.Allocator,
        requested_exports: @import("state.zig").ExportRequests = .{},
    }{ .allocator = a };
    defer graph.requested_exports.deinit(a);
    var m = Module.init(.fromUsize(0), "self.js");
    defer m.deinit(a);
    var bindings: [40]ExportBinding = undefined;
    var names: [bindings.len][2]u8 = undefined;
    var aliases: [bindings.len][2]u8 = undefined;
    for (&bindings, &names, &aliases, 0..) |*binding, *name, *alias, i| {
        name.* = .{ 'v', @intCast(i + 48) };
        alias.* = .{ 'w', @intCast(i + 48) };
        binding.* = .{ .kind = .re_export, .exported_name = name, .local_name = alias, .local_span = Span.EMPTY, .import_record_index = 0 };
        try std.testing.expect(try requestNamed(&graph, m.index, name));
    }
    m.export_bindings = &bindings;
    try populateExportIndexByName(&m, a);
    try std.testing.expect(try requestedExportsForReExportRecord(&graph, &m, 0, m.index));
    const all = graph.requested_exports.getPtr(0).?.names();
    try std.testing.expectEqual(80, all.len);
    for (all[names.len..], &aliases) |actual, *expected| try std.testing.expectEqualStrings(expected, actual);

    var fail = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    graph.allocator = fail.allocator();
    try std.testing.expect(!try requestedExportsForReExportRecord(&graph, &m, 0, m.index));
}
