// semantic_codec_test.zig — #4438 PR2 semantic 직렬화 round-trip + fail-safe.

const std = @import("std");
const testing = std.testing;
const codec = @import("../domain/cache/semantic_codec.zig");
const ModuleSemanticData = @import("../domain/graph/module.zig").ModuleSemanticData;
const Symbol = @import("../../semantic/symbol.zig").Symbol;
const Scope = @import("../../semantic/scope.zig").Scope;
const Reference = @import("../../semantic/symbol.zig").Reference;
const Span = @import("../../lexer/token.zig").Span;
const Scanner = @import("../../lexer/scanner.zig").Scanner;
const Parser = @import("../../parser/parser.zig").Parser;
const SemanticAnalyzer = @import("../../semantic/analyzer.zig").SemanticAnalyzer;

test "semantic_codec: analyzer round-trip — relocatable 필드 보존" {
    const alloc = testing.allocator;
    const source = "const a = 1; function f(x) { let y = x + a; return y; } class C { m() {} } let z = f(2);";

    var scanner = try Scanner.init(alloc, source);
    defer scanner.deinit();
    var parser = Parser.init(alloc, &scanner);
    defer parser.deinit();
    _ = try parser.parse();
    var ana = SemanticAnalyzer.init(alloc, &parser.ast);
    defer ana.deinit();
    ana.enable_stmt_info = true;
    try ana.analyze();

    try testing.expect(ana.symbols.items.len > 0); // 비어있으면 검증 무의미
    ana.symbols.items[0].output_name_hint = "deferred_output_name";
    ana.symbols.items[0].requires_uppercase_first_char = true;

    try testing.expect(ana.scope_maps.items.len > 0); // 맵 round-trip 검증 의미 보장
    try testing.expect(ana.scope_owner_map.count() > 0);
    try testing.expect(ana.class_self_symbol_map.count() > 0);
    var anchored_declaration = false;
    for (ana.references.items) |reference| {
        if (reference.flags.declare and !reference.declaration_node_index.isNone()) {
            anchored_declaration = true;
            break;
        }
    }
    try testing.expect(anchored_declaration);

    const sem = ModuleSemanticData{
        .symbols = ana.symbols,
        .scopes = ana.scopes.items,
        .scope_maps = ana.scope_maps.items,
        .scope_owner_map = ana.scope_owner_map,
        .class_self_symbol_map = ana.class_self_symbol_map,
        .exported_names = ana.exported_names,
        .symbol_ids = ana.symbol_ids.items,
        .unresolved_references = ana.unresolved_references,
        .references = ana.references.items,
        .numeric_const_texts = ana.numeric_const_texts,
        .helper_scope_map = ana.helper_scope_map,
    };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try codec.serialize(&sem, &buf, alloc);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const sem2 = try codec.deserialize(buf.items, arena.allocator());

    try testing.expectEqual(sem.symbols.items.len, sem2.symbols.items.len);
    try testing.expectEqual(sem.scopes.len, sem2.scopes.len);
    try testing.expectEqual(sem.symbol_ids.len, sem2.symbol_ids.len);
    try testing.expectEqual(sem.references.len, sem2.references.len);
    try testing.expectEqual(sem.scope_owner_map.count(), sem2.scope_owner_map.count());
    var owner_it = sem.scope_owner_map.iterator();
    while (owner_it.next()) |entry| {
        try testing.expectEqual(entry.value_ptr.*, sem2.scope_owner_map.get(entry.key_ptr.*).?);
    }
    try testing.expectEqual(sem.class_self_symbol_map.count(), sem2.class_self_symbol_map.count());
    var class_it = sem.class_self_symbol_map.iterator();
    while (class_it.next()) |entry| {
        try testing.expectEqual(entry.value_ptr.*, sem2.class_self_symbol_map.get(entry.key_ptr.*).?);
    }

    // relocatable 슬라이스는 byte 동일
    try testing.expectEqualSlices(Scope, sem.scopes, sem2.scopes);
    try testing.expectEqualSlices(?u32, sem.symbol_ids, sem2.symbol_ids);
    try testing.expectEqualSlices(Reference, sem.references, sem2.references);

    // Symbol: synthetic_name(슬라이스)은 content 비교, 나머지는 memcpy 동일
    for (sem.symbols.items, sem2.symbols.items) |s1, s2| {
        try testing.expectEqual(s1.name, s2.name);
        try testing.expectEqual(s1.scope_id, s2.scope_id);
        try testing.expectEqual(s1.kind, s2.kind);
        try testing.expectEqual(s1.declaration_span, s2.declaration_span);
        try testing.expectEqualStrings(s1.synthetic_name, s2.synthetic_name);
        try testing.expectEqualStrings(s1.output_name_hint, s2.output_name_hint);
        try testing.expectEqual(s1.requires_uppercase_first_char, s2.requires_uppercase_first_char);
        try testing.expectEqual(s1.synthetic_owner_id, s2.synthetic_owner_id);
        try testing.expectEqualDeep(s1.lexical_initialization, s2.lexical_initialization);
        try testing.expectEqual(s1.binding_instantiation.lexical_initialization, s2.binding_instantiation.lexical_initialization);
    }

    // scope_maps: 실 analyzer 출력 — 맵 개수 + 각 키→심볼인덱스 동일
    try testing.expectEqual(sem.scope_maps.len, sem2.scope_maps.len);
    for (sem.scope_maps, sem2.scope_maps) |*m1, *m2| {
        try testing.expectEqual(m1.count(), m2.count());
        var it = m1.iterator();
        while (it.next()) |e| {
            try testing.expectEqual(e.value_ptr.*, m2.get(e.key_ptr.*).?);
        }
    }
    try testing.expectEqual(sem.unresolved_references.count(), sem2.unresolved_references.count());
    try testing.expectEqual(sem.numeric_const_texts.count(), sem2.numeric_const_texts.count());
}

