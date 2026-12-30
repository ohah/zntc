//! Parser and post-transform metadata helpers for ModuleGraph.

const std = @import("std");
const types = @import("../types.zig");
const Module = @import("module.zig").Module;
const ModuleType = types.ModuleType;
const Parser = @import("../../../parser/parser.zig").Parser;
const ImportRecord = types.ImportRecord;
const import_scanner = @import("../dependency/import_scanner.zig");
const binding_scanner = @import("../symbol/binding_scanner.zig");
const runtime_helper_modules = @import("../../../runtime_helper_modules.zig");

pub fn suppressRuntimeHelperInternalUnresolved(module: *Module) void {
    if (!runtime_helper_modules.isVirtualId(module.path)) return;
    var semantic = &(module.semantic orelse return);
    runtime_helper_modules.removeRegisteredHelperBaseNames(&semantic.unresolved_references);
}

pub fn configureParserForModule(parser: *Parser, module: *const Module, ext: []const u8) void {
    parser.configureForBundler(ext);
    if (module.module_type.isJavaScriptLike()) {
        const flags = module.module_type.toParserFlags();
        parser.configureForBundlerKind(flags.is_ts, flags.is_jsx);
    }
}

pub fn moduleTypeForLoader(default_type: ModuleType, loader: types.Loader) ModuleType {
    return switch (loader) {
        .javascript => if (default_type.isJavaScriptLike()) default_type else .js,
        .json => .json,
        .css => .css,
        .none => default_type,
        else => if (loader.isAsset()) .asset else default_type,
    };
}

pub fn isFlowPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".js.flow") or std.mem.endsWith(u8, path, ".jsx.flow");
}

/// Only these fields identify an import across ASTs. Do not retain a pointer
/// into the fresh scan as its records may move during in-place compaction.
const ImportIdentity = struct {
    kind: types.ImportKind,
    start: u32,
    end: u32,
    specifier: []const u8,

    fn of(rec: *const ImportRecord) ImportIdentity {
        return .{ .kind = rec.kind, .start = rec.span.start, .end = rec.span.end, .specifier = rec.specifier };
    }

    const Context = struct {
        pub fn hash(_: Context, key: ImportIdentity) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(std.mem.asBytes(&key.kind));
            h.update(std.mem.asBytes(&key.start));
            h.update(std.mem.asBytes(&key.end));
            h.update(key.specifier);
            return h.final();
        }

        pub fn eql(_: Context, a: ImportIdentity, b: ImportIdentity) bool {
            return a.kind == b.kind and a.start == b.start and a.end == b.end and
                std.mem.eql(u8, a.specifier, b.specifier);
        }
    };
};

/// Consume a fresh, unshared scan in the module arena. The previous records
/// belong to an earlier graph view and must never be edited. A synthetic
/// import may need an extra slot, so use a separate buffer in that case.
pub fn mergeScannedImportRecords(
    arena_alloc: std.mem.Allocator,
    previous: []const ImportRecord,
    scanned: []ImportRecord,
) ![]ImportRecord {
    // A scan in unchanged source order can transfer metadata in one pass
    // without an index. Strictly increasing starts prove that no identity
    // is repeated. Validate the whole scan before overwriting any record.
    const ctx = ImportIdentity.Context{};
    var unchanged = previous.len == scanned.len;
    for (previous, 0..) |*rec, i| {
        if (isSyntheticImportRecord(rec)) return mergeImportRecords(arena_alloc, previous, scanned);
        if (unchanged) unchanged = (i == 0 or rec.span.start > previous[i - 1].span.start) and
            ctx.eql(.of(rec), .of(&scanned[i]));
    }
    if (unchanged) {
        for (previous, scanned) |*old, *fresh| {
            const source_node = fresh.source_node;
            fresh.* = old.*;
            fresh.source_node = source_node;
        }
        return scanned;
    }
    return mergeInto(arena_alloc, previous, scanned, scanned);
}

pub fn mergeImportRecords(
    allocator: std.mem.Allocator,
    previous: []const ImportRecord,
    transformed: []const ImportRecord,
) ![]ImportRecord {
    var capacity = transformed.len;
    for (previous) |*rec| {
        if (isSyntheticImportRecord(rec)) capacity += 1;
    }
    const buffer = try allocator.alloc(ImportRecord, capacity);
    errdefer allocator.free(buffer);
    const merged = try mergeInto(allocator, previous, transformed, buffer);
    return allocator.realloc(buffer, merged.len);
}

