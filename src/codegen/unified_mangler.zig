//! Unified Mangler.
//!
//! `mangleAll()` 한 번의 호출로 한 출력의 모든 이름을 정한다. 먼저 파일들의 최상위 변수가 쓰이는 횟수
//! 순서로 이름을 받는다. 한 출력에서 모두 같은 스코프에 있으므로 서로 달라야 한다. 다음으로 각 파일의 함수
//! 안 변수가 이름을 받는다(`scope_names.zig`). 함수가 쓰는 최상위 변수의 이름만 피하면 된다.
//!
//! `linker.computeMangling` → `runUnifiedMangle` 이 부르고, 결과는 linker 가 `rename_table` 과
//! `unified_result` 에 둔다.

const std = @import("std");
const builtin = @import("builtin");
const mangler = @import("mangler.zig");
const scope_names = @import("scope_names.zig");
const runtime = @import("../bundler/ports/runtime.zig");
const Scope = @import("../semantic/scope.zig").Scope;
const Symbol = @import("../semantic/symbol.zig").Symbol;
const Reference = @import("../semantic/symbol.zig").Reference;

pub const ModuleSymKey = struct {
    module_index: u32,
    symbol_id: u32,
};

/// A variable of another file whose name this file uses.
pub const ImportRef = struct {
    source_module_index: u32,
    source_symbol_id: u32,
    /// The import that stands for it in this file. Null when the bundler writes the name itself,
    /// in any function of the file.
    local_symbol: ?u32 = null,
};

/// Phase B 가 per-module 로 호출하는 mangler 입력. `mangler.MangleInput`
/// 과 동일한 semantic payload 에 더해, module scope 안의 symbol set 을 함께
/// 넘긴다 (Phase A 에서 이미 처리된 top-level 심볼을 skip 하기 위함).
pub const ModuleMangleInput = struct {
    scopes: []const Scope,
    symbols: []const Symbol,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    references: []const Reference,
    source: []const u8,
    /// scope_maps[0] 의 모든 symbol_id 를 담은 BitSet. `mangle` 이 skip_symbols
    /// 로 그대로 사용한다.
    module_scope_symbols: std.DynamicBitSet,
    /// 이 모듈이 import 한 cross-module symbol 의 source 위치.
    cross_module_imports: []const ImportRef = &.{},
    /// All symbols are named at module scope. Only used when the caller
    /// does not need per-file diagnostics from local name assignment.
    skip_local_names: bool = false,
    class_names: []const scope_names.ClassName = &.{},
    /// See `scope_names.Input`.
    references_are_final: bool = true,
    block_scopes: bool = true,
    /// wrapper (CJS `__commonJS` / ESM `__esm`) 로 감싸져 *function scope* 격리된
    /// 모듈인지. true 면 internal binding 이 다른 모듈과 이름 겹쳐도 안전 (per-module
    /// pool 후보). false (bare scope-hoist) 는 top-level 이 한 scope 라 globally
    /// unique 필수. J-step3a (RFC #3288) 측정용.
    wrapper_isolated: bool = false,
    /// Keep mangled component bindings uppercase when JSX syntax is preserved.
    preserve_jsx_components: bool = false,

    fn localNameCount(self: *const ModuleMangleInput) usize {
        return if (self.skip_local_names or self.scopes.len == 0) 0 else self.symbols.len;
    }
};

/// Phase A 의 mangling 후보. 호출부가 빈도/필터링을 수행해 넘긴다
/// (범주: exported/imported/default/arguments/import binding 제외).
pub const TopLevelCandidate = struct {
    module_index: u32,
    symbol_id: u32,
    name: []const u8,
    ref_count: u32,
    /// False when nothing needs the statement of this name. The statement can still be in the
    /// output, because some files are written as a whole. So it gets a name, after all others.
    needed: bool = true,
    /// A preserved bare JSX component tag must not start with a lowercase letter.
    requires_uppercase_first_char: bool = false,
    /// The bundler writes the name itself, in any function of the file. The references of the
    /// file do not show that, so nothing in it may have the same name.
    written_anywhere: bool = true,
    /// `unused_exports.zig` looks for the name in the finished text to see whether anything uses it.
    /// A variable of the same name in some function would count as a use.
    found_by_text: bool = false,
    /// `candidateLessThan` 의 tie-break — module_index 는 renumber 결정적이지만
    /// path 는 입력 의존이라 더 강한 invariant. caller 가 반드시 채워야 함.
    module_path: []const u8,
};

// Sort indices into the borrowed input. Once ranked, each row also links to the
// next top-level name needed by this file's local naming pass.
const RankedCandidate = struct {
    index: u32,
    next: u32 = scope_names.NONE,
    length: u8 = 0,
};

const FileNames = struct {
    first: u32 = scope_names.NONE,
    last: u32 = scope_names.NONE,

    fn append(self: *FileNames, sorted: []RankedCandidate, position: u32) void {
        if (self.last == scope_names.NONE) self.first = position else sorted[self.last].next = position;
        self.last = position;
    }
};

/// Phase A 빈도순 정렬 비교자. ref_count 내림차순, 동률은 name → module_path →
/// symbol_id. name 은 computeRenames 이후 bundle-wide 유일하므로 보통 동률 없고,
/// 합성 default 등 잔존 동률은 path 로 안정화.
fn candidateLessThan(candidates: []const TopLevelCandidate, lhs: RankedCandidate, rhs: RankedCandidate) bool {
    const a = candidates[lhs.index];
    const b = candidates[rhs.index];
    if (a.needed != b.needed) return a.needed;
    if (a.ref_count != b.ref_count) return a.ref_count > b.ref_count;
    const name_order = std.mem.order(u8, a.name, b.name);
    if (name_order != .eq) return name_order == .lt;
    const path_order = std.mem.order(u8, a.module_path, b.module_path);
    if (path_order != .eq) return path_order == .lt;
    return a.symbol_id < b.symbol_id;
}

