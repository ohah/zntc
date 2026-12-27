const std = @import("std");
const emitter = @import("../domain/emission/emitter.zig");
const emit = emitter.emit;
const EmitOptions = emitter.EmitOptions;
const appendRuntimeHelpers = emitter.appendRuntimeHelpers;
const runtime_helper_emitter = @import("../domain/emission/runtime_helpers.zig");
const Linker = @import("../domain/linking/linker.zig").Linker;
const RuntimeHelpers = @import("../../transformer/runtime_helper_bits.zig").RuntimeHelpers;
const ModuleGraph = @import("../domain/graph/graph.zig").ModuleGraph;
const types = @import("../domain/types.zig");
const ModuleIndex = types.ModuleIndex;
const chunk_mod = @import("../domain/chunk/chunk.zig");
const resolve_cache_mod = @import("../domain/dependency/resolve_cache.zig");
const writeFile = @import("test_helpers.zig").writeFile;
const profile = @import("../../profile.zig");

// Test-only inspection of the emitted binding and its actual factory AST.
fn tdzBindingStart(source: []const u8, selected: []const u8) !usize {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try @import("../../lexer/scanner.zig").Scanner.init(a, source);
    var parser = @import("../../parser/parser.zig").Parser.init(a, &scanner);
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    const ast = &parser.ast;
    var matches: usize = 0;
    var result: usize = 0;
    var statements = ast.iterateExtraList(ast.getNode(root).data.list);
    while (statements.next()) |statement| {
        const declaration = ast.getNode(statement);
        if (declaration.tag != .variable_declaration) continue;
        const start = ast.readExtra(declaration.data.extra, 1);
        const length = ast.readExtra(declaration.data.extra, 2);
        for (ast.extra_data.items[start..][0..length]) |raw| {
            const declarator = ast.getNode(@fromBackingInt(raw));
            try std.testing.expectEqual(@import("../../parser/ast.zig").Node.Tag.variable_declarator, declarator.tag);
            const binding = ast.getNode(ast.readExtraNode(declarator.data.extra, 0));
            if (binding.tag != .binding_identifier or !std.mem.eql(u8, ast.getText(binding.data.string_ref), selected)) continue;
            const value = ast.getNode(ast.readExtraNode(declarator.data.extra, 2));
            try std.testing.expectEqual(@import("../../parser/ast.zig").Node.Tag.function_expression, value.tag);
            matches += 1;
            result = declaration.span.start;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), matches);
    return result;
}

fn buildGraph(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, entry_name: []const u8) !struct { graph: ModuleGraph, cache: resolve_cache_mod.ResolveCache } {
    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dp);
    const entry = try std.fs.path.resolve(allocator, &.{ dp, entry_name });
    defer allocator.free(entry);

    var cache = resolve_cache_mod.ResolveCache.init(allocator, .{
        .inputs = @import("test_helpers.zig").inputs,
    });
    var graph = ModuleGraph.init(allocator, &cache);
    try graph.build(std.testing.io, &.{entry});
    return .{ .graph = graph, .cache = cache };
}

test "emitter: single module" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x: number = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{}, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // TS 타입 스트리핑: "const x: number = 1;" → "const x = 1;"
    try std.testing.expect(std.mem.indexOf(u8, output, "const x = 1;") != null);
}

test "#4819 retained ES5 lexical lowering keeps exact local identities through emit" {
    const compat = @import("../../transformer/compat.zig");
    const helpers = @import("test_helpers.zig");
    const source = "function make(input) { let result = input + 1; return result; } class Read { constructor(input) { let result = input + 2; this.value = result; } } console.log(make(1), new Read(2).value);";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.js", source);
    const entry = try helpers.absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);

    var cache = resolve_cache_mod.ResolveCache.init(std.testing.allocator, .{ .inputs = @import("test_helpers.zig").inputs, .platform = .node });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    graph.transform_options_base.unsupported = compat.fromESTarget(.es5);

    profile.resetForTest();
    defer profile.resetForTest();
    profile.setIoForTest(std.testing.io);
    profile.addFromCsv("graph.discover.pm.semantic,graph.resync.semantic");
    try graph.build(std.testing.io, &.{entry});

    const module = graph.findModuleByPath(entry) orelse return error.MissingRetainedLexicalModule;
    const ast = &(module.ast orelse return error.MissingRetainedLexicalAst);
    const semantic = &(module.semantic orelse return error.MissingRetainedLexicalSemantic);
    try std.testing.expect(module.transform_cache != null);
    try std.testing.expect(profile.count(.graph_discover_pm_semantic) > 0);
    try std.testing.expectEqual(@as(u32, 0), profile.count(.graph_resync_semantic));

    var result_symbols: [2]u32 = undefined;
    var result_symbol_count: usize = 0;
    for (semantic.symbols.items, 0..) |symbol, raw_sid| {
        if (symbol.synthetic_kind != null or !std.mem.eql(u8, ast.getText(symbol.name), "result")) continue;
        try std.testing.expect(result_symbol_count < result_symbols.len);
        result_symbols[result_symbol_count] = @intCast(raw_sid);
        result_symbol_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), result_symbol_count);
    try std.testing.expect(result_symbols[0] != result_symbols[1]);
    try std.testing.expect(semantic.symbols.items[result_symbols[0]].scope_id != semantic.symbols.items[result_symbols[1]].scope_id);

    for (result_symbols) |sid| {
        var declaration_count: usize = 0;
        var read_count: usize = 0;
        for (semantic.references) |reference| {
            if (@backingInt(reference.symbol_id) != sid) continue;
            if (reference.flags.declare) {
                declaration_count += 1;
                const declaration_raw = @backingInt(reference.declaration_node_index);
                try std.testing.expect(declaration_raw < ast.nodes.items.len);
                try std.testing.expect(declaration_raw < semantic.symbol_ids.len);
                const declaration = ast.nodes.items[declaration_raw];
                try std.testing.expectEqual(@import("../../parser/ast.zig").Node.Tag.binding_identifier, declaration.tag);
                try std.testing.expectEqualStrings("result", ast.identifierNameText(declaration));
                try std.testing.expectEqual(@as(?u32, sid), semantic.symbol_ids[declaration_raw]);
            } else if (reference.flags.read or reference.flags.write) {
                read_count += 1;
                const reference_raw = @backingInt(reference.node_index);
                try std.testing.expect(reference_raw < ast.nodes.items.len);
                try std.testing.expect(reference_raw < semantic.symbol_ids.len);
                const reference_node = ast.nodes.items[reference_raw];
                try std.testing.expectEqual(@import("../../parser/ast.zig").Node.Tag.identifier_reference, reference_node.tag);
                try std.testing.expectEqualStrings("result", ast.identifierNameText(reference_node));
                try std.testing.expectEqual(@as(?u32, sid), semantic.symbol_ids[reference_raw]);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), declaration_count);
        try std.testing.expectEqual(@as(usize, 1), read_count);
    }

    var named_identifier_count: usize = 0;
    for (ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .binding_identifier and node.tag != .identifier_reference) continue;
        if (!std.mem.eql(u8, ast.identifierNameText(node), "result")) continue;
        named_identifier_count += 1;
        try std.testing.expect(raw < semantic.symbol_ids.len);
        const sid = semantic.symbol_ids[raw] orelse return error.MissingRetainedResultSymbolId;
        try std.testing.expect(sid == result_symbols[0] or sid == result_symbols[1]);
    }
    try std.testing.expectEqual(@as(usize, 4), named_identifier_count);

    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    try linker.finalize(.{ .compute_renames = true, .compute_mangling = false });
    linker.populateImportSymbols();

    const emit_options: EmitOptions = .{
        .format = .esm,
        .transform_options_base = graph.transform_options_base,
        .unsupported = graph.transform_options_base.unsupported,
    };
    const emitted = try emitter.emitWithTreeShaking(std.testing.io, std.testing.allocator, &graph, &emit_options, &linker, null);
    defer emitted.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, emitted.output, "let result") == null);

    const native = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", source },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(native.stdout);
    defer std.testing.allocator.free(native.stderr);

    try writeFile(tmp.dir, "output.mjs", emitted.output);
    const output_path = try helpers.absPath(&tmp, "output.mjs");
    defer std.testing.allocator.free(output_path);
    const actual = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", output_path },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    });
    defer std.testing.allocator.free(actual.stdout);
    defer std.testing.allocator.free(actual.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, native.term);
    if (actual.term != .exited or actual.term.exited != 0) std.debug.print("emitted ES5 stderr:\n{s}\n", .{actual.stderr});
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, actual.term);
    try std.testing.expectEqualStrings(native.stdout, actual.stdout);
    try std.testing.expectEqualStrings("2 4\n", actual.stdout);
}

test "emitter: two modules exec order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './b';\nconst a = 1;");
    try writeFile(tmp.dir, "b.ts", "const b = 2;");

    var result = try buildGraph(std.testing.allocator, &tmp, "a.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{}, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // b.ts가 a.ts보다 먼저 출력 (exec_index 순서)
    const b_pos = std.mem.indexOf(u8, output, "const b = 2;") orelse return error.TestUnexpectedResult;
    const a_pos = std.mem.indexOf(u8, output, "const a = 1;") orelse return error.TestUnexpectedResult;
    try std.testing.expect(b_pos < a_pos);
}

test "emitter: minified output" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x: number = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{ .minify_whitespace = true }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // minify: 모듈 경계 주석 없음
    try std.testing.expect(std.mem.indexOf(u8, output, "// ---") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "const x=1;") != null);
}

test "emitter: IIFE format" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{ .format = .iife }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    try std.testing.expect(std.mem.startsWith(u8, output, "(() => {\n"));
    try std.testing.expect(std.mem.endsWith(u8, output, "})();\n"));
}

test "emitter: IIFE format — ES5 target uses `function` wrapper" {
    // arrow 미지원 타겟(ES5)에서는 기존 `(function() { ... })()` 형태를 유지해야 한다.
    const compat = @import("../../transformer/compat.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "var x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .format = .iife,
        .unsupported = compat.fromESTarget(.es5),
    }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    try std.testing.expect(std.mem.startsWith(u8, output, "(function() {\n"));
    try std.testing.expect(std.mem.endsWith(u8, output, "})();\n"));
}

test "emitter: CJS format" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{ .format = .cjs }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    try std.testing.expect(std.mem.startsWith(u8, output, "\"use strict\";\n"));
}

test "emitter: empty graph" {
    var cache = resolve_cache_mod.ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &graph, &.{}, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    try std.testing.expectEqual(@as(usize, 0), output.len);
}

test "emitter: chain A → B → C order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './b';\nconst a = 'a';");
    try writeFile(tmp.dir, "b.ts", "import './c';\nconst b = 'b';");
    try writeFile(tmp.dir, "c.ts", "const c = 'c';");

    var result = try buildGraph(std.testing.allocator, &tmp, "a.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{}, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // C → B → A 순서
    const c_pos = std.mem.indexOf(u8, output, "const c = \"c\";") orelse return error.TestUnexpectedResult;
    const b_pos = std.mem.indexOf(u8, output, "const b = \"b\";") orelse return error.TestUnexpectedResult;
    const a_pos = std.mem.indexOf(u8, output, "const a = \"a\";") orelse return error.TestUnexpectedResult;
    try std.testing.expect(c_pos < b_pos);
    try std.testing.expect(b_pos < a_pos);
}

test "emitter: TS enum and interface stripping" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts",
        \\interface Foo { x: number; }
        \\enum Color { Red, Green, Blue }
        \\const x: Foo = { x: 1 };
    );

    var result = try buildGraph(std.testing.allocator, &tmp, "a.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{}, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // interface 제거됨
    try std.testing.expect(std.mem.indexOf(u8, output, "interface") == null);
    // enum → IIFE 변환
    try std.testing.expect(std.mem.indexOf(u8, output, "Color") != null);
    // 일반 코드 유지
    try std.testing.expect(std.mem.indexOf(u8, output, "const x") != null);
}

// ============================================================
// Single-use Inline Bundle Tests (#1666 Phase 2+3)
// ============================================================

test "inline (bundle): 함수 body 안 literal — inline" {
    // single-file 테스트는 minify_test.zig 가 커버. 이 테스트는 bundler 경로 (emit)
    // 에서도 inline 이 동작함을 확인 — emitter 가 initInPlace 를 통해 module.ast 를
    // mutate 하고 minify 의 inline pass 가 그 위에서 도는 흐름을 end-to-end 검증.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts",
        \\function work() {
        \\  const n = 42;
        \\  return n;
        \\}
        \\console.log(work());
    );

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{}, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // work 내부 const n=42 는 return 에 inline 되어 사라졌어야.
    try std.testing.expect(std.mem.indexOf(u8, output, "const n = 42") == null);
    // return 42 가 출력에 존재 (inline 결과).
    try std.testing.expect(std.mem.indexOf(u8, output, "return 42") != null);
}

test "inline (bundle): top-level const — 보존 (scope=0)" {
    // module top-level 은 tree-shaker 영역이라 inline 하지 않는다 (scope_id=0 가드).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts",
        \\const MODE = "production";
        \\console.log(MODE);
    );

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{}, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // 여전히 MODE 선언이 남아있고 console.log 가 그걸 참조.
    try std.testing.expect(std.mem.indexOf(u8, output, "MODE") != null);
}

test "inline (bundle): 크로스 모듈 — 각 모듈 함수 내부 별개로 inline" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "helpers.ts",
        \\export function dbl(x: number) {
        \\  const factor = 2;
        \\  return x * factor;
        \\}
    );
    try writeFile(tmp.dir, "index.ts",
        \\import { dbl } from "./helpers";
        \\function run() {
        \\  const base = 10;
        \\  return dbl(base);
        \\}
        \\console.log(run());
    );

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{}, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // 두 함수의 internal const 모두 inline.
    try std.testing.expect(std.mem.indexOf(u8, output, "const factor") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "const base") == null);
    // inline 결과물 확인.
    try std.testing.expect(std.mem.indexOf(u8, output, "x * 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "dbl(10)") != null);
}

test "inline (bundle): container literal 여러 모듈에 걸쳐" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "config.ts",
        \\export function defaults() {
        \\  const cfg = { timeout: 5000, retries: 3 };
        \\  return cfg;
        \\}
    );
    try writeFile(tmp.dir, "index.ts",
        \\import { defaults } from "./config";
        \\function load() {
        \\  const opts = [1, 2, 3];
        \\  return { opts, ...defaults() };
        \\}
        \\console.log(load());
    );

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{}, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // cfg 는 inline 되어 사라짐.
    try std.testing.expect(std.mem.indexOf(u8, output, "const cfg") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "return { timeout: 5000, retries: 3 }") != null);
    // opts 는 shorthand property 의 value 가 identifier_reference 라 inline 조건 미충족 → 보존.
    try std.testing.expect(std.mem.indexOf(u8, output, "const opts") != null);
}

test "inline (bundle): minify_syntax 플래그 없어도 inline 실행 (#1552)" {
    // #1552 per: minify pass 는 --minify 여부와 무관하게 항상 실행 — inline 도 따라간다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts",
        \\function compute() {
        \\  const answer = 42;
        \\  return answer;
        \\}
        \\compute();
    );

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    // minify_syntax=false (기본) — 그래도 inline 돌아야 함.
    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{ .minify_syntax = false }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    try std.testing.expect(std.mem.indexOf(u8, output, "const answer") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "return 42") != null);
}

test "inline (bundle): shared module 내부 inline — emitChunks 경로" {
    // code splitting 으로 shared module 이 common chunk 에 올라가는 시나리오.
    // emitChunks 도 D1c 이후 in-place 경로라 inline 동작해야 함.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "shared.ts",
        \\export function helper() {
        \\  const secret = "x";
        \\  return secret;
        \\}
    );
    try writeFile(tmp.dir, "a.ts",
        \\import { helper } from "./shared";
        \\console.log("a:", helper());
    );
    try writeFile(tmp.dir, "b.ts",
        \\import { helper } from "./shared";
        \\console.log("b:", helper());
    );

    var result = try buildGraphMultiEntry(std.testing.allocator, &tmp, &.{ "a.ts", "b.ts" });
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const ep_a = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "a.ts" });
    defer std.testing.allocator.free(ep_a);
    const ep_b = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "b.ts" });
    defer std.testing.allocator.free(ep_b);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{ ep_a, ep_b }, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{}, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    // common chunk 에서 helper 의 const secret 이 inline 되었는지 확인.
    var found_inlined = false;
    for (outputs) |o| {
        if (std.mem.indexOf(u8, o.contents, "const secret") != null) return error.TestUnexpectedResult;
        if (std.mem.indexOf(u8, o.contents, "return \"x\"") != null) {
            found_inlined = true;
        }
    }
    try std.testing.expect(found_inlined);
}

// ============================================================
// emitChunks Tests
// ============================================================

fn buildGraphMultiEntry(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, entry_names: []const []const u8) !struct { graph: ModuleGraph, cache: resolve_cache_mod.ResolveCache } {
    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dp);

    var entries: std.ArrayList([]const u8) = .empty;
    defer {
        for (entries.items) |e| allocator.free(e);
        entries.deinit(allocator);
    }
    for (entry_names) |name| {
        try entries.append(allocator, try std.fs.path.resolve(allocator, &.{ dp, name }));
    }

    var cache = resolve_cache_mod.ResolveCache.init(allocator, .{
        .inputs = @import("test_helpers.zig").inputs,
    });
    var graph = ModuleGraph.init(allocator, &cache);
    try graph.build(std.testing.io, entries.items);
    return .{ .graph = graph, .cache = cache };
}

test "emitChunks: single chunk produces one OutputFile" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{}, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expectEqualStrings("index.js", outputs[0].path);
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "const x = 1;") != null);
}

