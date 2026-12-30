//! Dev mode 유틸리티.
//!
//! 활성 함수: addModuleMappings, makeModuleId — 프로덕션 경로에서도 사용.

const std = @import("std");
const Module = @import("../graph/module.zig").Module;
const SourceMap = @import("../../../codegen/sourcemap.zig");
const source_map_trace = @import("../../../codegen/source_map_trace.zig");
const TextPosition = @import("../../../codegen/text_moves.zig").TextPosition;

/// `addModuleMappings` 입력. caller 가 named field 로 채워 호출 site 가 self-documenting.
/// `plugin_source_maps` 가 비어 있으면 identity 매핑, 아니면 plugin source map chain 을 trace.
pub const ModuleMappingArgs = struct {
    sm: *SourceMap.SourceMapBuilder,
    module_id: []const u8,
    source: []const u8,
    /// Only for module paths and text kept alive by the graph until this map is written.
    borrow_source: bool = false,
    /// Mappings of the module's code, from its start to its end.
    maps: []const SourceMap.Mapping,
    /// Single-source points already sorted and coalesced by codegen on line
    /// zero. A rewrite or wrapper must drop this guarantee.
    codegen_line: bool = false,
    /// codegen builder 의 names 슬라이스. mapping.name_index 가 가리키는 식별자
    /// 원본 이름들 — chunk builder 로 옮길 때 module-local 인덱스를 chunk-global
    /// 인덱스로 재매핑.
    module_names: []const []const u8 = &.{},
    /// Optional scratch shared by successive modules using the builder's allocator.
    name_scratch: ?*std.ArrayList(u32) = null,
    /// Where the module's text starts, its marker lines included.
    start: TextPosition,
    sources_content: bool,
    /// module wrapper 전 boilerplate line 수 (e.g. //#region, default 0)
    pre_lines: u32,
    /// wrap 적용 후 code 의 전체 \n 갯수
    total_code_lines: u32,
    /// module wrapper 후 boilerplate line 수 (e.g. //#endregion, default 0)
    post_lines: u32,
    /// plugin load/transform 이 반환한 Source Map V3 JSON chain. 비어 있으면 identity.
    plugin_source_maps: []const []const u8 = &.{},

    fn codeStart(self: ModuleMappingArgs) TextPosition {
        return if (self.pre_lines == 0) self.start else .{ .line = self.start.line + self.pre_lines };
    }
};