/// What `candidateLessThan` compares first. Most names are used a few times, so the start of the name
/// decides nearly always, and the many comparisons need no look at the candidates.
const SortRow = struct {
    uses: u64,
    start: u64,
    index: u32,

    fn init(candidate: TopLevelCandidate, index: u32) SortRow {
        var start: [8]u8 = @splat(0);
        const len = @min(start.len, candidate.name.len);
        @memcpy(start[0..len], candidate.name[0..len]);
        return .{
            .uses = (@as(u64, @intFromBool(!candidate.needed)) << 32) | (std.math.maxInt(u32) - candidate.ref_count),
            .start = std.mem.readInt(u64, &start, .big),
            .index = index,
        };
    }

    fn lessThan(candidates: []const TopLevelCandidate, a: SortRow, b: SortRow) bool {
        if (a.uses != b.uses) return a.uses < b.uses;
        if (a.start != b.start) return a.start < b.start;
        return candidateLessThan(candidates, .{ .index = a.index }, .{ .index = b.index });
    }
};

pub const UnifiedMangleInput = struct {
    trace: runtime.Trace = .{},
    modules: []const ModuleMangleInput,
    /// The number in the graph of each file in `modules`, ascending. Empty: `modules` are all files
    /// of the graph. An output of many holds few of them.
    files: []const u32 = &.{},
    top_level_candidates: []const TopLevelCandidate,
    /// 런타임 헬퍼 이름 등 외부 예약어. Phase A 초기 reserved set 에 포함.
    global_reserved: []const []const u8 = &.{},
};

pub const UnifiedMangleResult = struct {
    /// Each renamed binding borrows one base54 spelling from this output.
    name_storage: [][8]u8 = &.{},
    renames: std.AutoHashMapUnmanaged(ModuleSymKey, []const u8) = .empty,
    /// See `UnifiedMangleInput`. Owned.
    files: []const u32 = &.{},
    /// Per-file slices borrow their name numbers from this single allocation.
    nested_storage: []u32 = &.{},
    nested: []const []const u32 = &.{},
    table: scope_names.Table,
    allocator: std.mem.Allocator,
    phase_a: mangler.ManglerStats = .{},
    phase_b_modules: []mangler.ManglerStats = &.{},

    pub fn deinit(self: *UnifiedMangleResult) void {
        self.renames.deinit(self.allocator);
        self.allocator.free(self.name_storage);
        self.allocator.free(self.nested_storage);
        self.allocator.free(self.nested);
        self.allocator.free(self.files);
        self.table.deinit();
        self.allocator.free(self.phase_b_modules);
    }

    /// Where `nested` has the file with this number in the graph. Null: the output does not hold it.
    pub fn placeOf(self: *const UnifiedMangleResult, module: u32) ?usize {
        const place = placeIn(self.files, module) orelse return null;
        return if (place < self.nested.len) place else null;
    }

    /// The new name of a symbol inside of the functions of the file at `place`.
    pub fn nestedName(self: *const UnifiedMangleResult, place: usize, symbol: usize) ?[]const u8 {
        if (symbol >= self.nested[place].len) return null;
        const number = self.nested[place][symbol];
        return if (number == scope_names.NONE) null else self.table.texts.items[number];
    }
};

fn placeIn(files: []const u32, module: u32) ?usize {
    if (files.len == 0) return module;
    return std.sort.binarySearch(u32, files, module, struct {
        fn order(wanted: u32, file: u32) std.math.Order {
            return std.math.order(wanted, file);
        }
    }.order);
}

/// 단일 호출 mangler. Phase A (최상위, 빈도순 base54) + Phase B (모듈마다 함수 안)
/// 를 counter/reserved 공유 상태로 순차 실행.
pub fn mangleAll(
    allocator: std.mem.Allocator,
    input: UnifiedMangleInput,
) !UnifiedMangleResult {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    return mangleAllWithReserved(allocator, input, &names);
}