test "semantic_codec: merged namespace member owner IDs survive cache round-trip" {
    const alloc = testing.allocator;
    const source = "enum Color { Red = 1, Green = Color.Red + 1 } enum Bare { A = 1, B = A + 2 } namespace N { export let value = 1; } namespace N { export let next = value + 2; } namespace Outer { export namespace Inner { export let x = 1; } } namespace Outer { export namespace Inner { export let y = x + 2; } }";
    var scanner = try Scanner.init(alloc, source);
    defer scanner.deinit();
    var parser = Parser.init(alloc, &scanner);
    defer parser.deinit();
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    var ana = SemanticAnalyzer.init(alloc, &parser.ast);
    defer ana.deinit();
    ana.is_ts = true;
    try ana.analyze();
    try testing.expect(ana.namespace_member_owners.count() > 0);
    try testing.expect(ana.namespace_declaration_owners.count() > 0);
    const helper_name_span = try parser.ast.addString("__inlineRuntimeHelper");
    const helper_name = "__inlineRuntimeHelper";
    const helper_symbol_id = ana.symbols.items.len;
    try ana.symbols.append(alloc, .{
        .name = helper_name_span,
        .scope_id = @fromBackingInt(@intCast(0)),
        .origin_scope = @fromBackingInt(@intCast(0)),
        .kind = .import_binding,
        .decl_flags = @import("../../semantic/symbol.zig").SymbolKind.import_binding.declFlags(),
        .declaration_span = Span.EMPTY,
        .synthetic_kind = .runtime_helper_preamble,
        .synthetic_name = helper_name,
    });
    try ana.helper_scope_map.put(alloc, helper_name, helper_symbol_id);
    try ana.symbols.append(alloc, .{
        .name = Span.EMPTY,
        .scope_id = .none,
        .kind = .variable_var,
        .declaration_span = Span.EMPTY,
        .synthetic_kind = .cjs_runtime_factory,
        .synthetic_name = "__commonJS",
    });
    const cjs_runtime_internal_names = [_][]const u8{ "cb", "mod", "e", "__require" };
    const cjs_runtime_internal_kinds = [_]@import("../../semantic/symbol.zig").SymbolKind{
        .parameter,
        .parameter,
        .catch_binding,
        .function_decl,
    };
    for (cjs_runtime_internal_names, cjs_runtime_internal_kinds) |name, kind| {
        try ana.symbols.append(alloc, .{
            .name = Span.EMPTY,
            .scope_id = .none,
            .kind = kind,
            .decl_flags = kind.declFlags(),
            .declaration_span = Span.EMPTY,
            .synthetic_kind = .cjs_runtime_internal_local,
            .synthetic_name = name,
        });
    }
    const esm_runtime_internal_names = [_][]const u8{ "fn", "res", "e", "__init", "f" };
    const esm_runtime_internal_kinds = [_]@import("../../semantic/symbol.zig").SymbolKind{
        .parameter,
        .parameter,
        .catch_binding,
        .function_decl,
        .variable_var,
    };
    for (esm_runtime_internal_names, esm_runtime_internal_kinds) |name, kind| {
        try ana.symbols.append(alloc, .{
            .name = Span.EMPTY,
            .scope_id = .none,
            .kind = kind,
            .decl_flags = kind.declFlags(),
            .declaration_span = Span.EMPTY,
            .synthetic_kind = .esm_runtime_internal_local,
            .synthetic_name = name,
        });
    }
    const esm_interop_internal_names = [_][]const u8{
        "copy_props.to",    "copy_props.from",     "copy_props.desc",        "copy_props.keys",
        "copy_props.index", "copy_props.key",      "copy_props.closure_key", "to_esm.module",
        "to_esm.node_mode", "to_esm.target",       "export.target",          "export.all",
        "export.name",      "to_common_js.module",
    };
    const esm_interop_internal_kinds = [_]@import("../../semantic/symbol.zig").SymbolKind{
        .parameter, .parameter, .parameter, .variable_var, .variable_var, .variable_var, .parameter,
        .parameter, .parameter, .parameter, .parameter,    .parameter,    .variable_var, .parameter,
    };
    for (esm_interop_internal_names, esm_interop_internal_kinds) |name, kind| {
        try ana.symbols.append(alloc, .{
            .name = Span.EMPTY,
            .scope_id = .none,
            .kind = kind,
            .decl_flags = kind.declFlags(),
            .declaration_span = Span.EMPTY,
            .synthetic_kind = .esm_interop_runtime_internal_local,
            .synthetic_name = name,
        });
    }
    try ana.symbols.append(alloc, .{
        .name = Span.EMPTY,
        .scope_id = .none,
        .kind = .variable_var,
        .decl_flags = @import("../../semantic/symbol.zig").SymbolKind.variable_var.declFlags(),
        .declaration_span = Span.EMPTY,
        .synthetic_kind = .bundler_runtime_helper,
        .synthetic_name = "__toBinary",
    });
    try ana.symbols.append(alloc, .{
        .name = Span.EMPTY,
        .scope_id = .none,
        .kind = .variable_var,
        .decl_flags = @import("../../semantic/symbol.zig").SymbolKind.variable_var.declFlags(),
        .declaration_span = Span.EMPTY,
        .synthetic_kind = .bundler_runtime_helper,
        .synthetic_name = "__esm",
    });
    const sem = ModuleSemanticData{
        .symbols = ana.symbols,
        .scopes = ana.scopes.items,
        .scope_maps = ana.scope_maps.items,
        .scope_owner_map = ana.scope_owner_map,
        .class_self_symbol_map = ana.class_self_symbol_map,
        .namespace_member_owners = ana.namespace_member_owners,
        .namespace_declaration_owners = ana.namespace_declaration_owners,
        .exported_names = ana.exported_names,
        .symbol_ids = ana.symbol_ids.items,
        .unresolved_references = ana.unresolved_references,
        .references = ana.references.items,
        .numeric_const_texts = ana.numeric_const_texts,
        .helper_scope_map = ana.helper_scope_map,
    };
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    try codec.serialize(&sem, &bytes, alloc);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const decoded = try codec.deserialize(bytes.items, arena.allocator());
    var namespace_iife_parameters: usize = 0;
    var enum_iife_parameters: usize = 0;
    var enum_iife_members: usize = 0;
    var runtime_helper_preambles: usize = 0;
    var cjs_runtime_factories: usize = 0;
    var cjs_runtime_internal_locals: usize = 0;
    var esm_runtime_internal_locals: usize = 0;
    var esm_interop_runtime_internal_locals: usize = 0;
    var bundler_runtime_helpers: usize = 0;
    for (sem.symbols.items, 0..) |symbol, raw| {
        switch (symbol.synthetic_kind orelse continue) {
            .namespace_iife_parameter => {
                namespace_iife_parameters += 1;
                try testing.expectEqual(symbol.synthetic_kind, decoded.symbols.items[raw].synthetic_kind);
                try testing.expectEqualStrings(symbol.synthetic_name, decoded.symbols.items[raw].synthetic_name);
            },
            .enum_iife_parameter => {
                enum_iife_parameters += 1;
                try testing.expectEqual(symbol.synthetic_kind, decoded.symbols.items[raw].synthetic_kind);
                try testing.expectEqualStrings(symbol.synthetic_name, decoded.symbols.items[raw].synthetic_name);
            },
            .enum_iife_member => {
                enum_iife_members += 1;
                try testing.expectEqual(symbol.synthetic_kind, decoded.symbols.items[raw].synthetic_kind);
                try testing.expectEqualStrings(symbol.synthetic_name, decoded.symbols.items[raw].synthetic_name);
                try testing.expectEqual(symbol.synthetic_owner_id, decoded.symbols.items[raw].synthetic_owner_id);
            },
            .runtime_helper_preamble => {
                runtime_helper_preambles += 1;
                try testing.expectEqual(symbol.synthetic_kind, decoded.symbols.items[raw].synthetic_kind);
                try testing.expectEqualStrings(symbol.synthetic_name, decoded.symbols.items[raw].synthetic_name);
            },
            .cjs_runtime_factory => {
                cjs_runtime_factories += 1;
                try testing.expectEqual(symbol.synthetic_kind, decoded.symbols.items[raw].synthetic_kind);
                try testing.expectEqualStrings(symbol.synthetic_name, decoded.symbols.items[raw].synthetic_name);
            },
            .cjs_runtime_internal_local => {
                cjs_runtime_internal_locals += 1;
                try testing.expectEqual(symbol.synthetic_kind, decoded.symbols.items[raw].synthetic_kind);
                try testing.expectEqual(symbol.kind, decoded.symbols.items[raw].kind);
                try testing.expectEqualStrings(symbol.synthetic_name, decoded.symbols.items[raw].synthetic_name);
            },
            .esm_runtime_internal_local => {
                esm_runtime_internal_locals += 1;
                try testing.expectEqual(symbol.synthetic_kind, decoded.symbols.items[raw].synthetic_kind);
                try testing.expectEqual(symbol.kind, decoded.symbols.items[raw].kind);
                try testing.expectEqualStrings(symbol.synthetic_name, decoded.symbols.items[raw].synthetic_name);
            },
            .esm_interop_runtime_internal_local => {
                esm_interop_runtime_internal_locals += 1;
                try testing.expectEqual(symbol.synthetic_kind, decoded.symbols.items[raw].synthetic_kind);
                try testing.expectEqual(symbol.kind, decoded.symbols.items[raw].kind);
                try testing.expectEqualStrings(symbol.synthetic_name, decoded.symbols.items[raw].synthetic_name);
            },
            .bundler_runtime_helper => {
                bundler_runtime_helpers += 1;
                try testing.expectEqual(symbol.synthetic_kind, decoded.symbols.items[raw].synthetic_kind);
                try testing.expectEqualStrings(symbol.synthetic_name, decoded.symbols.items[raw].synthetic_name);
            },
            else => {},
        }
    }
    try testing.expect(namespace_iife_parameters >= 4);
    try testing.expectEqual(@as(usize, 2), enum_iife_parameters);
    try testing.expectEqual(@as(usize, 1), enum_iife_members);
    try testing.expectEqual(@as(usize, 1), runtime_helper_preambles);
    try testing.expectEqual(@as(usize, 1), cjs_runtime_factories);
    try testing.expectEqual(@as(usize, 4), cjs_runtime_internal_locals);
    try testing.expectEqual(@as(usize, 5), esm_runtime_internal_locals);
    try testing.expectEqual(@as(usize, 14), esm_interop_runtime_internal_locals);
    try testing.expectEqual(@as(usize, 2), bundler_runtime_helpers);
    try testing.expectEqual(@as(?usize, helper_symbol_id), decoded.helper_scope_map.get("__inlineRuntimeHelper"));
    try testing.expectEqual(sem.namespace_member_owners.count(), decoded.namespace_member_owners.count());
    var it = sem.namespace_member_owners.iterator();
    while (it.next()) |entry| {
        try testing.expectEqual(entry.value_ptr.*, decoded.namespace_member_owners.get(entry.key_ptr.*).?);
    }
    try testing.expectEqual(sem.namespace_declaration_owners.count(), decoded.namespace_declaration_owners.count());
    var decl_it = sem.namespace_declaration_owners.iterator();
    while (decl_it.next()) |entry| {
        try testing.expectEqual(entry.value_ptr.*, decoded.namespace_declaration_owners.get(entry.key_ptr.*).?);
    }
}