/// 모듈의 소스맵 매핑을 번들 레벨 SourceMapBuilder에 추가한다.
/// sourcesContent 등록 + 모듈 시작 위치 반영 + module 영역 안의
/// 매핑 누락 line (region/endregion marker, wrapper closing brace, 그리고
/// codegen body 내부의 mapping 없는 줄 = blank line / 다행 statement 의 중간
/// 줄 / esm_wrap merge 후 빈 줄 등) 을 직전 source line 으로 채움 (#2648, #2651).
///
/// **bundle 의 module 영역 layout**:
/// ```
/// [start]
///   pre_lines (예: //#region <basename>\n) — 미매핑 시 first source line 으로
///   code_lines (wrapper 머리 + codegen mapping + 내부 gap fill — body + closing brace)
///   post_lines (예: //#endregion\n) — 미매핑 시 last source line 으로
/// ```
///
/// `total_code_lines` — wrap 적용 후 code 의 전체 \\n 갯수. body 영역 안에서
/// codegen mapping 이 없는 모든 줄을 직전 mapping 의 original_line 으로 채움.
/// 마지막 mapping 이후 ~ total (= wrapper closing brace) 도 동일 처리.
/// 이게 없으면 RN LogBox stack frame 이 source 매핑 안 되고 bundle URL
/// 그대로 표시 (#2648). #2651: 내부 gap (statement 사이 빈 줄, 다행 statement
/// 중간 줄) 도 채워서 empty mapping 비율 31.5% → ~5% 미만으로.
///
/// **호출자 invariant**: `maps` 는 `generated_line` 오름차순으로 정렬되어 있어야
/// 한다. codegen / esm_wrap merge 둘 다 이 보장을 만족 (#2651 perf — 보장이
/// 깨지면 builder 의 `is_sorted=false` 가 플립되어 bundle 전역 sort 비용 발생).
pub fn addModuleMappings(args: ModuleMappingArgs) !void {
    if (args.maps.len == 0) return;

    var resolver = try MappingResolver.init(args);
    defer resolver.deinit();

    // Repeated references share a local index. Intern each used name on
    // first occurrence to preserve the order of names in the final map.
    var small: [64]u32 = undefined;
    const count = @min(args.module_names.len, args.maps.len);
    var local: std.ArrayList(u32) = .empty;
    defer local.deinit(args.sm.allocator);
    const indices = if (count <= small.len) small[0..count] else blk: {
        const scratch = args.name_scratch orelse &local;
        try scratch.resize(args.sm.allocator, count);
        break :blk scratch.items;
    };
    @memset(indices, SourceMap.Mapping.no_name);
    const starts_late = args.maps[0].generated_line != 0 or args.maps[0].generated_column != 0;
    // Reserve the prefix too. It must not consume the body slots used below.
    try args.sm.mappings.ensureUnusedCapacity(args.sm.mapping_allocator, args.maps.len +| args.pre_lines +| @intFromBool(starts_late));

    // 첫 mapping 으로 초기 source/orig 를 정해 pre_lines / 매핑 없는 line / post_lines 채움.
    const first = try resolver.resolve(args.maps[0]);

    // pre_lines (region marker) — module 의 first source line 으로 매핑.
    var i: u32 = 0;
    while (i < args.pre_lines) : (i += 1) {
        try args.sm.addMapping(.{
            .generated_line = args.start.line + i,
            .generated_column = if (i == 0) args.start.column else 0,
            .source_index = first.source_idx,
            .original_line = first.line,
            .original_column = 0,
        });
    }

    // The text before the first mapping, such as a wrapper, is the module's too. Without
    // a mapping of its own it would count to the module before it on the same line.
    const code_start = args.codeStart();
    if (starts_late) try args.sm.addMapping(.{
        .generated_line = code_start.line,
        .generated_column = code_start.column,
        .source_index = first.source_idx,
        .original_line = first.line,
        .original_column = 0,
    });

    // Minified bodies usually have no lines to fill. Resolve the module's
    // source once and place its ordered points straight into the chunk.
    if (args.total_code_lines == 0 and args.post_lines == 0 and resolver == .identity and args.maps.len >= 3) {
        if (args.codegen_line) return appendCodegenLine(args, code_start, first.source_idx, indices);
        return appendIdentityPoints(args, code_start, first.source_idx, indices);
    }

    // body 영역 single-pass: maps 의 mapping 을 정렬 순서로 emit + 매핑 없는
    // 줄은 직전 줄의 orig 로 채움. generated_line 단조 증가 보장 → builder 의
    // is_sorted 유지 (#2651 perf — 별도 sort pass 회피).
    var last = first;
    var maps_idx: usize = 0;
    var line: u32 = 0;
    while (line < args.total_code_lines) : (line += 1) {
        var line_had_mapping = line == 0 and starts_late;
        while (maps_idx < args.maps.len and args.maps[maps_idx].generated_line == line) : (maps_idx += 1) {
            last = try emitResolvedMapping(args, &resolver, indices, args.maps[maps_idx]);
            line_had_mapping = true;
        }
        if (!line_had_mapping) {
            try args.sm.addMapping(.{
                .generated_line = code_start.line + line,
                .generated_column = 0,
                .source_index = last.source_idx,
                .original_line = last.line,
                .original_column = 0,
            });
        }
    }

    // total_code_lines 초과 mapping (안전망 — caller 가 잘못된 total 을 넘기면
    // 발생). 정렬 invariant 유지를 위해 post_lines 전에 emit.
    while (maps_idx < args.maps.len) : (maps_idx += 1) {
        last = try emitResolvedMapping(args, &resolver, indices, args.maps[maps_idx]);
    }

    // post_lines (endregion marker) — last source line 으로 매핑.
    i = 0;
    while (i < args.post_lines) : (i += 1) {
        try args.sm.addMapping(.{
            .generated_line = code_start.line + args.total_code_lines + i,
            .generated_column = 0,
            .source_index = last.source_idx,
            .original_line = last.line,
            .original_column = 0,
        });
    }
}