/// Takes the caller's temporary set, allocated with `allocator`, even on error.
/// Keys are borrowed for this call. Phase A may add names that Phase B must
/// avoid, so the set must be private to this output.
pub fn mangleAllWithReserved(
    allocator: std.mem.Allocator,
    input: UnifiedMangleInput,
    collected_names: *std.StringHashMapUnmanaged(void),
) !UnifiedMangleResult {
    var global_reserved_set = collected_names.move();
    defer global_reserved_set.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    // Global names constrain both passes. Only the top-level pass needs to
    // avoid the fixed names of unrelated functions in other files.
    try global_reserved_set.ensureUnusedCapacity(allocator, @intCast(input.global_reserved.len));
    for (input.global_reserved) |r| global_reserved_set.putAssumeCapacity(r, {});
    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    defer reserved.deinit(allocator);

    var native_masks: std.AutoHashMapUnmanaged(usize, std.DynamicBitSet) = .empty;
    defer {
        var masks = native_masks.valueIterator();
        while (masks.next()) |mask| mask.deinit();
        native_masks.deinit(allocator);
    }
    var local_name_count: usize = 0;
    for (input.modules, 0..) |module, index| {
        if (module.symbols.len == 0) continue;
        local_name_count = std.math.add(usize, local_name_count, module.localNameCount()) catch return error.OutOfMemory;
        // bindingMask validates every role, including malformed or lowered
        // ones. Only a file with a native pair needs its bits in later passes.
        _ = arena.reset(.retain_capacity);
        const mask = try @import("../semantic/native_name_affinity.zig").bindingMask(scratch, module.symbols);
        if (mask.count() != 0) {
            try native_masks.ensureUnusedCapacity(allocator, 1);
            native_masks.putAssumeCapacity(index, try mask.clone(allocator));
        }
        for (module.scope_maps, 0..) |map, scope| {
            const frozen = scope < module.scopes.len and module.scopes[scope].blocksMangling();
            var names = map.iterator();
            while (names.next()) |entry| {
                if (entry.value_ptr.* >= module.symbols.len) continue;
                if (frozen or mask.isSet(entry.value_ptr.*) or
                    (scope > 0 and mangler.keepsName(module.symbols[entry.value_ptr.*], entry.key_ptr.*, module.scopes)))
                {
                    if (!global_reserved_set.contains(entry.key_ptr.*)) try reserved.put(allocator, entry.key_ptr.*, {});
                }
            }
        }
    }

    // ================================================================
    // Phase A — cross-module frequency
    // ================================================================
    const count = std.math.cast(u32, input.top_level_candidates.len) orelse return error.OutOfMemory;
    const sorted = try allocator.alloc(RankedCandidate, count);
    defer allocator.free(sorted);
    var has_uppercase = false;
    {
        const rows = try allocator.alloc(SortRow, count);
        defer allocator.free(rows);
        for (rows, input.top_level_candidates, 0..) |*row, candidate, index| {
            row.* = .init(candidate, @intCast(index));
            has_uppercase = has_uppercase or candidate.requires_uppercase_first_char;
        }
        std.mem.sortUnstable(SortRow, rows, input.top_level_candidates, SortRow.lessThan);
        for (sorted, rows) |*ranked, row| ranked.* = .{ .index = row.index };
    }

    var renames: std.AutoHashMapUnmanaged(ModuleSymKey, []const u8) = .empty;
    errdefer renames.deinit(allocator);
    try renames.ensureTotalCapacity(allocator, count);
    const name_storage = try allocator.alloc([8]u8, count);
    errdefer allocator.free(name_storage);
    const per_file = try allocator.alloc(FileNames, input.modules.len);
    defer allocator.free(per_file);
    @memset(per_file, .{});

    // J-step2a (RFC #3288): cross-module ref 인 candidate 분류 — 진단 전용.
    // `cross_module_imports` source 집합. 여기 속하면 다른 모듈이 직접 참조 →
    // globally unique 필수. 속하지 않으면 module-internal (per-module pool 후보).
    // 본 step 은 *측정만* — mangle 로직 무변경 (회귀 0). per-module counter 실제
    // 적용은 후속 step (bare scope-hoist vs wrapper 격리 분류 정확성 선결 필요).
    // mangle_audit 비활성 시 set build + per-candidate lookup 전부 skip
    // (production hot path 낭비 회피).
    const audit_enabled = input.trace.enabled(.mangle_audit);
    var cross_module_ref_set: std.AutoHashMapUnmanaged(ModuleSymKey, void) = .empty;
    defer cross_module_ref_set.deinit(allocator);
    if (audit_enabled) {
        for (input.modules) |m| {
            for (m.cross_module_imports) |ref| {
                try cross_module_ref_set.put(allocator, .{
                    .module_index = ref.source_module_index,
                    .symbol_id = ref.source_symbol_id,
                }, {});
            }
        }
    }

    // Names that happen to be the short name that was next.
    var kept_names: std.AutoHashMapUnmanaged(ModuleSymKey, []const u8) = .empty;
    defer kept_names.deinit(allocator);
    var name_counter: u32 = 0;
    const initial_reserved: usize = @as(usize, global_reserved_set.count()) + reserved.count();
    var assigned: usize = 0;
    var phase_a_slot_name_length_sum: usize = 0;
    var phase_a_renamed: usize = 0;
    var phase_a_skips_1char: usize = 0;
    var phase_a_cross_module: usize = 0;
    var phase_a_internal: usize = 0;
    // J-step3a: internal candidate 중 *wrapper 격리 모듈* 소속 (per-module pool
    // 진짜 안전) vs *bare scope-hoist* (한 scope, globally unique 필수) 분리 측정.
    var phase_a_internal_wrapped: usize = 0;

    for (sorted, 0..) |*row, rank| {
        const cand = input.top_level_candidates[row.index];
        // 단위 테스트는 candidate 만 두고 modules 를 비울 수 있다 (Phase A 만 검증).
        const place = if (placeIn(input.files, cand.module_index)) |found| (if (found < input.modules.len) found else null) else null;
        if (place) |file| if (native_masks.get(file)) |mask| {
            if (cand.symbol_id < mask.capacity() and mask.isSet(cand.symbol_id)) continue;
        };
        if (audit_enabled) {
            if (cross_module_ref_set.contains(.{ .module_index = cand.module_index, .symbol_id = cand.symbol_id })) {
                phase_a_cross_module += 1;
            } else {
                phase_a_internal += 1;
                if (place) |file| if (input.modules[file].wrapper_isolated) {
                    phase_a_internal_wrapped += 1;
                };
            }
        }
        const additional = if (reserved.count() == 0) null else &reserved;
        const final_name = if (cand.requires_uppercase_first_char)
            mangler.nextNonReservedBase54NameUppercase(&name_counter, &name_storage[rank], &global_reserved_set, additional, &phase_a_skips_1char)
        else
            mangler.nextNonReservedBase54NameTwo(&name_counter, &name_storage[rank], &global_reserved_set, additional, &phase_a_skips_1char);
        phase_a_slot_name_length_sum += final_name.len;
        assigned += 1;
        row.length = @intCast(final_name.len);

        const key: ModuleSymKey = .{ .module_index = cand.module_index, .symbol_id = cand.symbol_id };
        if (!std.mem.eql(u8, cand.name, final_name)) {
            renames.putAssumeCapacity(key, final_name);
            phase_a_renamed += 1;
        } else try kept_names.put(allocator, key, final_name);
        // The counter never repeats. Uppercasing can turn two different
        // numbers into the same name, including a name kept by identity.
        if (cand.found_by_text) {
            try global_reserved_set.put(allocator, final_name, {});
        } else if (has_uppercase) {
            try reserved.put(allocator, final_name, {});
        }
        if (place) |file| {
            if (!input.modules[file].skip_local_names) per_file[file].append(sorted, @intCast(rank));
        }
    }

    const phase_a: mangler.ManglerStats = .{
        .slot_count = sorted.len,
        .slot_name_length_sum = phase_a_slot_name_length_sum,
        .name_counter_final = name_counter,
        .reserved_size = initial_reserved + assigned,
        .renamed_symbol_count = phase_a_renamed,
        .reserved_skips_1char = phase_a_skips_1char,
    };

    // ================================================================
    // Phase B — 모듈마다 함수 안의 이름
    // ================================================================
    const phase_b_stats = try allocator.alloc(mangler.ManglerStats, input.modules.len);
    errdefer allocator.free(phase_b_stats);

    var table: scope_names.Table = .{ .allocator = allocator, .reserved = &global_reserved_set };
    errdefer table.deinit();
    const nested = try allocator.alloc([]const u32, input.modules.len);
    errdefer allocator.free(nested);
    const nested_storage = try allocator.alloc(u32, local_name_count);
    errdefer allocator.free(nested_storage);
    var remaining = nested_storage;
    const files = try allocator.dupe(u32, input.files);
    errdefer allocator.free(files);
    for (input.modules, 0..) |m, i| {
        phase_b_stats[i] = .{};
        if (m.skip_local_names) std.debug.assert(m.module_scope_symbols.count() == m.symbols.len);
        const numbers = remaining[0..m.localNameCount()];
        remaining = remaining[numbers.len..];
        nested[i] = numbers;
        if (numbers.len == 0) continue;
        _ = arena.reset(.retain_capacity);
        // Only the current file needs these sets. Keep the original order:
        // top-level names by rank, then imports in source order.
        var file_reserved: std.StringHashMapUnmanaged(void) = .empty;
        var outer: std.ArrayListUnmanaged(scope_names.Outer) = .empty;
        var position = per_file[i].first;
        while (position != scope_names.NONE) : (position = sorted[position].next) {
            const row = sorted[position];
            const cand = input.top_level_candidates[row.index];
            const name = name_storage[position][0..row.length];
            if (cand.written_anywhere)
                try file_reserved.put(scratch, name, {})
            else
                try outer.append(scratch, .{ .symbol = cand.symbol_id, .name = name });
        }
        for (m.cross_module_imports) |ref| {
            const key: ModuleSymKey = .{ .module_index = ref.source_module_index, .symbol_id = ref.source_symbol_id };
            const name = renames.get(key) orelse kept_names.get(key) orelse continue;
            if (ref.local_symbol) |symbol|
                try outer.append(scratch, .{ .symbol = symbol, .name = name })
            else
                try file_reserved.put(scratch, name, {});
        }
        try scope_names.assignInto(scratch, &table, .{
            .scopes = m.scopes,
            .symbols = m.symbols,
            .scope_maps = m.scope_maps,
            .references = m.references,
            .skip = m.module_scope_symbols,
            .native = native_masks.get(i),
            .outer = outer.items,
            .class_names = m.class_names,
            .reserved = &file_reserved,
            .preserve_jsx_components = m.preserve_jsx_components,
            .references_are_final = m.references_are_final,
            .block_scopes = m.block_scopes,
        }, &phase_b_stats[i], numbers);
        for (numbers, m.symbols) |*number, symbol| {
            if (number.* == scope_names.NONE) continue;
            if (std.mem.eql(u8, symbol.preferredOutputName(m.source), table.texts.items[number.*])) number.* = scope_names.NONE else phase_b_stats[i].renamed_symbol_count += 1;
        }
    }
    std.debug.assert(remaining.len == 0);
    table.reserved = null;

    if (audit_enabled) {
        var sum_b_slots: usize = 0;
        var sum_unsure: usize = 0;
        var sum_b_skips_1char: usize = 0;
        var sum_b_counter: u32 = 0;
        for (phase_b_stats) |s| {
            sum_b_slots += s.slot_count;
            sum_unsure += s.unsure;
            sum_b_skips_1char += s.reserved_skips_1char;
            sum_b_counter += s.name_counter_final;
        }
        const phase_a_skips: usize = phase_a.name_counter_final - assigned;
        const sum_b_skips: usize = @as(usize, sum_b_counter) - sum_b_slots;
        input.trace.print(.mangle_audit, "PhaseA: slot={d} counter={d} skips={d} skips_1char={d} reserved_size={d} cross_module={d} internal={d} internal_wrapped={d}\n", .{
            phase_a.slot_count,
            phase_a.name_counter_final,
            phase_a_skips,
            phase_a.reserved_skips_1char,
            phase_a.reserved_size,
            phase_a_cross_module,
            phase_a_internal,
            phase_a_internal_wrapped,
        });
        input.trace.print(.mangle_audit, "PhaseB[total]: modules={d} slot_sum={d} counter_sum={d} skips_sum={d} skips_1char_sum={d} unsure_sum={d}\n", .{
            phase_b_stats.len,
            sum_b_slots,
            sum_b_counter,
            sum_b_skips,
            sum_b_skips_1char,
            sum_unsure,
        });
        // per-module breakdown — 1-char 잠식이 가장 큰 모듈 식별. reserved_size 가 큰 모듈은
        // cross-module imports 다수 (의존성 큰 hub) — scope-local mangle 의 fix 후보.
        for (phase_b_stats, 0..) |s, i| {
            if (s.reserved_skips_1char == 0) continue;
            const xmi: usize = if (i < input.modules.len) input.modules[i].cross_module_imports.len else 0;
            const scopes_len: usize = if (i < input.modules.len) input.modules[i].scopes.len else 0;
            input.trace.print(.mangle_audit, "  PhaseB[{d}]: slots={d} skips_1char={d} reserved={d} xmi={d} scopes={d}\n", .{
                i,
                s.slot_count,
                s.reserved_skips_1char,
                s.reserved_size,
                xmi,
                scopes_len,
            });
        }
    }

    return .{
        .name_storage = name_storage,
        .renames = renames,
        .files = files,
        .nested_storage = nested_storage,
        .nested = nested,
        .table = table,
        .allocator = allocator,
        .phase_a = phase_a,
        .phase_b_modules = phase_b_stats,
    };
}