test "semantic_codec: synthetic_name 보존 (합성 심볼)" {
    const alloc = testing.allocator;

    var symbols: std.ArrayList(Symbol) = .empty;
    defer symbols.deinit(alloc);
    try symbols.append(alloc, std.mem.zeroInit(Symbol, .{ .synthetic_name = @as([]const u8, "") }));
    try symbols.append(alloc, std.mem.zeroInit(Symbol, .{ .synthetic_name = @as([]const u8, "__syn_helper") }));

    const sem = ModuleSemanticData{
        .symbols = symbols,
        .scopes = &.{},
        .scope_maps = &.{},
        .exported_names = .empty,
        .symbol_ids = &.{},
        .unresolved_references = .empty,
        .references = &.{},
        .numeric_const_texts = .empty,
        .helper_scope_map = .empty,
    };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try codec.serialize(&sem, &buf, alloc);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const sem2 = try codec.deserialize(buf.items, arena.allocator());

    try testing.expectEqual(@as(usize, 2), sem2.symbols.items.len);
    try testing.expectEqualStrings("", sem2.symbols.items[0].synthetic_name);
    try testing.expectEqualStrings("__syn_helper", sem2.symbols.items[1].synthetic_name);
}

test "semantic_codec: HashMap 5개 round-trip (값 타입별)" {
    const alloc = testing.allocator;

    // scope_maps: 2개 스코프(StringHashMap usize). 빈 맵도 1개 섞어 경계 확인.
    var sm0: std.StringHashMapUnmanaged(usize) = .empty;
    var sm1: std.StringHashMapUnmanaged(usize) = .empty;
    defer sm0.deinit(alloc);
    defer sm1.deinit(alloc);
    try sm0.put(alloc, "a", 0);
    try sm0.put(alloc, "f", 1);
    try sm1.put(alloc, "x", 2);
    var scope_maps = [_]std.StringHashMapUnmanaged(usize){ sm0, sm1, .empty };

    var exported: std.StringHashMapUnmanaged(Span) = .empty;
    defer exported.deinit(alloc);
    try exported.put(alloc, "f", .{ .start = 9, .end = 10 });

    var unres: std.StringHashMapUnmanaged(void) = .empty;
    defer unres.deinit(alloc);
    try unres.put(alloc, "globalThis", {});

    var nums: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    defer nums.deinit(alloc);
    try nums.put(alloc, 0, "1");
    try nums.put(alloc, 2, "42");

    var helper: std.StringHashMapUnmanaged(usize) = .empty;
    defer helper.deinit(alloc);
    try helper.put(alloc, "_jsx", 3);

    const sem = ModuleSemanticData{
        .symbols = .empty,
        .scopes = &.{},
        .scope_maps = &scope_maps,
        .exported_names = exported,
        .symbol_ids = &.{},
        .unresolved_references = unres,
        .references = &.{},
        .numeric_const_texts = nums,
        .helper_scope_map = helper,
    };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try codec.serialize(&sem, &buf, alloc);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const sem2 = try codec.deserialize(buf.items, arena.allocator());

    try testing.expectEqual(@as(usize, 3), sem2.scope_maps.len);
    try testing.expectEqual(@as(?usize, 0), sem2.scope_maps[0].get("a"));
    try testing.expectEqual(@as(?usize, 1), sem2.scope_maps[0].get("f"));
    try testing.expectEqual(@as(?usize, 2), sem2.scope_maps[1].get("x"));
    try testing.expectEqual(@as(u32, 0), sem2.scope_maps[2].count());

    const exp = sem2.exported_names.get("f").?;
    try testing.expectEqual(@as(u32, 9), exp.start);
    try testing.expectEqual(@as(u32, 10), exp.end);

    try testing.expect(sem2.unresolved_references.contains("globalThis"));
    try testing.expectEqual(@as(u32, 1), sem2.unresolved_references.count());

    try testing.expectEqualStrings("1", sem2.numeric_const_texts.get(0).?);
    try testing.expectEqualStrings("42", sem2.numeric_const_texts.get(2).?);

    try testing.expectEqual(@as(?usize, 3), sem2.helper_scope_map.get("_jsx"));
}