test "emitChunks: parallel module emit preserves ordered output" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const module_count = 40;
    var entry_source: std.ArrayList(u8) = .empty;
    defer entry_source.deinit(std.testing.allocator);
    for (0..module_count) |i| {
        const import_line = try std.fmt.allocPrint(std.testing.allocator, "import {{ value{d} }} from './mod{d}';\n", .{ i, i });
        defer std.testing.allocator.free(import_line);
        try entry_source.appendSlice(std.testing.allocator, import_line);
    }
    try entry_source.appendSlice(std.testing.allocator, "console.log(");
    for (0..module_count) |i| {
        if (i > 0) try entry_source.appendSlice(std.testing.allocator, ", ");
        const name = try std.fmt.allocPrint(std.testing.allocator, "value{d}", .{i});
        defer std.testing.allocator.free(name);
        try entry_source.appendSlice(std.testing.allocator, name);
    }
    try entry_source.appendSlice(std.testing.allocator, ");\n");
    try writeFile(tmp.dir, "index.ts", entry_source.items);
    for (0..module_count) |i| {
        const file_name = try std.fmt.allocPrint(std.testing.allocator, "mod{d}.ts", .{i});
        defer std.testing.allocator.free(file_name);
        const source = try std.fmt.allocPrint(std.testing.allocator, "export const value{d} = {d};\n", .{ i, i });
        defer std.testing.allocator.free(source);
        try writeFile(tmp.dir, file_name, source);
    }

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();
    result.graph.max_threads = 2;

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    var serial_graph = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer serial_graph.deinit();
    var parallel_graph = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer parallel_graph.deinit();

    const emit_options: EmitOptions = .{ .sourcemap = .{ .enable = true } };
    const serial = try emitter.emitChunks(std.testing.allocator, &result.graph, &serial_graph, &emit_options, null);
    defer {
        for (serial) |o| o.deinit(std.testing.allocator);
        std.testing.allocator.free(serial);
    }
    const parallel = try emitter.emitChunksWithIo(std.testing.io, std.testing.allocator, &result.graph, &parallel_graph, &emit_options, null);
    defer {
        for (parallel) |o| o.deinit(std.testing.allocator);
        std.testing.allocator.free(parallel);
    }

    try std.testing.expectEqual(serial.len, parallel.len);
    try std.testing.expectEqual(@as(usize, 1), serial.len);
    for (serial, parallel) |serial_file, parallel_file| {
        try std.testing.expectEqualStrings(serial_file.path, parallel_file.path);
        try std.testing.expectEqualStrings(serial_file.contents, parallel_file.contents);
        try std.testing.expectEqualStrings(serial_file.sourcemap.?, parallel_file.sourcemap.?);
        // Check the final chunk after all module buffers have been released.
        // A matching but incomplete serial map would hide a lifetime bug.
        for (0..module_count) |i| {
            var buf: [32]u8 = undefined;
            const path = try std.fmt.bufPrint(&buf, "mod{d}.ts", .{i});
            try std.testing.expect(std.mem.indexOf(u8, parallel_file.sourcemap.?, path) != null);
            const symbol = try std.fmt.bufPrint(&buf, "value{d} = {d};", .{ i, i });
            try std.testing.expect(std.mem.indexOf(u8, parallel_file.contents, symbol) != null);
        }
    }
}

test "emitChunks: sourcemap.enable=false 시 OutputFile.sourcemap 은 null (#2654)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{}, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expect(outputs[0].sourcemap == null);
}

test "emitChunks: sourcemap.enable=true 시 OutputFile.sourcemap 채워짐 + V3 형식 (#2654)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;\nconst y = x + 2;\nconsole.log(y);");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{ .sourcemap = .{ .enable = true } }, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expect(outputs[0].sourcemap != null);
    const sm = outputs[0].sourcemap.?;
    try std.testing.expect(std.mem.indexOf(u8, sm, "\"version\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, sm, "\"sources\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, sm, "\"mappings\":") != null);
    // file 필드는 chunk 의 출력 파일명 — index.js
    try std.testing.expect(std.mem.indexOf(u8, sm, "\"file\":\"index.js\"") != null);
    // mappings 가 비어있지 않아야 함 (3줄 코드 → 최소 몇 개 매핑)
    try std.testing.expect(std.mem.indexOf(u8, sm, "\"mappings\":\"\"") == null);
}

test "emitChunks: 2 entries + shared module — 각 chunk 가 독립 sourcemap (#2654)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './shared';\nconsole.log('a');");
    try writeFile(tmp.dir, "b.ts", "import './shared';\nconsole.log('b');");
    try writeFile(tmp.dir, "shared.ts", "console.log('shared');");

    var result = try buildGraphMultiEntry(std.testing.allocator, &tmp, &.{ "a.ts", "b.ts" });
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const ep_a = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "a.ts" });
    defer std.testing.allocator.free(ep_a);
    const ep_b = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "b.ts" });
    defer std.testing.allocator.free(ep_b);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{ ep_a, ep_b }, .{});
    defer cg.deinit();
    try chunk_mod.computeCrossChunkLinks(&cg, &result.graph, std.testing.allocator, null);

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{ .sourcemap = .{ .enable = true } }, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    try std.testing.expectEqual(@as(usize, 3), outputs.len);
    // 모든 chunk 가 sourcemap 보유 (shared chunk 포함)
    for (outputs) |o| {
        try std.testing.expect(o.sourcemap != null);
        try std.testing.expect(std.mem.indexOf(u8, o.sourcemap.?, "\"version\":3") != null);
    }
}

test "emitChunks: sourcemap.lazy=true → builder 이관, JSON 은 caller 시점에 생성 (#2654)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;\nconst y = x + 2;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{ .sourcemap = .{ .enable = true, .lazy = true } }, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expect(outputs[0].sourcemap == null);
    try std.testing.expect(outputs[0].sourcemap_builder != null);

    // caller 가 호출 시점에 JSON 생성
    const json = try outputs[0].sourcemap_builder.?.generateJSON(outputs[0].path);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"version\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"mappings\":") != null);
}

test "emitChunks: hash 들어간 chunk filename 의 sourcemap \"file\" 필드가 final hash 정확 (#2661)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;\nconsole.log(x);");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{
        .entry_names = "[name]-[hash]",
        .sourcemap = .{ .enable = true },
    }, null);
    defer {
        for (outputs) |o| o.deinit(std.testing.allocator);
        std.testing.allocator.free(outputs);
    }

    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    // path 가 "index-{hash}.js" — placeholder 가 final hash 로 치환된 형태.
    try std.testing.expect(std.mem.startsWith(u8, outputs[0].path, "index-"));
    try std.testing.expect(std.mem.endsWith(u8, outputs[0].path, ".js"));

    // sourcemap JSON 의 "file" 필드가 outputs[0].path 와 정확히 일치해야 한다.
    // #2661 이전: chunk loop 단계의 generateJSON 이 placeholder filename 을
    // 박아넣음 → resolveContentHashes 의 sourcemap full-scan 으로 사후 치환.
    // #2661 이후: generateJSON 호출 자체를 hash 치환 후로 미뤄 placeholder 미들어감.
    try std.testing.expect(outputs[0].sourcemap != null);
    const expected_file = try std.fmt.allocPrint(
        std.testing.allocator,
        "\"file\":\"{s}\"",
        .{outputs[0].path},
    );
    defer std.testing.allocator.free(expected_file);
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].sourcemap.?, expected_file) != null);
    // placeholder marker (\x00ZH<hex>) 가 sourcemap 안에 절대 없어야 한다.
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].sourcemap.?, "\x00ZH") == null);
}

test "emitChunks: sourcemap.mode=linked 시 contents 끝에 //# sourceMappingURL 주석 + .map basename (#2654)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{ .sourcemap = .{ .enable = true, .mode = .linked } }, null);
    defer {
        for (outputs) |o| o.deinit(std.testing.allocator);
        std.testing.allocator.free(outputs);
    }

    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    // contents 에 sourceMappingURL=index.js.map 주석 (basename only).
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "//# sourceMappingURL=index.js.map") != null);
    try std.testing.expect(outputs[0].sourcemap != null);
    // sourcemap JSON 의 "file" 필드도 placeholder 없이 final filename.
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].sourcemap.?, "\"file\":\"index.js\"") != null);
}

test "emitChunks: sourcemap.mode=external 시 .map 파일은 있지만 주석 없음 (#2654)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{ .sourcemap = .{ .enable = true, .mode = .external } }, null);
    defer {
        for (outputs) |o| o.deinit(std.testing.allocator);
        std.testing.allocator.free(outputs);
    }

    try std.testing.expect(outputs[0].sourcemap != null);
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "sourceMappingURL") == null);
}

test "emitChunks: lazy + inline_ 조합 시 lazy 무시하고 eager 강제 (silent skip 회귀 방지, #2654)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer cg.deinit();

    // 사용자가 lazy=true + mode=inline_ 동시 요청 — inline 의 base64 embed 가 emit
    // 단계에 JSON 을 필요로 하므로 lazy 무시하고 eager 강제. silent broken 회피.
    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{ .sourcemap = .{ .enable = true, .mode = .inline_, .lazy = true } }, null);
    defer {
        for (outputs) |o| o.deinit(std.testing.allocator);
        std.testing.allocator.free(outputs);
    }

    // contents 에 base64 embed 가 정상 들어가야 함.
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "//# sourceMappingURL=data:application/json;base64,") != null);
    // 외부 .map 미생성 + lazy builder 도 없음 (eager 로 처리 후 inline 분기가 free).
    try std.testing.expect(outputs[0].sourcemap == null);
    try std.testing.expect(outputs[0].sourcemap_builder == null);
}

test "emitChunks: sourcemap.mode=inline_ 시 contents 에 base64 embed + sourcemap 필드 null (#2654)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{ .sourcemap = .{ .enable = true, .mode = .inline_ } }, null);
    defer {
        for (outputs) |o| o.deinit(std.testing.allocator);
        std.testing.allocator.free(outputs);
    }

    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "//# sourceMappingURL=data:application/json;base64,") != null);
    // inline 은 외부 .map 파일 미생성.
    try std.testing.expect(outputs[0].sourcemap == null);
}

test "emitChunks: lazy 와 eager 의 JSON 은 바이트 동등 (#2654)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;\nconst y = x + 2;\nconsole.log(y);");

    var dp_buf: [256]u8 = undefined;
    const dp_len = try tmp.dir.realPathFile(std.testing.io, ".", &dp_buf);
    const dp = dp_buf[0..dp_len];
    var entry_buf: [512]u8 = undefined;
    const entry_path = try std.fmt.bufPrint(&entry_buf, "{s}/index.ts", .{dp});

    // eager
    var result1 = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result1.graph.deinit();
    defer result1.cache.deinit();
    var cg1 = try chunk_mod.generateChunks(std.testing.allocator, &result1.graph, &.{entry_path}, .{});
    defer cg1.deinit();
    const eager_outputs = try emitter.emitChunks(std.testing.allocator, &result1.graph, &cg1, &.{ .sourcemap = .{ .enable = true } }, null);
    defer {
        for (eager_outputs) |o| o.deinit(std.testing.allocator);
        std.testing.allocator.free(eager_outputs);
    }

    // lazy
    var result2 = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result2.graph.deinit();
    defer result2.cache.deinit();
    var cg2 = try chunk_mod.generateChunks(std.testing.allocator, &result2.graph, &.{entry_path}, .{});
    defer cg2.deinit();
    const lazy_outputs = try emitter.emitChunks(std.testing.allocator, &result2.graph, &cg2, &.{ .sourcemap = .{ .enable = true, .lazy = true } }, null);
    defer {
        for (lazy_outputs) |o| o.deinit(std.testing.allocator);
        std.testing.allocator.free(lazy_outputs);
    }

    try std.testing.expectEqual(@as(usize, 1), eager_outputs.len);
    try std.testing.expectEqual(@as(usize, 1), lazy_outputs.len);
    try std.testing.expect(eager_outputs[0].sourcemap != null);
    try std.testing.expect(lazy_outputs[0].sourcemap_builder != null);

    const lazy_json = try lazy_outputs[0].sourcemap_builder.?.generateJSON(lazy_outputs[0].path);
    try std.testing.expectEqualStrings(eager_outputs[0].sourcemap.?, lazy_json);
}

test "emitChunks: two entries with shared module — 3 OutputFiles" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './shared';\nconsole.log('a');");
    try writeFile(tmp.dir, "b.ts", "import './shared';\nconsole.log('b');");
    try writeFile(tmp.dir, "shared.ts", "console.log('shared');");

    var result = try buildGraphMultiEntry(std.testing.allocator, &tmp, &.{ "a.ts", "b.ts" });
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const ep_a = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "a.ts" });
    defer std.testing.allocator.free(ep_a);
    const ep_b = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "b.ts" });
    defer std.testing.allocator.free(ep_b);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{ ep_a, ep_b }, .{});
    defer cg.deinit();
    try chunk_mod.computeCrossChunkLinks(&cg, &result.graph, std.testing.allocator, null);

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{}, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    // 2 엔트리 + 1 공통 = 3 파일
    try std.testing.expectEqual(@as(usize, 3), outputs.len);

    // shared 코드는 정확히 1개의 출력에만 포함
    var shared_count: usize = 0;
    for (outputs) |o| {
        if (std.mem.indexOf(u8, o.contents, "\"shared\"") != null) shared_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), shared_count);
}

// ============================================================
// rewriteDynamicImports Tests
// ============================================================

test "CodeSplitting: dynamic import path rewritten to chunk filename" {
    // 설정: index.ts가 import('./lazy')로 lazy.ts를 동적 import.
    // lazy.ts가 별도 청크에 속할 때, import('./lazy') → import('./lazy.js')로 리라이트 확인.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const load = () => import('./lazy');");
    try writeFile(tmp.dir, "lazy.ts", "export const x = 42;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    // lazy.ts를 별도 엔트리로도 추가하여 별도 청크가 생성되도록 함
    const lazy_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "lazy.ts" });
    defer std.testing.allocator.free(lazy_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{ entry_path, lazy_path }, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{}, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    // index.js 출력에서 import 경로가 리라이트되었는지 확인
    var found_rewrite = false;
    for (outputs) |o| {
        if (std.mem.indexOf(u8, o.path, "index") != null) {
            // 리라이트 후: import('./lazy.js') 또는 import("./lazy.js")
            if (std.mem.indexOf(u8, o.contents, "./lazy.js") != null) {
                found_rewrite = true;
            }
            // 원본 specifier('./lazy')가 그대로 남아있으면 안 됨
            // (단, './lazy.js'에 './lazy'가 부분 매칭되므로 정확히 확인)
            if (std.mem.indexOf(u8, o.contents, "'./lazy'") != null or
                std.mem.indexOf(u8, o.contents, "\"./lazy\"") != null)
            {
                // 원본이 리라이트 없이 남아있음 — 실패
                try std.testing.expect(false);
            }
            break;
        }
    }
    try std.testing.expect(found_rewrite);
}

test "CodeSplitting: multiple dynamic imports rewritten" {
    // 설정: index.ts가 두 개의 동적 import를 가짐.
    // 둘 다 별도 청크에 속할 때, 양쪽 모두 리라이트 확인.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts",
        \\const a = () => import('./pageA');
        \\const b = () => import('./pageB');
    );
    try writeFile(tmp.dir, "pageA.ts", "export const a = 1;");
    try writeFile(tmp.dir, "pageB.ts", "export const b = 2;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);
    const pageA_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "pageA.ts" });
    defer std.testing.allocator.free(pageA_path);
    const pageB_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "pageB.ts" });
    defer std.testing.allocator.free(pageB_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{ entry_path, pageA_path, pageB_path }, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{}, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    // index.js에서 두 경로 모두 리라이트 확인
    for (outputs) |o| {
        if (std.mem.indexOf(u8, o.path, "index") != null) {
            try std.testing.expect(std.mem.indexOf(u8, o.contents, "./pageA.js") != null);
            try std.testing.expect(std.mem.indexOf(u8, o.contents, "./pageB.js") != null);
            break;
        }
    }
}

// ============================================================
// Content Hash Filename Tests
// ============================================================

test "chunkStem: common chunk uses hex hash, not index" {
    // 공통 청크의 파일명이 chunk-{hex} 형식인지 확인.
    // 같은 모듈 조합이면 항상 같은 해시가 나와야 한다 (결정론적).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './shared';\nconsole.log('a');");
    try writeFile(tmp.dir, "b.ts", "import './shared';\nconsole.log('b');");
    try writeFile(tmp.dir, "shared.ts", "export const shared = 1;");

    var result = try buildGraphMultiEntry(std.testing.allocator, &tmp, &.{ "a.ts", "b.ts" });
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const ep_a = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "a.ts" });
    defer std.testing.allocator.free(ep_a);
    const ep_b = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "b.ts" });
    defer std.testing.allocator.free(ep_b);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{ ep_a, ep_b }, .{});
    defer cg.deinit();
    try chunk_mod.computeCrossChunkLinks(&cg, &result.graph, std.testing.allocator, null);

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{}, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    // 공통 청크 파일명이 chunk-{8자리 hex}.js 형식인지 확인
    var found_hash_chunk = false;
    for (outputs) |o| {
        if (std.mem.startsWith(u8, o.path, "chunk-")) {
            found_hash_chunk = true;
            // "chunk-" 뒤에 8자리 hex + ".js"여야 함
            const after_prefix = o.path["chunk-".len..];
            try std.testing.expect(after_prefix.len == 8 + ".js".len); // "XXXXXXXX.js"
            // hex 문자만 포함되는지 확인
            for (after_prefix[0..8]) |c| {
                try std.testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
            }
            try std.testing.expect(std.mem.endsWith(u8, o.path, ".js"));
        }
    }
    try std.testing.expect(found_hash_chunk);
}