fn mergeInto(
    allocator: std.mem.Allocator,
    previous: []const ImportRecord,
    transformed: []const ImportRecord,
    buffer: []ImportRecord,
) ![]ImportRecord {
    var records: std.ArrayList(ImportRecord) = .initBuffer(buffer);

    // A single index handles both matching and deduplication for high fan-out.
    // A non-null value points at the first previous record; null means emitted.
    const use_index = previous.len + transformed.len > 64;
    var index: std.HashMapUnmanaged(ImportIdentity, ?*const ImportRecord, ImportIdentity.Context, 80) = .empty;
    defer index.deinit(allocator);
    if (use_index) {
        try index.ensureTotalCapacity(allocator, @intCast(previous.len + transformed.len));
        for (previous) |*rec| {
            const entry = index.getOrPutAssumeCapacity(.of(rec));
            if (!entry.found_existing) entry.value_ptr.* = rec;
        }
    }

    // The write cursor never passes the record just read, including when
    // duplicates are skipped and buffer aliases transformed.
    for (transformed) |*rec| {
        var merged = rec.*;
        if (use_index) {
            const entry = index.getOrPutAssumeCapacity(.of(rec));
            if (entry.found_existing) merged = (entry.value_ptr.* orelse continue).*;
            entry.value_ptr.* = null;
        } else {
            if (findImportRecord(records.items, rec) != null) continue;
            if (findImportRecord(previous, rec)) |old| merged = old.*;
        }
        // Resolution belongs to the known dependency; syntax owns its current
        // literal anchor. A cloned/re-written AST must not keep the old node.
        merged.source_node = rec.source_node;
        records.appendAssumeCapacity(merged);
    }
    // Both callers reserve exactly one extra slot per synthetic record.
    if (buffer.len == transformed.len) return records.items;
    for (previous) |*rec| {
        // Discard imports removed by the transform (e.g. type-only imports).
        // Only synthetic dependencies without a source span survive removal.
        if (!isSyntheticImportRecord(rec)) continue;
        if (use_index) {
            const prior = index.getPtr(.of(rec)).?;
            if (prior.* == null) continue;
            prior.* = null;
        } else if (findImportRecord(records.items, rec) != null) continue;
        records.appendAssumeCapacity(rec.*);
    }
    return records.items;
}

fn findImportRecord(records: []const ImportRecord, needle: *const ImportRecord) ?*const ImportRecord {
    const ctx = ImportIdentity.Context{};
    for (records) |*rec| {
        if (ctx.eql(.of(rec), .of(needle))) return rec;
    }
    return null;
}

fn isSyntheticImportRecord(rec: *const ImportRecord) bool {
    return rec.span.start == 0 and rec.span.end == 0;
}

test "mergeScannedImportRecords unchanged fan-out needs no index and still refreshes syntax" {
    var previous: [40]ImportRecord = undefined;
    for (&previous, 0..) |*rec, i| {
        rec.* = .{
            .specifier = "./dep",
            .kind = .static_import,
            .span = .{ .start = @intCast(i + 1), .end = @intCast(i + 2) },
            .resolved = @fromBackingInt(@as(u32, @intCast(100 + i))),
        };
    }
    var fresh = previous;
    for (&fresh, 0..) |*rec, i| {
        rec.resolved = .none;
        rec.source_node = @fromBackingInt(@as(u32, @intCast(10 + i)));
    }
    const merged = try mergeScannedImportRecords(std.testing.failing_allocator, &previous, &fresh);
    try std.testing.expectEqual(previous.len, merged.len);
    for (merged, 0..) |rec, i| {
        try std.testing.expectEqual(previous[i].resolved, rec.resolved);
        try std.testing.expectEqual(@as(u32, @intCast(i + 10)), @backingInt(rec.source_node));
    }

    // An identical sequence with a repeated anchor still needs deduplication.
    previous[1] = previous[0];
    fresh[1] = fresh[0];
    const deduped = try mergeScannedImportRecords(std.testing.allocator, &previous, &fresh);
    try std.testing.expectEqual(previous.len - 1, deduped.len);
    try std.testing.expectEqual(previous[2].resolved, deduped[1].resolved);
}

