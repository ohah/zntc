const std = @import("std");
const mangler = @import("mangler.zig");
const base54 = mangler.base54;
const isReservedOrGlobal = mangler.isReservedOrGlobal;
const Scope = @import("../semantic/scope.zig").Scope;
const Symbol = @import("../semantic/symbol.zig").Symbol;
const SymbolKind = @import("../semantic/symbol.zig").SymbolKind;

test "base54: basic encoding" {
    var buf: [8]u8 = undefined;
    // 0 -> "e" (첫 번째 BASE54_CHARS 문자)
    try std.testing.expectEqualStrings("e", base54(0, &buf));
    // 1 -> "t"
    try std.testing.expectEqualStrings("t", base54(1, &buf));
    // 53 -> "$" (마지막 1글자)
    try std.testing.expectEqualStrings("$", base54(53, &buf));
    // 54 -> "ee" (2글자 시작)
    const two = base54(54, &buf);
    try std.testing.expect(two.len == 2);
    try std.testing.expect(two[0] == 'e');
}

test "#4819 namespace IIFE parameters receive final names by SymbolId" {
    const allocator = std.testing.allocator;
    const Span = @import("../lexer/token.zig").Span;

    var root_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer root_map.deinit(allocator);
    try root_map.put(allocator, "outer", 0);
    var namespace_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer namespace_map.deinit(allocator);
    try namespace_map.put(allocator, "_N", 1);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ root_map, namespace_map };
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = true, .symbol_count = 1 },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .function, .is_strict = true, .symbol_count = 1 },
    };
    var symbols = [_]Symbol{
        .{
            .name = .{ .start = 0, .end = 5 },
            .scope_id = @fromBackingInt(@intCast(0)),
            .origin_scope = @fromBackingInt(@intCast(0)),
            .kind = .variable_const,
            .declaration_span = Span{ .start = 0, .end = 5 },
            .reference_count = 10,
        },
        .{
            .name = .{ .start = 0, .end = 0 },
            .scope_id = @fromBackingInt(@intCast(1)),
            .origin_scope = @fromBackingInt(@intCast(1)),
            .kind = .parameter,
            .declaration_span = Span{ .start = 0, .end = 0 },
            .synthetic_kind = .namespace_iife_parameter,
            .synthetic_name = "_N",
        },
    };
    var namespace_result = try mangler.mangle(allocator, .{
        .scopes = &scopes,
        .symbols = &symbols,
        .scope_maps = &scope_maps,
        .references = &.{},
        .source = "outer",
    });
    defer namespace_result.deinit();
    try std.testing.expectEqual(@as(usize, 2), namespace_result.stats.slot_count);
    const outer_name = namespace_result.renames.get(0) orelse return error.MissingRename;
    const parameter_name = namespace_result.renames.get(1) orelse return error.MissingRename;
    // It is used ten times, and no reference says where.
    try std.testing.expectEqualStrings("e", outer_name);
    try std.testing.expectEqualStrings("t", parameter_name);
}

test "#4819 enum IIFE parameters receive final names by SymbolId" {
    const allocator = std.testing.allocator;
    const Span = @import("../lexer/token.zig").Span;

    var root_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer root_map.deinit(allocator);
    try root_map.put(allocator, "outer", 0);
    var enum_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer enum_map.deinit(allocator);
    try enum_map.put(allocator, "_Self", 1);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ root_map, enum_map };
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = true, .symbol_count = 1 },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .function, .is_strict = true, .symbol_count = 1 },
    };
    const symbols = [_]Symbol{
        .{
            .name = .{ .start = 0, .end = 5 },
            .scope_id = @fromBackingInt(@intCast(0)),
            .origin_scope = @fromBackingInt(@intCast(0)),
            .kind = .variable_const,
            .declaration_span = Span{ .start = 0, .end = 5 },
        },
        .{
            .name = .{ .start = 0, .end = 0 },
            .scope_id = @fromBackingInt(@intCast(1)),
            .origin_scope = @fromBackingInt(@intCast(1)),
            .kind = .parameter,
            .declaration_span = Span{ .start = 0, .end = 0 },
            .synthetic_kind = .enum_iife_parameter,
            .synthetic_name = "_Self",
        },
    };
    var result = try mangler.mangle(allocator, .{
        .scopes = &scopes,
        .symbols = &symbols,
        .scope_maps = &scope_maps,
        .references = &.{},
        .source = "outer",
    });
    defer result.deinit();

    // The function does not use the variable around it, so both get the shortest name.
    try std.testing.expectEqualStrings("e", result.renames.get(1) orelse return error.MissingEnumParameterRename);
    try std.testing.expectEqualStrings("e", result.renames.get(0).?);
}

