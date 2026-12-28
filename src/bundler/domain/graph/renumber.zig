//! Post-discovery deterministic renumber of ModuleIndex.
//!
//! 호출 시점 안전성:
//!   - discovery 워커 모두 join 완료 (linkExecutionRoots 직후) — 외부 *Module 보유자 없음
//!   - linker init 전 — linker.export_map 등 idx-키 자료구조 미존재
//!
//! After validating every owner and allocating the remap tables, rotate
//! module headers in place. Each cycle needs a single saved module.
//! All backing storage stays with its original module.

const std = @import("std");
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const ModuleGraph = @import("graph.zig").ModuleGraph;
const ModuleList = ModuleGraph.ModuleList;
const RequestedExports = @import("state.zig").RequestedExports;
const bundler_symbol = @import("../symbol/symbol.zig");
const profile = @import("../../../profile.zig");

pub const RenumberError = error{ RenumberIncomplete, InvalidQuotedExportOrigin, InvalidDiskSourceOwner, OutOfMemory };

/// A receipt describes the installation, before later passes may have grown
/// the backing arrays. Only its original owner may move the embedded headers.
fn validateDiskSourceOwner(module: *const @import("module.zig").Module) RenumberError!void {
    if (module.runtime_helper_cache_source == null and module.self_namespace_source_receipt == null) return;
    const arena = module.parse_arena orelse return error.InvalidDiskSourceOwner;
    const ast = if (module.ast) |*value| value else return error.InvalidDiskSourceOwner;
    const semantic = if (module.semantic) |*value| value else return error.InvalidDiskSourceOwner;
    if (semantic.owner_token == .unassigned) return error.InvalidDiskSourceOwner;
    if (module.runtime_helper_cache_source) |*receipt| {
        if (receipt.module_domain != module or receipt.ast_domain != ast or receipt.semantic_domain != semantic or
            receipt.arena_domain != arena or receipt.owner != semantic.owner_token or receipt.cache_key != module.disk_cache_key or
            !std.meta.eql(receipt.winning_source, module.source)) return error.InvalidDiskSourceOwner;
    }
    if (module.self_namespace_source_receipt) |receipt| {
        if (receipt.module != module or receipt.index != module.index or receipt.arena != arena or
            receipt.owner != semantic.owner_token or receipt.key != module.disk_cache_key or
            !std.meta.eql(receipt.winning_source, module.source)) return error.InvalidDiskSourceOwner;
    }
}