test "chunkStem: same modules produce same hash (deterministic)" {
    // 같은 모듈 조합으로 두 번 빌드해도 같은 chunk 파일명이 나와야 한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './shared';\nconsole.log('a');");
    try writeFile(tmp.dir, "b.ts", "import './shared';\nconsole.log('b');");
    try writeFile(tmp.dir, "shared.ts", "export const shared = 1;");

    var result1 = try buildGraphMultiEntry(std.testing.allocator, &tmp, &.{ "a.ts", "b.ts" });
    defer result1.graph.deinit();
    defer result1.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const ep_a = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "a.ts" });
    defer std.testing.allocator.free(ep_a);
    const ep_b = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "b.ts" });
    defer std.testing.allocator.free(ep_b);

    var cg1 = try chunk_mod.generateChunks(std.testing.allocator, &result1.graph, &.{ ep_a, ep_b }, .{});
    defer cg1.deinit();
    try chunk_mod.computeCrossChunkLinks(&cg1, &result1.graph, std.testing.allocator, null);

    const outputs1 = try emitter.emitChunks(std.testing.allocator, &result1.graph, &cg1, &.{}, null);
    defer {
        for (outputs1) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs1);
    }

    // 두 번째 빌드
    var result2 = try buildGraphMultiEntry(std.testing.allocator, &tmp, &.{ "a.ts", "b.ts" });
    defer result2.graph.deinit();
    defer result2.cache.deinit();

    var cg2 = try chunk_mod.generateChunks(std.testing.allocator, &result2.graph, &.{ ep_a, ep_b }, .{});
    defer cg2.deinit();
    try chunk_mod.computeCrossChunkLinks(&cg2, &result2.graph, std.testing.allocator, null);

    const outputs2 = try emitter.emitChunks(std.testing.allocator, &result2.graph, &cg2, &.{}, null);
    defer {
        for (outputs2) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs2);
    }

    // 공통 청크 파일명이 동일한지 확인
    var chunk_name1: ?[]const u8 = null;
    var chunk_name2: ?[]const u8 = null;
    for (outputs1) |o| {
        if (std.mem.startsWith(u8, o.path, "chunk-")) chunk_name1 = o.path;
    }
    for (outputs2) |o| {
        if (std.mem.startsWith(u8, o.path, "chunk-")) chunk_name2 = o.path;
    }
    try std.testing.expect(chunk_name1 != null);
    try std.testing.expect(chunk_name2 != null);
    try std.testing.expectEqualStrings(chunk_name1.?, chunk_name2.?);
}

// ============================================================
// Content Hash Tests
// ============================================================

test "content hash: same content produces same hash" {
    // 동일한 코드 내용이면 동일한 content hash가 나와야 한다.
    const content = "const x = 1;\nexport { x };";
    var hash1: [8]u8 = undefined;
    var hash2: [8]u8 = undefined;
    emitter.contentHash(content, &hash1);
    emitter.contentHash(content, &hash2);
    try std.testing.expectEqualStrings(&hash1, &hash2);
}

test "content hash: different content produces different hash" {
    // 다른 코드 내용이면 다른 content hash가 나와야 한다.
    var hash1: [8]u8 = undefined;
    var hash2: [8]u8 = undefined;
    emitter.contentHash("const x = 1;", &hash1);
    emitter.contentHash("const x = 2;", &hash2);
    try std.testing.expect(!std.mem.eql(u8, &hash1, &hash2));
}

test "content hash: ignores placeholders in content" {
    // content에 placeholder가 포함되어 있어도 placeholder를 제외하고 해시해야 한다.
    // 이는 자기 참조 순환을 방지하기 위함.
    const prefix = "\x00ZH";
    const placeholder = prefix ++ "abcdef01";
    const content1 = "import '" ++ placeholder ++ "'; const x = 1;";
    const content2 = "import '" ++ prefix ++ "12345678" ++ "'; const x = 1;";
    var hash1: [8]u8 = undefined;
    var hash2: [8]u8 = undefined;
    emitter.contentHash(content1, &hash1);
    emitter.contentHash(content2, &hash2);
    // placeholder 부분이 달라도, 나머지가 같으면 같은 해시
    try std.testing.expectEqualStrings(&hash1, &hash2);
}

// PR B-4b-1: stack buf → ArrayList API. caller 가 out ArrayList 소유,
// 함수가 clearRetainingCapacity + append. loop 안에서 reuse 시 단일 alloc
// amortize, deep path truncate 0.

test "naming pattern: [name] only" {
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try emitter.applyNamingPattern(&out, a, "[name]", "index", "abcdef01");
    try std.testing.expectEqualStrings("index", out.items);
}

test "naming pattern: [name]-[hash]" {
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try emitter.applyNamingPattern(&out, a, "[name]-[hash]", "chunk", "abcdef01");
    try std.testing.expectEqualStrings("chunk-abcdef01", out.items);
}

test "naming pattern: directory prefix" {
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try emitter.applyNamingPattern(&out, a, "chunks/[name]-[hash]", "chunk", "12345678");
    try std.testing.expectEqualStrings("chunks/chunk-12345678", out.items);
}

test "naming pattern: no placeholders" {
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try emitter.applyNamingPattern(&out, a, "bundle", "index", "abcdef01");
    try std.testing.expectEqualStrings("bundle", out.items);
}

// PR A: [dir] 토큰 지원 — applyNamingPatternWithDir 회귀 가드.

test "naming pattern: [dir]/[name] with dir" {
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try emitter.applyNamingPatternWithDir(&out, a, "[dir]/[name]", "index", "abcdef01", "pages-a");
    try std.testing.expectEqualStrings("pages-a/index", out.items);
}

test "naming pattern: empty dir → leading slash 제거" {
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try emitter.applyNamingPatternWithDir(&out, a, "[dir]/[name]", "main", "abc12345", "");
    try std.testing.expectEqualStrings("main", out.items);
}

test "naming pattern: 중간 [dir]+빈 문자열 → 인접 '/' skip" {
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try emitter.applyNamingPatternWithDir(&out, a, "dist/[dir]/[name]", "main", "abc12345", "");
    try std.testing.expectEqualStrings("dist/main", out.items);
}

test "naming pattern: [dir]/[name]-[hash] 전 토큰 결합" {
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try emitter.applyNamingPatternWithDir(&out, a, "[dir]/[name]-[hash]", "index", "abcdef01", "pages-b");
    try std.testing.expectEqualStrings("pages-b/index-abcdef01", out.items);
}

test "naming pattern: windows 백슬래시 정규화" {
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try emitter.applyNamingPatternWithDir(&out, a, "[dir]/[name]", "x", "h", "win\\sub");
    try std.testing.expectEqualStrings("win/sub/x", out.items);
}

test "naming pattern: applyNamingPattern (4-arg) 호환 — dir 없는 호출은 빈 dir 동작" {
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try emitter.applyNamingPattern(&out, a, "[name]", "x", "h");
    try std.testing.expectEqualStrings("x", out.items);
    try emitter.applyNamingPattern(&out, a, "[dir]/[name]", "x", "h");
    try std.testing.expectEqualStrings("x", out.items);
}

test "naming pattern: ArrayList reuse — clearRetainingCapacity (단일 alloc amortize)" {
    // 호출자 reuse 패턴 회귀 가드 — 두 번째 호출에서 capacity 재사용으로
    // alloc 없이 동작해야 한다(out.items 만 갱신).
    const a = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try emitter.applyNamingPattern(&out, a, "[name]-[hash]", "first", "h1234567");
    try std.testing.expectEqualStrings("first-h1234567", out.items);
    const cap_after_first = out.capacity;
    try emitter.applyNamingPattern(&out, a, "[name]-[hash]", "next", "h7654321");
    try std.testing.expectEqualStrings("next-h7654321", out.items);
    try std.testing.expect(out.capacity >= cap_after_first); // capacity 재사용 또는 grow
}

test "naming pattern: deep path 안전 (1024+ char dir, ArrayList 자동 grow)" {
    // 기존 [128]u8 stack buf 시대엔 truncation 위험. ArrayList 는 capacity
    // 자동 grow 라 임의 깊이 안전.
    const a = std.testing.allocator;
    var deep_dir = std.ArrayListUnmanaged(u8).empty;
    defer deep_dir.deinit(a);
    var n: usize = 0;
    while (n < 50) : (n += 1) {
        try deep_dir.appendSlice(a, "very-long-dir/");
    }
    // 50 × 14 = 700 chars + 추가 토큰 ~ 약 750+ chars (1024 stack 한계 가까움).
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try emitter.applyNamingPatternWithDir(&out, a, "[dir]/[name]-[hash]", "main", "abcdef01", deep_dir.items[0 .. deep_dir.items.len - 1]);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "very-long-dir/"));
    try std.testing.expect(std.mem.endsWith(u8, out.items, "/main-abcdef01"));
}

test "naming pattern: entry-names with hash" {
    // --entry-names=[name]-[hash] 설정 시 엔트리 청크에도 hash가 붙는지 확인
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{
        .entry_names = "[name]-[hash]",
    }, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    // 파일명이 "index-{8hex}.js" 형식인지 확인
    try std.testing.expect(std.mem.startsWith(u8, outputs[0].path, "index-"));
    try std.testing.expect(std.mem.endsWith(u8, outputs[0].path, ".js"));
    // "index-" (6) + 8hex + ".js" (3) = 17
    try std.testing.expectEqual(@as(usize, 17), outputs[0].path.len);
}

test "naming pattern: chunk-names with directory" {
    // --chunk-names=chunks/[name]-[hash] 설정 시 공통 청크 경로에 디렉토리가 포함되는지 확인
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './shared';\nconsole.log('a');");
    try writeFile(tmp.dir, "b.ts", "import './shared';\nconsole.log('b');");
    try writeFile(tmp.dir, "shared.ts", "export const shared = 1;");

    var result = try buildGraphMultiEntry(std.testing.allocator, &tmp, &.{ "a.ts", "b.ts" });
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const ep_a = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "a.ts" });
    defer std.testing.allocator.free(ep_a);
    const ep_b = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "b.ts" });
    defer std.testing.allocator.free(ep_b);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{ ep_a, ep_b }, .{});
    defer cg.deinit();
    try chunk_mod.computeCrossChunkLinks(&cg, &result.graph, std.testing.allocator, null);

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{
        .chunk_names = "chunks/[name]-[hash]",
    }, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    // 공통 청크가 "chunks/" 디렉토리 prefix를 가지는지 확인
    var found_chunk = false;
    for (outputs) |o| {
        if (std.mem.startsWith(u8, o.path, "chunks/")) {
            found_chunk = true;
            try std.testing.expect(std.mem.startsWith(u8, o.path, "chunks/chunk-"));
            try std.testing.expect(std.mem.endsWith(u8, o.path, ".js"));
        }
    }
    try std.testing.expect(found_chunk);
}

test "content hash: cross-chunk import uses content hash" {
    // cross-chunk import 경로에도 content hash가 적용되는지 확인.
    // 엔트리 청크가 공통 청크를 import할 때, 경로에 content hash가 포함되어야 한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import { shared } from './shared';\nconsole.log('a', shared);");
    try writeFile(tmp.dir, "b.ts", "import { shared } from './shared';\nconsole.log('b', shared);");
    try writeFile(tmp.dir, "shared.ts", "export const shared = 'common';");

    var result = try buildGraphMultiEntry(std.testing.allocator, &tmp, &.{ "a.ts", "b.ts" });
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const ep_a = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "a.ts" });
    defer std.testing.allocator.free(ep_a);
    const ep_b = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "b.ts" });
    defer std.testing.allocator.free(ep_b);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{ ep_a, ep_b }, .{});
    defer cg.deinit();
    try chunk_mod.computeCrossChunkLinks(&cg, &result.graph, std.testing.allocator, null);

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{}, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    // 공통 청크의 파일명 찾기
    var chunk_filename: ?[]const u8 = null;
    for (outputs) |o| {
        if (std.mem.startsWith(u8, o.path, "chunk-")) {
            chunk_filename = o.path;
        }
    }
    try std.testing.expect(chunk_filename != null);

    // 공통 청크의 stem (확장자 제외)
    const chunk_stem = chunk_filename.?[0 .. chunk_filename.?.len - ".js".len];

    // 엔트리 청크의 import 문에 공통 청크 stem이 포함되어야 한다
    var found_import = false;
    for (outputs) |o| {
        if (!std.mem.startsWith(u8, o.path, "chunk-")) {
            if (std.mem.indexOf(u8, o.contents, chunk_stem) != null) {
                found_import = true;
            }
        }
    }
    try std.testing.expect(found_import);

    // placeholder ("\x00ZH") 문자가 최종 출력에 남아있으면 안 된다
    for (outputs) |o| {
        try std.testing.expect(std.mem.indexOf(u8, o.contents, "\x00ZH") == null);
        try std.testing.expect(std.mem.indexOf(u8, o.path, "\x00ZH") == null);
    }
}

// ============================================================
// CJS Runtime Deduplication Tests
// ============================================================

test "CJS runtime: __commonJS only in chunks containing CJS modules" {
    // CJS 모듈이 없는 청크에는 __commonJS 런타임이 주입되지 않아야 한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // a.ts는 ESM만 사용 — CJS 런타임 불필요
    try writeFile(tmp.dir, "a.ts", "export const a = 1;");
    // b.ts도 ESM만 사용
    try writeFile(tmp.dir, "b.ts", "export const b = 2;");

    var result = try buildGraphMultiEntry(std.testing.allocator, &tmp, &.{ "a.ts", "b.ts" });
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const ep_a = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "a.ts" });
    defer std.testing.allocator.free(ep_a);
    const ep_b = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "b.ts" });
    defer std.testing.allocator.free(ep_b);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{ ep_a, ep_b }, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{}, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    // 어떤 청크에도 __commonJS가 없어야 함 (순수 ESM이므로)
    for (outputs) |o| {
        try std.testing.expect(std.mem.indexOf(u8, o.contents, "__commonJS") == null);
        try std.testing.expect(std.mem.indexOf(u8, o.contents, "__toESM") == null);
    }
}

test "CodeSplitting: static import not rewritten" {
    // 설정: index.ts가 static import만 사용 — 경로 리라이트 없어야 함.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "import { x } from './lib';\nconsole.log(x);");
    try writeFile(tmp.dir, "lib.ts", "export const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "index.ts" });
    defer std.testing.allocator.free(entry_path);

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &result.graph, &.{entry_path}, .{});
    defer cg.deinit();

    const outputs = try emitter.emitChunks(std.testing.allocator, &result.graph, &cg, &.{}, null);
    defer {
        for (outputs) |o| {
            o.deinit(std.testing.allocator);
        }
        std.testing.allocator.free(outputs);
    }

    // 단일 청크 — static import는 linker가 제거하므로 경로가 출력에 없음
    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    // import('./lib.js') 같은 동적 import 경로가 없어야 함
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "import('./") == null);
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "import(\"./") == null);
}

// ================================================================
// 런타임 헬퍼 주입 유닛 테스트
// ================================================================

test "appendRuntimeHelpers: no helpers → empty" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try appendRuntimeHelpers(&buf, std.testing.allocator, .{}, false, false);
    try std.testing.expectEqual(@as(usize, 0), buf.items.len);
}

test "appendRuntimeHelpers: extends only" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try appendRuntimeHelpers(&buf, std.testing.allocator, .{ .extends = true }, false, false);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "var __extends") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "__generator") == null);
}