test "#4819 standalone runtime helper preamble receives final name by SymbolId" {
    const allocator = std.testing.allocator;
    const Span = @import("../lexer/token.zig").Span;

    var root_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer root_map.deinit(allocator);
    try root_map.put(allocator, "outerLong", 0);
    try root_map.put(allocator, "__extends", 1);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){root_map};
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = true, .symbol_count = 2 },
    };
    const symbols = [_]Symbol{
        .{
            .name = .{ .start = 0, .end = 9 },
            .scope_id = @fromBackingInt(@intCast(0)),
            .origin_scope = @fromBackingInt(@intCast(0)),
            .kind = .variable_const,
            .declaration_span = Span{ .start = 0, .end = 9 },
            .reference_count = 1,
        },
        .{
            .name = .{ .start = 0, .end = 0 },
            .scope_id = @fromBackingInt(@intCast(0)),
            .origin_scope = @fromBackingInt(@intCast(0)),
            .kind = .import_binding,
            .decl_flags = SymbolKind.import_binding.declFlags(),
            .declaration_span = Span{ .start = 0, .end = 0 },
            .reference_count = 4,
            .synthetic_kind = .runtime_helper_preamble,
            .synthetic_name = "__extends",
        },
    };
    var result = try mangler.mangle(allocator, .{
        .scopes = &scopes,
        .symbols = &symbols,
        .scope_maps = &scope_maps,
        .references = &.{},
        .source = "outerLong",
    });
    defer result.deinit();

    const renamed = result.renames.get(1) orelse return error.MissingRuntimeHelperRename;
    try std.testing.expect(!std.mem.eql(u8, renamed, "__extends"));
    try std.testing.expect(!std.mem.eql(u8, renamed, result.renames.get(0).?));
}

test "mangle does not give away a name that something else has" {
    const allocator = std.testing.allocator;
    const Span = @import("../lexer/token.zig").Span;

    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    defer reserved.deinit(allocator);
    try reserved.put(allocator, "e", {});
    var root_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer root_map.deinit(allocator);
    try root_map.put(allocator, "e", 0);
    var function_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer function_map.deinit(allocator);
    try function_map.put(allocator, "outer", 1);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ root_map, function_map };
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = true, .symbol_count = 1 },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .function, .is_strict = true, .symbol_count = 1 },
    };
    const symbols = [_]Symbol{
        .{
            .name = .{ .start = 0, .end = 1 },
            .scope_id = @fromBackingInt(@intCast(0)),
            .origin_scope = @fromBackingInt(@intCast(0)),
            .kind = .variable_const,
            .declaration_span = Span{ .start = 0, .end = 1 },
            .reference_count = 1,
        },
        .{
            .name = .{ .start = 1, .end = 6 },
            .scope_id = @fromBackingInt(@intCast(1)),
            .origin_scope = @fromBackingInt(@intCast(1)),
            .kind = .parameter,
            .declaration_span = Span{ .start = 1, .end = 6 },
            .reference_count = 1,
        },
    };
    var skip_symbols = try std.DynamicBitSet.initEmpty(allocator, symbols.len);
    defer skip_symbols.deinit();
    skip_symbols.set(0);

    var result = try mangler.mangle(allocator, .{
        .scopes = &scopes,
        .symbols = &symbols,
        .scope_maps = &scope_maps,
        .references = &.{},
        .source = "eouter",
        .skip_symbols = skip_symbols,
        .external_reserved = &reserved,
    });
    defer result.deinit();

    try std.testing.expect(result.renames.get(0) == null);
    try std.testing.expectEqualStrings("t", result.renames.get(1) orelse return error.MissingRename);
}

