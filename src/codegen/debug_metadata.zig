//! Source-map and function-map helpers for codegen.

const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const NodeIndex = ast_mod.NodeIndex;
const Ast = ast_mod.Ast;
const Span = @import("../lexer/token.zig").Span;
const Mapping = @import("sourcemap.zig").Mapping;
const writer_mod = @import("writer.zig");

pub fn addSourceFile(self: anytype, source_name: []const u8) !void {
    if (self.sm_builder) |*sm| {
        _ = try sm.addSource(source_name);
        if (self.options.sources_content) {
            try sm.addSourceContent(self.ast.source);
        }
    }
}

pub fn generateSourceMap(self: anytype, output_file: []const u8) !?[]const u8 {
    if (self.sm_builder) |*sm| {
        return try sm.generateJSON(output_file);
    }
    return null;
}

pub fn generateSourceMapWithFunctionMap(self: anytype, output_file: []const u8) !?[]const u8 {
    const sm = &(self.sm_builder orelse return null);
    if (self.fn_map_builder) |*fm| {
        return try sm.generateJSONWithFunctionMap(self.allocator, output_file, fm);
    }
    return try sm.generateJSON(output_file);
}

pub fn addSourceMapping(self: anytype, span: Span) !void {
    if (self.sm_builder) |*sm| {
        // 합성 노드 (string_table 참조) 와 zero-width span 은 발행 안 함 (zero span 도 포함).
        // 호출자가 emitter 첫 줄에서 부담 없이 호출하도록 가드 일원화.
        if (span.start & Ast.STRING_TABLE_BIT != 0) return;
        if (span.start == span.end) return;
        // (C1 도구 보강 + review P1) 가드 통과 후에 측정 시작 — 발행 안 할 mapping 호출도
        // Timer.start + atomicAdd cost 지불하던 회귀 차단. JSX/TS 합성 span 비율 높은 입력
        // 에서 noise 큰 폭 감소.
        var scope = @import("../profile.zig").begin(.codegen_sm_add);
        defer scope.end();
        const lc = getOriginalLineColumn(self, span.start);
        try sm.addMapping(.{
            .generated_line = self.gen_line,
            .generated_column = self.gen_col,
            .source_index = 0,
            .original_line = lc.line,
            .original_column = lc.column,
        });
    }
}

/// mangler 가 rename 한 식별자 emit 직전 호출. 원본 이름을 names 배열에 등록하고
/// mapping 의 name_index 로 참조 — Sentry / DevTools 가 minified `f` → 원본
/// `calculateTotalPrice` 복원 가능. `original_name` 이 비어있거나 합성 span 이면
/// 일반 매핑으로 fallback (이름 없이).
pub fn addSourceMappingWithName(self: anytype, span: Span, original_name: []const u8) !void {
    if (self.sm_builder) |*sm| {
        if (span.start & Ast.STRING_TABLE_BIT != 0) return;
        if (span.start == span.end) return;
        const lc = getOriginalLineColumn(self, span.start);
        const name_idx: u32 = if (original_name.len > 0)
            try sm.addName(original_name)
        else
            Mapping.no_name;
        try sm.addMapping(.{
            .generated_line = self.gen_line,
            .generated_column = self.gen_col,
            .source_index = 0,
            .original_line = lc.line,
            .original_column = lc.column,
            .name_index = name_idx,
        });
    }
}

fn getOriginalLineColumn(self: anytype, offset: u32) struct { line: u32, column: u32 } {
    const offsets = self.line_offsets;
    if (offsets.len == 0) return .{ .line = 0, .column = offset };
    const line_idx = sourceLine(offsets, self.sm_col_line, offset);
    return .{
        .line = line_idx,
        .column = originalColumn(self, line_idx, offsets[line_idx], offset),
    };
}

// Nodes in output order usually share a line or step onto the next one.
// Transforms can move a node arbitrarily far, in either direction.
fn sourceLine(offsets: []const u32, previous: u32, offset: u32) u32 {
    if (previous < offsets.len and offset >= offsets[previous]) {
        const next = previous + 1;
        if (next == offsets.len or offset < offsets[next]) return previous;
        if (next + 1 == offsets.len or offset < offsets[next + 1]) return next;
    }
    var lo: u32 = 0;
    var hi: u32 = @intCast(offsets.len);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (offsets[mid] <= offset) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return if (lo > 0) lo - 1 else 0;
}

/// 줄 머리부터 offset 까지의 UTF-16 열. 소스맵 v3 의 열 단위다 — 바이트로
/// 세면 한글·이모지가 앞에 있는 줄에서 열이 부풀어 엉뚱한 칸을 짚는다.
///
/// 같은 줄을 앞에서 뒤로 훑는 일이 잦아(한 줄에 매핑이 여럿) 마지막으로 센
/// 자리를 기억해 두고 거기서부터 이어 센다. 줄이 바뀌거나 뒤로 가면 다시 센다.
fn originalColumn(self: anytype, line_idx: u32, line_start: u32, offset: u32) u32 {
    const src = self.ast.source;
    const end = @min(offset, @as(u32, @intCast(src.len)));
    if (end <= line_start) return 0;
    var from = line_start;
    var col: u32 = 0;
    if (self.sm_col_line == line_idx) {
        if (self.sm_col_off <= end) {
            from = self.sm_col_off;
            col = self.sm_col_val;
        } else if (self.sm_col_off - end < end - line_start) {
            // A short backwards step in a minified dependency should not
            // scan the entire line again. Each byte contributes independently.
            col = self.sm_col_val;
            for (src[end..self.sm_col_off]) |c| col -= writer_mod.utf16Units(c);
            from = end;
        }
    }
    for (src[from..end]) |c| col += writer_mod.utf16Units(c);
    self.sm_col_line = line_idx;
    self.sm_col_off = end;
    self.sm_col_val = col;
    return col;
}