test "appendRuntimeHelpersWithExtendsLocalName emits the selected local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithExtendsLocalName(
        &plain,
        std.testing.allocator,
        .{ .extends = true },
        false,
        false,
        "__extends2",
    );
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __extends2 = function") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __extends = function") == null);

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithExtendsLocalName(
        &minified,
        std.testing.allocator,
        .{ .extends = true },
        true,
        false,
        "$eX2",
    );
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $eX2=function") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $eX=function") == null);
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected generator local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .generator = true },
        false,
        false,
        .{ .generator = "__generator2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __generator2 = function()"));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __generator = function()"));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .generator = true },
        true,
        false,
        .{ .generator = "$g2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $g2=function()"));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $g=function()"));

    var combined: std.ArrayList(u8) = .empty;
    defer combined.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &combined,
        std.testing.allocator,
        .{ .extends = true, .generator = true, .rest = true, .async_helper = true, .async_values = true, .values = true, .await_helper = true, .async_generator = true, .yield_star = true, .public_field = true, .wrap_regex = true, .keep_names = true, .class_private_method_init = true, .class_private_method_get = true, .class_private_field_set = true, .class_call_check = true, .class_static_private_field = true, .call_super = true, .super_get = true, .super_set = true, .tdz = true, .read = true, .tagged_template_literal = true, .using_ctx = true, .metadata = true, .spread_array = true },
        false,
        false,
        .{
            .extends = "__extends2",
            .generator = "__generator2",
            .rest = "__rest2",
            .async_helper = "__async2",
            .async_values = "__asyncValues2",
            .values = "__values2",
            .await_helper = "__await2",
            .async_generator = "__asyncGenerator2",
            .yield_star = "__yieldStar2",
            .public_field = "__publicField2",
            .wrap_regex = "__wrapRegExp2",
            .keep_names = "__name2",
            .class_private_method_init = "__classPrivateMethodInit2",
            .class_private_method_get = "__classPrivateMethodGet2",
            .class_static_private_access = "__classCheckPrivateStaticAccess2",
            .class_static_private_descriptor = "__classCheckPrivateStaticFieldDescriptor2",
            .class_static_private_get = "__classStaticPrivateFieldSpecGet2",
            .class_static_private_set = "__classStaticPrivateFieldSpecSet2",
            .class_private_field_set = "__zntcClassPrivateFieldSet2",
            .class_call_check = "__classCallCheck2",
            .call_super = "__callSuper2",
            .super_get = "__superGet2",
            .super_set = "__superSet2",
            .tdz = "__tdz2",
            .read = "__read2",
            .tagged_template_literal = "__taggedTemplateLiteral2",
            .using = "__using2",
            .call_dispose = "__callDispose2",
            .metadata = "__metadata2",
            .array_like_to_array = "__arrayLikeToArray2",
            .to_consumable_array = "__toConsumableArray2",
        },
    );
    const extends_index = std.mem.indexOf(u8, combined.items, "var __extends2 = function").?;
    const generator_index = std.mem.indexOf(u8, combined.items, "var __generator2 = function").?;
    const rest_index = std.mem.indexOf(u8, combined.items, "var __rest2 = function").?;
    const async_index = std.mem.indexOf(u8, combined.items, "var __async2 = (fn) =>").?;
    const async_values_index = std.mem.indexOf(u8, combined.items, "var __asyncValues2 = function(o)").?;
    const values_index = std.mem.indexOf(u8, combined.items, "var __values2 = function(o)").?;
    const await_index = std.mem.indexOf(u8, combined.items, "var __await2 = function __awaitCtor(v, s)").?;
    const async_generator_index = std.mem.indexOf(u8, combined.items, "var __asyncGenerator2 = function(thisArg, _arguments, generator)").?;
    const yield_star_index = std.mem.indexOf(u8, combined.items, "var __yieldStar2 = function(value)").?;
    const public_field_index = std.mem.indexOf(u8, combined.items, "var __publicField2 = (function(O)").?;
    const wrap_regex_index = std.mem.indexOf(u8, combined.items, "var __wrapRegExp2 = function()").?;
    // The selected binding is the contract; the helper's capture parameters
    // can change without changing that output identity.
    const keep_names_index = std.mem.indexOf(u8, combined.items, "var __name2 = (function(").?;
    const private_method_init_index = std.mem.indexOf(u8, combined.items, "var __classPrivateMethodInit2 = function(obj, privateSet)").?;
    const private_method_get_index = std.mem.indexOf(u8, combined.items, "var __classPrivateMethodGet2 = function(receiver, privateSet, fn)").?;
    const static_private_access_index = std.mem.indexOf(u8, combined.items, "var __classCheckPrivateStaticAccess2 = function(receiver, classConstructor)").?;
    const static_private_descriptor_index = std.mem.indexOf(u8, combined.items, "var __classCheckPrivateStaticFieldDescriptor2 = function(descriptor, action)").?;
    const static_private_get_index = std.mem.indexOf(u8, combined.items, "var __classStaticPrivateFieldSpecGet2 = function(receiver, classConstructor, descriptor)").?;
    const static_private_set_index = std.mem.indexOf(u8, combined.items, "var __classStaticPrivateFieldSpecSet2 = function(receiver, classConstructor, descriptor, value)").?;
    const private_field_set_index = std.mem.indexOf(u8, combined.items, "var __zntcClassPrivateFieldSet2 = ") orelse return error.MissingSelectedPrivateFieldBinding;
    try checkSelectedPrivateFieldHelper(combined.items, "__zntcClassPrivateFieldSet2");
    const class_call_check_index = std.mem.indexOf(u8, combined.items, "var __classCallCheck2 = function(instance, Constructor)").?;
    const call_super_index = std.mem.indexOf(u8, combined.items, "var __callSuper2 = function(Parent, args, NewTarget)").?;
    const super_get_index = std.mem.indexOf(u8, combined.items, "var __superGet2 = (function(O)").?;
    const super_set_index = std.mem.indexOf(u8, combined.items, "var __superSet2 = (function(O)").?;
    const tdz_index = try tdzBindingStart(combined.items, "__tdz2");
    const read_index = std.mem.indexOf(u8, combined.items, "var __read2 = (").?;
    const tagged_index = std.mem.indexOf(u8, combined.items, "var __taggedTemplateLiteral2 = function").?;
    const using_index = std.mem.indexOf(u8, combined.items, "var __using2 = ((disposeSymbol, apply, TypeErrorCtor) => (stack, value, async, guard) =>").?;
    const call_dispose_index = std.mem.indexOf(u8, combined.items, "var __callDispose2 = (stack, error, hasError) =>").?;
    const metadata_index = std.mem.indexOf(u8, combined.items, "var __metadata2 = (key, value) =>").?;
    const array_like_to_array_index = std.mem.indexOf(u8, combined.items, "var __arrayLikeToArray2 = function(arr, len)").?;
    const to_consumable_array_index = std.mem.indexOf(u8, combined.items, "var __toConsumableArray2 = function(arr)").?;
    try std.testing.expect(extends_index < generator_index and generator_index < rest_index and rest_index < async_index and async_index < async_values_index and async_values_index < values_index and values_index < await_index and await_index < async_generator_index and async_generator_index < yield_star_index and yield_star_index < public_field_index and public_field_index < wrap_regex_index and wrap_regex_index < keep_names_index and keep_names_index < private_method_init_index and private_method_init_index < private_method_get_index and private_method_get_index < class_call_check_index and class_call_check_index < static_private_access_index and static_private_access_index < static_private_descriptor_index and static_private_descriptor_index < static_private_get_index and static_private_get_index < static_private_set_index and static_private_set_index < private_field_set_index and private_field_set_index < call_super_index and call_super_index < super_get_index and super_get_index < super_set_index and super_set_index < tdz_index and tdz_index < read_index and read_index < tagged_index and tagged_index < using_index and using_index < call_dispose_index and call_dispose_index < metadata_index and metadata_index < array_like_to_array_index and array_like_to_array_index < to_consumable_array_index);
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected keep-names local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .keep_names = true },
        false,
        false,
        .{ .keep_names = "__name2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __name2 = (function("));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __name = (function("));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .keep_names = true },
        true,
        false,
        .{ .keep_names = "$nm2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $nm2=(function("));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $nm=(function("));
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected wrap-regexp local and self references directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .wrap_regex = true },
        false,
        false,
        .{ .wrap_regex = "__wrapRegExp2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __wrapRegExp2 = function()"));
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "__wrapRegExp2 = function(re, groups)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "return __wrapRegExp2.apply(this, arguments)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __wrapRegExp = function()") == null);

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .wrap_regex = true },
        true,
        false,
        .{ .wrap_regex = "$wR2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $wR2=function()"));
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "$wR2=function(re,groups)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "return $wR2.apply(this,arguments)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $wR=function()") == null);
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits async-generator helper identities and cross references directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .async_generator = true, .await_helper = true, .yield_star = true },
        false,
        false,
        .{ .async_generator = "__asyncGenerator2", .await_helper = "__await2", .yield_star = "__yieldStar2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __await2 = function __awaitCtor(v, s)"));
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "this instanceof __awaitCtor") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "new __awaitCtor(v, s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __asyncGenerator2 = function(thisArg, _arguments, generator)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "r.value instanceof __await2") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __yieldStar2 = function(value)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "__await2(new Promise(function(resolve)") != null);

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .async_generator = true, .await_helper = true, .yield_star = true },
        true,
        false,
        .{ .async_generator = "$ag2", .await_helper = "$aw2", .yield_star = "$ys2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $aw2=function __awaitCtor(v,s)"));
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "this instanceof __awaitCtor") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "new __awaitCtor(v,s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $ag2=function(thisArg,_arguments,generator)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "r.value instanceof $aw2") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $ys2=function(value)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "$aw2(new Promise(function(resolve)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var __await=function") == null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var __asyncGenerator=function") == null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $yS=function") == null);
}

test "await helper minified outer name may match a parameter without shadowing its constructor" {
    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .async_generator = true, .await_helper = true },
        true,
        false,
        .{ .async_generator = "$ag", .await_helper = "s" },
    );

    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var s=function __awaitCtor(v,s)"));
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "this instanceof __awaitCtor") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "new __awaitCtor(v,s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "r.value instanceof s") != null);
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected metadata helper local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .metadata = true },
        false,
        false,
        .{ .metadata = "__metadata2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __metadata2 = (key, value) =>"));
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __metadata = (key, value) =>") == null);

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .metadata = true },
        true,
        false,
        .{ .metadata = "$mD2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $mD2=(key,value)=>"));
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $mD=(key,value)=>") == null);
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected using helper names in every template" {
    const Case = struct {
        minify: bool,
        es5: bool,
        using_name: []const u8,
        call_dispose_name: []const u8,
        using_declaration: []const u8,
        call_dispose_declaration: []const u8,
    };
    const cases = [_]Case{
        .{
            .minify = false,
            .es5 = false,
            .using_name = "__using2",
            .call_dispose_name = "__callDispose2",
            .using_declaration = "var __using2 = ((disposeSymbol, apply, TypeErrorCtor) => (stack, value, async, guard) =>",
            .call_dispose_declaration = "var __callDispose2 = (stack, error, hasError) =>",
        },
        .{
            .minify = true,
            .es5 = false,
            .using_name = "$us2",
            .call_dispose_name = "$cD2",
            .using_declaration = "var $us2=((disposeSymbol,apply,TypeErrorCtor)=>(stack,value,async,guard)=>",
            .call_dispose_declaration = "var $cD2=(stack,error,hasError)=>",
        },
        .{
            .minify = false,
            .es5 = true,
            .using_name = "__using2",
            .call_dispose_name = "__callDispose2",
            .using_declaration = "var __using2 = function(stack, value, async)",
            .call_dispose_declaration = "var __callDispose2 = function(stack, error, hasError)",
        },
        .{
            .minify = true,
            .es5 = true,
            .using_name = "$us2",
            .call_dispose_name = "$cD2",
            .using_declaration = "var $us2=function(stack,value,async)",
            .call_dispose_declaration = "var $cD2=function(stack,error,hasError)",
        },
    };

    for (cases) |case| {
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(std.testing.allocator);
        try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
            &output,
            std.testing.allocator,
            .{ .using_ctx = true },
            case.minify,
            case.es5,
            .{ .using = case.using_name, .call_dispose = case.call_dispose_name },
        );
        try std.testing.expect(std.mem.startsWith(u8, output.items, case.using_declaration));
        try std.testing.expect(std.mem.indexOf(u8, output.items, case.call_dispose_declaration) != null);
    }
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits every selected static private helper name directly" {
    const names: @import("../domain/emission/runtime/runtime_helpers.zig").StandaloneRuntimeHelperLocalNames = .{
        .class_static_private_access = "__classCheckPrivateStaticAccess2",
        .class_static_private_descriptor = "__classCheckPrivateStaticFieldDescriptor2",
        .class_static_private_get = "__classStaticPrivateFieldSpecGet2",
        .class_static_private_set = "__classStaticPrivateFieldSpecSet2",
    };
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .class_static_private_field = true },
        false,
        false,
        names,
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __classCheckPrivateStaticAccess2 = function(receiver, classConstructor)"));
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __classCheckPrivateStaticFieldDescriptor2 = function(descriptor, action)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __classStaticPrivateFieldSpecGet2 = function(receiver, classConstructor, descriptor)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __classStaticPrivateFieldSpecSet2 = function(receiver, classConstructor, descriptor, value)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "__classCheckPrivateStaticAccess2(receiver, classConstructor)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "__classCheckPrivateStaticFieldDescriptor2(descriptor, \"get\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "__classCheckPrivateStaticFieldDescriptor2(descriptor, \"set\")") != null);

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .class_static_private_field = true },
        true,
        false,
        .{
            .class_static_private_access = "$sA2",
            .class_static_private_descriptor = "$sD2",
            .class_static_private_get = "$sG2",
            .class_static_private_set = "$sS2",
        },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $sA2=function(receiver,classConstructor)"));
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $sD2=function(descriptor,action)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $sG2=function(receiver,classConstructor,descriptor)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $sS2=function(receiver,classConstructor,descriptor,value)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "$sA2(receiver,classConstructor)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "$sD2(descriptor,\"get\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "$sD2(descriptor,\"set\")") != null);
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits selected array-spread helper names and internal reference" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .spread_array = true },
        false,
        true,
        .{ .array_like_to_array = "__arrayLikeToArray2", .to_consumable_array = "__toConsumableArray2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __arrayLikeToArray2 = function(arr, len)"));
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __toConsumableArray2 = function(arr)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "return __arrayLikeToArray2(arr);") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __arrayLikeToArray = function") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __toConsumableArray = function") == null);

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .spread_array = true },
        true,
        false,
        .{ .array_like_to_array = "$aL2", .to_consumable_array = "$tA2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $aL2=function(arr,len)"));
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $tA2=function(arr)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "return $aL2(arr)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $aL=function") == null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $tA=function") == null);
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits selected derived-constructor helper names and internal reference" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .derived_constructor = true },
        false,
        true,
        .{
            .assert_this_initialized = "__assertThisInitialized2",
            .assert_this_uninitialized = "__assertThisUninitialized2",
            .possible_constructor_return = "__possibleConstructorReturn2",
            .native_ctor_this = "__nativeCtorThis2",
        },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __assertThisInitialized2 = function(self)"));
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __assertThisUninitialized2 = function(self)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __possibleConstructorReturn2 = function(call, self)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "return __assertThisInitialized2(self);") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __assertThisInitialized = function") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __assertThisUninitialized = function") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __possibleConstructorReturn = function") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __nativeCtorThis2 = (function()") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __nativeCtorThis =") == null);

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .derived_constructor = true },
        true,
        false,
        .{
            .assert_this_initialized = "$aT2",
            .assert_this_uninitialized = "$aU2",
            .possible_constructor_return = "$pR2",
            .native_ctor_this = "$nC2",
        },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $aT2=function(self)"));
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $aU2=function(self)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $pR2=function(call,self)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "return $aT2(self)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $aT=function") == null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $aU=function") == null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $pR=function") == null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $nC2=(function()") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $nC=") == null);
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits selected legacy-decorator helper names and internal references" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .legacy_decorator = true },
        false,
        true,
        .{
            .decorate_class = "__decorateClass2",
            .decorate_param = "__decorateParam2",
            .def_prop_2 = "__defProp22",
            .get_own_prop_desc = "__getOwnPropDesc2",
        },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __defProp22 = Object.defineProperty;"));
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __getOwnPropDesc2 = Object.getOwnPropertyDescriptor;") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __decorateClass2 = (decorators, target, key, kind) => {") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __decorateParam2 = (index, decorator) =>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "kind ? __getOwnPropDesc2(target, key) : target") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "__defProp22(target, key, result)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __decorateClass = ") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __decorateParam = ") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __defProp2 = ") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __getOwnPropDesc = ") == null);

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .legacy_decorator = true },
        true,
        false,
        .{
            .decorate_class = "$dC2",
            .decorate_param = "$dK2",
            .def_prop_2 = "$dp22",
            .get_own_prop_desc = "$gD2",
        },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $dp22=Object.defineProperty,$gD2=Object.getOwnPropertyDescriptor,$dC2="));
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "kind?$gD2(target,key):target") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "if(kind&&result)$dp22(target,key,result)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "$dK2=(index,decorator)=>") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $dC=") == null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $dK=") == null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $dp2=") == null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $gD=") == null);
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits selected Stage 3 decorator helper names" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .es_decorator = true },
        false,
        true,
        .{
            .es_decorate = "__esDecorate2",
            .run_initializers = "__runInitializers2",
            .set_function_name = "__setFunctionName2",
            .prop_key = "__propKey2",
        },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __esDecorate2 = function("));
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __runInitializers2 = function(") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __setFunctionName2 = function(") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __propKey2 = function(") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __esDecorate = function(") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __runInitializers = function(") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __setFunctionName = function(") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain.items, "var __propKey = function(") == null);

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .es_decorator = true },
        true,
        false,
        .{
            .es_decorate = "$eD2",
            .run_initializers = "$rI2",
            .set_function_name = "$sF2",
            .prop_key = "$pK2",
        },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $eD2=function("));
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $rI2=function(") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $sF2=function(") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $pK2=function(") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $eD=function(") == null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $rI=function(") == null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $sF=function(") == null);
    try std.testing.expect(std.mem.indexOf(u8, minified.items, "var $pK=function(") == null);
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected private method init local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .class_private_method_init = true },
        false,
        false,
        .{ .class_private_method_init = "__classPrivateMethodInit2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __classPrivateMethodInit2 = function(obj, privateSet)"));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __classPrivateMethodInit = function(obj, privateSet)"));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .class_private_method_init = true },
        true,
        false,
        .{ .class_private_method_init = "$pI2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $pI2=function(obj,privateSet)"));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $pI=function(obj,privateSet)"));
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected private method get local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .class_private_method_get = true },
        false,
        false,
        .{ .class_private_method_get = "__classPrivateMethodGet2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __classPrivateMethodGet2 = function(receiver, privateSet, fn)"));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __classPrivateMethodGet = function(receiver, privateSet, fn)"));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .class_private_method_get = true },
        true,
        false,
        .{ .class_private_method_get = "$pG2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $pG2=function(receiver,privateSet,fn)"));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $pG=function(receiver,privateSet,fn)"));
}