test "mergeScannedImportRecords compacts the fresh scan without allocating or mutating previous bindings" {
    const old: ImportRecord = .{
        .specifier = "./dep",
        .kind = .static_import,
        .span = .{ .start = 3, .end = 8 },
        .source_node = @fromBackingInt(@as(u32, 1)),
        .resolved = @fromBackingInt(@as(u32, 7)),
    };
    var duplicate = old;
    duplicate.resolved = @fromBackingInt(@as(u32, 8));
    const previous = [_]ImportRecord{ old, duplicate };
    var current = old;
    current.source_node = @fromBackingInt(@as(u32, 9));
    current.resolved = .none;
    var fresh = [_]ImportRecord{ current, old, current, current };
    fresh[2].kind = .require;
    fresh[3].specifier = "./new";

    const merged = try mergeScannedImportRecords(std.testing.failing_allocator, &previous, &fresh);
    try std.testing.expect(merged.ptr == fresh[0..].ptr);
    try std.testing.expectEqual(@as(usize, 3), merged.len);
    try std.testing.expectEqual(old.resolved, merged[0].resolved);
    try std.testing.expectEqual(current.source_node, merged[0].source_node);
    try std.testing.expectEqual(old.source_node, previous[0].source_node);
    try std.testing.expectEqual(types.ImportKind.require, merged[1].kind);
    try std.testing.expect(merged[1].resolved.isNone());
    try std.testing.expectEqualStrings("./new", merged[2].specifier);
    try std.testing.expect(merged[2].resolved.isNone());
}

test "mergeScannedImportRecords indexed compaction retains first anchors and stable identities" {
    var previous: [40]ImportRecord = undefined;
    for (&previous, 0..) |*rec, i| {
        rec.* = .{
            .specifier = "./dep",
            .kind = .static_import,
            .span = .{ .start = @intCast(i + 1), .end = @intCast(i + 2) },
            .resolved = @fromBackingInt(@as(u32, @intCast(100 + i))),
        };
    }
    var fresh: [42]ImportRecord = undefined;
    fresh[0] = .{ .specifier = "./new", .kind = .static_import, .span = .{ .start = 1, .end = 2 } };
    fresh[1] = fresh[0];
    for (fresh[2..41], 0..) |*rec, i| {
        rec.* = previous[i];
        rec.resolved = .none;
        rec.source_node = @fromBackingInt(@as(u32, @intCast(10 + i)));
    }
    fresh[41] = fresh[0];
    const merged = try mergeScannedImportRecords(std.testing.allocator, &previous, &fresh);
    try std.testing.expect(merged.ptr == fresh[0..].ptr);
    try std.testing.expectEqual(@as(usize, 40), merged.len);
    try std.testing.expectEqualStrings("./new", merged[0].specifier);
    try std.testing.expect(merged[0].resolved.isNone());
    for (merged[1..], 0..) |rec, i| {
        try std.testing.expectEqual(previous[i].resolved, rec.resolved);
        try std.testing.expectEqual(@as(u32, @intCast(10 + i)), @backingInt(rec.source_node));
        try std.testing.expect(previous[i].source_node.isNone());
    }
}

test "mergeScannedImportRecords grows only for synthetic dependencies and deduplicates them" {
    const synthetic: ImportRecord = .{ .specifier = "\x00synth", .kind = .require, .span = .EMPTY };
    var fresh = [_]ImportRecord{.{ .specifier = "./dep", .kind = .static_import, .span = .{ .start = 1, .end = 2 } }};
    const merged = try mergeScannedImportRecords(std.testing.allocator, &.{ synthetic, synthetic }, &fresh);
    defer std.testing.allocator.free(merged);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
    try std.testing.expectEqualStrings("./dep", merged[0].specifier);
    try std.testing.expectEqualStrings("\x00synth", merged[1].specifier);
}

test "mergeImportRecords drops parser record removed by transform" {
    const Span = @import("../../../lexer/token.zig").Span;
    const prev = [_]ImportRecord{.{
        .specifier = "./types",
        .kind = .static_import,
        .span = Span{ .start = 10, .end = 19 },
    }};
    const merged = try mergeImportRecords(std.testing.allocator, &prev, &.{});
    defer std.testing.allocator.free(merged);

    try std.testing.expectEqual(@as(usize, 0), merged.len);
}

test "mergeImportRecords preserves synthetic record without AST span" {
    const Span = @import("../../../lexer/token.zig").Span;
    const prev = [_]ImportRecord{.{
        .specifier = "\x00zntc:flow-enums-runtime",
        .kind = .require,
        .span = Span.EMPTY,
    }};
    const merged = try mergeImportRecords(std.testing.allocator, &prev, &.{});
    defer std.testing.allocator.free(merged);

    try std.testing.expectEqual(@as(usize, 1), merged.len);
    try std.testing.expectEqualStrings("\x00zntc:flow-enums-runtime", merged[0].specifier);
}