test "source map cursor handles backwards UTF-16 steps and reordered lines" {
    const source = "a\n0123456789한🙂zz\n\nend";
    const last: u32 = source.len - 3;
    const Probe = struct {
        ast: struct { source: []const u8 },
        line_offsets: []const u32,
        sm_col_line: u32 = std.math.maxInt(u32),
        sm_col_off: u32 = 0,
        sm_col_val: u32 = 0,
    };
    var cg = Probe{ .ast = .{ .source = source }, .line_offsets = &.{ 0, 2, last - 1, last } };
    for ([_]u32{ 1, 2, 19, 15, 12, 20, last, last + 3, last - 1, 1, last + 1, 0, 2, 19 }) |offset| {
        const actual = getOriginalLineColumn(&cg, offset);
        const before = source[0..offset];
        try std.testing.expectEqual(std.mem.count(u8, before, "\n"), actual.line);
        try std.testing.expectEqual(writer_mod.trailingColumn(before), actual.column);
    }
}

pub fn fnMapEnter(self: anytype, name: []const u8) !void {
    if (self.fn_map_builder == null) return;
    const interned = try self.fn_map_builder.?.internedName(name);
    try self.fn_name_stack.append(self.allocator, interned);
    errdefer _ = self.fn_name_stack.pop();
    try self.fn_map_builder.?.push(.{
        .name = interned,
        .line = self.gen_line + 1,
        .column = self.gen_col,
    });
}

pub fn fnMapExit(self: anytype) !void {
    if (self.fn_map_builder == null) return;
    if (self.fn_name_stack.items.len == 0) return;
    _ = self.fn_name_stack.pop();
    if (self.fn_name_stack.items.len == 0) return;
    const parent = self.fn_name_stack.items[self.fn_name_stack.items.len - 1];
    try self.fn_map_builder.?.push(.{
        .name = parent,
        .line = self.gen_line + 1,
        .column = self.gen_col,
    });
}

pub fn isFunctionLike(self: anytype, idx: NodeIndex) bool {
    if (idx.isNone()) return false;
    return switch (self.ast.getNode(idx).tag) {
        .function_declaration, .function_expression, .function, .arrow_function_expression, .class_declaration, .class_expression => true,
        else => false,
    };
}

pub fn resolveMemberLeafName(self: anytype, idx: NodeIndex) !?[]u8 {
    if (idx.isNone()) return null;
    const n = self.ast.getNode(idx);
    return switch (n.tag) {
        .identifier_reference, .assignment_target_identifier, .binding_identifier => try self.allocator.dupe(u8, self.ast.getText(n.data.string_ref)),
        .static_member_expression => blk: {
            const e = n.data.extra;
            if (!self.ast.hasExtra(e, 2)) break :blk null;
            const property = self.ast.readExtraNode(e, 1);
            break :blk try self.ast.staticKeyName(self.allocator, property);
        },
        .computed_member_expression => blk: {
            const e = n.data.extra;
            if (!self.ast.hasExtra(e, 2)) break :blk null;
            const property = self.ast.readExtraNode(e, 1);
            break :blk try self.ast.staticKeyName(self.allocator, property);
        },
        else => null,
    };
}

fn resolveParentClassName(self: anytype) ?[]const u8 {
    const stack = self.fn_name_stack.items;
    if (stack.len == 0) return null;
    const top = stack[stack.len - 1];
    if (std.mem.eql(u8, top, "<global>") or std.mem.eql(u8, top, "<anonymous>")) return null;
    return top;
}

pub fn resolveMethodName(self: anytype, key: NodeIndex, flags: u32) ![]u8 {
    const is_getter = flags & ast_mod.MethodFlags.is_getter != 0;
    const is_setter = flags & ast_mod.MethodFlags.is_setter != 0;
    const is_static = flags & ast_mod.MethodFlags.is_static != 0;
    const sep: []const u8 = if (is_static) "." else "#";

    const raw_owned: []u8 = (try self.ast.staticKeyName(self.allocator, key)) orelse
        try self.allocator.dupe(u8, "<anonymous>");
    defer self.allocator.free(raw_owned);
    const raw: []const u8 = raw_owned;

    if (std.mem.eql(u8, raw, "constructor")) {
        const parent = resolveParentClassName(self);
        return try self.allocator.dupe(u8, parent orelse "constructor");
    }

    const class_name = resolveParentClassName(self);

    if (is_getter) {
        return if (class_name) |cn|
            std.fmt.allocPrint(self.allocator, "{s}{s}get__{s}", .{ cn, sep, raw })
        else
            std.fmt.allocPrint(self.allocator, "get__{s}", .{raw});
    }
    if (is_setter) {
        return if (class_name) |cn|
            std.fmt.allocPrint(self.allocator, "{s}{s}set__{s}", .{ cn, sep, raw })
        else
            std.fmt.allocPrint(self.allocator, "set__{s}", .{raw});
    }
    return if (class_name) |cn|
        std.fmt.allocPrint(self.allocator, "{s}{s}{s}", .{ cn, sep, raw })
    else
        try self.allocator.dupe(u8, raw);
}