// #4438 회귀 가드: Symbol/Scope/Reference 의 struct 꼬리 padding(미초기화)이 직렬화에 새지
// 않아야 한다(결정성). 통째 memcpy 는 poison 을 stream 에 섞어 같은 의미도 byte 가 달라졌다.
// 정반대 poison(0xAA/0x55)으로 raw 를 채우고 의미 필드만 동일 세팅 → byte-identical 이어야.
test "semantic_codec: struct padding poison 이 직렬화에 새지 않는다 (#4438 결정성)" {
    const alloc = testing.allocator;

    const build = struct {
        fn f(a: std.mem.Allocator, poison: u8) !struct {
            sem: ModuleSemanticData,
            symbols: std.ArrayList(Symbol),
            scopes: []Scope,
            refs: []Reference,
            ids: []?u32,
        } {
            var symbols: std.ArrayList(Symbol) = .empty;
            var s: Symbol = undefined;
            @memset(std.mem.asBytes(&s), poison);
            s.synthetic_name = ""; // 슬라이스는 명시 세팅(poison ptr 미사용)
            s.output_name_hint = "";
            s.name = .{ .start = 1, .end = 2 };
            s.scope_id = @fromBackingInt(@intCast(0));
            s.origin_scope = @fromBackingInt(@intCast(0));
            s.kind = .variable_const;
            s.decl_flags = .{ .block_scoped = true, .is_const = true };
            s.declaration_span = .{ .start = 1, .end = 2 };
            s.reference_count = 5;
            s.write_count = 0;
            s.const_kind = .number;
            s.synthetic_kind = null;
            s.requires_uppercase_first_char = false;
            s.synthetic_owner_id = null;
            s.annex_b_alias = .{};
            s.parameter_copy = .{};
            s.binding_instantiation = .{};
            s.lexical_initialization = .{};
            try symbols.append(a, s);

            const scopes = try a.alloc(Scope, 1);
            @memset(std.mem.asBytes(&scopes[0]), poison);
            scopes[0].parent = @fromBackingInt(@intCast(std.math.maxInt(u32)));
            scopes[0].kind = .global;
            scopes[0].is_strict = true;
            scopes[0].subtree_has_direct_eval = false;
            scopes[0].subtree_has_with = false;
            scopes[0].symbol_count = 1;

            const refs = try a.alloc(Reference, 1);
            @memset(std.mem.asBytes(&refs[0]), poison);
            refs[0].node_index = @fromBackingInt(@intCast(3));
            refs[0].declaration_node_index = .none;
            refs[0].scope_id = @fromBackingInt(@intCast(0));
            refs[0].symbol_id = @fromBackingInt(@intCast(0));
            refs[0].stmt_idx = 0;
            refs[0].scope_stmt_idx = 0;
            refs[0].flags = .{ .read = true };

            const ids = try a.alloc(?u32, 2);
            ids[0] = 0;
            ids[1] = null;

            return .{
                .sem = .{
                    .symbols = symbols,
                    .scopes = scopes,
                    .scope_maps = &.{},
                    .exported_names = .empty,
                    .symbol_ids = ids,
                    .unresolved_references = .empty,
                    .references = refs,
                    .numeric_const_texts = .empty,
                    .helper_scope_map = .empty,
                },
                .symbols = symbols,
                .scopes = scopes,
                .refs = refs,
                .ids = ids,
            };
        }
    }.f;

    var r1 = try build(alloc, 0xAA);
    defer {
        r1.symbols.deinit(alloc);
        alloc.free(r1.scopes);
        alloc.free(r1.refs);
        alloc.free(r1.ids);
    }
    var r2 = try build(alloc, 0x55);
    defer {
        r2.symbols.deinit(alloc);
        alloc.free(r2.scopes);
        alloc.free(r2.refs);
        alloc.free(r2.ids);
    }

    var b1: std.ArrayList(u8) = .empty;
    defer b1.deinit(alloc);
    var b2: std.ArrayList(u8) = .empty;
    defer b2.deinit(alloc);
    try codec.serialize(&r1.sem, &b1, alloc);
    try codec.serialize(&r2.sem, &b2, alloc);

    try testing.expectEqualSlices(u8, b1.items, b2.items);

    // round-trip 의미 복원.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const rt = try codec.deserialize(b1.items, arena.allocator());
    try testing.expectEqual(@as(usize, 1), rt.symbols.items.len);
    try testing.expectEqual(@as(u32, 5), rt.symbols.items[0].reference_count);
    try testing.expectEqual(@as(?u32, 0), rt.symbol_ids[0]);
    try testing.expectEqual(@as(?u32, null), rt.symbol_ids[1]);
    try testing.expect(rt.references[0].flags.read);
}

test "semantic_codec: 변조/버전/매직/truncated 거부 (fail-safe)" {
    const alloc = testing.allocator;

    var symbols: std.ArrayList(Symbol) = .empty;
    defer symbols.deinit(alloc);
    try symbols.append(alloc, std.mem.zeroInit(Symbol, .{ .synthetic_name = @as([]const u8, "") }));

    const sem = ModuleSemanticData{
        .symbols = symbols,
        .scopes = &.{},
        .scope_maps = &.{},
        .exported_names = .empty,
        .symbol_ids = &.{},
        .unresolved_references = .empty,
        .references = &.{},
        .numeric_const_texts = .empty,
        .helper_scope_map = .empty,
    };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try codec.serialize(&sem, &buf, alloc);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    // 정상은 성공
    _ = try codec.deserialize(buf.items, arena.allocator());

    inline for (.{
        .{ 0, @as(u8, 0xFF), error.BadMagic },
        .{ 4, @as(u8, 0xEE), error.UnsupportedVersion },
    }) |tc| {
        const dup = try alloc.dupe(u8, buf.items);
        defer alloc.free(dup);
        dup[tc[0]] ^= tc[1];
        try testing.expectError(tc[2], codec.deserialize(dup, arena.allocator()));
    }
    // checksum (payload 변조)
    {
        const dup = try alloc.dupe(u8, buf.items);
        defer alloc.free(dup);
        dup[dup.len - 1] ^= 0xFF;
        try testing.expectError(error.ChecksumMismatch, codec.deserialize(dup, arena.allocator()));
    }
    // truncated
    try testing.expectError(error.Truncated, codec.deserialize(buf.items[0..8], arena.allocator()));
}

test "semantic_codec: reject incomplete and overflowing rows before allocating" {
    // Each preceding block has a zero count. A valid checksum forces decode
    // to reach the selected count, and the allocator rejects any allocation.
    const header = 16;
    var bytes: [header + 5 * 4 + 79]u8 = @splat(0);
    @memcpy(bytes[0..4], std.mem.asBytes(&codec.MAGIC));
    @memcpy(bytes[4..8], std.mem.asBytes(&codec.FORMAT_VERSION));

    // Minimum bytes per symbol, scope, ID, reference and scope map.
    for ([_]usize{ 79, 10, 4, 25, 4 }, 0..) |width, index| {
        const offset = header + index * 4;
        for ([_]u32{ 1, std.math.maxInt(u32) }) |count| {
            @memset(bytes[header..], 0);
            @memcpy(bytes[offset..][0..4], std.mem.asBytes(&count));
            const input = bytes[0 .. offset + 4 + width - 1];
            const digest = @import("../../util/wyhash.zig").hashU64(input[header..]);
            @memcpy(input[8..16], std.mem.asBytes(&digest));
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
            var arena = std.heap.ArenaAllocator.init(failing.allocator());
            defer arena.deinit();
            try testing.expectError(error.Truncated, codec.deserialize(input, arena.allocator()));
        }
    }
}