fn checkSelectedPrivateFieldHelper(source: []const u8, selected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try @import("../../lexer/scanner.zig").Scanner.init(allocator, source);
    var parser = @import("../../parser/parser.zig").Parser.init(allocator, &scanner);
    const root = try parser.parse();
    const tree = &parser.ast;
    const program = tree.getNode(root);
    var declarations: usize = 0;
    for (0..program.data.list.len) |offset| {
        const statement = tree.getNode(tree.readExtraNode(program.data.list.start, @intCast(offset)));
        if (statement.tag != .variable_declaration) continue;
        const start = tree.readExtra(statement.data.extra, 1);
        const count = tree.readExtra(statement.data.extra, 2);
        for (0..count) |entry| {
            const declarator = tree.getNode(tree.readExtraNode(start, @intCast(entry)));
            const binding = tree.getNode(tree.readExtraNode(declarator.data.extra, 0));
            if (binding.tag != .binding_identifier) continue;
            const name = tree.getText(binding.data.string_ref);
            try std.testing.expect(!std.mem.eql(u8, name, "__zntcClassPrivateFieldSet") and !std.mem.eql(u8, name, "$pF"));
            if (!std.mem.eql(u8, name, selected)) continue;
            declarations += 1;
            const initializer = tree.getNode(tree.readExtraNode(declarator.data.extra, 2));
            try std.testing.expectEqual(@import("../../parser/ast.zig").Node.Tag.call_expression, initializer.tag);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), declarations);
    const probe = try std.fmt.allocPrint(allocator, "{s}\nconst state=new WeakMap(),owned={{}};state.set(owned,1);" ++
        "const saved=WeakMap.prototype.has;try{{WeakMap.prototype.has=()=>false;" ++
        "console.log(typeof {s},{s}(state,owned,42),state.get(owned));" ++
        "try{{{s}(state,{{}},1)}}catch(error){{console.log(error.name)}}" ++
        "}}finally{{WeakMap.prototype.has=saved}}", .{ source, selected, selected, selected });
    const result = try std.process.run(allocator, std.testing.io, .{ .argv = &.{ "node", "-e", probe } });
    try std.testing.expect(result.term == .exited and result.term.exited == 0);
    try std.testing.expectEqualStrings("function 42 42\nTypeError\n", result.stdout);
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected private field set local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .class_private_field_set = true },
        false,
        false,
        .{ .class_private_field_set = "__zntcClassPrivateFieldSet2" },
    );
    try checkSelectedPrivateFieldHelper(plain.items, "__zntcClassPrivateFieldSet2");

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .class_private_field_set = true },
        true,
        false,
        .{ .class_private_field_set = "$pF2" },
    );
    try checkSelectedPrivateFieldHelper(minified.items, "$pF2");
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected call super local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .call_super = true },
        false,
        false,
        .{ .call_super = "__callSuper2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __callSuper2 = function(Parent, args, NewTarget)"));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __callSuper = function(Parent, args, NewTarget)"));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .call_super = true },
        true,
        false,
        .{ .call_super = "$cS2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $cS2=function(Parent,args,NewTarget)"));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $cS=function(Parent,args,NewTarget)"));
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected super get local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .super_get = true },
        false,
        false,
        .{ .super_get = "__superGet2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __superGet2 = (function(O)"));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __superGet = (function(O)"));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .super_get = true },
        true,
        false,
        .{ .super_get = "$sPg2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $sPg2=(function(O)"));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $sPg=(function(O)"));
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected super set local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .super_set = true },
        false,
        false,
        .{ .super_set = "__superSet2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __superSet2 = (function(O)"));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __superSet = (function(O)"));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .super_set = true },
        true,
        false,
        .{ .super_set = "$sPs2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $sPs2=(function(O)"));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $sPs=(function(O)"));
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected class call check local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .class_call_check = true },
        false,
        false,
        .{ .class_call_check = "__classCallCheck2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __classCallCheck2 = function(instance, Constructor)"));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __classCallCheck = function(instance, Constructor)"));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .class_call_check = true },
        true,
        false,
        .{ .class_call_check = "$cC2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $cC2=function(instance,Constructor)"));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $cC=function(instance,Constructor)"));
}

test "appendRuntimeHelpersWithStandaloneLocalNames lexical TDZ helper compares with its own selected name" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .tdz = true },
        false,
        false,
        .{ .tdz = "__tdz2" },
    );
    _ = try tdzBindingStart(plain.items, "__tdz2");

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .tdz = true },
        true,
        false,
        .{ .tdz = "$td2" },
    );
    _ = try tdzBindingStart(minified.items, "$td2");
    for ([_]struct { text: []const u8, selected: []const u8 }{ .{ .text = plain.items, .selected = "__tdz2" }, .{ .text = minified.items, .selected = "$td2" } }) |entry| {
        const source = try std.fmt.allocPrint(std.testing.allocator, "var __tdz=function(){{}},$td=function(){{}};{s};var selected={s},caught;try{{selected('value',selected,false)}}catch(e){{caught=e.name}}console.log(JSON.stringify([selected('value',42,false),caught]));", .{ entry.text, entry.selected });
        defer std.testing.allocator.free(source);
        const observed = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
        defer std.testing.allocator.free(observed.stdout);
        defer std.testing.allocator.free(observed.stderr);
        try std.testing.expect(observed.term == .exited and observed.term.exited == 0);
        try std.testing.expectEqualStrings("[42,\"ReferenceError\"]\n", observed.stdout);
    }
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected public field local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .public_field = true },
        false,
        false,
        .{ .public_field = "__publicField2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __publicField2 = (function(O)"));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __publicField = (function(O)"));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .public_field = true },
        true,
        false,
        .{ .public_field = "$pb2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $pb2=(function("));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $pb=(function("));
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected rest local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .rest = true },
        false,
        false,
        .{ .rest = "__rest2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __rest2 = function(s, e)"));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __rest = function(s, e)"));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .rest = true },
        true,
        false,
        .{ .rest = "$rs2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $rs2=function(s,e)"));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $rs=function(s,e)"));
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected tagged template local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .tagged_template_literal = true },
        false,
        false,
        .{ .tagged_template_literal = "__taggedTemplateLiteral2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __taggedTemplateLiteral2 = function(cooked, raw)"));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __taggedTemplateLiteral = function(cooked, raw)"));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .tagged_template_literal = true },
        true,
        false,
        .{ .tagged_template_literal = "$tt2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $tt2=function(cooked,raw)"));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $tt=function(cooked,raw)"));
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected async local in all templates" {
    const cases = .{
        .{ .minify = false, .es5_compat = false, .name = "__async2", .prefix = "var __async2 = (fn) =>", .canonical = "var __async = (fn) =>" },
        .{ .minify = true, .es5_compat = false, .name = "$aS2", .prefix = "var $aS2=(fn)=>", .canonical = "var $aS=(fn)=>" },
        .{ .minify = false, .es5_compat = true, .name = "__async2", .prefix = "var __async2 = function(fn)", .canonical = "var __async = function(fn)" },
        .{ .minify = true, .es5_compat = true, .name = "$aS2", .prefix = "var $aS2=function(fn)", .canonical = "var $aS=function(fn)" },
    };
    inline for (cases) |case| {
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(std.testing.allocator);
        try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
            &output,
            std.testing.allocator,
            .{ .async_helper = true },
            case.minify,
            case.es5_compat,
            .{ .async_helper = case.name },
        );
        try std.testing.expect(std.mem.startsWith(u8, output.items, case.prefix));
        try std.testing.expect(!std.mem.startsWith(u8, output.items, case.canonical));
    }
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected values local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .values = true },
        false,
        false,
        .{ .values = "__values2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __values2 = function(o)"));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __values = function(o)"));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .values = true },
        true,
        false,
        .{ .values = "__values2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var __values2=function(o)"));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var __values=function(o)"));
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected async-values local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .async_values = true },
        false,
        false,
        .{ .async_values = "__asyncValues2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __asyncValues2 = function(o)"));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __asyncValues = function(o)"));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .async_values = true },
        true,
        false,
        .{ .async_values = "$aV2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $aV2=function(o)"));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $aV=function(o)"));
}

test "appendRuntimeHelpersWithStandaloneLocalNames emits the selected read local directly" {
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &plain,
        std.testing.allocator,
        .{ .read = true },
        false,
        false,
        .{ .read = "__read2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, plain.items, "var __read2 = ("));
    try std.testing.expect(!std.mem.startsWith(u8, plain.items, "var __read = "));

    var minified: std.ArrayList(u8) = .empty;
    defer minified.deinit(std.testing.allocator);
    try @import("../domain/emission/runtime/runtime_helpers.zig").appendRuntimeHelpersWithStandaloneLocalNames(
        &minified,
        std.testing.allocator,
        .{ .read = true },
        true,
        false,
        .{ .read = "$rd2" },
    );
    try std.testing.expect(std.mem.startsWith(u8, minified.items, "var $rd2=("));
    try std.testing.expect(!std.mem.startsWith(u8, minified.items, "var $rd="));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{ plain.items, minified.items }, [_][]const u8{ "__read2", "$rd2" }) |source, name| {
        const code = try std.fmt.allocPrint(allocator, "{s}\nconst record={s}([42],0,0);console.log(JSON.stringify([{s}(new Set([20,22]),2),{s}(record,0,1)]));{s}(record,false,4);", .{ source, name, name, name, name });
        const result = try std.process.run(allocator, std.testing.io, .{ .argv = &.{ "node", "-e", code } });
        try std.testing.expect(result.term == .exited and result.term.exited == 0);
        try std.testing.expectEqualStrings("[[20,22],42]\n", result.stdout);
    }
}

test "appendRuntimeHelpers: generator only" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try appendRuntimeHelpers(&buf, std.testing.allocator, .{ .generator = true }, false, false);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "var __generator") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "__extends") == null);
}

test "appendRuntimeHelpers: rest only" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try appendRuntimeHelpers(&buf, std.testing.allocator, .{ .rest = true }, false, false);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "var __rest") != null);
}

test "appendRuntimeHelpers: multiple helpers" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try appendRuntimeHelpers(&buf, std.testing.allocator, .{ .extends = true, .generator = true, .rest = true }, false, false);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "var __extends") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "var __generator") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "var __rest") != null);
}

test "appendRuntimeHelpers: minified" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try appendRuntimeHelpers(&buf, std.testing.allocator, .{ .generator = true }, true, false);
    // #1621: minify 시 __generator → $gn 축약.
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "var $gn=function") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "var __generator") == null);
    // minified에는 줄바꿈이 없어야 함
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "\n") == null);
}

test "appendRuntimeHelpers: generator runtime is valid JS" {
    // __generator가 올바른 JS인지 기본 구조 검증
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try appendRuntimeHelpers(&buf, std.testing.allocator, .{ .generator = true }, false, false);
    // 핵심 구조 요소 존재 확인
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "label: 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "Symbol.iterator") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "function verb") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "function step") != null);
}

// #1755: GENERATOR_RUNTIME_MIN 에 닫는 brace `}` 가 하나 누락되어 RN+minify 번들이
// SyntaxError: Unexpected end of input 으로 파싱 실패. 문자열 외부의 brace 균형 검증.
test "GENERATOR_RUNTIME_MIN: brace balance" {
    const rt = @import("../domain/emission/runtime/runtime_helpers.zig");
    const src = rt.GENERATOR_RUNTIME_MIN;
    var opens: u32 = 0;
    var closes: u32 = 0;
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        // 문자열 literal 스킵 (escape 처리)
        if (c == '"') {
            i += 1;
            while (i < src.len) : (i += 1) {
                if (src[i] == '\\') {
                    i += 1; // 다음 루프 iteration 의 i+=1 이 escape 된 char 를 지나감
                    continue;
                }
                if (src[i] == '"') break;
            }
            continue;
        }
        if (c == '{') opens += 1;
        if (c == '}') closes += 1;
    }
    try std.testing.expectEqual(opens, closes);
}

test "CJS runtime: factory 실패 시 빈 module 캐시를 재사용하지 않는다" {
    const rt = @import("../domain/emission/runtime/runtime_helpers.zig");

    // CJS factory 는 순환 참조 때문에 실행 전에 module 객체를 캐시한다. 하지만
    // factory 가 throw 한 경우에는 Node/Metro 처럼 캐시를 폐기해야 한다. RN dev 의
    // ErrorUtils guard 가 첫 예외를 보고만 하고 다음 require 를 계속 진행하면,
    // 실패한 빈 exports 가 고정되어 named import 가 undefined 로 보이는 회귀가 난다.
    try std.testing.expect(std.mem.indexOf(u8, rt.CJS_RUNTIME, "catch (e) { mod = void 0; throw e; }") != null);
    try std.testing.expect(std.mem.indexOf(u8, rt.CJS_RUNTIME_ES5, "catch (e) { mod = void 0; throw e; }") != null);
    try std.testing.expect(std.mem.indexOf(u8, rt.CJS_RUNTIME_MIN, "catch(e){mod=void 0;throw e}") != null);
    try std.testing.expect(std.mem.indexOf(u8, rt.CJS_RUNTIME_ES5_MIN, "catch(e){mod=void 0;throw e}") != null);

    try expectCjsRuntimeRetriesAfterThrow(rt.CJS_RUNTIME, "__commonJS", false);
    try expectCjsRuntimeRetriesAfterThrow(rt.CJS_RUNTIME_ES5, "__commonJS", false);
    try expectCjsRuntimeRetriesAfterThrow(rt.CJS_RUNTIME_MIN, "$c", false);
    try expectCjsRuntimeRetriesAfterThrow(rt.CJS_RUNTIME_ES5_MIN, "$c", false);
    var development: std.ArrayList(u8) = .empty;
    defer development.deinit(std.testing.allocator);
    try rt.appendCommonJsFactoryRuntimeWithNames(&development, std.testing.allocator, false, false, false, true, "__commonJS", .{});
    try expectCjsRuntimeRetriesAfterThrow(development.items, "__commonJS", true);
}

test "CJS runtime: raw helper declarations and references use exact internal names" {
    const rt = @import("../domain/emission/runtime/runtime_helpers.zig");
    const runtime_names = @import("../../runtime_helper_names.zig");
    const internal_names: runtime_names.CjsRuntimeInternalNames = .{
        .callback_parameter = "callbackRef",
        .module_parameter = "moduleRef",
        .catch_parameter = "caughtError",
        .require_function = "requireRef",
    };
    const variants = [_]struct { minify: bool, es5: bool, named: bool = false }{
        .{ .minify = false, .es5 = false },
        .{ .minify = false, .es5 = true },
        .{ .minify = true, .es5 = false },
        .{ .minify = true, .es5 = true },
        .{ .minify = false, .es5 = false, .named = true },
        .{ .minify = true, .es5 = true, .named = true },
    };

    for (variants) |variant| {
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(std.testing.allocator);
        try rt.appendCommonJsFactoryRuntimeWithNames(
            &output,
            std.testing.allocator,
            variant.minify,
            variant.es5,
            false,
            variant.named,
            "factoryAlias",
            internal_names,
        );
        const text = output.items;
        try std.testing.expect(std.mem.indexOf(u8, text, "factoryAlias") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "callbackRef") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "moduleRef.exports") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "caughtError") != null);
        try std.testing.expect((std.mem.indexOf(u8, text, "Object.keys(callbackRef)") != null) == variant.named);
        try std.testing.expect(std.mem.indexOf(u8, text, "catch (e)") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "catch(e)") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "__commonJS") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "__require") == null);
        if (variant.minify and !variant.named) {
            try std.testing.expect(std.mem.indexOf(u8, text, "requireRef") == null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, text, "function requireRef()") != null);
        }
    }
}

test "ESM runtime: raw factory declarations and references use exact internal names" {
    const rt = @import("../domain/emission/runtime/runtime_helpers.zig");
    const runtime_names = @import("../../runtime_helper_names.zig");
    const internal_names: runtime_names.EsmRuntimeInternalNames = .{
        .factory_parameter = "factoryRef",
        .result_parameter = "resultRef",
        .catch_parameter = "caughtRef",
        .init_function = "initializeRef",
        .factory_local = "currentFactory",
    };
    const variants = [_]struct { minify: bool, es5: bool, named: bool = false }{
        .{ .minify = false, .es5 = false },
        .{ .minify = false, .es5 = true },
        .{ .minify = true, .es5 = false },
        .{ .minify = true, .es5 = true },
        .{ .minify = false, .es5 = false, .named = true },
        .{ .minify = true, .es5 = true, .named = true },
    };

    for (variants) |variant| {
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(std.testing.allocator);
        try rt.appendEsmWrapRuntimeWithInternalNames(
            &output,
            std.testing.allocator,
            variant.minify,
            variant.es5,
            false,
            variant.named,
            "esmFactoryAlias",
            runtime_names.defaultEsmInteropRuntimeNames(variant.minify),
            internal_names,
        );
        const text = output.items;
        try std.testing.expect(std.mem.indexOf(u8, text, "esmFactoryAlias") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "factoryRef") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "resultRef") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "caughtRef") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "initializeRef") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "currentFactory") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "__init") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "catch(e)") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "catch (e)") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "var f=") == null);
    }
}

test "ESM interop runtime: every raw local uses its own exact internal name" {
    const rt = @import("../domain/emission/runtime/runtime_helpers.zig");
    const runtime_names = @import("../../runtime_helper_names.zig");
    const interop_internal_names: runtime_names.EsmInteropRuntimeInternalNames = .{
        .copy_props_to = "localCopyTo",
        .copy_props_from = "localCopyFrom",
        .copy_props_desc = "localCopyDesc",
        .copy_props_keys = "localKeys",
        .copy_props_index = "localIndex",
        .copy_props_key = "localKey",
        .copy_props_closure_key = "localClosureKey",
        .to_esm_module = "localEsmModule",
        .to_esm_node_mode = "localNodeMode",
        .to_esm_target = "localEsmTarget",
        .export_target = "localExportTarget",
        .export_all = "localExportAll",
        .export_name = "localExportName",
        .to_common_js_module = "localCommonJsModule",
    };
    const variants = [_]struct { minify: bool, es5: bool, configurable: bool }{
        .{ .minify = false, .es5 = false, .configurable = false },
        .{ .minify = false, .es5 = true, .configurable = false },
        .{ .minify = true, .es5 = false, .configurable = false },
        .{ .minify = true, .es5 = true, .configurable = false },
        .{ .minify = false, .es5 = false, .configurable = true },
        .{ .minify = true, .es5 = false, .configurable = true },
    };
    const custom_names = [_][]const u8{
        "localCopyTo",    "localCopyFrom", "localCopyDesc",  "localKeys",         "localIndex",     "localKey",        "localClosureKey",
        "localEsmModule", "localNodeMode", "localEsmTarget", "localExportTarget", "localExportAll", "localExportName", "localCommonJsModule",
    };
    const original_names = [_][]const u8{ "to", "from", "desc", "keys", "i", "key", "k", "mod", "isNodeMode", "target", "all", "name" };

    for (variants) |variant| for ([_]bool{ false, true }) |leaves_out_name| {
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(std.testing.allocator);
        const helpers = runtime_names.defaultEsmInteropRuntimeNames(variant.minify);
        try rt.appendToEsmRuntimeWithInternalNames(
            &output,
            std.testing.allocator,
            variant.minify,
            variant.es5,
            variant.configurable,
            leaves_out_name,
            helpers,
            interop_internal_names,
        );
        try rt.appendEsmWrapRuntimeWithGraphInternalNames(
            &output,
            std.testing.allocator,
            variant.minify,
            variant.es5,
            variant.configurable,
            false,
            "__esm",
            helpers,
            .{},
            interop_internal_names,
        );
        for (custom_names) |name| try std.testing.expect(containsJsIdentifier(output.items, name));
        for (original_names) |name| try std.testing.expect(!containsJsIdentifier(output.items, name));
        try std.testing.expectEqual(leaves_out_name, std.mem.indexOf(u8, output.items, "localKey !== localCopyDesc") != null or
            std.mem.indexOf(u8, output.items, "localKey!==localCopyDesc") != null);
    };
}