pub fn renumberModulesDeterministically(
    self: *ModuleGraph,
    entry_points: []const []const u8,
) RenumberError!void {
    var scope = profile.begin(.graph_renumber);
    defer scope.end();

    const old_count = self.modules.count();
    if (old_count == 0) return;
    std.debug.assert(old_count <= std.math.maxInt(u32));

    const allocator = self.allocator;

    var visited = try std.DynamicBitSet.initEmpty(allocator, old_count);
    defer visited.deinit();

    // Linking appends its own modules (runtime providers) after the numbering. A
    // rebuild that keeps the graph leaves them at the end: sorted in, they would shift
    // every module behind them while lowered code still refers to the old numbers.
    const appended_from = if (self.keeps_appended_modules) @min(self.numbered_modules, old_count) else old_count;
    for (appended_from..old_count) |appended| visited.set(appended);

    var queue: std.ArrayList(u32) = .empty;
    defer queue.deinit(allocator);
    try queue.ensureTotalCapacityPrecise(allocator, old_count);

    // seed 순서 = build_flow 의 add 순서 (inject → run-before-main → entry) 로 cold/incremental 동등.
    try seedFromPaths(self, self.inject_files, &visited, &queue);
    try seedFromPaths(self, self.run_before_main_files, &visited, &queue);
    try seedFromPaths(self, entry_points, &visited, &queue);

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const old_u32 = queue.items[head];
        const m = self.modules.at(old_u32);
        for (m.import_records) |rec| {
            if (rec.added_by_linker) continue;
            try visitDep(rec.resolved, old_count, &visited, &queue, allocator);
        }
        for (m.dynamic_imports.items) |dep| {
            try visitDep(dep, old_count, &visited, &queue, allocator);
        }
    }

    // The BFS queue already maps new positions to old slots. Sort only the
    // unvisited suffix and keep runtime providers in their original slots.
    const orphan_start = queue.items.len;
    for (0..appended_from) |i| {
        if (!visited.isSet(i)) queue.appendAssumeCapacity(@intCast(i));
    }
    std.mem.sort(u32, queue.items[orphan_start..], self, lessThanByPath);
    for (appended_from..old_count) |i| queue.appendAssumeCapacity(@intCast(i));
    if (queue.items.len != old_count) return error.RenumberIncomplete;
    const new_to_old = queue.items;
    if (!self.runtime.flags.renumber_identity_fastpath_disabled) {
        for (new_to_old, 0..) |old, new| {
            if (old != new) break;
        } else {
            self.numbered_modules = appended_from;
            return;
        }
    }

    const old_to_new = try allocator.alloc(u32, old_count);
    defer allocator.free(old_to_new);
    for (new_to_old, 0..) |old, new| old_to_new[old] = @intCast(new);

    // A full renumber moves embedded AST headers even when their backing
    // allocations and all Source node identities stay unchanged. Authenticate
    // the old owner before copying; a foreign same-backing header is never
    // repaired merely because its bytes happen to match.
    for (0..old_count) |old_i| {
        const module = self.modules.at(old_i);
        try validateDiskSourceOwner(module);
        for (module.export_bindings) |binding| {
            if (binding.public_key_origin) |origin| {
                const ast = if (module.ast) |*actual| actual else return error.InvalidQuotedExportOrigin;
                if (origin.ast != ast) return error.InvalidQuotedExportOrigin;
                _ = try module.quotedExportOrigin(binding);
            }
        }
    }

    // Finish allocations before changing any shared module backing or source
    // origin carrier. Publication below is a no-fail ownership handoff.
    // A module with no requests can still occupy the destination of one
    // that has them. Make room for every destination before moving either.
    if (self.requested_exports.rows.items.len != 0)
        try self.requested_exports.ensureLength(allocator, old_count);
    rotateModules(&self.modules, self.requested_exports.rows.items, new_to_old);
    self.numbered_modules = appended_from;
    var nlit = self.modules.iterator(0);
    var new_index: usize = 0;
    while (nlit.next()) |m| : (new_index += 1) {
        m.index = ModuleIndex.fromUsize(new_index);
        // Owners were authenticated in their original slots above. Rebind
        // embedded headers before any consumer can observe the permutation.
        if (m.runtime_helper_cache_source) |*receipt| {
            receipt.module_domain = m;
            receipt.ast_domain = &m.ast.?;
            receipt.semantic_domain = &m.semantic.?;
        }
        if (m.self_namespace_source_receipt) |receipt| {
            receipt.module = m;
            receipt.index = m.index;
        }
        remapList(&m.dependencies, old_to_new);
        remapList(&m.importers, old_to_new);
        remapList(&m.dynamic_imports, old_to_new);
        remapList(&m.dynamic_importers, old_to_new);
        // #3664: implicitlyLoadedAfterOneOf 양방향 관계도 ModuleIndex 보유 → renumber 시 remap.
        // (injectEmittedChunks 가 renumber 전에 채우므로 안 하면 stale 인덱스 → 엉뚱한 모듈 보고.)
        remapList(&m.implicitly_loaded_after_one_of, old_to_new);
        remapList(&m.implicitly_loaded_before, old_to_new);
        for (m.import_records) |*rec| {
            if (rec.resolved.isNone()) continue;
            rec.resolved = @fromBackingInt(@intCast(old_to_new[rec.resolved.toU32()]));
        }
        // binding_scanner 가 scan 시점 (renumber 전) module_index 를 SymbolRef 에 박음.
        // ImportBinding.symbol/local_symbol + ExportBinding.symbol 의 .semantic.module / .alias.module
        // 필드를 renumber 후 새 idx 로 일괄 치환 — cross-module symbol resolution 정확성 보장.
        for (m.import_bindings) |*ib| {
            ib.symbol = remapSymbolRef(ib.symbol, old_to_new);
            ib.local_symbol = remapSymbolRef(ib.local_symbol, old_to_new);
        }
        for (m.export_bindings) |*eb| {
            eb.symbol = remapSymbolRef(eb.symbol, old_to_new);
            if (eb.public_key_origin) |*origin| origin.ast = &m.ast.?;
        }
    }

    var p_it = self.path_to_module.iterator();
    while (p_it.next()) |entry| {
        entry.value_ptr.* = @fromBackingInt(@intCast(old_to_new[entry.value_ptr.toU32()]));
    }

    for (self.worker_entries.items) |*we| {
        we.source_module = @fromBackingInt(@intCast(old_to_new[we.source_module.toU32()]));
    }
}