test "semantic_codec: unaligned rows own their data and reject an invalid scope kind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = "helper";
    const hint = "H";
    var symbols = [_]Symbol{.{
        .name = .EMPTY,
        .scope_id = @fromBackingInt(0),
        .kind = .variable_var,
        .declaration_span = .EMPTY,
        .synthetic_name = name,
        .output_name_hint = hint,
        .reference_count = 2,
        .write_count = 1,
    }};
    var scopes = [_]Scope{
        .{ .parent = .none, .kind = .module, .is_strict = true, .symbol_count = 1 },
        .{ .parent = @fromBackingInt(0), .kind = .block, .is_strict = true, .subtree_has_with = true },
    };
    var ids = [_]?u32{ null, 0, 0, null };
    var refs = [_]Reference{
        .{ .node_index = @fromBackingInt(1), .scope_id = @fromBackingInt(0), .symbol_id = @fromBackingInt(0), .flags = .{ .read = true } },
        .{ .node_index = @fromBackingInt(2), .scope_id = @fromBackingInt(1), .symbol_id = @fromBackingInt(0), .flags = .{ .write = true } },
    };
    const sem: ModuleSemanticData = .{
        .symbols = .fromOwnedSlice(&symbols),
        .scopes = &scopes,
        .scope_maps = &.{},
        .exported_names = .empty,
        .symbol_ids = &ids,
        .references = &refs,
        .unresolved_references = .empty,
    };
    var bytes: std.ArrayList(u8) = .empty;
    try codec.serialize(&sem, &bytes, a);
    const storage = try a.alloc(u8, bytes.items.len + 3);
    for (0..4) |start| {
        const input = storage[start..][0..bytes.items.len];
        @memcpy(input, bytes.items);
        const restored = try codec.deserialize(input, a);
        @memset(input, 0xaa);
        try testing.expectEqualDeep(symbols[0], restored.symbols.items[0]);
        try testing.expectEqualSlices(Scope, &scopes, restored.scopes);
        try testing.expectEqualSlices(?u32, &ids, restored.symbol_ids);
        try testing.expectEqualSlices(Reference, &refs, restored.references);
    }

    // A complete block must still report allocator failure.
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var empty = std.heap.ArenaAllocator.init(failing.allocator());
    defer empty.deinit();
    try testing.expectError(error.OutOfMemory, codec.deserialize(bytes.items, empty.allocator()));

    // Header, two counts, one symbol, first scope and second scope's parent.
    const symbol_bytes = 79 + name.len + hint.len;
    bytes.items[16 + 8 + symbol_bytes + 10 + 4] = 0xff;
    const digest = @import("../../util/wyhash.zig").hashU64(bytes.items[16..]);
    @memcpy(bytes.items[8..16], std.mem.asBytes(&digest));
    try testing.expectError(error.Truncated, codec.deserialize(bytes.items, a));
}

// #4438 결함2 회귀: checksum 은 유효하지만 HashMap count 가 거대한 손상 캐시는 panic 이 아니라
// error 로 거부돼야 한다. 빈 sem 직렬화의 runtime presence 앞 4B(= 마지막 map count)를 maxInt(u32)
// 로 바꾸고 checksum 을 재계산(=유효) → checkedMapCount 가 payload 길이 대비 상한해 Truncated.
// 가드 없으면 ensureTotalCapacity(maxInt) 의 ceilPowerOfTwo unreachable 로 panic(테스트 크래시).
test "semantic_codec: checksum 유효 + 거대 map count → panic 아닌 error (결함2)" {
    const alloc = testing.allocator;
    const wyhash = @import("../../util/wyhash.zig");

    var symbols: std.ArrayList(Symbol) = .empty;
    defer symbols.deinit(alloc);
    const sem = ModuleSemanticData{
        .symbols = symbols,
        .scopes = &.{},
        .scope_maps = &.{},
        .exported_names = .empty,
        .symbol_ids = &.{},
        .unresolved_references = .empty,
        .references = &.{},
        .numeric_const_texts = .empty,
        .helper_scope_map = .empty,
    };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try codec.serialize(&sem, &buf, alloc);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    // 마지막 runtime presence 앞의 namespace_declaration_owners count를 변조.
    const dup = try alloc.dupe(u8, buf.items);
    defer alloc.free(dup);
    const HEADER_LEN: usize = 16; // magic(4)+version(4)+checksum(8)
    std.mem.writeInt(u32, dup[dup.len - 20 ..][0..4], std.math.maxInt(u32), .little);
    // checksum 재계산(payload = HEADER_LEN..). 변조했어도 checksum 은 유효하게 만들어 가드만 검증.
    const new_checksum = wyhash.hashU64(dup[HEADER_LEN..]);
    std.mem.writeInt(u64, dup[8..16], new_checksum, .little);

    // checksum 통과(ChecksumMismatch 아님) + count 상한 위반 → Truncated (panic 아님).
    try testing.expectError(error.Truncated, codec.deserialize(dup, arena.allocator()));
}