// ============================================================
// Tests
// ============================================================

test "the first bytes of a name sort like the whole name" {
    const names = [_][]const u8{ "", "a", "a$1", "aa", "abcdefgh", "abcdefghi", "abcdefgi", "b", "\u{ac00}", "z" };
    const counts = [_]u32{ 0, 1, 2, std.math.maxInt(u32) };
    var candidates: [names.len * counts.len * 2]TopLevelCandidate = undefined;
    for (&candidates, 0..) |*candidate, i| candidate.* = .{
        .module_index = 0,
        .symbol_id = @intCast(i),
        .name = names[i % names.len],
        .ref_count = counts[i / names.len % counts.len],
        .needed = i < candidates.len / 2,
        .module_path = "a.js",
    };
    for (candidates, 0..) |a, i| for (candidates, 0..) |b, j| {
        const expected = candidateLessThan(&candidates, .{ .index = @intCast(i) }, .{ .index = @intCast(j) });
        try std.testing.expectEqual(expected, SortRow.lessThan(&candidates, .init(a, @intCast(i)), .init(b, @intCast(j))));
    };
}

test "mangleAll: empty input" {
    var result = try mangleAll(std.testing.allocator, .{
        .modules = &.{},
        .top_level_candidates = &.{},
    });
    defer result.deinit();

    try std.testing.expectEqual(@as(u32, 0), @as(u32, @intCast(result.renames.count())));
    try std.testing.expectEqual(@as(usize, 0), result.phase_a.slot_count);
    try std.testing.expectEqual(@as(usize, 0), result.phase_b_modules.len);
}