/// Preserve only real codegen points for independently emitted compiler shells.
/// Reuse plugin-chain and name-index resolution without inventing gap mappings.
pub fn addModuleMappingPoints(args: ModuleMappingArgs) !void {
    if (args.maps.len == 0) return;
    var resolver = try MappingResolver.init(args);
    defer resolver.deinit();
    for (args.maps) |mapping| _ = try emitResolvedMapping(args, &resolver, &.{}, mapping);
}

/// Intern names in first-use order even when the builder coalesces adjacent points.
inline fn mappedName(args: ModuleMappingArgs, indices: []u32, m: SourceMap.Mapping) !u32 {
    const local = m.nameIndex() orelse return SourceMap.Mapping.no_name;
    if (local >= args.module_names.len) return SourceMap.Mapping.no_name;
    if (local < indices.len and indices[local] != SourceMap.Mapping.no_name) return indices[local];
    const global = try args.sm.addName(args.module_names[local]);
    if (local < indices.len) indices[local] = global;
    return global;
}

/// Only the first point can coalesce with the previous module or prefix.
/// The same line and column offset applies to every point, so the order
/// and distinct positions established by codegen still hold after placement.
fn appendCodegenLine(args: ModuleMappingArgs, start: TextPosition, source: u32, indices: []u32) !void {
    const sm = args.sm;
    var first = start.place(args.maps[0]);
    first.source_index = source;
    first.name_index = try mappedName(args, indices, first);
    try sm.addMapping(first);

    const rest = args.maps[1..];
    const dst = sm.mappings.unusedCapacitySlice()[0..rest.len];
    for (rest, dst) |m, *out| {
        std.debug.assert(m.generated_line == 0 and m.source_index == 0);
        out.* = .{
            .generated_line = start.line,
            .generated_column = start.column + m.generated_column,
            .source_index = source,
            .original_line = m.original_line,
            .original_column = m.original_column,
            .name_index = try mappedName(args, indices, m),
        };
    }
    // Name interning can fail. Publish the tail and its cursor together.
    sm.mappings.items.len += rest.len;
    sm.last_gen_line = start.line;
    sm.last_gen_col = dst[rest.len - 1].generated_column;
}

/// Keep both ends of every strictly increasing run on the builder's normal
/// path. Only interior points can neither merge with a neighbour nor change
/// the sorted flag. The end point publishes the final cursor for the run.
fn appendIdentityPoints(args: ModuleMappingArgs, start: TextPosition, source: u32, indices: []u32) !void {
    const sm = args.sm;
    var rising = false;
    var pending: usize = 0;
    for (args.maps, 0..) |m, i| {
        var point = start.place(m);
        point.source_index = source;
        point.name_index = try mappedName(args, indices, m);
        const next_rises = i + 1 < args.maps.len and SourceMap.Mapping.lessThan({}, m, args.maps[i + 1]);
        if (rising and next_rises) {
            // Leave the run uncommitted if interning a later name fails.
            sm.mappings.unusedCapacitySlice()[pending] = point;
            pending += 1;
        } else {
            sm.mappings.items.len += pending;
            pending = 0;
            try sm.addMapping(point);
        }
        rising = next_rises;
    }
    std.debug.assert(pending == 0);
}

/// codegen mapping 한 개를 resolve → addMapping 로 emit. body 와 tail loop 에서 공유.
inline fn emitResolvedMapping(
    args: ModuleMappingArgs,
    resolver: *MappingResolver,
    indices: []u32,
    m: SourceMap.Mapping,
) !ResolvedMapping {
    const r = try resolver.resolve(m);
    const name = try mappedName(args, indices, m);
    const placed = args.codeStart().place(m);
    try args.sm.addMapping(.{
        .generated_line = placed.generated_line,
        .generated_column = placed.generated_column,
        .source_index = r.source_idx,
        .original_line = r.line,
        .original_column = r.column,
        .name_index = name,
    });
    return r;
}

/// `addModuleMappings` 가 매 mapping 마다 source_idx + 원본 line/column 을 결정할 때 쓰는
/// resolver. plugin source map 이 없으면 identity (mapping 의 값 그대로), 있으면
/// chain 을 타고 trace.
const ResolvedMapping = struct {
    source_idx: u32,
    line: u32,
    column: u32,
};