// Role IDs are graph-local. Malformed caches must fail before linker names
// can accidentally turn a corrupt role into another symbol.
test "semantic_codec: runtime identity roles reject malformed checksummed snapshots" {
    const alloc = testing.allocator;
    const module = @import("../domain/graph/module.zig");
    const wyhash = @import("../../util/wyhash.zig");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var symbols: std.ArrayList(Symbol) = .empty;
    defer symbols.deinit(alloc);
    for (0..12) |_| try symbols.append(alloc, std.mem.zeroInit(Symbol, .{ .synthetic_name = @as([]const u8, "") }));
    var snapshot: module.RuntimeIdentitySnapshot = .{
        .cjs_factory = @fromBackingInt(0),
        .cjs_internal = .{ .callback_parameter = @fromBackingInt(1), .module_parameter = @fromBackingInt(2), .catch_parameter = @fromBackingInt(3), .require_function = @fromBackingInt(4) },
        .esm_factory = @fromBackingInt(5),
        .esm_internal = .{ .factory_parameter = @fromBackingInt(6), .result_parameter = @fromBackingInt(7), .catch_parameter = @fromBackingInt(8), .init_function = @fromBackingInt(9), .factory_local = @fromBackingInt(10) },
        .to_binary = @fromBackingInt(11),
    };
    var sem: ModuleSemanticData = .{
        .symbols = symbols,
        .scopes = &.{},
        .scope_maps = &.{},
        .exported_names = .empty,
        .symbol_ids = &.{},
        .unresolved_references = .empty,
        .references = &.{},
        .numeric_const_texts = .empty,
        .helper_scope_map = .empty,
        .runtime_identities = &snapshot,
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try codec.serialize(&sem, &buf, alloc);
    const restored = try codec.deserialize(buf.items, arena.allocator());
    try testing.expectEqualDeep(snapshot, restored.runtime_identities.?.*);
    // Snapshot tail: present, CJS factory, CJS present + four IDs,
    // ESM factory, ESM present + five IDs, binary, two absent interop groups and absent HMR group (18 u32 words).
    const tail = buf.items.len - 21 * 4; // Exclude the following empty strict-role count and two context anchors.
    const corruptions = [_]struct { word: usize, value: u32 }{
        .{ .word = 0, .value = 2 }, // invalid snapshot presence
        .{ .word = 1, .value = 12 }, // out-of-range factory
        .{ .word = 1, .value = 0xffffffff }, // partial CJS pair
        .{ .word = 2, .value = 2 }, // invalid group presence
        .{ .word = 3, .value = 0xffffffff }, // required role missing
        .{ .word = 4, .value = 1 }, // duplicate CJS role
        .{ .word = 7, .value = 0xffffffff }, // partial ESM pair
        .{ .word = 8, .value = 2 }, // invalid ESM presence
        .{ .word = 13, .value = 0 }, // cross-family duplicate
        .{ .word = 14, .value = 12 }, // out-of-range binary role
        .{ .word = 15, .value = 2 }, // invalid interop helper presence
        .{ .word = 16, .value = 2 },
        .{ .word = 17, .value = 2 }, // invalid HMR group presence
    };
    for (corruptions) |corruption| {
        const bytes = try arena.allocator().dupe(u8, buf.items);
        const offset = tail + corruption.word * 4;
        std.mem.writeInt(u32, bytes[offset..][0..4], corruption.value, .little);
        std.mem.writeInt(u64, bytes[8..16], wyhash.hashU64(bytes[16..]), .little);
        try testing.expectError(error.Truncated, codec.deserialize(bytes, arena.allocator()));
    }
    const trailing = try arena.allocator().alloc(u8, buf.items.len + 1);
    @memcpy(trailing[0..buf.items.len], buf.items);
    trailing[buf.items.len] = 0;
    std.mem.writeInt(u64, trailing[8..16], wyhash.hashU64(trailing[16..]), .little);
    try testing.expectError(error.Truncated, codec.deserialize(trailing, arena.allocator()));
    // The writer also rejects malformed in-memory handles.
    const valid = snapshot;
    snapshot.cjs_internal = null;
    try testing.expectError(error.Truncated, codec.serialize(&sem, &buf, alloc));
    snapshot = valid;
    snapshot.to_binary = @fromBackingInt(12);
    try testing.expectError(error.Truncated, codec.serialize(&sem, &buf, alloc));
    snapshot = valid;
    snapshot.to_binary = snapshot.cjs_factory;
    try testing.expectError(error.Truncated, codec.serialize(&sem, &buf, alloc));
    snapshot = valid;
    snapshot.to_binary = @fromBackingInt(0xffffffff);
    try testing.expectError(error.Truncated, codec.serialize(&sem, &buf, alloc));
}

test "semantic owner token is memory only and decode cannot reuse its owner" {
    const alloc = testing.allocator;
    var sem = ModuleSemanticData{
        .symbols = .empty,
        .scopes = &.{},
        .scope_maps = &.{},
        .exported_names = .empty,
        .symbol_ids = &.{},
        .unresolved_references = .empty,
    };
    var before: std.ArrayList(u8) = .empty;
    defer before.deinit(alloc);
    try codec.serialize(&sem, &before, alloc);
    const token = sem.captureOwnerToken();
    try testing.expect(token != .unassigned);
    try testing.expectEqual(token, sem.captureOwnerToken());
    var stamped: std.ArrayList(u8) = .empty;
    defer stamped.deinit(alloc);
    try codec.serialize(&sem, &stamped, alloc);
    try testing.expectEqualSlices(u8, before.items, stamped.items);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var decoded = try codec.deserialize(stamped.items, arena.allocator());
    try testing.expectEqual(@import("../domain/graph/module.zig").SemanticOwnerToken.unassigned, decoded.owner_token);
    const decoded_token = decoded.captureOwnerToken();
    try testing.expect(decoded_token != .unassigned and decoded_token != token);
}

test "interop codec preserves helper-only groups and rejects v17 provenance loss" {
    const alloc = testing.allocator;
    const module = @import("../domain/graph/module.zig");
    const semantic_symbol = @import("../../semantic/symbol.zig");
    const names = @import("../../runtime_helper_names.zig");
    var symbols: std.ArrayList(Symbol) = .empty;
    defer symbols.deinit(alloc);
    var helpers: module.EsmInteropRuntimeHelperSymbolIds = undefined;
    inline for (names.ESM_INTEROP_RUNTIME_HELPERS) |helper| {
        @field(helpers, @tagName(helper)) = try semantic_symbol.extendSymbol(alloc, &symbols, .variable_var, .bundler_runtime_helper, names.esmInteropRuntimeHelperBaseName(helper), .EMPTY);
    }
    var roles: module.RuntimeIdentitySnapshot = .{ .interop_helpers = helpers };
    const sem = ModuleSemanticData{ .symbols = symbols, .scopes = &.{}, .scope_maps = &.{}, .exported_names = .empty, .symbol_ids = &.{}, .unresolved_references = .empty, .runtime_identities = &roles };
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    try codec.serialize(&sem, &bytes, alloc);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const decoded = try codec.deserialize(bytes.items, arena.allocator());
    try testing.expect(decoded.runtime_identities != null and decoded.runtime_identities.?.interop_helpers != null);
    try testing.expectEqualDeep(helpers, decoded.runtime_identities.?.interop_helpers.?);
    try testing.expect(decoded.runtime_identities.?.interop_internal == null);
    try testing.expectEqual(module.SemanticOwnerToken.unassigned, decoded.owner_token);
    const legacy = try alloc.dupe(u8, bytes.items);
    defer alloc.free(legacy);
    std.mem.writeInt(u32, legacy[4..8], 17, .little);
    try testing.expectError(error.UnsupportedVersion, codec.deserialize(legacy, arena.allocator()));
    // Internal-only groups cannot become a provenance-recovery loophole.
    var internal: module.EsmInteropRuntimeInternalSymbolIds = undefined;
    inline for (@typeInfo(module.EsmInteropRuntimeInternalSymbolIds).@"struct".field_names, module.ESM_INTEROP_INTERNAL_ROWS) |field, row| {
        @field(internal, field) = try semantic_symbol.extendSymbol(alloc, &symbols, row.kind, .esm_interop_runtime_internal_local, row.identity, .EMPTY);
    }
    roles.interop_helpers = null;
    roles.interop_internal = internal;
    var invalid: std.ArrayList(u8) = .empty;
    defer invalid.deinit(alloc);
    const internal_sem = ModuleSemanticData{ .symbols = symbols, .scopes = &.{}, .scope_maps = &.{}, .exported_names = .empty, .symbol_ids = &.{}, .unresolved_references = .empty, .runtime_identities = &roles };
    try testing.expectError(error.Truncated, codec.serialize(&internal_sem, &invalid, alloc));
}

test "HMR codec preserves independent canonical roles and rejects corrupt role handles" {
    const module = @import("../domain/graph/module.zig");
    const semantic_symbol = @import("../../semantic/symbol.zig");
    const wyhash = @import("../../util/wyhash.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var symbols: std.ArrayList(Symbol) = .empty;
    var ids: module.HmrRuntimeInternalSymbolIds = undefined;
    inline for (@typeInfo(module.HmrRuntimeInternalSymbolIds).@"struct".field_names, module.HMR_RUNTIME_INTERNAL_ROWS) |field, row| {
        @field(ids, field) = try semantic_symbol.extendSymbol(alloc, &symbols, row.kind, .hmr_runtime_internal_local, row.identity, .EMPTY);
    }
    const rows: u32 = module.HMR_RUNTIME_INTERNAL_ROWS.len;
    // Dev snapshots contain CJS and HMR together; check all role slots.
    for (0..5) |_| try symbols.append(alloc, std.mem.zeroInit(Symbol, .{ .synthetic_name = @as([]const u8, "") }));
    var roles: module.RuntimeIdentitySnapshot = .{
        .hmr_internal = ids,
        .cjs_factory = @fromBackingInt(rows),
        .cjs_internal = .{ .callback_parameter = @fromBackingInt(rows + 1), .module_parameter = @fromBackingInt(rows + 2), .catch_parameter = @fromBackingInt(rows + 3), .require_function = @fromBackingInt(rows + 4) },
    };
    const sem: ModuleSemanticData = .{ .symbols = symbols, .scopes = &.{}, .scope_maps = &.{}, .exported_names = .empty, .symbol_ids = &.{}, .unresolved_references = .empty, .runtime_identities = &roles };
    var bytes: std.ArrayList(u8) = .empty;
    try codec.serialize(&sem, &bytes, alloc);
    const decoded = try codec.deserialize(bytes.items, alloc);
    try testing.expectEqualDeep(ids, decoded.runtime_identities.?.hmr_internal.?);
    try testing.expect(module.validHmrRuntimeIds(decoded.runtime_identities.?.hmr_internal.?, decoded.symbols.items));
    // HMR is the last group: its presence and all IDs are checksummed.
    const tail = bytes.items.len - (rows + 4) * 4; // Exclude the following empty strict-role count and two context anchors.
    const invalid = [_]struct { word: usize, value: u32 }{
        .{ .word = 0, .value = 2 },
        .{ .word = 1, .value = rows + 5 },
        .{ .word = 2, .value = 0 },
        .{ .word = 2, .value = rows },
        .{ .word = rows, .value = 0xffffffff },
    };
    for (invalid) |bad| {
        const copy = try alloc.dupe(u8, bytes.items);
        std.mem.writeInt(u32, copy[tail + bad.word * 4 ..][0..4], bad.value, .little);
        std.mem.writeInt(u64, copy[8..16], wyhash.hashU64(copy[16..]), .little);
        try testing.expectError(error.Truncated, codec.deserialize(copy, alloc));
    }
    roles.hmr_internal.?.global = ids.modules;
    var out: std.ArrayList(u8) = .empty;
    try testing.expectError(error.Truncated, codec.serialize(&sem, &out, alloc));
    const legacy = try alloc.dupe(u8, bytes.items);
    std.mem.writeInt(u32, legacy[4..8], 18, .little);
    try testing.expectError(error.UnsupportedVersion, codec.deserialize(legacy, alloc));
}

test "semantic_codec: import expression use scopes survive cache independently from owners" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "function read(x=import('./parameter')) { return import('./body'); } with({}){import('./with');}");
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".cjs");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_module = false;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();
    const sem: ModuleSemanticData = .{
        .symbols = analyzer.symbols,
        .scopes = analyzer.scopes.items,
        .scope_maps = analyzer.scope_maps.items,
        .scope_owner_map = analyzer.scope_owner_map,
        .node_scope_provenance = analyzer.node_scope_provenance,
        .exported_names = analyzer.exported_names,
        .symbol_ids = analyzer.symbol_ids.items,
        .unresolved_references = analyzer.unresolved_references,
        .references = analyzer.references.items,
    };
    var bytes: std.ArrayList(u8) = .empty;
    try codec.serialize(&sem, &bytes, a);
    const restored = try codec.deserialize(bytes.items, a);
    try testing.expectEqual(@as(u32, 3), restored.node_scope_provenance.count());
    var entries = sem.node_scope_provenance.iterator();
    while (entries.next()) |entry| {
        try @import("../../semantic/test_node_equality.zig").expectEqualDeep(entry.value_ptr.*, restored.node_scope_provenance.get(entry.key_ptr.*).?);
        try testing.expect(!restored.scope_owner_map.contains(@backingInt(entry.key_ptr.*)));
    }
    var editor = try sem.beginEdit(a, &parser.ast);
    _ = try editor.finish();
    editor = try sem.beginEdit(a, &parser.ast);
    editor.node_scope_provenance.clearRetainingCapacity();
    try testing.expectError(error.InvalidScope, editor.finish());
    editor = try sem.beginEdit(a, &parser.ast);
    var scope_entries = editor.node_scope_provenance.keyIterator();
    const first = scope_entries.next().?.*;
    editor.node_scope_provenance.getPtr(first).?.scope = @fromBackingInt(@as(u32, 0));
    try testing.expectError(error.InvalidScope, editor.finish());
}