fn containsJsIdentifier(source: []const u8, name: []const u8) bool {
    var cursor: usize = 0;
    var previous_significant_char: u8 = 0;
    while (cursor < source.len) {
        const c = source[cursor];
        if (c == '\'' or c == '"' or c == '`') {
            const quote = c;
            cursor += 1;
            while (cursor < source.len) {
                if (source[cursor] == '\\') {
                    cursor = @min(cursor + 2, source.len);
                    continue;
                }
                if (source[cursor] == quote) {
                    cursor += 1;
                    break;
                }
                cursor += 1;
            }
            previous_significant_char = quote;
            continue;
        }
        if (c == '/' and cursor + 1 < source.len) {
            if (source[cursor + 1] == '/') {
                cursor += 2;
                while (cursor < source.len and source[cursor] != '\n') : (cursor += 1) {}
                continue;
            }
            if (source[cursor + 1] == '*') {
                cursor += 2;
                while (cursor + 1 < source.len and !(source[cursor] == '*' and source[cursor + 1] == '/')) : (cursor += 1) {}
                cursor = @min(cursor + 2, source.len);
                continue;
            }
        }
        const identifier_start = std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c >= 0x80;
        if (!identifier_start) {
            if (!std.ascii.isWhitespace(c)) previous_significant_char = c;
            cursor += 1;
            continue;
        }
        const start = cursor;
        cursor += 1;
        while (cursor < source.len) {
            const next = source[cursor];
            if (!(std.ascii.isAlphabetic(next) or std.ascii.isDigit(next) or next == '_' or next == '$' or next >= 0x80)) break;
            cursor += 1;
        }
        if (previous_significant_char != '.' and std.mem.eql(u8, source[start..cursor], name)) return true;
        previous_significant_char = 'a';
    }
    return false;
}

fn expectCjsRuntimeRetriesAfterThrow(runtime: []const u8, factory: []const u8, named: bool) !void {
    const module =
        \\function(exports, module) {
        \\  calls++;
        \\  if (calls === 1) throw new Error("first failure");
        \\  exports.value = 42;
        \\}
    ;

    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(std.testing.allocator);
    try script.appendSlice(std.testing.allocator, runtime);
    try script.appendSlice(std.testing.allocator,
        \\var calls = 0;
        \\var req = 
    );
    try script.print(std.testing.allocator, "{s}({s}{s}{s})", .{ factory, if (named) "{ \"dep.js\": " else "", module, if (named) "}" else "" });
    try script.appendSlice(std.testing.allocator,
        \\;
        \\try { req(); } catch (e) {}
        \\var second = req();
        \\if (calls !== 2 || second.value !== 42) {
        \\  throw new Error("stale CJS cache: calls=" + calls + ", value=" + second.value);
        \\}
    );

    const result = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", script.items },
        .stdout_limit = std.Io.Limit.limited(16 * 1024),
        .stderr_limit = std.Io.Limit.limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("node stderr:\n{s}\n", .{result.stderr});
            return error.TestUnexpectedResult;
        },
        else => {
            std.debug.print("node stderr:\n{s}\n", .{result.stderr});
            return error.TestUnexpectedResult;
        },
    }
}

test "HMR runtime: RN reload goes through DevSettings wrapper before native proxy" {
    const rt = @import("../domain/emission/runtime/runtime_helpers.zig");

    // RN/Expo 환경에서 nativeModuleProxy.DevSettings.reload() 를 직접 호출하면
    // New Architecture surface teardown 중 AppRegistryBinding global 미설치 예외가
    // 날 수 있다. Metro 와 같은 JS DevSettings wrapper 를 우선 사용해야 한다.
    try std.testing.expect(std.mem.indexOf(u8, rt.HMR_RUNTIME, "require(\"react-native\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, rt.HMR_RUNTIME, "rn.DevSettings.reload(why)") != null);
    try std.testing.expect(std.mem.indexOf(u8, rt.HMR_RUNTIME, "setTimeout(fn, 0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, rt.HMR_RUNTIME, "__zntc_g.nativeModuleProxy.DevSettings.reload()") == null);

    try std.testing.expect(std.mem.indexOf(u8, rt.HMR_RUNTIME_MIN, "require(\"react-native\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, rt.HMR_RUNTIME_MIN, "rn.DevSettings.reload(why)") != null);
    try std.testing.expect(std.mem.indexOf(u8, rt.HMR_RUNTIME_MIN, "setTimeout(f,0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, rt.HMR_RUNTIME_MIN, "__zntc_g.nativeModuleProxy.DevSettings.reload()") == null);
}

test "emitter: dev HMR is emitted when the graph has no CJS wrappers" {
    var cache = resolve_cache_mod.ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    try runtime_helper_emitter.emitBundleRuntimeHelpers(
        &output,
        std.testing.allocator,
        &.{},
        &graph,
        &linker,
        &.{ .dev_mode = true },
    );

    try std.testing.expect(std.mem.indexOf(u8, output.items, "__zntc_modules") != null);
}

// ============================================================
// banner/footer Tests
// ============================================================

test "banner/footer — basic ESM" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .banner_js = "/* banner */",
        .footer_js = "/* footer */",
    }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // banner가 맨 앞에 위치
    try std.testing.expect(std.mem.startsWith(u8, output, "/* banner */\n"));
    // footer가 맨 뒤에 위치
    try std.testing.expect(std.mem.endsWith(u8, output, "/* footer */\n"));
}

test "banner/footer — IIFE format" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .format = .iife,
        .banner_js = "// license header",
        .footer_js = "// end",
    }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // banner → IIFE prologue → code → IIFE epilogue → footer
    try std.testing.expect(std.mem.startsWith(u8, output, "// license header\n(() => {\n"));
    try std.testing.expect(std.mem.endsWith(u8, output, "})();\n// end\n"));
}

test "banner/footer — CJS format" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .format = .cjs,
        .banner_js = "/* CJS banner */",
    }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // banner가 "use strict" 앞에 위치
    try std.testing.expect(std.mem.startsWith(u8, output, "/* CJS banner */\n\"use strict\";\n"));
}

// ============================================================
// globalName Tests
// ============================================================

test "IIFE + globals: epilogue emits factory call args (#1824)" {
    // external 이 없는 그래프라도 `options.globals` 가 설정되어 있으면 external
    // 수집이 활성화되지만 ext_specifiers 가 비어있으면 기존 `})();\n` 경로.
    // 이 테스트는 "globals 옵션이 비어있을 때는 기존 epilogue 유지" 를 확인.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    // globals 비어있음 → 기존 IIFE 경로
    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .format = .iife,
        .globals = &.{},
    }, null);
    defer emit_result.deinit(std.testing.allocator);

    // 정적 factory_fn ("(() => {\n") + 빈 factory call ("})();\n")
    try std.testing.expect(std.mem.startsWith(u8, emit_result.output, "(() => {\n"));
    try std.testing.expect(std.mem.endsWith(u8, emit_result.output, "})();\n"));
}

test "globalName — IIFE wrapping" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .format = .iife,
        .global_name = "MyLib",
    }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // prologue: "var MyLib = (() => {\n"
    try std.testing.expect(std.mem.startsWith(u8, output, "var MyLib = (() => {\n"));
    // epilogue: "})();\n"
    try std.testing.expect(std.mem.endsWith(u8, output, "})();\n"));
}

test "globalName — dotted name warning" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .format = .iife,
        .global_name = "MyApp.Utils",
    }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // 경고 주석이 포함되어야 함
    try std.testing.expect(std.mem.indexOf(u8, output, "[ZNTC WARNING] Dotted globalName") != null);
    // dotted name이면 일반 IIFE로 폴백
    try std.testing.expect(std.mem.indexOf(u8, output, "(() => {\n") != null);
}

test "globalName — ignored for non-IIFE" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .format = .esm,
        .global_name = "MyLib",
    }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // ESM에서는 globalName이 무시됨
    try std.testing.expect(std.mem.indexOf(u8, output, "var MyLib") == null);
}

test "globalName — with banner/footer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .format = .iife,
        .global_name = "MyLib",
        .banner_js = "/* license */",
        .footer_js = "/* end */",
    }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // banner → globalName prologue → code → epilogue → footer
    try std.testing.expect(std.mem.startsWith(u8, output, "/* license */\nvar MyLib = (() => {\n"));
    try std.testing.expect(std.mem.endsWith(u8, output, "})();\n/* end */\n"));
}

// ============================================================
// JSON Module Tests
// ============================================================

test "JSON module — ESM format" {
    // JSON → ESM AST: export default {...} → 번들 모드에서 var _default = {...}
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "import data from './data.json';\nconsole.log(data);");
    try writeFile(tmp.dir, "data.json",
        \\{"key":"value","num":42}
    );

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{ .format = .esm }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // JSON ESM: object 내용이 번들에 포함됨
    try std.testing.expect(std.mem.indexOf(u8, output, "\"key\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"value\"") != null);
    // __commonJS 래핑 없음
    try std.testing.expect(std.mem.indexOf(u8, output, "__commonJS") == null);
}

test "JSON module — CJS format" {
    // CJS 포맷에서도 JSON ESM AST는 정상 출력됨.
    // JSON 모듈은 wrap_kind=.none이므로 ESM codegen → var 할당 형태.
    // CJS 래핑은 require()로 참조될 때만 graph가 wrap_kind를 변경.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "import data from './data.json';\nconsole.log(data);");
    try writeFile(tmp.dir, "data.json",
        \\{"key":"value"}
    );

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const emit_result = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{ .format = .cjs }, null);
    defer emit_result.deinit(std.testing.allocator);
    const output = emit_result.output;

    // JSON 내용이 출력에 포함됨
    try std.testing.expect(std.mem.indexOf(u8, output, "\"key\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"value\"") != null);
}

// Lazy sourcemap (Issue #1727 Phase B) — eager 와 동일한 JSON 을 생성해야 한다.
// lazy 경로: emit 에서 builder 이관 → caller 가 generateJSON 호출.
// eager 경로: emit 에서 바로 JSON 생성.
// 두 경로의 output 바이트 및 sourcemap JSON 바이트가 완전 동등함을 보장.
test "emitter: lazy_sourcemap 은 eager 경로와 바이트 동등한 JSON 을 생성한다" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x: number = 42;\nconsole.log(x);\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const base_opts: EmitOptions = .{
        .sourcemap = .{ .enable = true },
        .output_filename = "bundle.js",
    };

    // Eager: emit 단계에서 JSON 생성, sourcemap_builder 는 null.
    var eager_opts = base_opts;
    eager_opts.sourcemap.lazy = false;
    const eager_res = try emit(std.testing.io, std.testing.allocator, &result.graph, &eager_opts, null);
    defer eager_res.deinit(std.testing.allocator);
    try std.testing.expect(eager_res.sourcemap != null);
    try std.testing.expect(eager_res.sourcemap_builder == null);

    // Lazy: emit 단계에서 builder 이관, sourcemap 은 null.
    var lazy_opts = base_opts;
    lazy_opts.sourcemap.lazy = true;
    const lazy_res = try emit(std.testing.io, std.testing.allocator, &result.graph, &lazy_opts, null);
    defer lazy_res.deinit(std.testing.allocator);
    try std.testing.expect(lazy_res.sourcemap == null);
    try std.testing.expect(lazy_res.sourcemap_builder != null);

    // Lazy 경로에서 caller 가 직접 generateJSON 호출.
    const lazy_json = try lazy_res.sourcemap_builder.?.generateJSON("bundle.js");

    // 바이트 동등: JSON 과 output(`//# sourceMappingURL=` 주석 포함) 모두.
    try std.testing.expectEqualStrings(eager_res.sourcemap.?, lazy_json);
    try std.testing.expectEqualStrings(eager_res.output, lazy_res.output);
}

test "emitter: lazy_sourcemap 은 sourcemap=false 일 때 builder 도 null" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const y = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    // sourcemap.enable=false 면 lazy 플래그는 무시된다 — builder/json 모두 null.
    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{ .sourcemap = .{ .lazy = true } }, null);
    defer res.deinit(std.testing.allocator);
    try std.testing.expect(res.sourcemap == null);
    try std.testing.expect(res.sourcemap_builder == null);
}

// ── Issue #1727 Phase B lazy sourcemap 추가 테스트 케이스 ─────────────────────

test "emitter: lazy_sourcemap multi-module 바이트 동등성 (eager vs lazy)" {
    // 여러 모듈 번들에서도 lazy/eager JSON 이 일치하는지 확인.
    // 모듈 경계에서 mapping offset 계산 회귀를 잡는다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "import './b';\nimport './c';\nconst a: number = 1;\n");
    try writeFile(tmp.dir, "b.ts", "export const b: string = 'hello';\n");
    try writeFile(tmp.dir, "c.ts", "export function greet(name: string) { return `hi ${name}`; }\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "a.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const base: EmitOptions = .{ .sourcemap = .{ .enable = true }, .output_filename = "bundle.js" };

    var eager = base;
    eager.sourcemap.lazy = false;
    const eager_res = try emit(std.testing.io, std.testing.allocator, &result.graph, &eager, null);
    defer eager_res.deinit(std.testing.allocator);

    var lazy = base;
    lazy.sourcemap.lazy = true;
    const lazy_res = try emit(std.testing.io, std.testing.allocator, &result.graph, &lazy, null);
    defer lazy_res.deinit(std.testing.allocator);

    const lazy_json = try lazy_res.sourcemap_builder.?.generateJSON("bundle.js");
    try std.testing.expectEqualStrings(eager_res.sourcemap.?, lazy_json);
    try std.testing.expectEqualStrings(eager_res.output, lazy_res.output);
}

test "emitter: lazy_sourcemap 에서 sourceMappingURL 주석은 항상 붙는다" {
    // lazy 경로에서도 bungae dev server 가 `/bundle.js.map` 을 serve 하므로 주석이 필요.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true, .lazy = true },
        .output_filename = "bundle.js",
    }, null);
    defer res.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.indexOf(u8, res.output, "//# sourceMappingURL=bundle.js.map") != null);
}

test "emitter: lazy_sourcemap + debug_ids 는 builder 에 UUID 를 보관한다" {
    // debug_ids 를 lazy 경로에서도 지원. bundle.js 의 `//# debugId=` 주석과 JSON 의 `debugId`
    // 필드가 동일 UUID 로 일치해야 Sentry 매칭이 동작.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true, .lazy = true, .debug_ids = true },
        .output_filename = "bundle.js",
    }, null);
    defer res.deinit(std.testing.allocator);

    // bundle.js 의 `//# debugId=<UUID>` 주석에서 UUID 추출
    const marker = "//# debugId=";
    const idx = std.mem.indexOf(u8, res.output, marker) orelse return error.TestUnexpectedResult;
    const uuid_start = idx + marker.len;
    const uuid_end = std.mem.indexOfScalarPos(u8, res.output, uuid_start, '\n') orelse return error.TestUnexpectedResult;
    const uuid_from_js = res.output[uuid_start..uuid_end];

    // Lazy getter 로 JSON 생성 → 같은 UUID 가 "debugId" 필드로 직렬화
    const json = try res.sourcemap_builder.?.generateJSON("bundle.js");
    const needle = try std.fmt.allocPrint(std.testing.allocator, "\"debugId\":\"{s}\"", .{uuid_from_js});
    defer std.testing.allocator.free(needle);
    try std.testing.expect(std.mem.indexOf(u8, json, needle) != null);
}

test "emitter: lazy_sourcemap 은 source_root 를 builder 에 전파" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true, .lazy = true, .source_root = "/src" },
        .output_filename = "bundle.js",
    }, null);
    defer res.deinit(std.testing.allocator);

    const json = try res.sourcemap_builder.?.generateJSON("bundle.js");
    try std.testing.expect(std.mem.indexOf(u8, json, "\"sourceRoot\":\"/src\"") != null);
}

test "emitter: lazy_sourcemap 은 sources_content=false 를 반영해 배열 제외" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true, .lazy = true, .sources_content = false },
        .output_filename = "bundle.js",
    }, null);
    defer res.deinit(std.testing.allocator);

    const json = try res.sourcemap_builder.?.generateJSON("bundle.js");
    try std.testing.expect(std.mem.indexOf(u8, json, "\"sourcesContent\"") == null);
}

test "emitter: lazy_sourcemap dev mode — ModuleDevCode.sm_builder 채워지고 map 은 null" {
    // HMR 경로 핵심: collect_module_codes=true + dev_mode=true + lazy=true 조합에서 각
    // ModuleDevCode 가 `sm_builder` 로 전달되고 기존 `map` 필드는 비어 있어야 한다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        m.dev_id = try std.testing.allocator.dupe(u8, m.path);
    }
    defer for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        if (m.dev_id.len > 0) std.testing.allocator.free(m.dev_id);
        m.dev_id = "";
    };

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true, .lazy = true },
        .output_filename = "bundle.js",
        .dev_mode = true,
        .collect_module_codes = true,
    }, null);
    defer res.deinit(std.testing.allocator);

    const codes = res.module_codes orelse return error.TestUnexpectedResult;
    try std.testing.expect(codes.len > 0);
    for (codes) |c| {
        try std.testing.expect(c.sm_builder != null);
        try std.testing.expect(c.map == null);
    }
}

test "emitter: per-module sm_builder lazy/eager JSON 바이트 동등" {
    // 동일 입력에 대해 eager(.map) 과 lazy(.sm_builder.generateJSON) 결과가 일치.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x: number = 7;\nconsole.log(x);\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        m.dev_id = try std.testing.allocator.dupe(u8, m.path);
    }
    defer for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        if (m.dev_id.len > 0) std.testing.allocator.free(m.dev_id);
        m.dev_id = "";
    };

    const base: EmitOptions = .{
        .sourcemap = .{ .enable = true },
        .output_filename = "bundle.js",
        .dev_mode = true,
        .collect_module_codes = true,
    };

    var eager = base;
    eager.sourcemap.lazy = false;
    const eager_res = try emit(std.testing.io, std.testing.allocator, &result.graph, &eager, null);
    defer eager_res.deinit(std.testing.allocator);

    var lazy = base;
    lazy.sourcemap.lazy = true;
    const lazy_res = try emit(std.testing.io, std.testing.allocator, &result.graph, &lazy, null);
    defer lazy_res.deinit(std.testing.allocator);

    const eager_codes = eager_res.module_codes orelse return error.TestUnexpectedResult;
    const lazy_codes = lazy_res.module_codes orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(eager_codes.len, lazy_codes.len);

    for (eager_codes, lazy_codes) |ec, lc| {
        try std.testing.expect(ec.map != null);
        try std.testing.expect(lc.sm_builder != null);
        const lazy_json = try lc.sm_builder.?.generateJSON(lc.id);
        try std.testing.expectEqualStrings(ec.map.?, lazy_json);
    }
}