const MappingResolver = union(enum) {
    identity: u32,
    traced: TraceResolver,

    fn init(args: ModuleMappingArgs) !MappingResolver {
        if (args.plugin_source_maps.len == 0) {
            const idx = if (args.borrow_source)
                try args.sm.addBorrowedSource(args.module_id)
            else
                try args.sm.addSource(args.module_id);
            if (args.sources_content and args.source.len > 0) {
                if (args.borrow_source)
                    try args.sm.addBorrowedSourceContent(args.source)
                else
                    try args.sm.addSourceContent(args.source);
            }
            return .{ .identity = idx };
        }
        // Trace results can point into temporary parsed maps.
        return .{ .traced = try TraceResolver.init(args.sm, args.module_id, args.source, args.plugin_source_maps, args.sources_content) };
    }

    fn deinit(self: *MappingResolver) void {
        switch (self.*) {
            .identity => {},
            .traced => |*tr| tr.deinit(),
        }
    }

    fn resolve(self: *MappingResolver, m: SourceMap.Mapping) !ResolvedMapping {
        switch (self.*) {
            .identity => |idx| return .{ .source_idx = idx, .line = m.original_line, .column = m.original_column },
            .traced => |*tr| return tr.resolve(m),
        }
    }
};

const TraceResolver = struct {
    sm: *SourceMap.SourceMapBuilder,
    module_id: []const u8,
    fallback_source: []const u8,
    parsed_maps: std.ArrayList(source_map_trace.ParsedMap),
    source_cache: std.StringHashMapUnmanaged(u32) = .empty,
    sources_content: bool,

    fn init(
        sm: *SourceMap.SourceMapBuilder,
        module_id: []const u8,
        source: []const u8,
        plugin_source_maps: []const []const u8,
        sources_content: bool,
    ) !TraceResolver {
        var parsed_maps: std.ArrayList(source_map_trace.ParsedMap) = .empty;
        errdefer {
            for (parsed_maps.items) |*parsed| parsed.deinit();
            parsed_maps.deinit(sm.allocator);
        }
        for (plugin_source_maps) |source_map_json| {
            try parsed_maps.append(sm.allocator, try source_map_trace.parse(sm.allocator, source_map_json));
        }
        return .{
            .sm = sm,
            .module_id = module_id,
            .fallback_source = source,
            .parsed_maps = parsed_maps,
            .source_cache = .empty,
            .sources_content = sources_content,
        };
    }

    fn deinit(self: *TraceResolver) void {
        for (self.parsed_maps.items) |*parsed| parsed.deinit();
        self.parsed_maps.deinit(self.sm.allocator);
        self.source_cache.deinit(self.sm.allocator);
    }

    fn resolve(self: *TraceResolver, m: SourceMap.Mapping) !ResolvedMapping {
        if (source_map_trace.trace(self.parsed_maps.items, m.original_line, m.original_column)) |hit| {
            const idx = try self.ensureSource(hit.source, hit.source_content);
            return .{ .source_idx = idx, .line = hit.line, .column = hit.column };
        }
        const idx = try self.ensureSource(self.module_id, self.fallback_source);
        return .{ .source_idx = idx, .line = m.original_line, .column = m.original_column };
    }

    /// `source_name` 첫 등장 시 `sm.addSource` + (옵션) sourcesContent 등록 + cache. 이후엔 cache hit.
    fn ensureSource(self: *TraceResolver, source_name: []const u8, source_content: ?[]const u8) !u32 {
        if (self.source_cache.get(source_name)) |idx| return idx;
        const idx = try self.sm.addSource(source_name);
        if (self.sources_content) {
            try self.sm.addSourceContent(source_content orelse "");
        }
        try self.source_cache.put(self.sm.allocator, source_name, idx);
        return idx;
    }
};

/// 모듈 경로를 dev bundle용 ID로 변환.
/// root_dir이 있으면 상대 경로, 없으면 절대 경로 그대로 사용.
pub fn makeModuleId(path: []const u8, root_dir: ?[]const u8) []const u8 {
    const root = root_dir orelse return path;
    if (root.len == 0) return path;

    // root_dir prefix를 제거하여 상대 경로 생성
    if (std.mem.startsWith(u8, path, root)) {
        var rel = path[root.len..];
        // 선행 '/' 제거
        if (rel.len > 0 and rel[0] == '/') rel = rel[1..];
        if (rel.len > 0) return rel;
    }

    // root_dir 밖의 경로 (monorepo node_modules 등):
    // 공통 prefix를 찾아 ../로 시작하는 상대 경로 생성 대신,
    // 절대 경로에서 node_modules 이후 부분만 추출
    if (std.mem.indexOf(u8, path, "/node_modules/")) |nm_pos| {
        return path[nm_pos + 1 ..]; // "node_modules/..." 반환
    }

    return path;
}