test "mergeImportRecords keeps previous resolved state for unchanged record" {
    const Span = @import("../../../lexer/token.zig").Span;
    const span = Span{ .start = 10, .end = 17 };
    const prev = [_]ImportRecord{.{
        .specifier = "./dep",
        .kind = .static_import,
        .span = span,
        .resolved = @fromBackingInt(@intCast(7)),
    }};
    const transformed = [_]ImportRecord{.{
        .specifier = "./dep",
        .kind = .static_import,
        .span = span,
    }};
    const merged = try mergeImportRecords(std.testing.allocator, &prev, &transformed);
    defer std.testing.allocator.free(merged);

    try std.testing.expectEqual(@as(usize, 1), merged.len);
    try std.testing.expectEqual(@as(u32, 7), @backingInt(merged[0].resolved));
}

test "mergeImportRecords: index 경로(>64 records) — dedup + previous 보존 + synthetic 보존" {
    const Span = @import("../../../lexer/token.zig").Span;
    const N = 70; // > 64 임계값 → identity 해시맵(index) 경로 강제
    var prev_buf: [N + 1]ImportRecord = undefined;
    var trans_buf: [N + 1]ImportRecord = undefined;
    for (0..N) |i| {
        const s = Span{ .start = @intCast(i + 1), .end = @intCast(i + 1) }; // start!=0 → non-synthetic, 유니크 identity
        prev_buf[i] = .{ .specifier = "./dep", .kind = .static_import, .span = s, .resolved = @fromBackingInt(@intCast(@as(u32, @intCast(i + 100)))) };
        trans_buf[i] = .{ .specifier = "./dep", .kind = .static_import, .span = s };
    }
    prev_buf[N] = .{ .specifier = "\x00synth", .kind = .require, .span = Span.EMPTY }; // synthetic, transformed 에 없음 → 보존
    trans_buf[N] = trans_buf[0]; // 첫 record 와 동일 identity → dedup 대상

    const merged = try mergeImportRecords(std.testing.allocator, prev_buf[0 .. N + 1], trans_buf[0 .. N + 1]);
    defer std.testing.allocator.free(merged);

    // transformed N개(중복 1개 제거) + synthetic 1개
    try std.testing.expectEqual(@as(usize, N + 1), merged.len);
    // 매칭된 transformed 는 previous 의 resolved 를 보존 (index 경로 = linear 경로 등가)
    for (0..N) |i| {
        try std.testing.expectEqual(@as(u32, @intCast(i + 100)), @backingInt(merged[i].resolved));
    }
    try std.testing.expectEqualStrings("\x00synth", merged[N].specifier);
}

/// `ExportBinding[]` -> `[]const []const u8` 평탄 이름 슬라이스 (#1883).
/// `ModuleInfo` 가 binding_scanner internal struct 를 노출 안 하도록 사전 투영.
/// 실패 시 빈 슬라이스 - caller 가 fallback 가능하게.
pub fn projectExportedNames(allocator: std.mem.Allocator, bindings: []const binding_scanner.ExportBinding) []const []const u8 {
    if (bindings.len == 0) return &.{};
    const out = allocator.alloc([]const u8, bindings.len) catch return &.{};
    for (bindings, 0..) |b, i| out[i] = b.exported_name;
    return out;
}

/// 스캔 결과와 파일 확장자로 모듈의 export 방식을 결정한다.
/// 우선순위: 1) ESM+CJS 혼용 → esm_with_dynamic_fallback
///          2) ESM만 → esm
///          3) CJS 신호 → commonjs
///          4) 확장자 (.cjs/.mjs 등) → commonjs/esm
///          5) 판별 불가 → none
pub fn determineExportsKind(
    scan: import_scanner.ScanResult,
    path: []const u8,
) types.ExportsKind {
    const has_cjs = scan.has_cjs_host_parameters or scan.has_cjs_require or scan.has_module_exports or scan.has_exports_dot;

    // ESM + CJS 혼용
    if (scan.has_esm_syntax and has_cjs) return .esm_with_dynamic_fallback;

    // ESM만
    if (scan.has_esm_syntax) return .esm;

    // CJS 신호
    if (has_cjs) return .commonjs;

    // 확장자로 판별
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".cjs") or std.mem.eql(u8, ext, ".cts")) return .commonjs;
    if (std.mem.eql(u8, ext, ".mjs") or std.mem.eql(u8, ext, ".mts")) return .esm;

    return .none;
}