test "mangleAll: Phase A renames by frequency" {
    const candidates = [_]TopLevelCandidate{
        .{ .module_index = 0, .symbol_id = 0, .name = "rarelyUsed", .ref_count = 1, .module_path = "a.ts" },
        .{ .module_index = 0, .symbol_id = 1, .name = "hotPath", .ref_count = 100, .module_path = "a.ts" },
        .{ .module_index = 0, .symbol_id = 2, .name = "medium", .ref_count = 10, .module_path = "a.ts" },
    };

    var result = try mangleAll(std.testing.allocator, .{
        .modules = &.{},
        .top_level_candidates = &candidates,
    });
    defer result.deinit();

    try std.testing.expectEqual(@as(u32, 3), @as(u32, @intCast(result.renames.count())));
    // 빈도 1위(hotPath)가 가장 짧은 이름.
    const hot = result.renames.get(.{ .module_index = 0, .symbol_id = 1 }).?;
    const medium = result.renames.get(.{ .module_index = 0, .symbol_id = 2 }).?;
    const rare = result.renames.get(.{ .module_index = 0, .symbol_id = 0 }).?;
    try std.testing.expect(hot.len <= medium.len);
    try std.testing.expect(medium.len <= rare.len);
}

test "mangleAll: global_reserved blocks name assignment" {
    // Base54 첫 이름은 "e" (eternia/...) — 이를 reserved 로 막아 다음 이름이 오게.
    const candidates = [_]TopLevelCandidate{
        .{ .module_index = 0, .symbol_id = 0, .name = "longOriginal", .ref_count = 10, .module_path = "a.ts" },
    };

    var result = try mangleAll(std.testing.allocator, .{
        .modules = &.{},
        .top_level_candidates = &candidates,
        .global_reserved = &.{"e"},
    });
    defer result.deinit();

    const got = result.renames.get(.{ .module_index = 0, .symbol_id = 0 }).?;
    try std.testing.expect(!std.mem.eql(u8, got, "e"));
}