test "semantic_codec: Annex B lexical variable parameter roles round-trip without identity reconstruction" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "function run(value=1){var value;{function read(){return 42}}return value}");
    var parser = Parser.init(allocator, &scanner);
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    const roles = @import("../../semantic/annex_b_function.zig");
    var lexical: u32 = std.math.maxInt(u32);
    for (analyzer.symbols.items, 0..) |symbol, index| {
        if (!symbol.annex_b_alias.variable.isNone()) lexical = @intCast(index);
    }
    try testing.expect(lexical != std.math.maxInt(u32));
    const original = (try roles.forSymbol(analyzer.symbols.items, @fromBackingInt(lexical))).?;
    var sem = ModuleSemanticData{
        .symbols = analyzer.symbols,
        .scopes = analyzer.scopes.items,
        .scope_maps = analyzer.scope_maps.items,
        .scope_owner_map = analyzer.scope_owner_map,
        .exported_names = analyzer.exported_names,
        .symbol_ids = analyzer.symbol_ids.items,
        .unresolved_references = analyzer.unresolved_references,
        .references = analyzer.references.items,
        .numeric_const_texts = analyzer.numeric_const_texts,
        .helper_scope_map = analyzer.helper_scope_map,
    };
    const original_kind = sem.symbols.items[lexical].kind;
    const original_flags = sem.symbols.items[lexical].decl_flags;
    for ([_]@import("../../semantic/symbol.zig").AnnexBFunctionAlias.State{ .native, .lowered, .lowered_catch }) |state| {
        sem.symbols.items[lexical].kind = if (state == .lowered_catch) .catch_binding else original_kind;
        sem.symbols.items[lexical].decl_flags = sem.symbols.items[lexical].kind.declFlags();
        sem.symbols.items[lexical].annex_b_alias.state = state;
        var bytes: std.ArrayList(u8) = .empty;
        try codec.serialize(&sem, &bytes, allocator);
        const restored = try codec.deserialize(bytes.items, allocator);
        const actual = (try roles.forSymbol(restored.symbols.items, @fromBackingInt(lexical))).?;
        try testing.expectEqual(original.lexical, actual.lexical);
        try testing.expectEqual(original.variable, actual.variable);
        try testing.expectEqual(state, actual.state);
        try testing.expectEqual(original.source_assignment_count, actual.source_assignment_count);
        var observed_copy = false;
        for (sem.symbols.items, restored.symbols.items) |before, after| {
            try testing.expectEqualDeep(before.parameter_copy, after.parameter_copy);
            if (!before.parameter_copy.parameter_source.isNone()) observed_copy = true;
        }
        try testing.expect(observed_copy);
        try testing.expectEqualSlices(?u32, sem.symbol_ids, restored.symbol_ids);
        try testing.expectEqual(@import("../domain/graph/module.zig").SemanticOwnerToken.unassigned, restored.owner_token);
    }
    sem.symbols.items[lexical].annex_b_alias.state = .lowered_catch;
    for ([_]@import("../../semantic/symbol.zig").SymbolKind{ .function_decl, .variable_var, .parameter }) |kind| {
        sem.symbols.items[lexical].kind = kind;
        var invalid_state_kind: std.ArrayList(u8) = .empty;
        try testing.expectError(error.InvalidAnnexBRole, codec.serialize(&sem, &invalid_state_kind, allocator));
    }
    sem.symbols.items[lexical].kind = original_kind;
    sem.symbols.items[lexical].decl_flags = original_flags;
    sem.symbols.items[lexical].annex_b_alias.state = .native;
    const saved_alias = sem.symbols.items[lexical].annex_b_alias;
    var copied_parameter: ?u32 = null;
    sem.symbols.items[lexical].annex_b_alias = .{};
    var rejected: std.ArrayList(u8) = .empty;
    try testing.expectError(error.InvalidAnnexBRole, codec.serialize(&sem, &rejected, allocator));
    sem.symbols.items[lexical].annex_b_alias = saved_alias;
    for (sem.symbols.items, 0..) |symbol, index| {
        if (symbol.parameter_copy.parameter_source.isNone()) continue;
        copied_parameter = @backingInt(symbol.parameter_copy.parameter_source);
        sem.symbols.items[index].parameter_copy = .{};
        try testing.expectError(error.InvalidParameterBodyVarRole, codec.serialize(&sem, &rejected, allocator));
        sem.symbols.items[index].parameter_copy = symbol.parameter_copy;
    }
    var valid: std.ArrayList(u8) = .empty;
    try codec.serialize(&sem, &valid, allocator);
    const patterns = [_][5]u32{
        .{ @backingInt(saved_alias.variable), 0, saved_alias.source_assignment_count, std.math.maxInt(u32), 0 },
        .{ std.math.maxInt(u32), 0, 0, copied_parameter.?, 0 },
    };
    for (patterns, 0..) |words, index| {
        var pattern: [21]u8 = undefined;
        for (words, 0..) |word, offset| std.mem.writeInt(u32, pattern[offset * 4 ..][0..4], word, .little);
        pattern[20] = if (index == 0) 1 else 2;
        const start = std.mem.indexOf(u8, valid.items, &pattern) orelse return error.MissingEncodedSourceRole;
        try testing.expectEqual(start, std.mem.lastIndexOf(u8, valid.items, &pattern).?);
        const corrupt = try allocator.dupe(u8, valid.items);
        if (index == 0) {
            std.mem.writeInt(u32, corrupt[start..][0..4], std.math.maxInt(u32), .little);
            std.mem.writeInt(u32, corrupt[start + 8 ..][0..4], 0, .little);
        } else {
            std.mem.writeInt(u32, corrupt[start + 12 ..][0..4], std.math.maxInt(u32), .little);
        }
        // Keep the independent source-operation marker and a valid checksum.
        // Losing the optional tuple must be a miss, never a name-based repair.
        std.mem.writeInt(u64, corrupt[8..16], @import("../../util/wyhash.zig").hashU64(corrupt[16..]), .little);
        try testing.expectError(error.Truncated, codec.deserialize(corrupt, allocator));
    }
}