test "emitter: lazy_sourcemap builder.generateJSON 은 두 번 호출 가능 (재진입)" {
    // NAPI getter 가 여러 번 호출될 수 있으므로 builder state 를 손상시키지 않는지 확인.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true, .lazy = true },
        .output_filename = "bundle.js",
    }, null);
    defer res.deinit(std.testing.allocator);

    const sm = res.sourcemap_builder.?;
    const first = try std.testing.allocator.dupe(u8, try sm.generateJSON("bundle.js"));
    defer std.testing.allocator.free(first);
    const second = try sm.generateJSON("bundle.js");
    try std.testing.expectEqualStrings(first, second);
}

test "emitter: SourceMapOptions 기본값 — 모든 sourcemap 기능 비활성" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "const x = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    // EmitOptions.{} 기본값에서 sourcemap 은 완전 비활성. output 에 sourceMappingURL 없어야.
    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{}, null);
    defer res.deinit(std.testing.allocator);
    try std.testing.expect(res.sourcemap == null);
    try std.testing.expect(res.sourcemap_builder == null);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "sourceMappingURL") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "debugId") == null);
}

// HMR per-module `//# sourceURL=<mod_id>` 주석 (DevTools VM:1 방지). sourceMappingURL 은
// dev server 가 별도 부착 — 여기서는 sourceURL 만 검증.

test "emitter: dev_mode + sourcemap 활성 시 per-module code 끝에 sourceURL 주석" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "export const x = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        m.dev_id = try std.testing.allocator.dupe(u8, m.path);
    }
    defer for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        if (m.dev_id.len > 0) std.testing.allocator.free(m.dev_id);
        m.dev_id = "";
    };

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true },
        .dev_mode = true,
        .collect_module_codes = true,
    }, null);
    defer res.deinit(std.testing.allocator);

    const codes = res.module_codes orelse return error.TestUnexpectedResult;
    try std.testing.expect(codes.len > 0);
    for (codes) |c| {
        // eval 코드 끝에 `//# sourceURL=<mod_id>` 주석. IIFE `})();\n` 이후에 위치.
        const needle = try std.fmt.allocPrint(std.testing.allocator, "//# sourceURL={s}\n", .{c.id});
        defer std.testing.allocator.free(needle);
        try std.testing.expect(std.mem.endsWith(u8, c.code, needle));
    }
}

test "emitter: dev_mode + sourcemap 비활성 시 sourceURL 주석 없음" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "export const x = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        m.dev_id = try std.testing.allocator.dupe(u8, m.path);
    }
    defer for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        if (m.dev_id.len > 0) std.testing.allocator.free(m.dev_id);
        m.dev_id = "";
    };

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .dev_mode = true,
        .collect_module_codes = true,
    }, null);
    defer res.deinit(std.testing.allocator);

    const codes = res.module_codes orelse return error.TestUnexpectedResult;
    for (codes) |c| {
        try std.testing.expect(std.mem.indexOf(u8, c.code, "//# sourceURL=") == null);
    }
}

test "emitter: multi-module 각각에 고유 sourceURL 포함" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "a.ts", "export const A = 1;\n");
    try writeFile(tmp.dir, "b.ts", "export const B = 2;\n");
    try writeFile(tmp.dir, "entry.ts", "import { A } from './a';\nimport { B } from './b';\nconsole.log(A, B);\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "entry.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        m.dev_id = try std.testing.allocator.dupe(u8, m.path);
    }
    defer for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        if (m.dev_id.len > 0) std.testing.allocator.free(m.dev_id);
        m.dev_id = "";
    };

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true },
        .dev_mode = true,
        .collect_module_codes = true,
    }, null);
    defer res.deinit(std.testing.allocator);

    const codes = res.module_codes orelse return error.TestUnexpectedResult;
    try std.testing.expect(codes.len >= 3);

    // 각 모듈의 sourceURL 이 해당 모듈 path 로 끝나야 한다 (absolute path 포함).
    var seen_a = false;
    var seen_b = false;
    var seen_entry = false;
    for (codes) |c| {
        const needle = try std.fmt.allocPrint(std.testing.allocator, "//# sourceURL={s}\n", .{c.id});
        defer std.testing.allocator.free(needle);
        try std.testing.expect(std.mem.endsWith(u8, c.code, needle));
        if (std.mem.endsWith(u8, c.id, "a.ts")) seen_a = true;
        if (std.mem.endsWith(u8, c.id, "b.ts")) seen_b = true;
        if (std.mem.endsWith(u8, c.id, "entry.ts")) seen_entry = true;
    }
    try std.testing.expect(seen_a);
    try std.testing.expect(seen_b);
    try std.testing.expect(seen_entry);
}

test "emitter: root_dir 설정 시 sourceURL 이 상대경로" {
    // dev server / DevTools 가 보기 좋은 경로로 표시하려고 root_dir 을 자주 설정함.
    // sourceURL 값이 절대경로가 아니라 root 기준 상대 — makeModuleId 동작과 일치해야.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "export const x = 1;\n");

    const tmp_abs = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_abs);

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        m.dev_id = try std.testing.allocator.dupe(u8, m.path);
    }
    defer for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        if (m.dev_id.len > 0) std.testing.allocator.free(m.dev_id);
        m.dev_id = "";
    };

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true },
        .dev_mode = true,
        .collect_module_codes = true,
        .root_dir = tmp_abs,
    }, null);
    defer res.deinit(std.testing.allocator);

    const codes = res.module_codes orelse return error.TestUnexpectedResult;
    for (codes) |c| {
        // root_dir prefix 가 제거된 상대경로여야 한다.
        try std.testing.expect(!std.mem.startsWith(u8, c.id, tmp_abs));
        try std.testing.expect(std.mem.endsWith(u8, c.id, "index.ts"));
        const needle = try std.fmt.allocPrint(std.testing.allocator, "//# sourceURL={s}\n", .{c.id});
        defer std.testing.allocator.free(needle);
        try std.testing.expect(std.mem.endsWith(u8, c.code, needle));
    }
}

test "emitter: collect_module_codes=false — per-module code 자체 미수집 (sourceURL 도 없음)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "export const x = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true },
        .dev_mode = true,
        // collect_module_codes 의도적으로 false.
    }, null);
    defer res.deinit(std.testing.allocator);

    try std.testing.expect(res.module_codes == null);
    // 번들 output 의 sourceMappingURL 은 eager 경로대로 유지 — sourceURL (per-module)
    // 은 module code 가 수집되지 않았으므로 어디에도 없어야.
    try std.testing.expect(std.mem.indexOf(u8, res.output, "//# sourceURL=") == null);
}

test "emitter: sourceURL 은 IIFE 뒤에 위치 — HMR_PREAMBLE_LINES 오프셋 불변" {
    // per-module sourcemap 의 preamble offset 은 hmr_code 앞부분 2줄에 의존.
    // sourceURL 주석이 IIFE 뒤에 와야 mapping offset 이 변하지 않는다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "export const x = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        m.dev_id = try std.testing.allocator.dupe(u8, m.path);
    }
    defer for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        if (m.dev_id.len > 0) std.testing.allocator.free(m.dev_id);
        m.dev_id = "";
    };

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true },
        .dev_mode = true,
        .collect_module_codes = true,
    }, null);
    defer res.deinit(std.testing.allocator);

    const codes = res.module_codes orelse return error.TestUnexpectedResult;
    for (codes) |c| {
        const iife_end = std.mem.indexOf(u8, c.code, "\n})();\n") orelse return error.TestUnexpectedResult;
        const source_url_idx = std.mem.indexOf(u8, c.code, "//# sourceURL=") orelse return error.TestUnexpectedResult;
        try std.testing.expect(source_url_idx > iife_end);
    }
}

// skip_bundle_output: dev_mode + collect_module_codes incremental rebuild path 에서
// 풀 bundle output (`output` ArrayList concat) 과 sourcemap finalize 를 skip 하면서
// 도 module_dev_codes 는 정상 수집되어야 한다 (HMR client 가 사용).
test "emitter: skip_bundle_output 활성 — output 은 모듈 byte 미포함, module_codes 는 정상 수집" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "export const HMR_TEST_MARKER_42 = 'hello';\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();
    for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        m.dev_id = try std.testing.allocator.dupe(u8, m.path);
    }
    defer for (0..result.graph.moduleCount()) |i| {
        const m = result.graph.moduleAtMut(ModuleIndex.fromUsize(i)) orelse continue;
        if (m.dev_id.len > 0) std.testing.allocator.free(m.dev_id);
        m.dev_id = "";
    };

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true },
        .dev_mode = true,
        .collect_module_codes = true,
        .skip_bundle_output = true,
    }, null);
    defer res.deinit(std.testing.allocator);

    // output 은 prelude/runtime/epilogue 만 포함 — 모듈 source 의 marker 가 없어야.
    try std.testing.expect(std.mem.indexOf(u8, res.output, "HMR_TEST_MARKER_42") == null);
    // module_codes 에는 변경된 module 의 코드가 marker 와 함께 정상 수집.
    const codes = res.module_codes orelse return error.TestUnexpectedResult;
    try std.testing.expect(codes.len >= 1);
    var found = false;
    for (codes) |c| {
        if (std.mem.indexOf(u8, c.code, "HMR_TEST_MARKER_42") != null) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

// skip_bundle_output 가드는 `dev_mode and collect_module_codes` 가 모두 true 일 때만 활성.
// 셋 중 하나라도 false 면 기존 동작 유지 (정합성 fallback).
test "emitter: skip_bundle_output — collect_module_codes=false 면 가드 비활성, output 정상 emit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.ts", "export const FALLBACK_GUARD_MARKER = 1;\n");

    var result = try buildGraph(std.testing.allocator, &tmp, "index.ts");
    defer result.graph.deinit();
    defer result.cache.deinit();

    const res = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .sourcemap = .{ .enable = true },
        .dev_mode = true,
        .collect_module_codes = false, // 핵심: false → guard inactive
        .skip_bundle_output = true,
    }, null);
    defer res.deinit(std.testing.allocator);

    // collect_module_codes=false 라 가드가 비활성 → output 에 모듈 source 정상 포함.
    try std.testing.expect(std.mem.indexOf(u8, res.output, "FALLBACK_GUARD_MARKER") != null);
}

// PR-3b-i (lazy compilation): emitChunks 의 restrict_to_chunk 로 *단일* 청크만 emit.
// dev lazy 의 on-demand 컴파일 전제 — 첫 GET 시 해당 lazy 청크만 빌드. lazy seed 청크는
// 정상 emit 에서 skip 되지만 restrict 면 force-emit(미파싱→파싱된 on-demand 청크 경로).
test "PR-3b-i: emitChunks restrict_to_chunk — 단일 청크 emit + lazy seed force" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "heavy.ts", "export function heavyMarkerFn() { return 'HEAVY_BODY_MARKER'; }");
    try writeFile(tmp.dir, "entry.ts",
        \\async function go() { const m = await import('./heavy'); console.log(m.heavyMarkerFn()); }
        \\go();
    );
    const dp = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dp);
    const ep = try std.fs.path.resolve(std.testing.allocator, &.{ dp, "entry.ts" });
    defer std.testing.allocator.free(ep);

    var cache = resolve_cache_mod.ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    // dev + splitting + lazy → heavy 가 미파싱 lazy seed.
    graph.dev_mode = true;
    graph.code_splitting = true;
    graph.lazy_compilation = true;
    try graph.build(std.testing.io, &.{ep});

    var cg = try chunk_mod.generateChunks(std.testing.allocator, &graph, &.{ep}, .{});
    defer cg.deinit();

    const opts: EmitOptions = .{ .format = .iife, .code_splitting = true, .dev_mode = true };

    // 전체 emit: lazy heavy 청크 skip → entry 청크만.
    const full = try emitter.emitChunks(std.testing.allocator, &graph, &cg, &opts, null);
    defer {
        for (full) |o| o.deinit(std.testing.allocator);
        std.testing.allocator.free(full);
    }
    try std.testing.expectEqual(@as(usize, 1), full.len);
    try std.testing.expect(std.mem.indexOf(u8, full[0].contents, "HEAVY_BODY_MARKER") == null);
    try std.testing.expect(std.mem.indexOf(u8, full[0].contents, "__zntc_load_chunk") != null);

    // 청크 인덱스 식별 — entry 는 *정적* entry_point(비-dynamic), lazy 는 is_lazy_seed.
    // (last-wins 모호성 방지: 정적 entry_point 만 entry_idx 로.)
    var lazy_idx: ?usize = null;
    var entry_idx: ?usize = null;
    for (cg.chunks.items, 0..) |c, i| {
        if (c.is_lazy_seed) {
            lazy_idx = i;
        } else switch (c.kind) {
            .entry_point => |ep_info| if (!ep_info.is_dynamic and c.modules.items.len > 0) {
                entry_idx = i;
            },
            else => {},
        }
    }
    const li = lazy_idx orelse return error.TestUnexpectedResult;
    const ei = entry_idx orelse return error.TestUnexpectedResult;

    // (1) restrict = lazy 청크 → force-emit 1 output(heavy stub). entry 내용 없음.
    var lazy_opts = opts;
    lazy_opts.restrict_to_chunk = li;
    const only_lazy = try emitter.emitChunks(std.testing.allocator, &graph, &cg, &lazy_opts, null);
    defer {
        for (only_lazy) |o| o.deinit(std.testing.allocator);
        std.testing.allocator.free(only_lazy);
    }
    try std.testing.expectEqual(@as(usize, 1), only_lazy.len);
    try std.testing.expect(std.mem.indexOf(u8, only_lazy[0].contents, "heavy.js") != null); // heavy 모듈 register
    try std.testing.expect(std.mem.indexOf(u8, only_lazy[0].contents, "__zntc_load_chunk") == null); // entry 미emit
    // force-emit 된 lazy 청크는 미파싱이라 *stub* — heavy 본문은 없다(파싱은 PR-3b-iii).
    try std.testing.expect(std.mem.indexOf(u8, only_lazy[0].contents, "HEAVY_BODY_MARKER") == null);

    // (2) restrict = entry 청크 → full emit 의 entry 와 byte-identical (restrict 가 출력 안 바꿈).
    var entry_opts = opts;
    entry_opts.restrict_to_chunk = ei;
    const only_entry = try emitter.emitChunks(std.testing.allocator, &graph, &cg, &entry_opts, null);
    defer {
        for (only_entry) |o| o.deinit(std.testing.allocator);
        std.testing.allocator.free(only_entry);
    }
    try std.testing.expectEqual(@as(usize, 1), only_entry.len);
    try std.testing.expectEqualStrings(full[0].contents, only_entry[0].contents);
}

test "emitter: direct static initializer lowering rejects lost dynamic class environment" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js", "class Box { static read=()=>eval('this'); } console.log(Box.read());");
    var result = try buildGraph(std.testing.allocator, &tmp, "index.js");
    defer result.graph.deinit();
    defer result.cache.deinit();
    // Parse with the native target, then request lowering only at emission.
    // This explicitly exercises the path without a transformed-AST cache.
    var modules = result.graph.modules.iterator(0);
    while (modules.next()) |module| try std.testing.expect(module.transform_cache == null);
    const native = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{}, null);
    defer native.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, native.output, "static read") != null);
    try std.testing.expectError(error.StaticInitializerDynamicScope, emit(std.testing.io, std.testing.allocator, &result.graph, &.{
        .transform_options_base = .{ .unsupported = @import("../../transformer/options.zig").TransformOptions.compat.fromESTarget(.es2015) },
    }, null));
}

test "emitter: static initializer omission requires matching typed module error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.js", "class Box{static read=()=>eval('this');}console.log(Box.read());");
    var result = try buildGraph(std.testing.allocator, &tmp, "index.js");
    defer result.graph.deinit();
    defer result.cache.deinit();
    var linker = Linker.init(std.testing.allocator, &result.graph, .esm);
    defer linker.deinit();
    const module = result.graph.modules.at(0);
    const options: EmitOptions = .{ .transform_options_base = .{
        .unsupported = @import("../../transformer/options.zig").TransformOptions.compat.fromESTarget(.es2015),
    } };
    const Span = @import("../../lexer/token.zig").Span;
    // Same code at another path does not describe this module's failure.
    result.graph.addDiag(.static_initializer_dynamic_scope, .@"error", "different.js", Span.EMPTY, .parse, "different module", null);
    try std.testing.expectError(error.StaticInitializerDynamicScope, emitter.emitModule(std.testing.allocator, module, &options, &linker, true, null, null, null, null, null, null, null, null));
    // Same path and code at warning level is also insufficient.
    result.graph.addDiag(.static_initializer_dynamic_scope, .warning, module.path, Span.EMPTY, .parse, "warning only", null);
    try std.testing.expectError(error.StaticInitializerDynamicScope, emitter.emitModule(std.testing.allocator, module, &options, &linker, true, null, null, null, null, null, null, null, null));
    // An unrelated typed error at this path must not swallow the actual error.
    result.graph.addDiag(.parse_error, .@"error", module.path, Span.EMPTY, .parse, "other error", null);
    try std.testing.expectError(error.StaticInitializerDynamicScope, emitter.emitModule(std.testing.allocator, module, &options, &linker, true, null, null, null, null, null, null, null, null));
    result.graph.addDiag(.static_initializer_dynamic_scope, .@"error", module.path, Span.EMPTY, .parse, "already diagnosed", null);
    const output = try emitter.emitModule(std.testing.allocator, module, &options, &linker, true, null, null, null, null, null, null, null, null);
    try std.testing.expect(output == null);
    try std.testing.expectEqual(@as(usize, 4), result.graph.diagnostics.items.len);
    try std.testing.expectEqual(types.BundlerDiagnostic.ErrorCode.static_initializer_dynamic_scope, result.graph.diagnostics.items[3].code);
    try std.testing.expectEqual(types.BundlerDiagnostic.Severity.@"error", result.graph.diagnostics.items[3].severity);
}