test "mangleAll: consumes the reserved set on success and allocation failure" {
    const Check = struct {
        fn run(a: std.mem.Allocator) !void {
            var names: std.StringHashMapUnmanaged(void) = .empty;
            defer names.deinit(a);
            try names.put(a, "e", {});
            var local: std.StringHashMapUnmanaged(usize) = .empty;
            defer local.deinit(a);
            try local.put(a, "parameter", 0);
            var skip = try std.DynamicBitSet.initEmpty(a, 1);
            defer skip.deinit();
            var result = mangleAllWithReserved(a, .{
                .global_reserved = &.{ "e", "t" },
                .top_level_candidates = &.{
                    .{ .module_index = 1, .symbol_id = 0, .name = "searched", .ref_count = 1, .module_path = "provider.js", .found_by_text = true },
                },
                .modules = &.{.{
                    .scopes = &.{
                        .{ .parent = .none, .kind = .module, .is_strict = true },
                        .{ .parent = @fromBackingInt(@as(u32, 0)), .kind = .function, .is_strict = true },
                    },
                    .symbols = &.{testSymbol("parameter", 1, .parameter)},
                    .scope_maps = &.{ .empty, local },
                    .module_scope_symbols = skip,
                    .references = &.{},
                    .source = "",
                }},
            }, &names) catch |err| {
                try std.testing.expectEqual(0, names.capacity());
                return err;
            };
            defer result.deinit();
            try std.testing.expectEqual(0, names.capacity());
            try std.testing.expect(result.table.reserved == null);
            try std.testing.expectEqual(3, result.phase_a.reserved_size);
            try std.testing.expectEqualStrings("n", result.renames.get(.{ .module_index = 1, .symbol_id = 0 }).?);
            // Text searches also keep that name out of unrelated functions.
            try std.testing.expectEqualStrings("r", result.nestedName(0, 0).?);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "mangleAll: an output with a few files of the graph finds them by their number" {
    var masks: [2]std.DynamicBitSet = undefined;
    for (&masks) |*mask| mask.* = try std.DynamicBitSet.initEmpty(std.testing.allocator, 0);
    defer for (&masks) |*mask| mask.deinit();
    const empty: ModuleMangleInput = .{ .scopes = &.{}, .symbols = &.{}, .scope_maps = &.{}, .references = &.{}, .source = "", .module_scope_symbols = masks[0] };
    var second = empty;
    second.module_scope_symbols = masks[1];
    var result = try mangleAll(std.testing.allocator, .{
        .modules = &.{ empty, second },
        .files = &.{ 3, 7 },
        .top_level_candidates = &.{.{ .module_index = 7, .symbol_id = 1, .name = "inTheSecond", .ref_count = 1, .module_path = "b.ts" }},
    });
    defer result.deinit();

    try std.testing.expectEqual(0, result.placeOf(3));
    try std.testing.expectEqual(1, result.placeOf(7));
    for ([_]u32{ 0, 1, 5, 8 }) |other| try std.testing.expectEqual(null, result.placeOf(other));
    try std.testing.expect(result.renames.contains(.{ .module_index = 7, .symbol_id = 1 }));

    var all = try mangleAll(std.testing.allocator, .{ .modules = &.{ empty, second }, .top_level_candidates = &.{} });
    defer all.deinit();
    try std.testing.expectEqual(1, all.placeOf(1));
    try std.testing.expectEqual(null, all.placeOf(2));
}

test "mangleAll: Phase B loop runs with empty module (counter carried through)" {
    // semantic 이 빈 모듈이어도 Phase B 루프가 실행되고, 각 모듈 stats 가
    // 할당되며, counter 가 Phase A 값부터 출발하는지 검증. 실제 mangler.mangle
    // 은 scope_count=0 에서 early-return 하므로 rename 없음 — 이 테스트의 목적은
    // "Phase B 경로가 컴파일/실행되고 result 구조가 올바른지" 다.
    const empty_scope_maps: []const std.StringHashMapUnmanaged(usize) = &.{};
    var bitset = try std.DynamicBitSet.initEmpty(std.testing.allocator, 0);
    defer bitset.deinit();

    const modules = [_]ModuleMangleInput{
        .{
            .scopes = &.{},
            .symbols = &.{},
            .scope_maps = empty_scope_maps,
            .references = &.{},
            .source = "",
            .module_scope_symbols = bitset,
        },
    };

    const candidates = [_]TopLevelCandidate{
        .{ .module_index = 0, .symbol_id = 0, .name = "alpha", .ref_count = 5, .module_path = "a.ts" },
    };

    var result = try mangleAll(std.testing.allocator, .{
        .modules = &modules,
        .top_level_candidates = &candidates,
    });
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.phase_b_modules.len);
    try std.testing.expectEqual(@as(u32, 1), @as(u32, @intCast(result.renames.count())));
    // Phase B 는 실제로 할당한 이름이 없으므로 slot_count 0.
    try std.testing.expectEqual(@as(usize, 0), result.phase_b_modules[0].slot_count);
}

test "mangleAll: deterministic — same input twice yields identical renames" {
    const candidates = [_]TopLevelCandidate{
        .{ .module_index = 0, .symbol_id = 0, .name = "alpha", .ref_count = 7, .module_path = "a.ts" },
        .{ .module_index = 1, .symbol_id = 0, .name = "beta", .ref_count = 12, .module_path = "b.ts" },
        .{ .module_index = 2, .symbol_id = 0, .name = "gamma", .ref_count = 3, .module_path = "c.ts" },
        .{ .module_index = 0, .symbol_id = 1, .name = "delta", .ref_count = 7, .module_path = "a.ts" },
    };

    var r1 = try mangleAll(std.testing.allocator, .{
        .modules = &.{},
        .top_level_candidates = &candidates,
    });
    defer r1.deinit();

    var r2 = try mangleAll(std.testing.allocator, .{
        .modules = &.{},
        .top_level_candidates = &candidates,
    });
    defer r2.deinit();

    try std.testing.expectEqual(r1.renames.count(), r2.renames.count());
    var it = r1.renames.iterator();
    while (it.next()) |kv| {
        const v2 = r2.renames.get(kv.key_ptr.*) orelse {
            std.debug.print("missing key in r2: ({d},{d})\n", .{ kv.key_ptr.module_index, kv.key_ptr.symbol_id });
            return error.MissingKey;
        };
        try std.testing.expectEqualStrings(kv.value_ptr.*, v2);
    }
}

test "mangleAll: candidate tie-break uses path, not module_index" {
    // 같은 path 의 candidate 는 module_index 와 무관하게 동일 rename 받아야 함.
    // c1 vs c2 의 module_index 만 다름 (path 동일) → 결과 byte-identical 이면
    // path 우선 invariant 보장. module_index tie-break 였다면 rename 발산.
    const c1 = [_]TopLevelCandidate{
        .{ .module_index = 0, .symbol_id = 0, .name = "shared", .ref_count = 5, .module_path = "a.ts" },
        .{ .module_index = 1, .symbol_id = 0, .name = "shared", .ref_count = 5, .module_path = "z.ts" },
    };
    const c2 = [_]TopLevelCandidate{
        .{ .module_index = 100, .symbol_id = 0, .name = "shared", .ref_count = 5, .module_path = "a.ts" },
        .{ .module_index = 1, .symbol_id = 0, .name = "shared", .ref_count = 5, .module_path = "z.ts" },
    };

    var r1 = try mangleAll(std.testing.allocator, .{ .modules = &.{}, .top_level_candidates = &c1 });
    defer r1.deinit();
    var r2 = try mangleAll(std.testing.allocator, .{ .modules = &.{}, .top_level_candidates = &c2 });
    defer r2.deinit();

    const a1 = r1.renames.get(.{ .module_index = 0, .symbol_id = 0 }) orelse return error.MissingRename;
    const a2 = r2.renames.get(.{ .module_index = 100, .symbol_id = 0 }) orelse return error.MissingRename;
    try std.testing.expectEqualStrings(a1, a2);

    const z1 = r1.renames.get(.{ .module_index = 1, .symbol_id = 0 }) orelse return error.MissingRename;
    const z2 = r2.renames.get(.{ .module_index = 1, .symbol_id = 0 }) orelse return error.MissingRename;
    try std.testing.expectEqualStrings(z1, z2);
}

test "mangleAll: identity rename (name already equals base54 head) — no rename entry" {
    // 원본 이름이 base54 의 첫 이름 "e" 와 같으면
    // renames 에 기록하지 않음 (no-op).
    const candidates = [_]TopLevelCandidate{
        .{ .module_index = 0, .symbol_id = 0, .name = "e", .ref_count = 10, .module_path = "a.ts" },
    };

    var result = try mangleAll(std.testing.allocator, .{
        .modules = &.{},
        .top_level_candidates = &candidates,
    });
    defer result.deinit();

    try std.testing.expectEqual(@as(u32, 0), @as(u32, @intCast(result.renames.count())));
    try std.testing.expectEqual(@as(usize, 1), result.phase_a.slot_count);
    try std.testing.expectEqual(@as(usize, 0), result.phase_a.renamed_symbol_count);
}

test "mangle audit respects each invocation's category mask and sink" {
    const Probe = struct {
        writer: std.Io.Writer,
        fn emit(ctx: ?*anyopaque, _: runtime.Level, message: runtime.Message) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.writer.print("{f}", .{message}) catch unreachable;
        }
    };
    var bytes: [1024]u8 = undefined;
    var probe: Probe = .{ .writer = .fixed(&bytes) };
    const host: runtime.Runtime = .{ .diagnostics = .{ .context = &probe, .emitFn = Probe.emit } };
    for ([_]runtime.Trace{ host.trace(), host.traceForBuild(&.{"mangle_audit"}), host.trace() }) |trace| {
        var result = try mangleAll(std.testing.allocator, .{
            .modules = &.{},
            .top_level_candidates = &.{},
            .trace = trace,
        });
        defer result.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, probe.writer.buffered(), "[mangle_audit] PhaseA:"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, probe.writer.buffered(), "[mangle_audit] PhaseB[total]:"));
}