/// Consume a permutation built by discovery. Mark each visited slot fixed in
/// the same array. No move duplicates or drops the resources a module owns.
fn rotateModules(modules: *ModuleList, requests: []RequestedExports, new_to_old: []u32) void {
    for (0..new_to_old.len) |start| {
        if (new_to_old[start] == start) continue;
        const saved = modules.at(start).*;
        const saved_request = if (requests.len != 0) requests[start] else .none;
        var dest = start;
        while (true) {
            const src = new_to_old[dest];
            new_to_old[dest] = @intCast(dest);
            if (src == start) {
                modules.at(dest).* = saved;
                if (requests.len != 0) requests[dest] = saved_request;
                break;
            }
            modules.at(dest).* = modules.at(src).*;
            if (requests.len != 0) requests[dest] = requests[src];
            dest = src;
        }
    }
}

fn seedFromPaths(
    self: *ModuleGraph,
    paths: []const []const u8,
    visited: *std.DynamicBitSet,
    queue: *std.ArrayList(u32),
) !void {
    const old_count = self.modules.count();
    for (paths) |path| {
        const idx_e = self.path_to_module.get(path) orelse continue;
        const old_u32 = idx_e.toU32();
        if (old_u32 >= old_count or visited.isSet(old_u32)) continue;
        visited.set(old_u32);
        try queue.append(self.allocator, old_u32);
    }
}

fn visitDep(
    dep: ModuleIndex,
    old_count: usize,
    visited: *std.DynamicBitSet,
    queue: *std.ArrayList(u32),
    allocator: std.mem.Allocator,
) !void {
    if (dep.isNone()) return;
    const old_u32 = dep.toU32();
    if (old_u32 >= old_count or visited.isSet(old_u32)) return;
    visited.set(old_u32);
    try queue.append(allocator, old_u32);
}

inline fn remapList(list: *std.ArrayList(ModuleIndex), old_to_new: []const u32) void {
    for (list.items) |*idx| {
        idx.* = @fromBackingInt(@intCast(old_to_new[idx.toU32()]));
    }
}

fn remapSymbolRef(ref: bundler_symbol.SymbolRef, old_to_new: []const u32) bundler_symbol.SymbolRef {
    return switch (ref) {
        .semantic => |s| if (s.module.isNone()) ref else .{ .semantic = .{
            .module = @fromBackingInt(@intCast(old_to_new[s.module.toU32()])),
            .symbol = s.symbol,
        } },
        .alias => |a| if (a.module.isNone()) ref else .{ .alias = .{
            .module = @fromBackingInt(@intCast(old_to_new[a.module.toU32()])),
            .symbol = a.symbol,
        } },
    };
}

fn lessThanByPath(graph: *const ModuleGraph, a: u32, b: u32) bool {
    return std.mem.lessThan(u8, graph.modules.at(a).path, graph.modules.at(b).path);
}
