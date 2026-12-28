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

/// Phase A 빈도순 정렬 비교자. ref_count 내림차순, 동률은 name → module_path →
/// symbol_id. name 은 computeRenames 이후 bundle-wide 유일하므로 보통 동률 없고,
/// 합성 default 등 잔존 동률은 path 로 안정화.
fn candidateLessThan(_: void, a: TopLevelCandidate, b: TopLevelCandidate) bool {
    if (a.needed != b.needed) return a.needed;
    if (a.ref_count != b.ref_count) return a.ref_count > b.ref_count;
    const name_order = std.mem.order(u8, a.name, b.name);
    if (name_order != .eq) return name_order == .lt;
    const path_order = std.mem.order(u8, a.module_path, b.module_path);
    if (path_order != .eq) return path_order == .lt;
    return a.symbol_id < b.symbol_id;
}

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
    /// Names of the variables of the files.
    renames: std.AutoHashMapUnmanaged(ModuleSymKey, []const u8) = .empty,
    /// See `UnifiedMangleInput`. Owned.
    files: []const u32 = &.{},
    /// Per file and symbol the number of a name in `table`: what is inside of the functions.
    nested: []const []const u32 = &.{},
    table: scope_names.Table,
    allocator: std.mem.Allocator,
    phase_a: mangler.ManglerStats = .{},
    phase_b_modules: []mangler.ManglerStats = &.{},

    pub fn deinit(self: *UnifiedMangleResult) void {
        var it = self.renames.valueIterator();
        while (it.next()) |v| self.allocator.free(v.*);
        self.renames.deinit(self.allocator);
        for (self.nested) |numbers| self.allocator.free(numbers);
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
    var renames: std.AutoHashMapUnmanaged(ModuleSymKey, []const u8) = .empty;
    errdefer {
        var vit = renames.valueIterator();
        while (vit.next()) |v| allocator.free(v.*);
        renames.deinit(allocator);
    }

    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    defer reserved.deinit(allocator);
    for (input.global_reserved) |r| try reserved.put(allocator, r, {});

    const native_masks = try allocator.alloc(std.DynamicBitSet, input.modules.len);
    var initialized_masks: usize = 0;
    defer {
        for (native_masks[0..initialized_masks]) |*mask| mask.deinit();
        allocator.free(native_masks);
    }
    for (input.modules, 0..) |module, index| {
        native_masks[index] = try @import("../semantic/native_name_affinity.zig").bindingMask(allocator, module.symbols);
        initialized_masks += 1;
        // A name of the file must not be one that a function in it keeps for something else.
        for (module.scope_maps, 0..) |map, scope| {
            const frozen = scope < module.scopes.len and module.scopes[scope].blocksMangling();
            var names = map.iterator();
            while (names.next()) |entry| {
                if (entry.value_ptr.* >= module.symbols.len) continue;
                if (frozen or native_masks[index].isSet(entry.value_ptr.*) or
                    (scope > 0 and mangler.keepsName(module.symbols[entry.value_ptr.*], entry.key_ptr.*, module.scopes)))
                    try reserved.put(allocator, entry.key_ptr.*, {});
            }
        }
    }

    // ================================================================
    // Phase A — cross-module frequency
    // ================================================================
    const sorted = try allocator.alloc(TopLevelCandidate, input.top_level_candidates.len);
    defer allocator.free(sorted);
    @memcpy(sorted, input.top_level_candidates);
    std.mem.sortUnstable(TopLevelCandidate, sorted, {}, candidateLessThan);

    // Names of the files that everything inside of a file has to avoid, and those that only a
    // function avoids that refers to the variable.
    var per_mod_reserved = try allocator.alloc(std.StringHashMapUnmanaged(void), input.modules.len);
    for (per_mod_reserved) |*s| s.* = .empty;
    defer {
        for (per_mod_reserved) |*s| s.deinit(allocator);
        allocator.free(per_mod_reserved);
    }
    var per_mod_outer = try allocator.alloc(std.ArrayListUnmanaged(scope_names.Outer), input.modules.len);
    for (per_mod_outer) |*s| s.* = .empty;
    defer {
        for (per_mod_outer) |*s| s.deinit(allocator);
        allocator.free(per_mod_outer);
    }
    var global_reserved_set: std.StringHashMapUnmanaged(void) = .empty;
    defer global_reserved_set.deinit(allocator);
    try global_reserved_set.ensureUnusedCapacity(allocator, @intCast(input.global_reserved.len));
    for (input.global_reserved) |r| global_reserved_set.putAssumeCapacity(r, {});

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
    var name_buf: [8]u8 = undefined;
    var phase_a_slot_name_length_sum: usize = 0;
    var phase_a_renamed: usize = 0;
    var phase_a_skips_1char: usize = 0;
    var phase_a_cross_module: usize = 0;
    var phase_a_internal: usize = 0;
    // J-step3a: internal candidate 중 *wrapper 격리 모듈* 소속 (per-module pool
    // 진짜 안전) vs *bare scope-hoist* (한 scope, globally unique 필수) 분리 측정.
    var phase_a_internal_wrapped: usize = 0;

    for (sorted) |cand| {
        // 단위 테스트는 candidate 만 두고 modules 를 비울 수 있다 (Phase A 만 검증).
        const place = if (placeIn(input.files, cand.module_index)) |found| (if (found < input.modules.len) found else null) else null;
        if (place) |file| if (cand.symbol_id < native_masks[file].capacity() and native_masks[file].isSet(cand.symbol_id)) continue;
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
        const new_name = if (cand.requires_uppercase_first_char)
            mangler.nextNonReservedBase54NameUppercase(&name_counter, &name_buf, &reserved, null, &phase_a_skips_1char)
        else
            mangler.nextNonReservedBase54Name(&name_counter, &name_buf, &reserved, &phase_a_skips_1char);
        phase_a_slot_name_length_sum += new_name.len;

        const final_name = if (!std.mem.eql(u8, cand.name, new_name)) renamed: {
            const duped = try allocator.dupe(u8, new_name);
            errdefer allocator.free(duped);
            try renames.put(allocator, .{ .module_index = cand.module_index, .symbol_id = cand.symbol_id }, duped);
            phase_a_renamed += 1;
            break :renamed duped;
        } else kept: {
            try kept_names.put(allocator, .{ .module_index = cand.module_index, .symbol_id = cand.symbol_id }, cand.name);
            break :kept cand.name;
        };
        // 원본과 동일해도 다음 Phase A 후보가 같은 이름을 집지 못하도록 reserved.
        try reserved.put(allocator, final_name, {});
        if (cand.found_by_text) try global_reserved_set.put(allocator, final_name, {});
        // Without a file there is no function that could hide the name.
        if (place) |file| {
            if (input.modules[file].skip_local_names) continue;
            if (cand.written_anywhere)
                try per_mod_reserved[file].put(allocator, final_name, {})
            else
                try per_mod_outer[file].append(allocator, .{ .symbol = cand.symbol_id, .name = final_name });
        }
    }

    // Phase A 완료 후, 각 모듈의 cross-module import 의 source mangled name 을
    // *그 모듈* 의 per-mod reserved 에 추가. helper module / external 등 candidate
    // 가 아닌 source 는 `renames.get` 이 null 이라 자동 skip.
    for (input.modules, 0..) |m, mi| {
        for (m.cross_module_imports) |ref| {
            const key: ModuleSymKey = .{ .module_index = ref.source_module_index, .symbol_id = ref.source_symbol_id };
            if (renames.get(key) orelse kept_names.get(key)) |mangled| {
                if (ref.local_symbol) |symbol|
                    try per_mod_outer[mi].append(allocator, .{ .symbol = symbol, .name = mangled })
                else
                    try per_mod_reserved[mi].put(allocator, mangled, {});
            }
        }
    }

    const phase_a: mangler.ManglerStats = .{
        .slot_count = sorted.len,
        .slot_name_length_sum = phase_a_slot_name_length_sum,
        .name_counter_final = name_counter,
        .reserved_size = reserved.count(),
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
    for (nested) |*numbers| numbers.* = &.{};
    errdefer {
        for (nested) |numbers| allocator.free(numbers);
        allocator.free(nested);
    }
    const files = try allocator.dupe(u32, input.files);
    errdefer allocator.free(files);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    for (input.modules, 0..) |m, i| {
        phase_b_stats[i] = .{};
        if (m.skip_local_names) {
            std.debug.assert(m.module_scope_symbols.count() == m.symbols.len);
            continue;
        }
        if (m.scopes.len == 0 or m.symbols.len == 0) continue;
        _ = arena.reset(.retain_capacity);
        const numbers = try scope_names.assign(arena.allocator(), &table, .{
            .scopes = m.scopes,
            .symbols = m.symbols,
            .scope_maps = m.scope_maps,
            .references = m.references,
            .skip = m.module_scope_symbols,
            .native = native_masks[i],
            .outer = per_mod_outer[i].items,
            .class_names = m.class_names,
            .reserved = &per_mod_reserved[i],
            .preserve_jsx_components = m.preserve_jsx_components,
            .references_are_final = m.references_are_final,
            .block_scopes = m.block_scopes,
        }, &phase_b_stats[i]);
        const own = try allocator.dupe(u32, numbers);
        nested[i] = own;
        for (own, m.symbols) |*number, symbol| {
            if (number.* == scope_names.NONE) continue;
            if (std.mem.eql(u8, symbol.preferredOutputName(m.source), table.texts.items[number.*])) number.* = scope_names.NONE else phase_b_stats[i].renamed_symbol_count += 1;
        }
    }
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
        const phase_a_skips: usize = phase_a.name_counter_final - phase_a.slot_count;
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
        .renames = renames,
        .files = files,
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