test "base54: every name of one letter can be given out" {
    var buf: [8]u8 = undefined;
    for (0..54) |i| try std.testing.expect(!isReservedOrGlobal(base54(@intCast(i), &buf)));
}

test "base54Number finds the number of a name" {
    var buf: [8]u8 = undefined;
    for (0..300_000) |i| try std.testing.expectEqual(@as(?u32, @intCast(i)), mangler.base54Number(base54(@intCast(i), &buf)));
    for ([_][]const u8{ "", "0a", "a-b", "é", "a.b", "longer" }) |name| try std.testing.expect(mangler.base54Number(name) == null);
}

test "base54Number distinguishes every initial and continuation byte" {
    for (0..256) |i| {
        const c: u8 = @intCast(i);
        const initial = std.ascii.isAlphabetic(c) or c == '_' or c == '$';
        try std.testing.expectEqual(initial, mangler.base54Number(&.{c}) != null);
        try std.testing.expectEqual(initial or std.ascii.isDigit(c), mangler.base54Number(&.{ 'e', c }) != null);
    }
}

test "isReservedOrGlobal" {
    try std.testing.expect(!isReservedOrGlobal(""));
    try std.testing.expect(!isReservedOrGlobal("reservedLongName"));
    try std.testing.expect(isReservedOrGlobal("do"));
    try std.testing.expect(isReservedOrGlobal("if"));
    try std.testing.expect(isReservedOrGlobal("in"));
    try std.testing.expect(isReservedOrGlobal("for"));
    try std.testing.expect(isReservedOrGlobal("var"));
    try std.testing.expect(isReservedOrGlobal("null"));
    try std.testing.expect(isReservedOrGlobal("true"));
    try std.testing.expect(isReservedOrGlobal("false"));
    try std.testing.expect(isReservedOrGlobal("this"));
    try std.testing.expect(isReservedOrGlobal("void"));
    try std.testing.expect(isReservedOrGlobal("class"));
    try std.testing.expect(isReservedOrGlobal("return"));
    try std.testing.expect(!isReservedOrGlobal("a"));
    try std.testing.expect(!isReservedOrGlobal("foo"));
    // #4312: strict mode(ESM) 에서 `eval` 은 BindingIdentifier 금지 → base54 가 배정 못 하게 reserve.
    try std.testing.expect(isReservedOrGlobal("eval"));
}

// #1618 / #1621: minify 모드에서 runtime helper 이름이 `$xx` 형태로 축약된다.
// base54가 사용자 심볼에 동일 이름을 배정하면 preamble 정의(`var $cj=...`, `var $tE=...`
// 등)를 덮어써 runtime 파괴. isReservedOrGlobal 에 전부 등록되어 nextBase54Name
// 가 자동 skip 해야 함.
// #1618 / #1621: runtime helper 축약 이름이 모두 mangler 예약 목록에 등록되어 있는지.
// `runtime_helpers.PAIRS` 가 단일 소스 — 빌드 타임에 순회해 drift 를 잡는다.
test "isReservedOrGlobal: all #1621 runtime helper short names registered" {
    const rt = @import("../runtime_helper_names.zig");
    inline for (rt.PAIRS) |p| {
        try std.testing.expect(isReservedOrGlobal(p.short));
    }
    for (rt.RESERVED_SHORT_NAMES) |name| {
        try std.testing.expect(isReservedOrGlobal(name));
    }
    // 경계 케이스: 정확히 일치할 때만 reserved (prefix/suffix, case 구별).
    // 주의: `$c` 는 CJS_FACTORY_MIN 이라 reserved (#3256 후 단축).
    try std.testing.expect(!isReservedOrGlobal("$j"));
    try std.testing.expect(!isReservedOrGlobal("$cjq"));
    try std.testing.expect(!isReservedOrGlobal("$te"));
    try std.testing.expect(!isReservedOrGlobal("$tc"));
    try std.testing.expect(!isReservedOrGlobal("$eX2"));
}