test "enum outer binding codec24 retains lexical source identity and rejects codec23" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "function f(){enum E{A=7};return E}");
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    var ana = SemanticAnalyzer.init(a, &parser.ast);
    ana.is_ts = true;
    ana.enable_exact_declaration_anchors = true;
    try ana.analyze();
    const sem = ModuleSemanticData{
        .symbols = ana.symbols,
        .scopes = ana.scopes.items,
        .scope_maps = ana.scope_maps.items,
        .scope_owner_map = ana.scope_owner_map,
        .exported_names = ana.exported_names,
        .symbol_ids = ana.symbol_ids.items,
        .unresolved_references = ana.unresolved_references,
        .references = ana.references.items,
    };
    var bytes: std.ArrayList(u8) = .empty;
    try codec.serialize(&sem, &bytes, a);
    const restored = try codec.deserialize(bytes.items, a);
    var enums: usize = 0;
    for (parser.ast.nodes.items) |node| {
        if (node.tag != .ts_enum_declaration) continue;
        const name = parser.ast.readExtraNode(node.data.extra, @import("../../parser/ast.zig").EnumExtra.name);
        const id = ana.symbol_ids.items[@backingInt(name)].?;
        try testing.expectEqual(.variable_let, restored.symbols.items[id].kind);
        try testing.expectEqual(ana.symbols.items[id].scope_id, restored.symbols.items[id].scope_id);
        try testing.expectEqual(@as(?u32, id), restored.symbol_ids[@backingInt(name)]);
        enums += 1;
    }
    try testing.expectEqual(@as(usize, 1), enums);
    for ([_]u32{ 23, 24 }) |legacy_version| {
        std.mem.writeInt(u32, bytes.items[4..8], legacy_version, .little);
        try testing.expectError(error.UnsupportedVersion, codec.deserialize(bytes.items, a));
    }
}

test "static block environment codec25 restores exact var owners with matching cached AST" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "class C{static{var value=3;this.a=()=>value}static{var value=9;this.b=()=>value}}");
    var parser = Parser.init(a, &scanner);
    const root = try parser.parse();
    var ana = SemanticAnalyzer.init(a, &parser.ast);
    ana.enable_exact_declaration_anchors = true;
    try ana.analyze();
    const sem = ModuleSemanticData{
        .symbols = ana.symbols,
        .scopes = ana.scopes.items,
        .scope_maps = ana.scope_maps.items,
        .scope_owner_map = ana.scope_owner_map,
        .class_self_symbol_map = ana.class_self_symbol_map,
        .exported_names = ana.exported_names,
        .symbol_ids = ana.symbol_ids.items,
        .unresolved_references = ana.unresolved_references,
        .references = ana.references.items,
    };
    var bytes: std.ArrayList(u8) = .empty;
    try codec.serialize(&sem, &bytes, a);
    var restored = try codec.deserialize(bytes.items, a);
    var ast_bytes: std.ArrayList(u8) = .empty;
    const ast_codec = @import("../../parser/ast_codec.zig");
    try ast_codec.serialize(&parser.ast, &ast_bytes, a);
    var restored_ast = try ast_codec.deserialize(ast_bytes.items, a);
    var ids: std.ArrayList(u32) = .empty;
    for (restored_ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .binding_identifier or !std.mem.eql(u8, restored_ast.getText(node.span), "value")) continue;
        const sid = restored.symbol_ids[raw].?;
        try testing.expectEqual(.class_static_block, restored.scopes[restored.symbols.items[sid].scope_id.toIndex()].kind);
        try testing.expectEqual(ana.symbol_ids.items[raw], restored.symbol_ids[raw]);
        try ids.append(a, sid);
    }
    try testing.expectEqual(@as(usize, 2), ids.items.len);
    try testing.expect(ids.items[0] != ids.items[1]);
    var t = try @import("../../transformer/transformer.zig").Transformer.init(a, &restored_ast, .{ .unsupported = @import("../../transformer/options.zig").TransformOptions.compat.fromESTarget(.es5) });
    try t.initSymbolIdsOwned(&restored_ast, restored.symbol_ids);
    t.symbols = restored.symbols.items;
    t.scopes = restored.scopes;
    t.scope_maps = restored.scope_maps;
    t.references = restored.references;
    t.scope_owner_map = restored.scope_owner_map;
    t.class_self_symbol_map = restored.class_self_symbol_map;
    t.unresolved_references = &restored.unresolved_references;
    t.semantic_edit_enabled = true;
    try t.buildBlockRenameMap();
    _ = try t.visitNode(root);
    for (ids.items) |id| {
        const storage = t.semantic_editor.?.symbols.items[id].scope_id;
        try testing.expectEqual(.function, t.semantic_editor.?.scopes.items[storage.toIndex()].kind);
        try testing.expect(storage.toIndex() >= restored.scopes.len);
    }
    for ([_]u32{ 23, 24 }) |version| {
        std.mem.writeInt(u32, bytes.items[4..8], version, .little);
        try testing.expectError(error.UnsupportedVersion, codec.deserialize(bytes.items, a));
    }
}