fn testSymbol(name: []const u8, scope: u32, kind: @import("../semantic/symbol.zig").SymbolKind) Symbol {
    return .{
        .name = .{ .start = 0, .end = 0 },
        .synthetic_name = name,
        .scope_id = @fromBackingInt(scope),
        .origin_scope = @fromBackingInt(scope),
        .kind = kind,
        .decl_flags = kind.declFlags(),
        .declaration_span = .{ .start = 0, .end = 0 },
    };
}

test "mangleAll: native pairs survive scratch reuse and stale roles still fail" {
    const a = std.testing.allocator;
    var symbols = [_]Symbol{
        testSymbol("e", 0, .variable_var),
        testSymbol("e", 1, .function_decl),
        testSymbol("t", 2, .parameter),
        testSymbol("t", 3, .variable_var),
        testSymbol("other", 2, .parameter),
    };
    symbols[1].binding_instantiation.annex_b = true;
    symbols[1].annex_b_alias = .{ .variable = @fromBackingInt(@as(u32, 0)), .source_assignment_count = 1 };
    symbols[3].binding_instantiation.parameter_copy = true;
    symbols[3].parameter_copy = .{ .parameter_source = @fromBackingInt(@as(u32, 2)) };
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false },
        .{ .parent = @fromBackingInt(@as(u32, 0)), .kind = .block, .is_strict = false },
        .{ .parent = @fromBackingInt(@as(u32, 0)), .kind = .function, .is_strict = false },
        .{ .parent = @fromBackingInt(@as(u32, 2)), .kind = .function, .is_strict = false },
    };
    var maps: [scopes.len]std.StringHashMapUnmanaged(usize) = @splat(.empty);
    defer for (&maps) |*map| map.deinit(a);
    for (symbols, 0..) |symbol, i| try maps[symbol.scope_id.toIndex()].put(a, symbol.synthetic_name, i);
    var skip = try std.DynamicBitSet.initEmpty(a, symbols.len);
    defer skip.deinit();
    skip.set(0);
    const first: ModuleMangleInput = .{ .scopes = &scopes, .scope_maps = &maps, .symbols = &symbols, .references = &.{}, .source = "", .module_scope_symbols = skip };
    var second = first;
    second.symbols = &.{testSymbol("otherFile", 0, .variable_const)};
    second.scope_maps = &.{};
    second.skip_local_names = true;
    const input: UnifiedMangleInput = .{
        .modules = &.{ first, second },
        .files = &.{ 3, 7 },
        .top_level_candidates = &.{
            .{ .module_index = 3, .symbol_id = 0, .name = "e", .ref_count = 9, .module_path = "a.js" },
            .{ .module_index = 7, .symbol_id = 0, .name = "otherFile", .ref_count = 1, .module_path = "b.js" },
        },
        .global_reserved = &.{ "t", "t" },
    };
    const Check = struct {
        fn run(allocator: std.mem.Allocator, args: UnifiedMangleInput) !void {
            var result = try mangleAll(allocator, args);
            defer result.deinit();
            try std.testing.expectEqual(1, result.renames.count());
            try std.testing.expectEqualStrings("n", result.renames.get(.{ .module_index = 7, .symbol_id = 0 }).?);
            try std.testing.expectEqual(3, result.phase_a.reserved_size);
            try std.testing.expectEqual(args.modules[0].symbols.len, result.nested_storage.len);
            try std.testing.expectEqual(0, result.nested[1].len);
            for (0..4) |id| try std.testing.expectEqual(null, result.nestedName(0, id));
            try std.testing.expectEqualStrings("n", result.nestedName(0, 4).?);
        }
    };
    try std.testing.checkAllAllocationFailures(a, Check.run, .{input});
    symbols[3].binding_instantiation.parameter_copy = false;
    try std.testing.expectError(error.InvalidParameterBodyVarRole, mangleAll(a, input));
    symbols[1].binding_instantiation.annex_b = false;
    try std.testing.expectError(error.InvalidAnnexBRole, mangleAll(a, input));
}