test "#4491 nextBase54Name: CJS 래퍼 파라미터 이름($e/$m)도 건너뛴다" {
    // 래퍼 파라미터는 helper 가 아니라 PAIRS 에 없다. 예약하지 않으면 mangler 가 모듈
    // 게터에 `$m` 을 배정하고, 다른 CJS 래퍼 안에서 그 게터를 참조하면 래퍼의 `$m`
    // 파라미터(= module 객체)가 게터를 섀도잉한다 → `TypeError: $m is not a function`.
    // **빌드도 파싱도 통과하고 런타임에만** 터지는 계열이라 재파싱 게이트로는 못 잡는다.
    const rt = @import("../runtime_helper_names.zig");
    const nextBase54Name = mangler.nextBase54Name;
    var buf: [8]u8 = undefined;
    var counter: u32 = 0;
    var i: usize = 0;
    while (i < 50_000) : (i += 1) {
        const name = nextBase54Name(&counter, &buf);
        for (rt.CJS_WRAPPER_PARAM_NAMES) |s| {
            try std.testing.expect(!std.mem.eql(u8, name, s));
        }
    }
    // 이름 풀이 실제로 `$` 영역까지 내려오는지 (테스트가 헛돌지 않는지) 확인.
    try std.testing.expect(mangler.isReservedOrGlobal("$m"));
    try std.testing.expect(mangler.isReservedOrGlobal("$e"));
}

test "nextBase54Name: a bundle with very many names does not get a name of the runtime" {
    const rt = @import("../runtime_helper_names.zig");
    var buf: [8]u8 = undefined;
    var counter: u32 = 0;
    var last_of_three = false;
    // All names with up to three letters: 54 + 54 * 64 + 54 * 64 * 64.
    while (counter < 224_694) {
        const name = mangler.nextBase54Name(&counter, &buf);
        last_of_three = last_of_three or name.len == 3 and name[0] == '$';
        for (rt.RESERVED_SHORT_NAMES) |s| try std.testing.expect(!std.mem.eql(u8, name, s));
    }
    try std.testing.expect(last_of_three);
}

test "nextBase54Name: skips all runtime helper short names" {
    const rt = @import("../runtime_helper_names.zig");
    const nextBase54Name = mangler.nextBase54Name;
    var buf: [8]u8 = undefined;
    var counter: u32 = 0;
    // base54 에서 각 축약 이름이 나타나는 카운터를 모르므로 많은 이름을 생성해 검증.
    var i: usize = 0;
    while (i < 50_000) : (i += 1) {
        const name = nextBase54Name(&counter, &buf);
        for (rt.ALL_SHORT_NAMES) |s| {
            try std.testing.expect(!std.mem.eql(u8, name, s));
        }
    }
}

// `helperName` 분배 함수가 각 base_name 에 대해 올바른 축약 이름을 반환하는지.
// transformer 가 이 함수를 통해 AST identifier 이름을 결정하므로 정의 ↔ 매핑 drift 검증.
test "helperName: base_name → short mapping for every PAIR" {
    const rt = @import("../runtime_helper_names.zig");
    inline for (rt.PAIRS) |p| {
        const plain = if (std.mem.eql(u8, p.base, "__classPrivateFieldSet"))
            rt.NAMES.PRIVATE_FIELD_SET_LOCAL
        else
            p.base;
        try std.testing.expectEqualStrings(plain, rt.helperName(p.base, false));
        try std.testing.expectEqualStrings(p.short, rt.helperName(p.base, true));
    }
    // 알 수 없는 이름 → 원본 반환 (fallback 안전성)
    try std.testing.expectEqualStrings("__unknown", rt.helperName("__unknown", true));
}