// ============================================================
// Tests
// ============================================================

const testing = std.testing;

test "addModuleMappings codegen line keeps ties, first-use names and the next cursor" {
    const Check = struct {
        fn run(a: std.mem.Allocator) !void {
            var local = SourceMap.SourceMapBuilder.init(a);
            defer local.deinit();
            // Same generated column with different originals must survive.
            // The following exact duplicate adds the name to its predecessor.
            for ([_]u32{ 1, 2, 2, 3, 4, 5 }, 0..) |col, i| {
                try local.addMapping(.{
                    .generated_line = 0,
                    .generated_column = if (col <= 2) 2 else col,
                    .original_line = 1,
                    .original_column = col,
                    .name_index = switch (i) {
                        2, 4 => 1,
                        3 => 0,
                        else => SourceMap.Mapping.no_name,
                    },
                });
            }
            try testing.expectEqual(5, local.mappings.items.len);
            var fast = SourceMap.SourceMapBuilder.init(a);
            defer fast.deinit();
            var reference = SourceMap.SourceMapBuilder.init(a);
            defer reference.deinit();
            for ([_]*SourceMap.SourceMapBuilder{ &fast, &reference }) |sm| {
                _ = try sm.addSource("prior.js");
                try sm.addMapping(.{ .generated_line = 2, .generated_column = 1, .original_line = 0, .original_column = 0 });
                try addModuleMappings(.{
                    .sm = sm,
                    .module_id = "entry.js",
                    .source = "",
                    .maps = local.mappings.items,
                    .codegen_line = sm == &fast,
                    .module_names = &.{ "second", "first" },
                    .start = .{ .line = 2, .column = 10 },
                    .sources_content = false,
                    .pre_lines = 0,
                    .total_code_lines = 0,
                    .post_lines = 0,
                });
                try testing.expect(sm.is_sorted);
                try testing.expectEqual(15, sm.last_gen_col);
                try testing.expectEqualStrings("first", sm.names.items[0]);
                try sm.addMapping(.{ .generated_line = 2, .generated_column = 14, .original_line = 0, .original_column = 0 });
                try testing.expect(!sm.is_sorted);
            }
            try testing.expectEqualSlices(SourceMap.Mapping, reference.mappings.items, fast.mappings.items);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{});
}

test "addModuleMappings ordered runs match per-point insertion across ties, gaps and reversals" {
    const Mapping = SourceMap.Mapping;
    for ([_][]const u32{
        &.{ 0, 1, 2 },
        &.{ 1, 2, 3, 3, 3, 3, 4, 5, 8, 11 },
        &.{ 0, 1, 2, 5, 4, 7, 8, 9, 3, 4, 5 },
        &.{ 2, 3, 7, 8, 8, 9, 11, 12, 14, 15, 18, 22 },
    }, 0..) |columns, run| {
        var points: [12]Mapping = undefined;
        for (columns, 0..) |column, i| points[i] = .{
            .generated_line = if (run == 3 and i >= 6) 1 else 0,
            .generated_column = column,
            .source_index = 55,
            .original_line = 7,
            .original_column = if (i == 5) 999 else column,
            .name_index = switch (i) {
                2 => Mapping.no_name,
                3 => 1,
                4 => 2,
                6 => 77,
                else => 0,
            },
        };
        var fast = SourceMap.SourceMapBuilder.init(testing.allocator);
        defer fast.deinit();
        var reference = SourceMap.SourceMapBuilder.init(testing.allocator);
        defer reference.deinit();
        for ([_]*SourceMap.SourceMapBuilder{ &fast, &reference }) |sm| {
            _ = try sm.addSource("previous.js");
            _ = try sm.addName("previous");
            try sm.addMapping(.{ .generated_line = 4, .generated_column = 12, .original_line = 8, .original_column = 3 });
            // Line zero always has a point or a prefix here. Counting that
            // line forces the general loop without creating any gap points.
            try addModuleMappings(.{
                .sm = sm,
                .module_id = "entry.js",
                .source = "",
                .maps = points[0..columns.len],
                .module_names = &.{ "재사용", "first", "second" },
                .start = .{ .line = 4, .column = 12 },
                .sources_content = false,
                .pre_lines = if (run == 3) 2 else 0,
                .total_code_lines = if (sm == &reference) 1 else 0,
                .post_lines = 0,
            });
        }
        try testing.expectEqual(reference.is_sorted, fast.is_sorted);
        try testing.expectEqual(reference.last_gen_line, fast.last_gen_line);
        try testing.expectEqual(reference.last_gen_col, fast.last_gen_col);
        try testing.expectEqualSlices(Mapping, reference.mappings.items, fast.mappings.items);
        try testing.expectEqualStrings(try reference.generateJSON("out.js"), try fast.generateJSON("out.js"));
    }
}

test "addModuleMappings remaps repeated names in first-use order across modules" {
    const Check = struct {
        fn run(a: std.mem.Allocator) !void {
            var sm = SourceMap.SourceMapBuilder.init(a);
            defer sm.deinit();
            _ = try sm.addName("existing");
            var names: [66][]const u8 = @splat("unused");
            names[0] = "existing";
            names[64] = "first";
            names[65] = "last";
            var points: [70]SourceMap.Mapping = undefined;
            for (&points, 0..) |*point, i| point.* = .{
                .generated_line = 0,
                .generated_column = @intCast(i),
                .original_line = 1,
                .original_column = @intCast(i),
                .name_index = switch (i) {
                    0 => 64,
                    1 => 0,
                    2 => 65,
                    3 => 99,
                    else => 64,
                },
            };
            var scratch: std.ArrayList(u32) = .empty;
            defer scratch.deinit(a);
            var args: ModuleMappingArgs = .{
                .sm = &sm,
                .module_id = "mod.js",
                .source = "",
                .maps = &points,
                .module_names = &names,
                .name_scratch = &scratch,
                .start = .{ .line = 7 },
                .sources_content = false,
                .pre_lines = 0,
                .total_code_lines = 0,
                .post_lines = 0,
            };
            try addModuleMappings(args);
            try testing.expectEqual(3, sm.names.items.len);
            try testing.expectEqualStrings("first", sm.names.items[1]);
            try testing.expectEqualStrings("last", sm.names.items[2]);
            for (sm.mappings.items, 0..) |point, i|
                try testing.expectEqual(@as(?u32, switch (i) {
                    1 => 0,
                    2 => 2,
                    3 => null,
                    else => 1,
                }), point.nameIndex());
            const storage = scratch.items.ptr;
            names[64] = "other";
            args.module_id = "another.js";
            args.start.line += 1;
            try addModuleMappings(args);
            try testing.expect(storage == scratch.items.ptr);
            try testing.expectEqual(4, sm.names.items.len);
            try testing.expectEqualStrings("other", sm.names.items[3]);
            try testing.expectEqual(3, sm.mappings.items[points.len].nameIndex().?);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{});
}

test "addModuleMappings: codegen body 의 내부 빈 줄 (gap) 도 직전 orig 로 채워진다 (#2651)" {
    var sm = SourceMap.SourceMapBuilder.init(testing.allocator);
    defer sm.deinit();

    // codegen output 6 줄 가정. 줄 0,2,5 만 mapping 존재 (1,3,4 = blank).
    const maps = [_]SourceMap.Mapping{
        .{ .generated_line = 0, .generated_column = 0, .original_line = 10, .original_column = 0 },
        .{ .generated_line = 2, .generated_column = 0, .original_line = 12, .original_column = 0 },
        .{ .generated_line = 5, .generated_column = 0, .original_line = 15, .original_column = 0 },
    };

    try addModuleMappings(.{
        .sm = &sm,
        .module_id = "src/foo.ts",
        .source = "// dummy source",
        .maps = &maps,
        .start = .{ .line = 100 },
        .sources_content = false,
        .pre_lines = 0,
        .total_code_lines = 6,
        .post_lines = 0,
    });

    // generated_line 100~105 (base + 0~5) 모두 mapping 존재해야 함.
    var has_line = std.AutoHashMap(u32, u32).init(testing.allocator);
    defer has_line.deinit();
    for (sm.mappings.items) |m| {
        try has_line.put(m.generated_line, m.original_line);
    }
    try testing.expectEqual(@as(u32, 10), has_line.get(100).?);
    try testing.expectEqual(@as(u32, 10), has_line.get(101).?); // gap, prev = 10
    try testing.expectEqual(@as(u32, 12), has_line.get(102).?);
    try testing.expectEqual(@as(u32, 12), has_line.get(103).?); // gap, prev = 12
    try testing.expectEqual(@as(u32, 12), has_line.get(104).?); // gap, prev = 12
    try testing.expectEqual(@as(u32, 15), has_line.get(105).?);
}

test "addModuleMappings: 첫 매핑 이전의 wrap header 줄들도 first_orig 로 채워진다 (#2651)" {
    var sm = SourceMap.SourceMapBuilder.init(testing.allocator);
    defer sm.deinit();

    // 줄 0,1 = wrap header (no codegen mapping). 줄 2 부터 mapping 시작.
    const maps = [_]SourceMap.Mapping{
        .{ .generated_line = 2, .generated_column = 0, .original_line = 5, .original_column = 0 },
        .{ .generated_line = 3, .generated_column = 0, .original_line = 6, .original_column = 0 },
    };

    try addModuleMappings(.{
        .sm = &sm,
        .module_id = "src/foo.ts",
        .source = "",
        .maps = &maps,
        .start = .{ .line = 0 },
        .sources_content = false,
        .pre_lines = 0,
        .total_code_lines = 4, // wrap header 2 + body 2
        .post_lines = 0,
    });

    var has_line = std.AutoHashMap(u32, u32).init(testing.allocator);
    defer has_line.deinit();
    for (sm.mappings.items) |m| {
        try has_line.put(m.generated_line, m.original_line);
    }
    try testing.expectEqual(@as(u32, 5), has_line.get(0).?); // header → first_orig
    try testing.expectEqual(@as(u32, 5), has_line.get(1).?); // header → first_orig
    try testing.expectEqual(@as(u32, 5), has_line.get(2).?);
    try testing.expectEqual(@as(u32, 6), has_line.get(3).?);
}

test "addModuleMappings: tail (마지막 mapping 이후 wrap closing brace) 영역도 채워진다 (#2648 + #2651)" {
    var sm = SourceMap.SourceMapBuilder.init(testing.allocator);
    defer sm.deinit();

    // 줄 0 만 mapping. 줄 1,2,3 = wrap closing brace 등 boilerplate.
    const maps = [_]SourceMap.Mapping{
        .{ .generated_line = 0, .generated_column = 0, .original_line = 7, .original_column = 0 },
    };

    try addModuleMappings(.{
        .sm = &sm,
        .module_id = "src/foo.ts",
        .source = "",
        .maps = &maps,
        .start = .{ .line = 0 },
        .sources_content = false,
        .pre_lines = 0,
        .total_code_lines = 4,
        .post_lines = 0,
    });

    var has_line = std.AutoHashMap(u32, u32).init(testing.allocator);
    defer has_line.deinit();
    for (sm.mappings.items) |m| {
        try has_line.put(m.generated_line, m.original_line);
    }
    try testing.expectEqual(@as(u32, 7), has_line.get(0).?);
    try testing.expectEqual(@as(u32, 7), has_line.get(1).?); // tail
    try testing.expectEqual(@as(u32, 7), has_line.get(2).?); // tail
    try testing.expectEqual(@as(u32, 7), has_line.get(3).?); // tail
}

test "addModuleMappings: pre/post (region/endregion marker) + 내부 gap 동시 cover" {
    var sm = SourceMap.SourceMapBuilder.init(testing.allocator);
    defer sm.deinit();

    // layout:
    //   line 0      = //#region marker (pre_lines=1)
    //   line 1,2,3  = body. line 1,3 mapped. line 2 gap.
    //   line 4      = //#endregion marker (post_lines=1)
    const maps = [_]SourceMap.Mapping{
        .{ .generated_line = 0, .generated_column = 0, .original_line = 20, .original_column = 0 },
        .{ .generated_line = 2, .generated_column = 0, .original_line = 22, .original_column = 0 },
    };

    try addModuleMappings(.{
        .sm = &sm,
        .module_id = "src/foo.ts",
        .source = "",
        .maps = &maps,
        .start = .{ .line = 0 },
        .sources_content = false,
        .pre_lines = 1, // region marker
        .total_code_lines = 3, // body
        .post_lines = 1, // endregion marker
    });

    var has_line = std.AutoHashMap(u32, u32).init(testing.allocator);
    defer has_line.deinit();
    for (sm.mappings.items) |m| {
        try has_line.put(m.generated_line, m.original_line);
    }
    // generated_line 0 = pre_lines region → first_orig = 20
    try testing.expectEqual(@as(u32, 20), has_line.get(0).?);
    // generated_line 1 = body line 0 (offset by pre_lines=1) → mapping[0] = 20
    try testing.expectEqual(@as(u32, 20), has_line.get(1).?);
    // generated_line 2 = body line 1 → gap, prev = 20
    try testing.expectEqual(@as(u32, 20), has_line.get(2).?);
    // generated_line 3 = body line 2 → mapping[1] = 22
    try testing.expectEqual(@as(u32, 22), has_line.get(3).?);
    // generated_line 4 = post_lines endregion → last_orig = 22
    try testing.expectEqual(@as(u32, 22), has_line.get(4).?);
}

test "addModuleMappings: maps 가 비어있으면 아무 mapping 도 추가 안 됨" {
    var sm = SourceMap.SourceMapBuilder.init(testing.allocator);
    defer sm.deinit();

    try addModuleMappings(.{
        .sm = &sm,
        .module_id = "src/foo.ts",
        .source = "",
        .maps = &.{}, // empty maps
        .start = .{ .line = 0 },
        .sources_content = false,
        .pre_lines = 1,
        .total_code_lines = 5,
        .post_lines = 1,
    });

    // empty mapping 입력은 source 등록도 하지 않고 빠져나간다.
    try testing.expectEqual(@as(usize, 0), sm.mappings.items.len);
}

test "addModuleMappings borrows only stable graph sources and owns traced and deferred sources" {
    var backing = testing.FailingAllocator.init(testing.allocator, .{});
    var sm = SourceMap.SourceMapBuilder.init(backing.allocator());
    const graph_text = try testing.allocator.alloc(u8, 128 * 1024);
    defer testing.allocator.free(graph_text);
    @memset(graph_text, 'a');
    defer sm.deinit();

    var args = ModuleMappingArgs{
        .sm = &sm,
        .module_id = "graph.js",
        .source = graph_text,
        .borrow_source = true,
        .maps = &.{.{ .generated_line = 0, .generated_column = 0, .original_line = 0, .original_column = 0 }},
        .start = .{},
        .sources_content = true,
        .pre_lines = 0,
        .total_code_lines = 1,
        .post_lines = 0,
    };
    try addModuleMappings(args);
    try testing.expect(backing.allocated_bytes < graph_text.len);
    try testing.expect(args.module_id.ptr == sm.sources.items[0].ptr);
    try testing.expectEqual(graph_text.ptr, sm.source_contents.items[0].text.ptr);

    args.start.line = 1;
    args.module_id = "plugin.js";
    args.plugin_source_maps = &.{
        \\{"version":3,"sources":["original.ts"],"sourcesContent":["from plugin\\n"],"names":[],"mappings":"AAAA"}
    };
    try addModuleMappings(args);

    var temporary = "temporary".*;
    args.start.line = 2;
    var temporary_path = "later.js".*;
    args.module_id = &temporary_path;
    args.source = &temporary;
    args.plugin_source_maps = &.{};
    args.borrow_source = false;
    try addModuleMappings(args);
    @memset(&temporary_path, 'x');
    @memset(&temporary, 'x');

    const json = try sm.generateJSON("out.js");
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const paths = parsed.value.object.get("sources").?.array.items;
    try testing.expectEqual(3, paths.len);
    try testing.expectEqualStrings("graph.js", paths[0].string);
    try testing.expectEqualStrings("original.ts", paths[1].string);
    try testing.expectEqualStrings("later.js", paths[2].string);
    const contents = parsed.value.object.get("sourcesContent").?.array.items;
    try testing.expectEqual(3, contents.len);
    try testing.expectEqualStrings(graph_text, contents[0].string);
    try testing.expectEqualStrings("from plugin\\n", contents[1].string);
    try testing.expectEqualStrings("temporary", contents[2].string);
}