test "mangleAll: import uses, file-wide names and text searches have different visibility" {
    const a = std.testing.allocator;
    const symbols = [_]Symbol{
        testSymbol("imported", 0, .import_binding),
        testSymbol("topLevel", 0, .variable_const),
        testSymbol("reader", 1, .parameter),
        testSymbol("other", 2, .parameter),
    };
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .module, .is_strict = true },
        .{ .parent = @fromBackingInt(@as(u32, 0)), .kind = .function, .is_strict = true },
        .{ .parent = @fromBackingInt(@as(u32, 0)), .kind = .function, .is_strict = true },
    };
    var maps: [scopes.len]std.StringHashMapUnmanaged(usize) = @splat(.empty);
    defer for (&maps) |*map| map.deinit(a);
    for (symbols, 0..) |symbol, i| try maps[symbol.scope_id.toIndex()].put(a, symbol.synthetic_name, i);
    var skip = try std.DynamicBitSet.initEmpty(a, symbols.len);
    defer skip.deinit();
    skip.set(0);
    skip.set(1);
    const consumer: ModuleMangleInput = .{
        .scopes = &scopes,
        .symbols = &symbols,
        .scope_maps = &maps,
        .module_scope_symbols = skip,
        .source = "",
        .references = &.{.{ .node_index = .none, .symbol_id = @fromBackingInt(@as(u32, 0)), .scope_id = @fromBackingInt(@as(u32, 1)), .flags = .{ .read = true } }},
        .cross_module_imports = &.{
            .{ .source_module_index = 3, .source_symbol_id = 0, .local_symbol = 0 },
            .{ .source_module_index = 3, .source_symbol_id = 2 },
            .{ .source_module_index = 3, .source_symbol_id = 2 },
        },
    };
    var next = consumer;
    next.cross_module_imports = &.{};
    var empty = consumer;
    empty.scopes = &.{};
    empty.scope_maps = &.{};
    empty.references = &.{};
    empty.cross_module_imports = &.{};
    var result = try mangleAll(a, .{
        .modules = &.{ consumer, empty, next },
        .files = &.{ 7, 8, 9 },
        .top_level_candidates = &.{
            .{ .module_index = 7, .symbol_id = 1, .name = "topLevel", .ref_count = 1, .module_path = "b.js" },
            .{ .module_index = 3, .symbol_id = 0, .name = "e", .ref_count = 4, .module_path = "a.js" },
            .{ .module_index = 3, .symbol_id = 2, .name = "written", .ref_count = 2, .module_path = "a.js" },
            .{ .module_index = 3, .symbol_id = 1, .name = "text", .ref_count = 3, .module_path = "a.js", .found_by_text = true },
            .{ .module_index = 9, .symbol_id = 1, .name = "topLevel", .ref_count = 5, .module_path = "c.js", .needed = false, .written_anywhere = false },
        },
    });
    defer result.deinit();
    try std.testing.expectEqual(2 * symbols.len, result.nested_storage.len);
    try std.testing.expectEqual(0, result.nested[1].len);
    try std.testing.expectEqual(5, result.phase_a.reserved_size);
    try std.testing.expectEqual(2, result.phase_b_modules[0].reserved_size);
    try std.testing.expectEqualStrings("i", result.nestedName(0, 2).?);
    try std.testing.expectEqualStrings("e", result.nestedName(0, 3).?);
    try std.testing.expectEqual(0, result.phase_b_modules[2].reserved_size);
    try std.testing.expectEqualStrings("e", result.nestedName(2, 2).?);
}

test "mangleAll: a kept JSX spelling blocks a later ordinary base54 candidate" {
    var candidates: [42]TopLevelCandidate = undefined;
    for (&candidates, 0..) |*cand, i| cand.* = .{
        .module_index = 0,
        .symbol_id = @intCast(i),
        .name = if (i == 0) "E" else "longName",
        .module_path = "jsx.js",
        .requires_uppercase_first_char = i == 0,
        .ref_count = @intCast(candidates.len - i),
    };
    var result = try mangleAll(std.testing.allocator, .{ .modules = &.{}, .top_level_candidates = &candidates });
    defer result.deinit();
    try std.testing.expectEqual(candidates.len - 1, result.renames.count());
    try std.testing.expectEqual(candidates.len, result.phase_a.reserved_size);
    try std.testing.expectEqual(1, result.phase_a.reserved_skips_1char);
    var number: u32 = 1;
    var buf: [8]u8 = undefined;
    for (candidates[1..]) |cand| {
        var expected = mangler.nextBase54Name(&number, &buf);
        if (std.mem.eql(u8, expected, "E")) expected = mangler.nextBase54Name(&number, &buf);
        try std.testing.expectEqualStrings(expected, result.renames.get(.{ .module_index = 0, .symbol_id = cand.symbol_id }).?);
    }
}