test "emitter: retained private capture omission requires matching typed module error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.cjs", "function Parent(){return()=>{with({}){return class{#value=7;[this.key](){return this.#value}}}}}Parent();");
    var result = try buildGraph(std.testing.allocator, &tmp, "index.cjs");
    defer result.graph.deinit();
    defer result.cache.deinit();
    var linker = Linker.init(std.testing.allocator, &result.graph, .cjs);
    defer linker.deinit();
    const module = result.graph.modules.at(0);
    const options: EmitOptions = .{ .transform_options_base = .{
        .unsupported = @import("../../transformer/options.zig").TransformOptions.compat.fromESTarget(.es5),
    } };
    const Span = @import("../../lexer/token.zig").Span;
    // Same code at another path does not describe this module's failure.
    result.graph.addDiag(.arrow_private_dynamic_scope, .@"error", "different.js", Span.EMPTY, .parse, "different module", null);
    try std.testing.expectError(error.ArrowPrivateDynamicScope, emitter.emitModule(std.testing.allocator, module, &options, &linker, true, null, null, null, null, null, null, null, null));
    // Same path and code at warning level is also insufficient.
    result.graph.addDiag(.arrow_private_dynamic_scope, .warning, module.path, Span.EMPTY, .parse, "warning only", null);
    try std.testing.expectError(error.ArrowPrivateDynamicScope, emitter.emitModule(std.testing.allocator, module, &options, &linker, true, null, null, null, null, null, null, null, null));
    // An unrelated typed error at this path must not swallow the actual error.
    result.graph.addDiag(.parse_error, .@"error", module.path, Span.EMPTY, .parse, "other error", null);
    try std.testing.expectError(error.ArrowPrivateDynamicScope, emitter.emitModule(std.testing.allocator, module, &options, &linker, true, null, null, null, null, null, null, null, null));
    result.graph.addDiag(.arrow_private_dynamic_scope, .@"error", module.path, Span.EMPTY, .parse, "already diagnosed", null);
    const output = try emitter.emitModule(std.testing.allocator, module, &options, &linker, true, null, null, null, null, null, null, null, null);
    try std.testing.expect(output == null);
    try std.testing.expectEqual(@as(usize, 4), result.graph.diagnostics.items.len);
    try std.testing.expectEqual(types.BundlerDiagnostic.ErrorCode.arrow_private_dynamic_scope, result.graph.diagnostics.items[3].code);
    try std.testing.expectEqual(types.BundlerDiagnostic.Severity.@"error", result.graph.diagnostics.items[3].severity);
}

test "retained private capture public bundle keeps typed error source coordinates" {
    const Bundler = @import("../composition.zig").Bundler;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = "function Parent(){return()=>{\nwith({}){return class{\n#value=7;[this.key](){return this.#value}}}}}";
    try writeFile(tmp.dir, "index.cjs", source);
    const path = try @import("test_helpers.zig").absPath(&tmp, "index.cjs");
    defer std.testing.allocator.free(path);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{path}, .format = .cjs, .unsupported = @import("../../transformer/compat.zig").fromESTarget(.es5) });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.hasErrors());
    // Failure results may still contain runtime stubs. They are not a
    // successful artifact; the rejected source module must not be emitted.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "#value") == null);
    const diagnostics = result.getDiagnostics();
    try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
    const diagnostic = diagnostics[0];
    try std.testing.expectEqual(types.BundlerDiagnostic.ErrorCode.arrow_private_dynamic_scope, diagnostic.code);
    try std.testing.expectEqual(types.BundlerDiagnostic.Severity.@"error", diagnostic.severity);
    try std.testing.expect(std.mem.endsWith(u8, diagnostic.file_path, "index.cjs"));
    const span = diagnostic.span orelse return error.MissingDiagnosticSpan;
    try std.testing.expectEqualStrings("#value", source[span.start..span.end]);
    try std.testing.expectEqual(@as(u32, 3), diagnostic.line.?);
    try std.testing.expectEqual(@as(u32, 0), diagnostic.column.?);
}

test "retained private capture keeps absent source spans absent on existing warnings" {
    const Bundler = @import("../composition.zig").Bundler;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "index.cjs", "function Parent(){with({}){return()=>this}}Parent();");
    const path = try @import("test_helpers.zig").absPath(&tmp, "index.cjs");
    defer std.testing.allocator.free(path);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{path}, .format = .cjs, .unsupported = @import("../../transformer/compat.zig").fromESTarget(.es5) });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    var found_warning = false;
    for (result.getDiagnostics()) |diagnostic| {
        if (diagnostic.code != .arrow_dynamic_scope) continue;
        try std.testing.expectEqual(types.BundlerDiagnostic.Severity.warning, diagnostic.severity);
        try std.testing.expect(diagnostic.span == null);
        try std.testing.expect(diagnostic.line == null and diagnostic.column == null);
        found_warning = true;
    }
    try std.testing.expect(found_warning);
}

test "emitter: Unicode symbol renames keep their selected binding names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ids = [_]?u32{0};
    var metadata: @import("../domain/linking/linker.zig").LinkingMetadata = .{
        .allocator = a,
        .skip_nodes = try std.DynamicBitSet.initEmpty(a, 0),
        .final_exports = null,
        .symbol_ids = &ids,
    };
    for ([_][]const u8{ "plain$1", "__ns.read", "이름$1", "é$1", "𐐀$1" }) |selected| {
        try metadata.renames.put(a, 0, selected);
        try std.testing.expectEqualStrings(selected, emitter.resolveNodeName(&metadata, 0, "source"));
    }
}

test "emitter: Unicode rename handling preserves malformed-start rejection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ids = [_]?u32{0};
    var metadata: @import("../domain/linking/linker.zig").LinkingMetadata = .{
        .allocator = a,
        .skip_nodes = try std.DynamicBitSet.initEmpty(a, 0),
        .final_exports = null,
        .symbol_ids = &ids,
    };
    for ([_][]const u8{ "", "\x00", "\xAA", "\xEC\x9D", "\xC0\xAF", "\xED\xA0\x80", "😀$1" }) |invalid| {
        try metadata.renames.put(a, 0, invalid);
        try std.testing.expectEqualStrings("source", emitter.resolveNodeName(&metadata, 0, "source"));
    }
    try std.testing.expectEqualStrings("source", emitter.resolveNodeName(null, 0, "source"));
    try std.testing.expectEqualStrings("source", emitter.resolveNodeName(&metadata, 2, "source"));
}

test "emitter: Unicode hoisted bindings execute across lazy module collisions" {
    const Bundler = @import("../composition.zig").Bundler;
    const helpers = @import("test_helpers.zig");
    const Mode = struct { syntax: bool = false, identifiers: bool = false, whitespace: bool = false };
    const modes = [_]Mode{ .{}, .{ .syntax = true }, .{ .identifiers = true }, .{ .whitespace = true }, .{ .syntax = true, .identifiers = true, .whitespace = true } };
    const BindingKind = enum { class, variable, function };
    for ([_][]const u8{ "이름", "é", "𐐀", "이\\uB984" }) |name| {
        for ([_]BindingKind{ .class, .variable, .function }) |kind| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const first = switch (kind) {
                .class => try std.fmt.allocPrint(a, "export class {s} {{value(){{return 1}}}}", .{name}),
                .variable => try std.fmt.allocPrint(a, "export let {s}=1;", .{name}),
                .function => try std.fmt.allocPrint(a, "export function {s}(){{return 1}}", .{name}),
            };
            const second = switch (kind) {
                .class => try std.fmt.allocPrint(a, "export class {s} {{value(){{return 2}}}}", .{name}),
                .variable => try std.fmt.allocPrint(a, "export let {s}=2;", .{name}),
                .function => try std.fmt.allocPrint(a, "export function {s}(){{return 2}}", .{name}),
            };
            const entry_source = switch (kind) {
                .class => try std.fmt.allocPrint(a, "const a=await import('./a.mjs');const b=await import('./b.mjs');console.log(new a.{s}().value(),new b.{s}().value());", .{ name, name }),
                .variable => try std.fmt.allocPrint(a, "const a=await import('./a.mjs');const b=await import('./b.mjs');console.log(a.{s},b.{s});", .{ name, name }),
                .function => try std.fmt.allocPrint(a, "const a=await import('./a.mjs');const b=await import('./b.mjs');console.log(a.{s}(),b.{s}());", .{ name, name }),
            };
            try writeFile(tmp.dir, "a.mjs", first);
            try writeFile(tmp.dir, "b.mjs", second);
            try writeFile(tmp.dir, "entry.mjs", entry_source);
            const entry = try helpers.absPath(&tmp, "entry.mjs");
            defer std.testing.allocator.free(entry);
            const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", entry } });
            try std.testing.expect(native.term == .exited and native.term.exited == 0);
            try std.testing.expectEqualStrings("1 2\n", native.stdout);
            for (modes) |mode| {
                var bundler = Bundler.init(std.testing.allocator, .{
                    .entry_points = &.{entry},
                    .platform = .node,
                    .format = .esm,
                    .minify_syntax = mode.syntax,
                    .minify_identifiers = mode.identifiers,
                    .minify_whitespace = mode.whitespace,
                });
                defer bundler.deinit();
                const result = try bundler.bundle(std.testing.io);
                defer result.deinit(std.testing.allocator);
                try std.testing.expect(!result.hasErrors());
                try writeFile(tmp.dir, "out.mjs", result.output);
                const output = try helpers.absPath(&tmp, "out.mjs");
                defer std.testing.allocator.free(output);
                const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", output } });
                if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout))
                    std.debug.print("Unicode hoist name={s} kind={s} mode={any}: {s}\n", .{ name, @tagName(kind), mode, actual.stderr });
                try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
                try std.testing.expectEqualStrings(native.stdout, actual.stdout);
            }
        }
    }
}

test "emitter: Unicode scope aliases yield one candidate per exact symbol" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.mjs", "import {이름} from './dep.mjs';console.log(이름);");
    try writeFile(tmp.dir, "dep.mjs", "export let 이\\uB984=1;");
    const entry_path = try @import("test_helpers.zig").absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry_path);
    var cache = resolve_cache_mod.ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    graph.minify_identifiers = true;
    try graph.build(std.testing.io, &.{entry_path});
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    try linker.computeRenames();
    var input = try linker.collectUnifiedInput(null, &.{});
    defer input.deinit();
    var seen: std.AutoHashMapUnmanaged(@import("../../codegen/unified_mangler.zig").ModuleSymKey, void) = .empty;
    defer seen.deinit(std.testing.allocator);
    for (input.top_level_candidates) |candidate| {
        const key = @import("../../codegen/unified_mangler.zig").ModuleSymKey{
            .module_index = candidate.module_index,
            .symbol_id = candidate.symbol_id,
        };
        const entry = try seen.getOrPut(std.testing.allocator, key);
        if (entry.found_existing) std.debug.print("duplicate Unicode candidate module={d} sid={d} name={s}\n", .{ candidate.module_index, candidate.symbol_id, candidate.name });
        try std.testing.expect(!entry.found_existing);
    }
}

test "entry CJS result handoff preserves configured exports and one guarded evaluation" {
    const Bundler = @import("../composition.zig").Bundler;
    const OutputExports = @import("../composition.zig").OutputExports;
    const helpers = @import("test_helpers.zig");
    const Case = struct { source: []const u8, extension: []const u8 = ".cjs", probe: []const u8, shadow: bool = false };
    const cases = [_]Case{
        .{ .source = "const value = { result: 7 }; export = value;", .extension = ".ts", .probe = "value.result" },
        .{ .source = "module.exports = { result: 7 };", .probe = "value.result" },
        .{ .source = "module.exports = 7;", .probe = "value" },
        .{ .source = "module.exports = function () { return 7; };", .probe = "value()" },
        .{ .source = "var module=17;exports.result=7;globalThis.__shadow=module;", .probe = "value.result", .shadow = true },
        .{ .source = "var exports=17;module.exports={result:7};globalThis.__shadow=exports;", .probe = "value.result", .shadow = true },
    };
    for (cases, 0..) |case, index| {
        for ([_]OutputExports{ .auto, .default_, .named, .none }) |mode| {
            for ([_]bool{ false, true }) |guard| {
                for ([_]bool{ false, true }) |minify| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    const a = std.testing.allocator;
                    const basename = try std.fmt.allocPrint(a, "entry{s}", .{case.extension});
                    defer a.free(basename);
                    const source = try std.mem.concat(a, u8, &.{ "globalThis.__entryHits += 1;", case.source });
                    defer a.free(source);
                    try helpers.writeFile(tmp.dir, basename, source);
                    const entry = try helpers.absPath(&tmp, basename);
                    defer a.free(entry);
                    var bundler = Bundler.init(a, .{
                        .entry_points = &.{entry},
                        .platform = .node,
                        .format = .cjs,
                        .output_exports = mode,
                        .entry_error_guard = guard,
                        .minify_identifiers = minify,
                        .minify_syntax = minify,
                        .unsupported = @import("../../transformer/compat.zig").fromESTarget(.es5),
                    });
                    defer bundler.deinit();
                    const result = try bundler.bundle(std.testing.io);
                    defer result.deinit(a);
                    try std.testing.expect(!result.hasErrors());
                    try helpers.writeFile(tmp.dir, "output.cjs", result.output);
                    const output = try helpers.absPath(&tmp, "output.cjs");
                    defer a.free(output);
                    const selection = if (mode == .named) "raw.default" else "raw";
                    const probe = if (mode == .none) "Object.keys(raw).length" else case.probe;
                    const shadow_check = if (case.shadow) "if(globalThis.__shadow!==17)throw Error('source shadow changed');" else "";
                    const script = try std.fmt.allocPrint(a, "globalThis.__entryHits=0;globalThis.ErrorUtils={{reportFatalError(e){{throw e}}}};const raw=require(process.argv[1]);const value={s};{s}console.log({s},globalThis.__entryHits);", .{ selection, shadow_check, probe });
                    defer a.free(script);
                    const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", script, output } });
                    defer a.free(actual.stdout);
                    defer a.free(actual.stderr);
                    const expected = if (mode == .none) "0 1\n" else "7 1\n";
                    if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, expected, actual.stdout))
                        std.debug.print("CJS_ENTRY_RESULT case={d} mode={s} guard={any} min={any} stdout={s} stderr={s}\n{s}\n", .{ index, @tagName(mode), guard, minify, actual.stdout, actual.stderr, result.output });
                    try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
                    try std.testing.expectEqualStrings(expected, actual.stdout);
                }
            }
        }
    }
}

test "entry CJS result handoff leaves run-before-main calls value-discarding" {
    const Bundler = @import("../composition.zig").Bundler;
    const helpers = @import("test_helpers.zig");
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |guard| {
        for ([_]bool{ false, true }) |minify| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try helpers.writeFile(tmp.dir, "rbm.cjs", "globalThis.__rbmHits+=1;module.exports=99;");
            try helpers.writeFile(tmp.dir, "entry.cjs", "globalThis.__entryHits+=1;globalThis.__before=typeof globalThis.__readHost();module.exports=7;");
            const entry = try helpers.absPath(&tmp, "entry.cjs");
            defer a.free(entry);
            const rbm = try helpers.absPath(&tmp, "rbm.cjs");
            defer a.free(rbm);
            var bundler = Bundler.init(a, .{
                .entry_points = &.{entry},
                .run_before_main = &.{rbm},
                .platform = .node,
                .format = .cjs,
                .entry_error_guard = guard,
                .minify_identifiers = minify,
                .minify_syntax = minify,
            });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(a);
            try std.testing.expect(!result.hasErrors());
            try helpers.writeFile(tmp.dir, "output.cjs", result.output);
            const output = try helpers.absPath(&tmp, "output.cjs");
            defer a.free(output);
            const script = "const output=process.argv[1];globalThis.__rbmHits=0;globalThis.__entryHits=0;globalThis.__readHost=()=>require.cache[output].exports;globalThis.ErrorUtils={reportFatalError(e){throw e}};const value=require(output);console.log(value,globalThis.__before,globalThis.__rbmHits,globalThis.__entryHits);";
            const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", script, output } });
            defer a.free(actual.stdout);
            defer a.free(actual.stderr);
            if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, "7 object 1 1\n", actual.stdout))
                std.debug.print("CJS_ENTRY_RBM guard={any} min={any} stdout={s} stderr={s}\n{s}\n", .{ guard, minify, actual.stdout, actual.stderr, result.output });
            try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
            try std.testing.expectEqualStrings("7 object 1 1\n", actual.stdout);
        }
    }
}

test "entry CJS result handoff rejects a different actual registered role" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, "entry.cjs", "module.exports=7;");
    var result = try buildGraph(std.testing.allocator, &tmp, "entry.cjs");
    defer result.graph.deinit();
    defer result.cache.deinit();
    const module = result.graph.moduleAtMut(ModuleIndex.fromUsize(0)).?;
    const original = module.require_symbol orelse return error.MissingCjsRequireRole;
    const other = module.exports_symbol orelse return error.MissingCjsExportsRole;
    try std.testing.expect(original != other);
    module.require_symbol = other;
    defer module.require_symbol = original;
    try std.testing.expectError(error.InvalidCjsEntryRequireIdentity, emit(std.testing.io, std.testing.allocator, &result.graph, &.{ .format = .cjs }, null));
    module.require_symbol = original;
    const restored = try emit(std.testing.io, std.testing.allocator, &result.graph, &.{ .format = .cjs }, null);
    defer restored.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, restored.output, "module.exports = ") != null);
}
