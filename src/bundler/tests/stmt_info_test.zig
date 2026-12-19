const std = @import("std");
const stmt_info = @import("../domain/analysis/stmt_info.zig");
const ModuleStmtInfos = stmt_info.ModuleStmtInfos;
const build = stmt_info.build;
const Scanner = @import("../../lexer/scanner.zig").Scanner;
const Parser = @import("../../parser/parser.zig").Parser;
const SemanticAnalyzer = @import("../../semantic/analyzer.zig").SemanticAnalyzer;

// ============================================================
// Tests
// ============================================================

fn buildTestInfos(allocator: std.mem.Allocator, source: []const u8) !struct {
    infos: ModuleStmtInfos,
    arena: std.heap.ArenaAllocator,
} {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const arena_alloc = arena.allocator();

    var scanner = try Scanner.init(arena_alloc, source);
    scanner.is_module = true;
    var parser = Parser.init(arena_alloc, &scanner);
    parser.is_module = true;
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(arena_alloc, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();

    const infos = (try build(
        allocator,
        &parser.ast,
        analyzer.symbols.items,
        analyzer.scopes.items,
        analyzer.symbol_ids.items,
        &analyzer.unresolved_references,
        false,
        false,
    )) orelse return error.NullResult;

    return .{ .infos = infos, .arena = arena };
}

fn buildSemanticTestInfos(allocator: std.mem.Allocator, source: []const u8) !struct {
    infos: ModuleStmtInfos,
    arena: std.heap.ArenaAllocator,
    hidden_symbol: u32,
} {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const arena_alloc = arena.allocator();

    var scanner = try Scanner.init(arena_alloc, source);
    scanner.is_module = true;
    var parser = Parser.init(arena_alloc, &scanner);
    parser.is_module = true;
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(arena_alloc, &parser.ast);
    analyzer.is_module = true;
    analyzer.enable_stmt_info = true;
    try analyzer.analyze();

    var hidden_symbol: ?u32 = null;
    for (analyzer.symbols.items, 0..) |symbol, i| {
        if (std.mem.eql(u8, parser.ast.getText(symbol.name), "hidden")) {
            hidden_symbol = @intCast(i);
            break;
        }
    }

    const infos = (try stmt_info.buildFromSemantic(
        allocator,
        &parser.ast,
        analyzer.symbols.items,
        analyzer.scopes.items,
        analyzer.symbol_ids.items,
        analyzer.references.items,
        null,
        false,
        false,
    )) orelse return error.NullResult;

    return .{
        .infos = infos,
        .arena = arena,
        .hidden_symbol = hidden_symbol orelse return error.MissingHiddenSymbol,
    };
}

test "stmt_info: function declarations" {
    const alloc = std.testing.allocator;
    var r = try buildTestInfos(alloc,
        \\function a() { return b(); }
        \\function b() { return 1; }
        \\function c() { return 2; }
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    // 3개 함수 선언 → 3개 StmtInfo
    try std.testing.expectEqual(@as(usize, 3), r.infos.stmts.len);
    // 각 statement는 1개 심볼 선언
    try std.testing.expectEqual(@as(usize, 1), r.infos.stmts[0].declared_symbols.len);
    try std.testing.expectEqual(@as(usize, 1), r.infos.stmts[1].declared_symbols.len);
    // a()는 b()를 참조
    try std.testing.expect(r.infos.stmts[0].referenced_symbols.len >= 1);
    // 함수 선언은 side-effect-free
    try std.testing.expect(!r.infos.stmts[0].has_side_effects);
}

test "stmt_info: fallback builder keeps every top-level redeclaration of one var symbol" {
    const alloc = std.testing.allocator;
    var r = try buildTestInfos(alloc,
        \\var x = 1;
        \\var x = 2;
        \\console.log(x);
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    try std.testing.expectEqual(@as(usize, 3), r.infos.stmts.len);
    try std.testing.expectEqual(@as(usize, 1), r.infos.stmts[0].declared_symbols.len);
    try std.testing.expectEqual(@as(usize, 1), r.infos.stmts[1].declared_symbols.len);
    const x_sym = r.infos.stmts[0].declared_symbols[0];
    try std.testing.expectEqual(x_sym, r.infos.stmts[1].declared_symbols[0]);
    try std.testing.expectEqual(@as(?u32, 1), r.infos.declaredStmtBySymbol(x_sym));
    try std.testing.expectEqualSlices(u32, &.{0}, r.infos.writerStmts(x_sym));

    var reachable = try r.infos.computeReachable(alloc, &.{});
    defer reachable.deinit();
    try std.testing.expect(reachable.isSet(0));
    try std.testing.expect(reachable.isSet(1));
    try std.testing.expect(reachable.isSet(2));
}

test "stmt_info: exact top-level writes retain every writer statement" {
    const alloc = std.testing.allocator;
    var r = try buildTestInfos(alloc,
        \\let hidden;
        \\hidden = "first";
        \\hidden = "last";
        \\export function observe() { eval("globalThis.observed = hidden"); }
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    try std.testing.expectEqual(@as(usize, 4), r.infos.stmts.len);
    const hidden_sym = r.infos.stmts[0].declared_symbols[0];
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, r.infos.writerStmts(hidden_sym));
}

test "stmt_info: semantic builder records each dynamic-root binding writer" {
    const alloc = std.testing.allocator;
    var r = try buildSemanticTestInfos(alloc,
        \\let hidden = "first";
        \\eval("globalThis.first = hidden");
        \\hidden = "middle";
        \\eval("globalThis.middle = hidden");
        \\hidden = "last";
        \\eval("globalThis.last = hidden");
        \\export const included = true;
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    try std.testing.expectEqualSlices(u32, &.{ 2, 4 }, r.infos.writerStmts(r.hidden_symbol));
}

test "stmt_info: import binding tracked" {
    const alloc = std.testing.allocator;
    var r = try buildTestInfos(alloc,
        \\import { x } from './mod';
        \\const y = x + 1;
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    // 2개 문
    try std.testing.expectEqual(@as(usize, 2), r.infos.stmts.len);
    // import → side-effect-free
    try std.testing.expect(!r.infos.stmts[0].has_side_effects);
    // import는 1개 심볼(x) 선언
    try std.testing.expect(r.infos.stmts[0].declared_symbols.len >= 1);
    // const y = x + 1 → x를 참조
    try std.testing.expect(r.infos.stmts[1].referenced_symbols.len >= 1);
}

test "stmt_info: import 선언 stmt 자신은 local 심볼을 referenced로 보고하지 않음 (#1558 Phase 5)" {
    // isImportLiveInModule이 entry import 자체를 "foo 참조"로 오해하지 않아야.
    // import stmt 자신이 foo를 참조한다고 보면 foo는 다른 곳에서 사용 안 돼도
    // always-live로 판정 → 불필요한 모듈 포함.
    const alloc = std.testing.allocator;
    var r = try buildTestInfos(alloc,
        \\import { foo } from './lib';
        \\console.log('no foo usage');
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    try std.testing.expectEqual(@as(usize, 2), r.infos.stmts.len);

    // import stmt는 foo를 declare하고, referenced_symbols에는 포함하지 않아야.
    const import_stmt = r.infos.stmts[0];
    try std.testing.expect(import_stmt.declared_symbols.len >= 1);
    const foo_sym = import_stmt.declared_symbols[0];

    // import stmt의 referenced_symbols에 foo가 없어야.
    for (import_stmt.referenced_symbols) |ref| {
        try std.testing.expect(ref != foo_sym);
    }
    // sym_to_referencing_stmts[foo]에 import stmt(index 0)가 없어야.
    if (foo_sym < r.infos.sym_to_referencing_stmts.len) {
        for (r.infos.sym_to_referencing_stmts[foo_sym]) |si| {
            try std.testing.expect(si != 0);
        }
    }
}

test "stmt_info: reachability BFS" {
    const alloc = std.testing.allocator;
    var r = try buildTestInfos(alloc,
        \\import { x } from './mod';
        \\function used() { return x; }
        \\function unused() { return 1; }
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    // used의 심볼 index 가져오기
    const used_sym = r.infos.stmts[1].declared_symbols[0];

    var reachable = try r.infos.computeReachable(alloc, &.{used_sym});
    defer reachable.deinit();

    // stmt 0 (import) → side-effect-free, x만 선언
    // stmt 1 (used) → seed, x 참조 → stmt 0 도달
    // stmt 2 (unused) → 미도달
    try std.testing.expect(reachable.isSet(0)); // import (used가 x 참조)
    try std.testing.expect(reachable.isSet(1)); // used (seed)
    try std.testing.expect(!reachable.isSet(2)); // unused (미도달)
}

test "stmt_info: unused import not reachable" {
    const alloc = std.testing.allocator;
    var r = try buildTestInfos(alloc,
        \\import { x } from './a';
        \\import { y } from './b';
        \\function used() { return x; }
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    const used_sym = r.infos.stmts[2].declared_symbols[0];

    var reachable = try r.infos.computeReachable(alloc, &.{used_sym});
    defer reachable.deinit();

    // used → x 참조 → import x 도달
    // import y → 미참조 → 미도달
    try std.testing.expect(reachable.isSet(0)); // import x
    try std.testing.expect(!reachable.isSet(1)); // import y (unused)
    try std.testing.expect(reachable.isSet(2)); // used
}

test "stmt_info: arrow function body references tracked" {
    // arktype flatMorph 패턴: import 심볼이 arrow function body에서 참조됨
    const alloc = std.testing.allocator;
    var r = try buildTestInfos(alloc,
        \\import { x } from './mod';
        \\export const fn1 = (a) => x + a;
        \\export const fn2 = () => 1;
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    // fn1은 x를 참조해야 함
    const fn1_stmt = r.infos.stmts[1];
    var has_x_ref = false;
    for (fn1_stmt.referenced_symbols) |sym| {
        // x의 심볼 인덱스와 매칭되는지
        if (r.infos.stmts[0].declared_symbols.len > 0) {
            if (sym == r.infos.stmts[0].declared_symbols[0]) {
                has_x_ref = true;
            }
        }
    }
    try std.testing.expect(has_x_ref); // fn1은 x를 참조

    // fn1을 seed로 BFS → import x도 reachable
    const fn1_sym = fn1_stmt.declared_symbols[0];
    var reachable = try r.infos.computeReachable(alloc, &.{fn1_sym});
    defer reachable.deinit();

    try std.testing.expect(reachable.isSet(0)); // import x (fn1이 참조)
    try std.testing.expect(reachable.isSet(1)); // fn1 (seed)
    try std.testing.expect(!reachable.isSet(2)); // fn2 (미도달)
}

test "stmt_info: var object literal with function value tracks closure refs (mobx-style)" {
    // mobx error message dict 패턴:
    //   var ga = {0: "x", 1: function(c){ return c + shared; }};
    //   function die(c) { return ga[c]; }
    //   function alive() { return die(0); }
    //
    // entry=alive → cascade reachable: alive → die → ga → shared.
    // entry=∅ → 모두 dead (모든 stmt pure: var/function decl).
    // 이 cascade 가 가능한 *유일한* 조건은 stmt_info graph 가
    // (1) var init object literal 의 function value 안 closure ref 를
    //     enclosing var decl 의 referenced_symbols 로,
    // (2) function decl body 안 ref 를 enclosing function decl 의
    //     referenced_symbols 로 귀속하는 것. N RFC #3267 step2 의 graph 검증.
    const alloc = std.testing.allocator;
    var r = try buildTestInfos(alloc,
        \\const shared = " err";
        \\var ga = {0: "x", 1: function(c){ return c + shared; }};
        \\function die(c) { return ga[c]; }
        \\function alive() { return die(0); }
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    try std.testing.expectEqual(@as(usize, 4), r.infos.stmts.len);

    const shared_sym = r.infos.stmts[0].declared_symbols[0];
    const ga_sym = r.infos.stmts[1].declared_symbols[0];
    const die_sym = r.infos.stmts[2].declared_symbols[0];
    const alive_sym = r.infos.stmts[3].declared_symbols[0];

    // (1) var ga init 안 function value 가 shared 를 ref → stmt 1 의 referenced_symbols 에 shared.
    var ga_refs_shared = false;
    for (r.infos.stmts[1].referenced_symbols) |s| {
        if (s == shared_sym) ga_refs_shared = true;
    }
    try std.testing.expect(ga_refs_shared);

    // (2) function die body 가 ga 를 ref → stmt 2 의 referenced_symbols 에 ga.
    var die_refs_ga = false;
    for (r.infos.stmts[2].referenced_symbols) |s| {
        if (s == ga_sym) die_refs_ga = true;
    }
    try std.testing.expect(die_refs_ga);

    // (3) function alive body 가 die 를 ref → stmt 3 의 referenced_symbols 에 die.
    var alive_refs_die = false;
    for (r.infos.stmts[3].referenced_symbols) |s| {
        if (s == die_sym) alive_refs_die = true;
    }
    try std.testing.expect(alive_refs_die);

    // entry=alive → cascade (alive → die → ga → shared) 모두 reachable.
    {
        var reachable = try r.infos.computeReachable(alloc, &.{alive_sym});
        defer reachable.deinit();
        try std.testing.expect(reachable.isSet(0)); // shared
        try std.testing.expect(reachable.isSet(1)); // ga
        try std.testing.expect(reachable.isSet(2)); // die
        try std.testing.expect(reachable.isSet(3)); // alive (seed)
    }

    // entry=∅ + 모든 stmt pure → 아무것도 reachable 아님.
    {
        var reachable = try r.infos.computeReachable(alloc, &.{});
        defer reachable.deinit();
        try std.testing.expect(!reachable.isSet(0));
        try std.testing.expect(!reachable.isSet(1));
        try std.testing.expect(!reachable.isSet(2));
        try std.testing.expect(!reachable.isSet(3));
    }

    // entry=die → die → ga → shared. alive 는 unreachable.
    {
        var reachable = try r.infos.computeReachable(alloc, &.{die_sym});
        defer reachable.deinit();
        try std.testing.expect(reachable.isSet(0)); // shared
        try std.testing.expect(reachable.isSet(1)); // ga
        try std.testing.expect(reachable.isSet(2)); // die (seed)
        try std.testing.expect(!reachable.isSet(3)); // alive
    }
}

test "stmt_info: multi-statement module with arrow closures (arktype pattern)" {
    // arktype records.js 패턴: 22개 statement, import가 arrow body에서 참조
    const alloc = std.testing.allocator;
    var r = try buildTestInfos(alloc,
        \\import { noSuggest } from './errors';
        \\import { flatMorph } from './flatMorph';
        \\export const entriesOf = Object.entries;
        \\export const fromEntries = (entries) => Object.fromEntries(entries);
        \\export const keysOf = (o) => Object.keys(o);
        \\export const isKeyOf = (k, o) => k in o;
        \\export const hasKey = (o, k) => k in o;
        \\export const hasDefinedKey = (o, k) => o[k] !== undefined;
        \\export const splitByKeys = (o, leftKeys) => {
        \\    const l = {};
        \\    const r = {};
        \\    let k;
        \\    for (k in o) {
        \\        if (k in leftKeys) l[k] = o[k];
        \\        else r[k] = o[k];
        \\    }
        \\    return [l, r];
        \\};
        \\export const invert = (t) => flatMorph(t, (k, v) => [v, k]);
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    // "invert" statement가 flatMorph를 참조하는지 확인
    // flatMorph는 stmt 1 (import)에서 선언
    const flatMorph_sym = r.infos.stmts[1].declared_symbols[0];

    // invert는 마지막 statement
    const last_stmt = r.infos.stmts[r.infos.stmts.len - 1];
    var has_ref = false;
    for (last_stmt.referenced_symbols) |sym| {
        if (sym == flatMorph_sym) has_ref = true;
    }
    try std.testing.expect(has_ref); // invert는 flatMorph를 참조해야 함

    // invert를 seed로 BFS → flatMorph import도 reachable
    if (last_stmt.declared_symbols.len > 0) {
        var reachable = try r.infos.computeReachable(alloc, &.{last_stmt.declared_symbols[0]});
        defer reachable.deinit();
        try std.testing.expect(reachable.isSet(1)); // flatMorph import reachable
    }
}

fn buildTestInfosWithCjs(allocator: std.mem.Allocator, source: []const u8) !struct {
    infos: ModuleStmtInfos,
    arena: std.heap.ArenaAllocator,
} {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const arena_alloc = arena.allocator();

    var scanner = try Scanner.init(arena_alloc, source);
    var parser = Parser.init(arena_alloc, &scanner);
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(arena_alloc, &parser.ast);
    try analyzer.analyze();

    const infos = (try build(
        allocator,
        &parser.ast,
        analyzer.symbols.items,
        analyzer.scopes.items,
        analyzer.symbol_ids.items,
        &analyzer.unresolved_references,
        true,
        false,
    )) orelse return error.NullResult;

    return .{ .infos = infos, .arena = arena };
}

test "stmt_info: CJS export fact 가 함수 body 내부 dynamic exports access 시 prune 비활성화" {
    const alloc = std.testing.allocator;
    var r = try buildTestInfosWithCjs(alloc,
        \\exports.a = 1;
        \\exports.c = [];
        \\exports.e = function init() { exports.c.push(99); };
        \\exports.e();
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    // 함수 body 안에서 exports.c.push(...) 가 발견되므로 모든 fact 의 is_safe_to_prune = false
    try std.testing.expect(r.infos.cjs_export_facts.len > 0);
    for (r.infos.cjs_export_facts) |fact| {
        try std.testing.expect(!fact.is_safe_to_prune);
    }
}

test "stmt_info: CJS export fact 가 함수 body 없는 모듈에서는 prune 가능 유지" {
    const alloc = std.testing.allocator;
    var r = try buildTestInfosWithCjs(alloc,
        \\exports.a = 1;
        \\exports.b = "hello";
        \\exports.c = [];
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    // 함수 정의가 없어 dynamic access 도 없음. 기존 prune 결정 유지.
    try std.testing.expect(r.infos.cjs_export_facts.len > 0);
    var any_safe = false;
    for (r.infos.cjs_export_facts) |fact| {
        if (fact.is_safe_to_prune) any_safe = true;
    }
    try std.testing.expect(any_safe);
}

test "stmt_info: 함수 RHS 가 exports 안 참조하면 prune 가능 유지" {
    const alloc = std.testing.allocator;
    var r = try buildTestInfosWithCjs(alloc,
        \\exports.used = function used() { return 1; };
        \\exports.unused = function unused() { return 2; };
    );
    defer r.infos.deinit();
    defer r.arena.deinit();

    try std.testing.expect(r.infos.cjs_export_facts.len > 0);
    var any_safe = false;
    for (r.infos.cjs_export_facts) |fact| {
        if (fact.is_safe_to_prune) any_safe = true;
    }
    try std.testing.expect(any_safe);
}

// A transform can project a generated storage declaration onto its source class
// span. That projection cannot turn reads of its exact SID into declarations.
fn expectOverlappingDeclarationSpanKeepsDependency(source: []const u8) !void {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, source);
    scanner.is_module = true;
    var parser = Parser.init(a, &scanner);
    parser.is_module = true;
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();
    const ast = &parser.ast;
    const root = ast.nodes.items[ast.nodes.items.len - 1];
    const statements = ast.extra_data.items[root.data.list.start .. root.data.list.start + root.data.list.len];
    const storage_sid: u32 = @intCast(analyzer.scope_maps.items[0].get("storage") orelse return error.MissingStorage);
    analyzer.symbols.items[storage_sid].declaration_span = ast.nodes.items[statements[1]].span;
    var infos = (try build(alloc, ast, analyzer.symbols.items, analyzer.scopes.items, analyzer.symbol_ids.items, &analyzer.unresolved_references, false, false)) orelse return error.NullResult;
    defer infos.deinit();
    try std.testing.expectEqualSlices(u32, &.{storage_sid}, infos.stmts[0].declared_symbols);
    try std.testing.expect(std.mem.indexOfScalar(u32, infos.stmts[1].declared_symbols, storage_sid) == null);
    try std.testing.expect(std.mem.indexOfScalar(u32, infos.stmts[1].referenced_symbols, storage_sid) != null);
    try std.testing.expectEqual(@as(?u32, 0), infos.declaredStmtBySymbol(storage_sid));
    var reachable = try infos.computeReachable(alloc, &.{});
    defer reachable.deinit();
    try std.testing.expect(reachable.isSet(0));
    try std.testing.expect(reachable.isSet(1));
    try std.testing.expect(reachable.isSet(2));
}

test "stmt_info: overlapping declaration span preserves method dependency" {
    try expectOverlappingDeclarationSpanKeepsDependency("const storage={};class Box{read(){return storage;}}console.log(new Box().read());");
}

test "stmt_info: overlapping declaration span preserves constructor dependency" {
    try expectOverlappingDeclarationSpanKeepsDependency("const storage={};class Box{constructor(){this.value=storage;}}console.log(new Box());");
}

test "stmt_info: overlapping declaration span preserves getter dependency" {
    try expectOverlappingDeclarationSpanKeepsDependency("const storage={};class Box{get value(){return storage;}}console.log(new Box().value);");
}

test "stmt_info: overlapping declaration span preserves static-method dependency" {
    try expectOverlappingDeclarationSpanKeepsDependency("const storage={};class Box{static read(){return storage;}}console.log(Box.read());");
}

test "stmt_info: overlapping declaration span preserves arrow dependency" {
    try expectOverlappingDeclarationSpanKeepsDependency("const storage={};const read=()=>storage;console.log(read());");
}

test "stmt_info: overlapping declaration span preserves ordinary-function dependency" {
    try expectOverlappingDeclarationSpanKeepsDependency("const storage={};function read(){return storage;}console.log(read());");
}

test "stmt_info: overlapping declaration span preserves parameter-default dependency" {
    try expectOverlappingDeclarationSpanKeepsDependency("const storage={};function read(value=storage){return value;}console.log(read());");
}

test "stmt_info: overlapping declaration span preserves generator dependency" {
    try expectOverlappingDeclarationSpanKeepsDependency("const storage={};function* read(){yield storage;}console.log(read().next());");
}

test "stmt_info: overlapping declaration span preserves async-function dependency" {
    try expectOverlappingDeclarationSpanKeepsDependency("const storage={};async function read(){return storage;}console.log(read());");
}

test "stmt_info: overlapping declaration span preserves write dependency" {
    try expectOverlappingDeclarationSpanKeepsDependency("let storage={};function read(){storage={n:1};return storage;}console.log(read());");
}

test "stmt_info: binding roles preserve imports and still discard dead closure storage" {
    const alloc = std.testing.allocator;
    var imports = try buildTestInfos(alloc, "import value from './value';import * as ns from './ns';import {item as local} from './item';console.log(value,ns,local);");
    defer imports.infos.deinit();
    defer imports.arena.deinit();
    for (imports.infos.stmts[0..3]) |stmt| {
        try std.testing.expectEqual(@as(usize, 1), stmt.declared_symbols.len);
        try std.testing.expectEqual(@as(usize, 0), stmt.referenced_symbols.len);
    }
    var live = try imports.infos.computeReachable(alloc, &.{});
    defer live.deinit();
    for (0..4) |i| try std.testing.expect(live.isSet(i));

    var dead = try buildTestInfos(alloc, "const storage={};const read=()=>storage;");
    defer dead.infos.deinit();
    defer dead.arena.deinit();
    var unused = try dead.infos.computeReachable(alloc, &.{});
    defer unused.deinit();
    try std.testing.expect(!unused.isSet(0));
    try std.testing.expect(!unused.isSet(1));
}

test "stmt_info: binding roles exclude nested parameters and member spellings" {
    const alloc = std.testing.allocator;
    var r = try buildTestInfos(alloc, "const storage={};function read(storage){return storage;}console.log(read(1));");
    defer r.infos.deinit();
    defer r.arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), r.infos.stmts[1].declared_symbols.len);
    try std.testing.expectEqual(@as(usize, 1), r.infos.stmts[1].referenced_symbols.len);
    try std.testing.expect(r.infos.stmts[1].referenced_symbols[0] != r.infos.stmts[0].declared_symbols[0]);
    var reachable = try r.infos.computeReachable(alloc, &.{});
    defer reachable.deinit();
    try std.testing.expect(!reachable.isSet(0));
    try std.testing.expect(reachable.isSet(1));
    try std.testing.expect(reachable.isSet(2));

    var members = try buildTestInfos(alloc, "const storage={};const box={storage:1};console.log(box.storage);");
    defer members.infos.deinit();
    defer members.arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), members.infos.stmts[1].referenced_symbols.len);
    var member_live = try members.infos.computeReachable(alloc, &.{});
    defer member_live.deinit();
    try std.testing.expect(!member_live.isSet(0));
    try std.testing.expect(member_live.isSet(1));
    try std.testing.expect(member_live.isSet(2));
}

test "stmt_info: removed import specifier cannot declare its reused live local node" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "import {value} from 'pkg';console.log(value);");
    scanner.is_module = true;
    var parser = Parser.init(a, &scanner);
    parser.is_module = true;
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();
    const ast = &parser.ast;
    const root_idx = ast.nodes.items.len - 1;
    const root = ast.nodes.items[root_idx];
    const statements = ast.extra_data.items[root.data.list.start .. root.data.list.start + root.data.list.len];
    const call_statement = statements[1];
    const value_sid: u32 = @intCast(analyzer.scope_maps.items[0].get("value").?);
    var reused = false;
    for (ast.nodes.items) |node| {
        if (node.tag != .import_specifier) continue;
        const local = node.data.binary.right;
        try std.testing.expectEqual(@as(?u32, value_sid), analyzer.symbol_ids.items[@backingInt(local)]);
        for (ast.nodes.items) |call| {
            if (call.tag != .call_expression) continue;
            const args_start = ast.extra_data.items[call.data.extra + 1];
            try std.testing.expectEqual(@as(u32, 1), ast.extra_data.items[call.data.extra + 2]);
            ast.extra_data.items[args_start] = @backingInt(local);
            reused = true;
        }
    }
    try std.testing.expect(reused);
    const new_statements = try ast.addNodeList(&.{@fromBackingInt(@intCast(call_statement))});
    ast.nodes.items[root_idx].data.list = new_statements;
    var infos = (try build(alloc, ast, analyzer.symbols.items, analyzer.scopes.items, analyzer.symbol_ids.items, &analyzer.unresolved_references, false, false)) orelse return error.NullResult;
    defer infos.deinit();
    try std.testing.expectEqual(@as(usize, 1), infos.stmts.len);
    try std.testing.expectEqualSlices(u32, &.{}, infos.stmts[0].declared_symbols);
    try std.testing.expectEqualSlices(u32, &.{value_sid}, infos.stmts[0].referenced_symbols);
    try std.testing.expectEqual(@as(?u32, null), infos.declaredStmtBySymbol(value_sid));
}
