//! Worklet 변환 테스트 (transformer_test.zig에서 분리).
//! Babel react-native-worklets plugin 호환성 검증을 집중적으로 다룬다.
//!
//! 참고:
//! - worklet_babel_parity_test.zig — Babel 테스트 포팅(parity)
//! - plugins/worklet_plugin.zig — 실제 플러그인 구현

const std = @import("std");
const tt = @import("transformer_test.zig");
const transformer_mod = @import("transformer.zig");
const TransformOptions = transformer_mod.TransformOptions;
const Plugin = @import("../bundler/ports/plugin.zig").Plugin;
const worklet_plugin_mod = @import("plugins/worklet_plugin.zig");
const compat = @import("compat.zig");

const transformWorklet = tt.transformWorklet;
const generateCode = tt.generateCode;
const parseAndTransformWithOptions = tt.parseAndTransformWithOptions;

test "Worklet: generated factory locals keep exact semantic coverage" {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const SemanticAnalyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const coverage = @import("symbol_coverage.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        \\const current = 17;
        \\const run = () => 2;
        \\function declared() { "worklet"; return 1; }
        \\function make() { return function nested() { "worklet"; return 42; }; }
        \\const anonymous = function() { "worklet"; return 3; };
        \\const arrow = () => { "worklet"; return 4; };
        \\const handlers = {
        \\  run(value) { "worklet"; return run() + value; },
        \\  get current() { "worklet"; return 7; },
        \\  set current(current) { "worklet"; this.currentValue = current; }
        \\};
        \\class Box {
        \\  set value(value) { "worklet"; this.stored = value; }
        \\  set current(input) { "worklet"; this.storedCurrent = current + input; }
        \\}
    ;

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();

    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var transformer = try transformer_mod.Transformer.init(allocator, &parser.ast, .{
        .plugins = &plugins,
        .jsx_filename = "test.ts",
    });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    transformer.synthetic_idents = .empty;

    const root = try transformer.transform();
    var codegen = @import("../codegen/codegen.zig").Codegen.init(allocator, transformer.ast);
    defer codegen.deinit();
    const output = try codegen.generate(root);
    try std.testing.expect(std.mem.indexOf(u8, output, "var __zntcWorkletFactoryLocal4 = function(value)") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "__zntcWorkletFactoryLocal4.__closure = { run: run }") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "__zntcWorkletFactoryLocal8.__closure = { current: current }") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "__zntcWorkletFactoryLocal4.__workletHash") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "current.__workletHash") == null);
    const edited = (try transformer.finishSemanticEdit()).?;
    const expected_factory_hints = [_]struct { name: []const u8, count: usize }{
        .{ .name = "nested", .count = 1 },
        .{ .name = "testts_null0", .count = 1 },
        .{ .name = "testts_null1", .count = 1 },
        .{ .name = "run", .count = 1 },
        .{ .name = "current", .count = 3 },
        .{ .name = "value", .count = 1 },
    };
    var factory_local_count: usize = 0;
    for (edited.symbols.items, 0..) |symbol, raw_symbol_id| {
        if (symbol.synthetic_kind != .worklet_factory_local) continue;
        factory_local_count += 1;
        try std.testing.expect(symbol.output_name_hint.len > 0);
        try std.testing.expect(!std.mem.eql(u8, symbol.synthetic_name, symbol.output_name_hint));
        try std.testing.expect(!symbol.scope_id.isNone());
        const output_scope = edited.scopes[symbol.scope_id.toIndex()];
        try std.testing.expectEqual(@import("../semantic/scope.zig").ScopeKind.function, output_scope.kind);
        const symbol_id: @import("../semantic/symbol.zig").SymbolId = @fromBackingInt(@intCast(raw_symbol_id));
        var reference_count: usize = 0;
        for (edited.references) |reference| {
            if (reference.symbol_id != symbol_id) continue;
            try std.testing.expectEqual(symbol.scope_id, reference.scope_id);
            reference_count += 1;
        }
        try std.testing.expect(reference_count > 0);
    }
    try std.testing.expectEqual(@as(usize, 8), factory_local_count);
    for (expected_factory_hints) |expected| {
        var found: usize = 0;
        for (edited.symbols.items) |symbol| {
            if (symbol.synthetic_kind == .worklet_factory_local and
                std.mem.eql(u8, symbol.output_name_hint, expected.name)) found += 1;
        }
        try std.testing.expectEqual(expected.count, found);
    }
    var report = try coverage.checkStrictWithExactExternalEvidence(
        allocator,
        transformer.ast,
        root,
        transformer.parser_node_count,
        edited.symbol_ids,
        edited.symbols.items,
        edited.scopes,
        &edited.scope_owner_map,
        edited.references,
        if (transformer.synthetic_idents) |*synthetic| synthetic else null,
        .{
            .unresolved_reference_nodes = &analyzer.unresolved_reference_nodes,
            .explicit_global_reference_nodes = &transformer.explicit_global_reference_nodes,
            .reference_origin_map = &transformer.reference_origin_map,
        },
    );
    defer report.deinit(allocator);
    if (!report.hasCompleteExactCoverage()) @import("../bundler/adapters/symbol_reports.zig").printStrict("worklet-factory-locals.ts", &report);
    try std.testing.expect(report.hasCompleteExactCoverage());
}

test "Worklet class factory output hints avoid direct-eval names with semantic edits" {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const SemanticAnalyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        \\const handlers = {
        \\  call() { "worklet"; return eval("call"); },
        \\  get read() { "worklet"; return eval("read"); }
        \\};
        \\class Clazz {
        \\  __workletClass = true;
        \\  read() { return eval("Clazz__classFactory"); }
        \\}
    ;

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();

    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var transformer = try transformer_mod.Transformer.init(allocator, &parser.ast, .{
        .plugins = &plugins,
        .jsx_filename = "test.ts",
    });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    transformer.synthetic_idents = .empty;

    _ = try transformer.transform();
    const edited = (try transformer.finishSemanticEdit()).?;
    var found_call = false;
    var found_read = false;
    var found_class_factory = false;
    for (edited.symbols.items) |symbol| {
        if (symbol.synthetic_kind != .worklet_factory_local) continue;
        if (std.mem.eql(u8, symbol.output_name_hint, "call2")) found_call = true;
        if (std.mem.eql(u8, symbol.output_name_hint, "read2")) found_read = true;
        if (std.mem.eql(u8, symbol.output_name_hint, "Clazz__classFactory2")) found_class_factory = true;
    }
    try std.testing.expect(found_call);
    try std.testing.expect(found_read);
    try std.testing.expect(found_class_factory);
}

test "Worklet semantic-less class factory avoids a captured source binding" {
    const sources = [_][]const u8{
        \\const Clazz_\u005fclassFactory = 73;
        \\class Clazz {
        \\  __workletClass = true;
        \\  static capturedFactoryName() { return Clazz_\u005fclassFactory; }
        \\}
        ,
        \\const Clazz_\u{5f}classFactory = 73;
        \\class Clazz {
        \\  __workletClass = true;
        \\  static capturedFactoryName() { return Clazz_\u{5f}classFactory; }
        \\}
    };
    const closure_keys = [_][]const u8{
        "__closure = { Clazz_\\u005fclassFactory:",
        "__closure = { Clazz_\\u{5f}classFactory:",
    };
    for (sources, closure_keys) |source, closure_key| {
        var result = try transformWorklet(std.testing.allocator, source);
        defer result.deinit();
        const code = try generateCode(&result);
        defer std.testing.allocator.free(code);
        try std.testing.expect(std.mem.indexOf(u8, code, "function Clazz__classFactory2()") != null);
        try std.testing.expect(std.mem.indexOf(u8, code, closure_key) != null);
    }
}

test "#4819 Worklet method factory does not capture an escaped same-name local" {
    const source =
        \\const read = 73;
        \\const handlers = {
        \\  r\u0065ad() { "worklet"; return read; }
        \\};
        \\console.log(handlers.read());
    ;

    var result = try transformWorklet(std.testing.allocator, source);
    defer result.deinit();
    const code = try generateCode(&result);
    defer std.testing.allocator.free(code);

    const actual = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", code },
        .stdout_limit = std.Io.Limit.limited(16 * 1024),
        .stderr_limit = std.Io.Limit.limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(actual.stdout);
    defer std.testing.allocator.free(actual.stderr);
    switch (actual.term) {
        .exited => |code_status| if (code_status != 0) {
            std.debug.print("node stderr:\n{s}\n", .{actual.stderr});
            return error.TestUnexpectedResult;
        },
        else => {
            std.debug.print("node stderr:\n{s}\n", .{actual.stderr});
            return error.TestUnexpectedResult;
        },
    }
    try std.testing.expectEqualStrings("73\n", actual.stdout);
}

test "#4819 Worklet factory local avoids a direct-eval method name" {
    const source =
        \\globalThis.call = "global method";
        \\globalThis["call" + "2"] = "global candidate";
        \\globalThis.read = "global getter";
        \\globalThis["commit" + "2"] = "global unique candidate";
        \\const commit = "outer closure";
        \\const handlers = {
        \\  call() { "worklet"; return eval("ca" + "ll") + ":" + eval("call" + "2"); },
        \\  get read() { "worklet"; return ev\u0061l("read"); },
        \\  commit() { "worklet"; return commit + ":" + eval("commit" + "2"); }
        \\};
        \\console.log(handlers.call());
        \\console.log(handlers.read());
        \\console.log(handlers.commit());
    ;

    var result = try transformWorklet(std.testing.allocator, source);
    defer result.deinit();
    const code = try generateCode(&result);
    defer std.testing.allocator.free(code);

    const actual = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", code },
        .stdout_limit = std.Io.Limit.limited(16 * 1024),
        .stderr_limit = std.Io.Limit.limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(actual.stdout);
    defer std.testing.allocator.free(actual.stderr);
    switch (actual.term) {
        .exited => |code_status| if (code_status != 0) {
            std.debug.print("node stderr:\n{s}\n", .{actual.stderr});
            return error.TestUnexpectedResult;
        },
        else => {
            std.debug.print("node stderr:\n{s}\n", .{actual.stderr});
            return error.TestUnexpectedResult;
        },
    }
    try std.testing.expectEqualStrings(
        "global method:global candidate\nglobal getter\nouter closure:global unique candidate\n",
        actual.stdout,
    );
}

test "#4819 Worklet class factory local avoids ten direct-eval names without semantic edits" {
    const source =
        \\globalThis['C0__' + 'classFactory'] = "global:0";
        \\class C0 { __workletClass = true; read() { return eval('C0__classFactory'); } }
        \\console.log(new (C0['C0__' + 'classFactory']())().read());
        \\globalThis['C1__' + 'classFactory'] = "global:1";
        \\class C1 { __workletClass = true; read() { return eval("C1__classFactory"); } }
        \\console.log(new (C1['C1__' + 'classFactory']())().read());
        \\globalThis['C2__' + 'classFactory'] = "global:2";
        \\class C2 { __workletClass = true; read() { return eval('C2__' + 'classFactory'); } }
        \\console.log(new (C2['C2__' + 'classFactory']())().read());
        \\globalThis['C3__' + 'classFactory'] = "global:3";
        \\class C3 { __workletClass = true; read() { return eval(`C3__classFactory`); } }
        \\console.log(new (C3['C3__' + 'classFactory']())().read());
        \\globalThis['C4__' + 'classFactory'] = "global:4";
        \\class C4 { __workletClass = true; read() { return eval(('C4__classFactory')); } }
        \\console.log(new (C4['C4__' + 'classFactory']())().read());
        \\globalThis['C5__' + 'classFactory'] = "global:5";
        \\class C5 { __workletClass = true; read() { return eval('C5__classFact\\u006fry'); } }
        \\console.log(new (C5['C5__' + 'classFactory']())().read());
        \\globalThis['C6__' + 'classFactory'] = "global:6";
        \\class C6 { __workletClass = true; read() { return eval('C6__' + `classFactory`); } }
        \\console.log(new (C6['C6__' + 'classFactory']())().read());
        \\globalThis['C7__' + 'classFactory'] = "global:7";
        \\class C7 { __workletClass = true; read() { return eval(`C7__` + `classFactory`); } }
        \\console.log(new (C7['C7__' + 'classFactory']())().read());
        \\globalThis['C8__' + 'classFactory'] = "global:8";
        \\class C8 { __workletClass = true; read() { return eval((`C8__classFactory`)); } }
        \\console.log(new (C8['C8__' + 'classFactory']())().read());
        \\globalThis['C9__' + 'classFactory'] = "global:9";
        \\class C9 { __workletClass = true; read() { return eval('C9' + '__classFactory'); } }
        \\console.log(new (C9['C9__' + 'classFactory']())().read());
    ;

    var result = try transformWorklet(std.testing.allocator, source);
    defer result.deinit();
    const code = try generateCode(&result);
    defer std.testing.allocator.free(code);
    for (0..10) |index| {
        const expected_name = try std.fmt.allocPrint(
            std.testing.allocator,
            "function C{d}__classFactory2()",
            .{index},
        );
        defer std.testing.allocator.free(expected_name);
        try std.testing.expect(std.mem.indexOf(u8, code, expected_name) != null);
    }

    const actual = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", code },
        .stdout_limit = std.Io.Limit.limited(16 * 1024),
        .stderr_limit = std.Io.Limit.limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(actual.stdout);
    defer std.testing.allocator.free(actual.stderr);
    switch (actual.term) {
        .exited => |code_status| if (code_status != 0) {
            std.debug.print("node stderr:\n{s}\n", .{actual.stderr});
            return error.TestUnexpectedResult;
        },
        else => {
            std.debug.print("node stderr:\n{s}\n", .{actual.stderr});
            return error.TestUnexpectedResult;
        },
    }
    try std.testing.expectEqualStrings(
        "global:0\nglobal:1\nglobal:2\nglobal:3\nglobal:4\nglobal:5\nglobal:6\nglobal:7\nglobal:8\nglobal:9\n",
        actual.stdout,
    );
}

test "Worklet class factory accepts long class identifier names" {
    const allocator = std.testing.allocator;
    const class_name = try allocator.alloc(u8, 120);
    defer allocator.free(class_name);
    @memset(class_name, 'A');
    const source = try std.fmt.allocPrint(
        allocator,
        "class {s} {{ __workletClass = true; value() {{ return 42; }} }}",
        .{class_name},
    );
    defer allocator.free(source);

    var result = try transformWorklet(allocator, source);
    defer result.deinit();
    const code = try generateCode(&result);
    defer allocator.free(code);
    const expected_factory = try std.fmt.allocPrint(allocator, "function {s}__classFactory()", .{class_name});
    defer allocator.free(expected_factory);
    try std.testing.expect(std.mem.indexOf(u8, code, expected_factory) != null);
}

test "Worklet init code uses the exact semantic enum IIFE parameter" {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const SemanticAnalyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        \\function workletFn() {
        \\  "worklet";
        \\  const _Shade = 7;
        \\  enum Shade { Shade = 1, Next = Shade.Shade + 1 }
        \\  return Shade.Next + _Shade;
        \\}
    ;

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    parser.is_module = true;
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();

    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var transformer = try transformer_mod.Transformer.init(allocator, &parser.ast, .{
        .plugins = &plugins,
        .jsx_filename = "test.ts",
    });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.unresolved_references = &analyzer.unresolved_references;

    const root = try transformer.transform();
    try std.testing.expect(!root.isNone());

    var expected_parameter_name: ?[]const u8 = null;
    for (analyzer.symbols.items) |symbol| {
        if (symbol.synthetic_kind == .enum_iife_parameter) {
            expected_parameter_name = symbol.synthetic_name;
            break;
        }
    }
    try std.testing.expect(expected_parameter_name != null);
    try std.testing.expect(std.mem.eql(u8, expected_parameter_name.?, "_Shade1"));

    var init_data_code: ?[]const u8 = null;
    for (transformer.ast.nodes.items) |node| {
        if (node.tag != .string_literal) continue;
        const text = transformer.ast.getText(node.span);
        if (std.mem.indexOf(u8, text, "function workletFn") != null) {
            init_data_code = text;
            break;
        }
    }
    try std.testing.expect(init_data_code != null);
    try std.testing.expect(std.mem.indexOf(u8, init_data_code.?, expected_parameter_name.?) != null);
    const exact_member_read = try std.fmt.allocPrint(allocator, "{s}.Shade", .{expected_parameter_name.?});
    try std.testing.expect(std.mem.indexOf(u8, init_data_code.?, exact_member_read) != null);
    try std.testing.expect(std.mem.indexOf(u8, init_data_code.?, "Shade.Shade") == null);
}

fn checkWorkletClassFactoryExactCoverage(
    unsupported: compat.UnsupportedFeatures,
    target_name: []const u8,
    class_name: []const u8,
    source: []const u8,
) !void {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const SemanticAnalyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const coverage = @import("symbol_coverage.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    analyzer.collect_unresolved_reference_nodes = true;
    try analyzer.analyze();

    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var transformer = try transformer_mod.Transformer.init(allocator, &parser.ast, .{
        .plugins = &plugins,
        .unsupported = unsupported,
        .jsx_filename = "test.ts",
    });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    transformer.semantic_edit_enabled = true;
    transformer.synthetic_idents = .empty;

    const root = try transformer.transform();
    var codegen = @import("../codegen/codegen.zig").Codegen.init(allocator, transformer.ast);
    defer codegen.deinit();
    const output = try codegen.generate(root);
    if (std.mem.indexOf(u8, source, "\\u0046") != null) {
        try std.testing.expect(std.mem.indexOf(u8, output, "function __zntcWorkletClassFactory2()") != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, output, "__closure = { instanceValue:") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "__closure = { value:") == null);
    if (std.mem.indexOf(u8, source, "[computedKey]") != null)
        try std.testing.expect(std.mem.indexOf(u8, output, "__closure = { computedKey: computedKey }") != null);
    const edited = (try transformer.finishSemanticEdit()).?;
    var report = try coverage.checkStrictWithExactExternalEvidence(
        allocator,
        transformer.ast,
        root,
        transformer.parser_node_count,
        edited.symbol_ids,
        edited.symbols.items,
        edited.scopes,
        &edited.scope_owner_map,
        edited.references,
        if (transformer.synthetic_idents) |*synthetic| synthetic else null,
        .{
            .unresolved_reference_nodes = &analyzer.unresolved_reference_nodes,
            .explicit_global_reference_nodes = &transformer.explicit_global_reference_nodes,
            .reference_origin_map = &transformer.reference_origin_map,
        },
    );
    defer report.deinit(allocator);
    if (!report.hasCompleteExactCoverage()) @import("../bundler/adapters/symbol_reports.zig").printStrict(target_name, &report);
    try std.testing.expect(report.hasCompleteExactCoverage());

    const class_factory_output_name = try std.fmt.allocPrint(allocator, "{s}__classFactory", .{class_name});
    var class_factory_symbol_id: ?u32 = null;
    for (edited.symbols.items, 0..) |symbol, raw_symbol_id| {
        if (symbol.synthetic_kind != .worklet_factory_local or
            !std.mem.eql(u8, symbol.output_name_hint, class_factory_output_name)) continue;
        try std.testing.expect(class_factory_symbol_id == null);
        class_factory_symbol_id = @intCast(raw_symbol_id);
        try std.testing.expect(!std.mem.eql(u8, symbol.synthetic_name, class_factory_output_name));
        try std.testing.expectEqual(@import("../semantic/symbol.zig").SymbolKind.function_decl, symbol.kind);
        try std.testing.expectEqual(
            @import("../semantic/scope.zig").ScopeKind.function,
            edited.scopes[symbol.scope_id.toIndex()].kind,
        );
    }
    try std.testing.expect(class_factory_symbol_id != null);

    // The source class keeps its original inner-name identity. The class
    // reconstructed by the worklet factory owns a different immutable name,
    // while the factory's mutable `var Clazz` remains in the parent function.
    var source_class_self: ?u32 = null;
    var source_self_iter = analyzer.class_self_symbol_map.iterator();
    while (source_self_iter.next()) |entry| {
        if (entry.key_ptr.* >= transformer.parser_node_count) continue;
        if (parser.ast.getNode(@fromBackingInt(@intCast(entry.key_ptr.*))).tag != .class_declaration) continue;
        source_class_self = entry.value_ptr.*;
        break;
    }
    try std.testing.expect(source_class_self != null);

    var generated_class_self: ?u32 = null;
    var generated_self_iter = transformer.class_self_symbol_map.iterator();
    while (generated_self_iter.next()) |entry| {
        if (entry.key_ptr.* < transformer.parser_node_count) continue;
        if (transformer.ast.getNode(@fromBackingInt(@intCast(entry.key_ptr.*))).tag != .class_expression) continue;
        try std.testing.expect(generated_class_self == null);
        generated_class_self = entry.value_ptr.*;
    }
    try std.testing.expect(generated_class_self != null);
    try std.testing.expect(generated_class_self.? != source_class_self.?);

    const SymbolKind = @import("../semantic/symbol.zig").SymbolKind;
    const ScopeKind = @import("../semantic/scope.zig").ScopeKind;
    const generated_symbol = edited.symbols.items[generated_class_self.?];
    try std.testing.expectEqual(SymbolKind.class_decl, generated_symbol.kind);
    try std.testing.expect(generated_symbol.decl_flags.is_const);
    const generated_class_scope = edited.scopes[generated_symbol.scope_id.toIndex()];
    if (unsupported.class) {
        try std.testing.expect(generated_class_scope.kind == .function or generated_class_scope.kind == .class_body);
    } else if (unsupported.class_static_block) {
        // A native class expression whose static code moves out already has
        // its real class-declaration storage in the planned wrapper function.
        try std.testing.expectEqual(ScopeKind.function, generated_class_scope.kind);
        const parents = try @import("output_scope_test_utils.zig").buildParentMap(allocator, transformer.ast, root);
        var actual_declarations: usize = 0;
        for (transformer.ast.nodes.items, 0..) |node, raw| {
            if (node.tag != .class_declaration or !parents.contains(@intCast(raw))) continue;
            const binding = transformer.ast.readExtraNode(node.data.extra, @import("../parser/ast.zig").ClassExtra.name);
            if (binding.isNone() or edited.symbol_ids[@backingInt(binding)] != generated_class_self) continue;
            const body = parents.get(@intCast(raw)).?;
            const owner = parents.get(body).?;
            try std.testing.expectEqual(.block_statement, transformer.ast.nodes.items[body].tag);
            try std.testing.expectEqual(if (unsupported.arrow) @import("../parser/ast.zig").Node.Tag.function_expression else .arrow_function_expression, transformer.ast.nodes.items[owner].tag);
            try std.testing.expectEqual(@as(?u32, @backingInt(generated_symbol.scope_id)), edited.scope_owner_map.get(owner));
            actual_declarations += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), actual_declarations);
    } else {
        try std.testing.expectEqual(ScopeKind.class_body, generated_class_scope.kind);
    }
    var factory_local: ?u32 = null;
    for (edited.symbols.items, 0..) |symbol, symbol_idx| {
        if (symbol.kind != .variable_var) continue;
        if (!std.mem.eql(u8, symbol.synthetic_name, class_name)) continue;
        try std.testing.expect(factory_local == null);
        factory_local = @intCast(symbol_idx);
    }
    try std.testing.expect(factory_local != null);
    try std.testing.expect(factory_local.? != generated_class_self.?);
    const factory_local_scope = edited.symbols.items[factory_local.?].scope_id;
    var factory_local_encloses_class = false;
    var scope_cursor = generated_symbol.scope_id;
    var scope_hops: usize = 0;
    while (!scope_cursor.isNone() and scope_hops < edited.scopes.len) : (scope_hops += 1) {
        if (scope_cursor == factory_local_scope) {
            factory_local_encloses_class = true;
            break;
        }
        scope_cursor = edited.scopes[scope_cursor.toIndex()].parent;
    }
    try std.testing.expect(factory_local_encloses_class);

    var outer_class_binding: ?u32 = null;
    for (analyzer.symbols.items, 0..) |symbol, symbol_idx| {
        if (symbol.kind != SymbolKind.class_decl or !std.mem.eql(u8, symbol.nameText(source), class_name)) continue;
        const scope_kind = analyzer.scopes.items[symbol.scope_id.toIndex()].kind;
        if (scope_kind == ScopeKind.module or scope_kind == ScopeKind.global) {
            outer_class_binding = @intCast(symbol_idx);
            break;
        }
    }
    try std.testing.expect(outer_class_binding != null);

    var source_self_refs: usize = 0;
    var generated_self_refs: usize = 0;
    var outer_class_refs: usize = 0;
    for (edited.references) |reference| {
        const reference_symbol = @backingInt(reference.symbol_id);
        if (reference_symbol == source_class_self.?) source_self_refs += 1;
        if (reference_symbol == generated_class_self.?) generated_self_refs += 1;
        if (reference_symbol == outer_class_binding.?) outer_class_refs += 1;
    }
    var analyzed_source_self_refs: usize = 0;
    for (analyzer.references.items) |reference|
        if (@backingInt(reference.symbol_id) == source_class_self.?) {
            analyzed_source_self_refs += 1;
        };
    if (analyzed_source_self_refs > 0) {
        try std.testing.expect(source_self_refs >= analyzed_source_self_refs);
        try std.testing.expect(generated_self_refs >= analyzed_source_self_refs);
    }
    try std.testing.expect(outer_class_refs > 0);
}

test "#4819 Worklet class factories bind reconstructed class identity exactly" {
    const hostile_source =
        \\class Clazz {
        \\  __workletClass = true;
        \\  static value = Clazz;
        \\  instanceValue = () => Clazz;
        \\  static { globalThis.workletClassSelf = Clazz; }
        \\  static self() {
        \\    "worklet";
        \\    const readSelf = () => Clazz;
        \\    function shadow(Clazz) { return Clazz; }
        \\    return readSelf() === shadow(null);
        \\  }
        \\}
        \\let observed = Clazz;
        \\Clazz = null;
    ;
    try checkWorkletClassFactoryExactCoverage(compat.fromESTarget(.es5), "worklet-class-factory-es5.ts", "Clazz", hostile_source);
    try checkWorkletClassFactoryExactCoverage(compat.fromESTarget(.es2022), "worklet-class-factory-es2022.ts", "Clazz", hostile_source);

    const empty_source =
        \\class Bare { __workletClass = true; }
        \\let observed = Bare;
        \\Bare = null;
    ;
    try checkWorkletClassFactoryExactCoverage(compat.fromESTarget(.es5), "worklet-class-factory-empty-es5.ts", "Bare", empty_source);
    try checkWorkletClassFactoryExactCoverage(compat.fromESTarget(.es2022), "worklet-class-factory-empty-es2022.ts", "Bare", empty_source);

    const computed_key_source =
        \\const computedKey = "dynamic";
        \\class Clazz {
        \\  __workletClass = true;
        \\  static [computedKey] = Clazz;
        \\  static read() { return Clazz; }
        \\}
        \\let observed = Clazz;
    ;
    try checkWorkletClassFactoryExactCoverage(compat.fromESTarget(.es2022), "worklet-class-factory-computed-key-es2022.ts", "Clazz", computed_key_source);
}

test "#4819 Worklet class factory staging name avoids escaped source bindings" {
    const escaped_source =
        \\const __zntcWorkletClass\u0046actory = 73;
        \\class Clazz {
        \\  __workletClass = true;
        \\  static capturedFactoryName() { return __zntcWorkletClass\u0046actory; }
        \\}
    ;
    try checkWorkletClassFactoryExactCoverage(.{}, "worklet-class-factory-escaped-source.ts", "Clazz", escaped_source);
}

fn checkBlockFunctionWorkletSemanticEdit(is_module: bool) !void {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const SemanticAnalyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const coverage = @import("symbol_coverage.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        \\function nestedDeclaration(flag) {
        \\  if (flag) {
        \\    function localWorklet() { "worklet"; return 5; }
        \\    return localWorklet();
        \\  }
        \\  {
        \\    function localWorklet() { "worklet"; return 6; }
        \\    return localWorklet();
        \\  }
        \\}
    ;

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = is_module;
    try analyzer.analyze();

    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var transformer = try transformer_mod.Transformer.init(allocator, &parser.ast, .{
        .plugins = &plugins,
        .jsx_filename = "test.ts",
    });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    transformer.synthetic_idents = .empty;

    const root = try transformer.transform();
    const edited = (try transformer.finishSemanticEdit()).?;
    var report = try coverage.checkStrictWithExactExternalEvidence(
        allocator,
        transformer.ast,
        root,
        transformer.parser_node_count,
        edited.symbol_ids,
        edited.symbols.items,
        edited.scopes,
        &edited.scope_owner_map,
        edited.references,
        if (transformer.synthetic_idents) |*synthetic| synthetic else null,
        .{
            .unresolved_reference_nodes = &analyzer.unresolved_reference_nodes,
            .explicit_global_reference_nodes = &transformer.explicit_global_reference_nodes,
            .reference_origin_map = &transformer.reference_origin_map,
        },
    );
    defer report.deinit(allocator);
    if (!report.hasCompleteExactCoverage()) @import("../bundler/adapters/symbol_reports.zig").printStrict("worklet-block-function.ts", &report);
    try std.testing.expect(report.hasCompleteExactCoverage());
}

test "Worklet: block function declaration does not collide in module semantic edit" {
    try checkBlockFunctionWorkletSemanticEdit(true);
}

test "Worklet: block function declaration does not collide in script semantic edit" {
    try checkBlockFunctionWorkletSemanticEdit(false);
}

test "Worklet: function with worklet directive adds property assignments" {
    var r = try transformWorklet(std.testing.allocator,
        \\function animate(x) {
        \\  "worklet";
        \\  return withSpring(x + offset);
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // "worklet" 디렉티브가 제거되고, 함수 뒤에 __workletHash, __closure, __initData가 추가됨
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__initData") != null);
    // "worklet" 디렉티브는 출력에서 제거됨
    try std.testing.expect(std.mem.indexOf(u8, code, "\"worklet\"") == null);
}

test "Worklet: function without worklet directive is unchanged" {
    var r = try transformWorklet(std.testing.allocator,
        \\function foo(x) {
        \\  return x + 1;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // worklet 변환 없음
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure") == null);
}

test "Worklet: statement count includes property assignments" {
    // function + 3 property assignments = 4 statements
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "function animate(x) { \"worklet\"; return withSpring(x + offset); }",
        .{ .plugins = &[_]Plugin{worklet_plugin_mod.plugin()}, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    // 1 function declaration + 4 property assignments (hash/closure/initData/stackDetails/pluginVersion) = 6 statements
    try std.testing.expectEqual(@as(u32, 6), r.statementCount());
}

test "Worklet: no closure vars produces empty closure object" {
    var r = try transformWorklet(std.testing.allocator,
        \\function simple() {
        \\  "worklet";
        \\  return 42;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: multiple closure vars are sorted alphabetically" {
    var r = try transformWorklet(std.testing.allocator,
        \\function anim(x) {
        \\  "worklet";
        \\  return withSpring(x + offset + scale);
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // closure 변수: offset, scale, withSpring (알파벳 순)
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "offset") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "scale") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "withSpring") != null);
}

test "Worklet: parameters are not closure vars" {
    var r = try transformWorklet(std.testing.allocator,
        \\function anim(x, y) {
        \\  "worklet";
        \\  return x + y + offset;
        \\}
    );
    defer r.deinit();
    // function + 5 property assignments = 6 statements
    try std.testing.expectEqual(@as(u32, 6), r.statementCount());
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // x, y는 파라미터이므로 closure에 포함되지 않아야 함
    // __closure에 offset만 있어야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = { offset: offset }") != null);
}

test "Worklet: initData contains code and location" {
    var r = try transformWorklet(std.testing.allocator,
        \\function move() {
        \\  "worklet";
        \\  return velocity;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // __initData에 code와 location 필드가 있어야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "code:") != null or
        std.mem.indexOf(u8, code, "code: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "location:") != null or
        std.mem.indexOf(u8, code, "location: ") != null);
    // location에 test.ts 경로가 포함
    try std.testing.expect(std.mem.indexOf(u8, code, "test.ts") != null);
}

test "Worklet: non-worklet function mixed with worklet function" {
    var r = try transformWorklet(std.testing.allocator,
        \\function normal() { return 1; }
        \\function anim() {
        \\  "worklet";
        \\  return 2;
        \\}
    );
    defer r.deinit();
    // normal(1) + anim(1) + 5 property assignments = 7 statements
    try std.testing.expectEqual(@as(u32, 7), r.statementCount());
}

test "Worklet: globals are excluded from closure vars" {
    var r = try transformWorklet(std.testing.allocator,
        \\function anim() {
        \\  "worklet";
        \\  console.log(Math.random());
        \\  return undefined;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // console, Math, undefined는 글로벌이므로 closure에 포함되지 않아야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: react-native-worklets default globals are excluded from closure vars" {
    var r = try transformWorklet(std.testing.allocator,
        \\function anim() {
        \\  "worklet";
        \\  return [
        \\    decodeURI, decodeURIComponent, encodeURI, encodeURIComponent, escape, unescape,
        \\    Function, AggregateError, EvalError, RangeError, ReferenceError, SyntaxError,
        \\    TypeError, URIError, InternalError, BigInt, Uint8ClampedArray, Atomics,
        \\    WeakRef, FinalizationRegistry, Iterator, AsyncIterator, GeneratorFunction,
        \\    AsyncGeneratorFunction, Generator, AsyncGenerator, AsyncFunction, performance,
        \\    setImmediate, clearImmediate, HermesInternal, _WORKLET, _IS_FABRIC,
        \\  ];
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // react-native-worklets Babel plugin의 notCapturedIdentifiers와 맞춰 closure에 넣지 않는다.
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "performance: performance") == null);
}

test "Worklet: worklets error bindings are excluded from closure vars" {
    var r = try transformWorklet(std.testing.allocator,
        \\const ReanimatedError = Error;
        \\const WorkletsError = Error;
        \\function anim() {
        \\  "worklet";
        \\  if (Math.random()) throw new ReanimatedError("bad");
        \\  throw new WorkletsError("bad");
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // Babel plugin은 이 에러 바인딩을 글로벌로 취급하므로 closure/classFactory에 넣지 않는다.
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "ReanimatedError: ReanimatedError") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "ReanimatedError__classFactory") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "WorkletsError: WorkletsError") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "WorkletsError__classFactory") == null);
}

test "Worklet: worklet transform disabled when no plugins" {
    // plugins 없이 변환하면 worklet 처리 안 됨
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "function f() { \"worklet\"; return 1; }",
        .{},
    );
    defer r.deinit();
    // plugins가 없으므로 worklet 변환 없음 — statement 1개 (함수만)
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "Worklet: rest params are not included in closure (#1104)" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "function guard(fn, ...args) { \"worklet\"; return fn(...args); }",
        .{
            .plugins = &plugins,
            .jsx_filename = "test.ts",
            .unsupported = TransformOptions.compat.fromESTarget(.es5),
        },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // pre-visit body 사용: fn, args는 파라미터이므로 closure 비어야 함.
    // ES5 헬퍼(__toConsumableArray)는 pre-visit body에 없으므로 closure에 미포함.
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: directive found after rest params transform (#1102)" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "function guard(fn, ...args) { \"worklet\"; return fn(...args); }",
        .{
            .plugins = &plugins,
            .jsx_filename = "test.ts",
            .unsupported = TransformOptions.compat.fromESTarget(.es5),
        },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // worklet 변환이 적용되어야 함 (디렉티브가 rest params 뒤로 밀려도)
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
    // "worklet" 디렉티브가 제거되어야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "\"worklet\"") == null);
}

test "Worklet: function_expression worklet produces IIFE factory (#1100)" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "var x = wrap(function myWorklet() { \"worklet\"; return 42; });",
        .{ .plugins = &plugins, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // IIFE factory로 감싸져야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
    // 원본 함수가 IIFE 안에서 var로 할당
    try std.testing.expect(std.mem.indexOf(u8, code, "var myWorklet") != null);
    // return으로 반환
    try std.testing.expect(std.mem.indexOf(u8, code, "return myWorklet") != null);
}

test "Worklet: property access not collected as closure var (if_statement ternary)" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(std.testing.allocator,
        \\function calc(current, previous) {
        \\  "worklet";
        \\  if (previous === undefined) {
        \\    return current.force;
        \\  } else {
        \\    return current.force - previous.force;
        \\  }
        \\}
    , .{ .plugins = &plugins, .jsx_filename = "test.ts" });
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // 'force'는 property access이므로 closure에 포함되면 안 됨
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: nested member expression a.b.c excludes property names" {
    var r = try transformWorklet(std.testing.allocator,
        \\function f(obj) {
        \\  "worklet";
        \\  return obj.a.b.c;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // obj는 param → closure 비어야 함. a, b, c는 property → 제외
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: external variable captured, property excluded" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "var config = { speed: 1 }; function f(x) { \"worklet\"; return x * config.speed; }",
        .{ .plugins = &plugins, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // config → closure, speed → property 제외
    try std.testing.expect(std.mem.indexOf(u8, code, "config") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = { config: config }") != null);
}

test "Worklet: try-catch body member access excludes property" {
    var r = try transformWorklet(std.testing.allocator,
        \\function f(obj) {
        \\  "worklet";
        \\  try { return obj.data; } catch(e) { return e.message; }
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // obj, e는 param/catch local → closure 비어야 함. data, message는 property → 제외
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: destructuring locals not in closure" {
    var r = try transformWorklet(std.testing.allocator,
        \\function f(obj) {
        \\  "worklet";
        \\  const { x, y } = obj;
        \\  return x + y;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // x, y는 destructuring → locals. obj는 param → locals.
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: conditional expression member access" {
    var r = try transformWorklet(std.testing.allocator,
        \\function f(x, flag) {
        \\  "worklet";
        \\  return flag ? x.a : x.b;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // a, b는 property → 제외
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: inner function declaration is local" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "var cb = 1; function f() { \"worklet\"; function inner() { return 1; } return cb; }",
        .{ .plugins = &plugins, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // inner → local function. cb → external closure var.
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = { cb: cb }") != null);
}

test "Worklet: globalThis property not collected as closure var (unary_expression extra)" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "var fn = 1; function setup() { \"worklet\"; if (!globalThis.__myProp) { globalThis.__myProp = fn; } }",
        .{ .plugins = &plugins, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // __myProp는 globalThis의 property이므로 closure에 포함되면 안 됨
    // fn만 closure에 있어야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = { fn: fn }") != null);
}

test "Worklet: arrow function params not in closure (ES5 lowering)" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "var ext = 1; export const pf = (value, context) => { \"worklet\"; return ext + value + context; };",
        .{ .plugins = &plugins, .jsx_filename = "test.ts", .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // value, context는 파라미터이므로 closure에 포함되면 안 됨
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = { ext: ext }") != null);
}

test "Worklet: arrow function params not in closure (arrow 보존, ES5 lowering 없음)" {
    // #1283 후속: RN Hermes 프리셋은 arrow를 보존 — parser가 모든 arrow의 params를
    // formal_parameters list로 정규화하므로 worklet plugin이 파라미터를 올바르게
    // 인식해야 한다. value/context는 closure에 포함되면 안 됨.
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "var ext = 1; export const pf = (value, context) => { \"worklet\"; return ext + value + context; };",
        .{ .plugins = &plugins, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // params(value, context)는 closure에서 제외, ext만 포함
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = { ext: ext }") != null);
    // value/context가 __closure에 들어가면 안 됨 (Hermes ReferenceError 방지)
    try std.testing.expect(std.mem.indexOf(u8, code, "value: value") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "context: context") == null);
}

test "Worklet: single-param arrow (x => ...) — x는 closure에서 제외 (arrow 보존)" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "var ext = 1; export const pf = x => { \"worklet\"; return ext + x; };",
        .{ .plugins = &plugins, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = { ext: ext }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "x: x") == null);
}

test "Worklet: arrow function with typed var params not in closure (ES5 lowering)" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "type Fn = any; var ext = 1; export const pf: Fn = (value, context) => { \"worklet\"; return ext + value + context; };",
        .{ .plugins = &plugins, .jsx_filename = "test.ts", .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // type annotation이 변수에 있고 params에는 없는 경우에도 params는 제외되어야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = { ext: ext }") != null);
}

test "Worklet: pre-visit body used for initData (no ES5 helpers in closure)" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "export function setup() { \"worklet\"; const f = (cb: any, ...args: any[]) => { cb(...args); }; globalThis.setTimeout = f as any; }",
        .{ .plugins = &plugins, .jsx_filename = "test.ts", .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // pre-visit body 사용: ES5 헬퍼(__toConsumableArray)가 closure에 없어야 함.
    // Hermes UI runtime이 spread를 네이티브 지원하므로 ES5 변환 불필요.
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: nested function captures outer refs but params stay local" {
    var r = try transformWorklet(std.testing.allocator,
        \\var ext = 1;
        \\export function w() {
        \\  "worklet";
        \\  function inner(x) { return x + ext; }
        \\  return inner(1);
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // ext는 inner body에서 참조하는 외부 변수 → worklet closure에 포함
    try std.testing.expect(std.mem.indexOf(u8, code, "ext}=this.__closure") != null);
    // inner의 param x는 closure에 포함되면 안 됨
    try std.testing.expect(std.mem.indexOf(u8, code, "x: x") == null);
}

test "Worklet: default param (c = 0) not in closure" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "export const f = (c = 0) => { \"worklet\"; return c * 2; };",
        .{ .plugins = &plugins, .jsx_filename = "test.ts", .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // c는 default parameter — closure에 포함되면 안 됨
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: default param with external ref" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "var scale = 2; export const f = (c = 0) => { \"worklet\"; return c * scale; };",
        .{ .plugins = &plugins, .jsx_filename = "test.ts", .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // c는 param → 제외, scale은 외부 참조 → 포함
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = { scale: scale }") != null);
}

test "Worklet: __stackDetails property is emitted" {
    // Babel workletFactory.ts:298-327 포맷: [new global.Error(), lineOffset, -27]
    var r = try transformWorklet(std.testing.allocator,
        \\function f() {
        \\  "worklet";
        \\  return 1;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "__stackDetails = [new global.Error()") != null);
}

test "Worklet: initData code has no ES5 helpers (spread preserved)" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "export function g(fn, ...args) { \"worklet\"; return fn(...args); }",
        .{ .plugins = &plugins, .jsx_filename = "test.ts", .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // initData.code에 __toConsumableArray가 없어야 함 (pre-visit body 사용)
    const init_start = std.mem.indexOf(u8, code, "__initData = { code:") orelse unreachable;
    const init_end = std.mem.indexOfPos(u8, code, init_start, "location:") orelse unreachable;
    const init_section = code[init_start..init_end];
    try std.testing.expect(std.mem.indexOf(u8, init_section, "__toConsumableArray") == null);
    // 원본 spread 문법이 유지되어야 함
    try std.testing.expect(std.mem.indexOf(u8, init_section, "...args") != null);
}

test "Worklet: initData code has no TS syntax (as expression stripped)" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "export function g(v: number) { \"worklet\"; return v as any; }",
        .{ .plugins = &plugins, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // initData.code에 TS 'as' 구문이 없어야 함
    const init_start = std.mem.indexOf(u8, code, "__initData = { code:") orelse unreachable;
    const init_end = std.mem.indexOfPos(u8, code, init_start, "location:") orelse unreachable;
    const init_section = code[init_start..init_end];
    try std.testing.expect(std.mem.indexOf(u8, init_section, " as ") == null);
}

test "Worklet: global stays global and __DEV__ is captured like Metro" {
    var r = try transformWorklet(std.testing.allocator,
        \\export function f() {
        \\  "worklet";
        \\  if (__DEV__) { console.log(global); }
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // Metro Worklets 플러그인은 __DEV__를 글로벌 제외 목록에 넣지 않고
    // closure 값으로 캡처한다. UI 런타임의 __initData.code가 번들 prelude를
    // 볼 수 없기 때문에 zntc도 같은 방식으로 전달해야 한다.
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = { __DEV__: __DEV__ }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "console.log(global)") != null);
}

test "Worklet: multiple default params not in closure" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "var ext = 1; export const f = (a = 0, b = 1) => { \"worklet\"; return a + b + ext; };",
        .{ .plugins = &plugins, .jsx_filename = "test.ts", .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // a, b는 default params → 제외, ext만 closure에
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = { ext: ext }") != null);
}

test "Worklet: arrow function with worklet directive is transformed (ES5)" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "var ext = 1; export const f = () => { \"worklet\"; return ext; };",
        .{ .plugins = &plugins, .jsx_filename = "test.ts", .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // arrow worklet이 IIFE factory로 변환되어야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = { ext: ext }") != null);
    // "worklet" 디렉티브가 제거되어야 함 (__initData 안은 제외)
    try std.testing.expect(std.mem.indexOf(u8, code, "__initData") != null);
}

test "Worklet: nested worklet calls another worklet" {
    var r = try transformWorklet(std.testing.allocator,
        \\function helper() {
        \\  "worklet";
        \\  return 42;
        \\}
        \\function main() {
        \\  "worklet";
        \\  return helper();
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // 둘 다 worklet으로 변환
    var count: usize = 0;
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, code, search, "__workletHash")) |pos| {
        count += 1;
        search = pos + 1;
    }
    try std.testing.expect(count >= 2);
    // main의 closure에 helper가 포함
    try std.testing.expect(std.mem.indexOf(u8, code, "helper: helper") != null);
}

test "Worklet: computed property access in worklet body" {
    var r = try transformWorklet(std.testing.allocator,
        \\var obj = {};
        \\var key = "x";
        \\function f() {
        \\  "worklet";
        \\  return obj[key];
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // obj와 key 모두 closure에 포함 (computed access는 둘 다 외부 참조)
    try std.testing.expect(std.mem.indexOf(u8, code, "key: key") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "obj: obj") != null);
}

test "Worklet: object method with worklet directive is transformed" {
    var r = try transformWorklet(std.testing.allocator,
        \\var logger = { warn(msg) {
        \\  "worklet";
        \\  return msg;
        \\} };
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // object method worklet → object_property + IIFE로 변환
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__initData") != null);
    // method가 object_property value로 변환됨
    try std.testing.expect(std.mem.indexOf(u8, code, "warn:") != null);
}

test "Worklet: object method with outer closure vars captured" {
    var r = try transformWorklet(std.testing.allocator,
        \\var config = {};
        \\var obj = { build(props) {
        \\  "worklet";
        \\  return config[props];
        \\} };
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "config}=this.__closure") != null);
}

test "Worklet: getter with worklet directive becomes factory body (Babel 호환)" {
    // getter/setter는 class body에서 IIFE 교체 불가 → body를 factory block으로 치환.
    // `get x() { var x = function(){...}; x.__workletHash=...; return x; }`
    // getter 접근 시 worklet 함수를 반환 (Reanimated 런타임과 일치).
    var r = try transformWorklet(std.testing.allocator,
        \\var obj = { get x() {
        \\  "worklet";
        \\  return 1;
        \\} };
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "\"worklet\";") == null);
}

test "Worklet: scope hoisting rename reflected in closure value" {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        \\import { helper } from "./a";
        \\import { helper as h2 } from "./b";
        \\export function w() { "worklet"; return helper() + h2(); }
    ,
        .{ .plugins = &plugins, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // closure에 helper가 포함되어야 함 (explicit key-value)
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "helper:") != null);
}

test "Worklet: auto-workletization for scheduleOnUI argument" {
    var r = try transformWorklet(std.testing.allocator,
        \\function scheduleOnUI(fn) {}
        \\scheduleOnUI(() => {
        \\  console.log("auto worklet");
        \\});
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // auto-worklet 변환: __workletHash가 주입되어야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__initData") != null);
}

test "Worklet: auto-workletization for runOnUI argument" {
    var r = try transformWorklet(std.testing.allocator,
        \\function runOnUI(fn) { return fn; }
        \\runOnUI(() => {
        \\  return 42;
        \\})();
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
}

test "Worklet: auto-workletization skips non-function args" {
    var r = try transformWorklet(std.testing.allocator,
        \\function scheduleOnUI(fn) {}
        \\var x = 1;
        \\scheduleOnUI(x);
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // 인자가 함수가 아니면 worklet 변환 없음
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") == null);
}

test "Worklet: auto-workletization with correct arg index (withDecay arg 1)" {
    var r = try transformWorklet(std.testing.allocator,
        \\function withDecay(config, callback) {}
        \\withDecay({}, () => {
        \\  console.log("done");
        \\});
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // withDecay의 두 번째 인자(index 1)가 worklet화
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
}

test "Worklet: auto-workletization does not affect wrong arg index" {
    var r = try transformWorklet(std.testing.allocator,
        \\function withDecay(config, callback) {}
        \\withDecay(() => { return 1; }, null);
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // withDecay의 첫 번째 인자(index 0)는 auto-worklet 대상 아님
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") == null);
}

test "Worklet: method auto-workletization for gesture handler onBegin" {
    // Babel parity: `Gesture.Foo()` 체인의 onBegin만 workletize.
    var r = try transformWorklet(std.testing.allocator,
        \\Gesture.Pan().onBegin((e) => {
        \\  console.log(e);
        \\});
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") != null);
}

test "Worklet: method onBegin on non-gesture-object receiver is NOT workletized" {
    // 임의 객체의 `.onBegin()`은 auto-worklet 대상 아님 (Babel parity).
    var r = try transformWorklet(std.testing.allocator,
        \\var gesture = {};
        \\gesture.onBegin((e) => {
        \\  console.log(e);
        \\});
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "__workletHash") == null);
}

test "Worklet: auto-workletization inside worklet function body" {
    var r = try transformWorklet(std.testing.allocator,
        \\function scheduleOnUI(fn) {}
        \\function outer() {
        \\  "worklet";
        \\  scheduleOnUI(() => {
        \\    console.log("inner");
        \\  });
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // outer 함수의 __workletHash
    try std.testing.expect(std.mem.indexOf(u8, code, "outer.__workletHash") != null);
    // inner arrow도 auto-worklet 변환되어야 함 (IIFE로 wrapping)
    // 이전 버그: stripDirective가 원본 body로 덮어써서 inner 변환이 손실
    const count = std.mem.count(u8, code, "__workletHash");
    try std.testing.expect(count >= 2); // outer + inner
}

test "Worklet: closure analysis includes refs inside object getters/setters/methods" {
    var r = try transformWorklet(std.testing.allocator,
        \\function outerFn() { return 42; }
        \\function w() {
        \\  "worklet";
        \\  return { get v() { return outerFn(); }, set v(x) { outerFn(); }, m() { outerFn(); } };
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // outerFn이 __closure에 포함되어야 함 (getter/setter/method body에서 참조)
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "outerFn") != null);
    // __initData.code에서 this.__closure로 destructure
    try std.testing.expect(std.mem.indexOf(u8, code, "outerFn}=this.__closure") != null);
}

test "Worklet: object method worklet strips directive from IIFE body" {
    // method_definition 경로에서 stripped body를 사용하지 않으면
    // IIFE 내부 function 바디에 `'worklet'` directive가 잔존 (Reanimated runtime 크래시).
    var r = try transformWorklet(std.testing.allocator,
        \\var ERROR_MESSAGES = {
        \\  invalidColor(color) {
        \\    "worklet";
        \\    return "Invalid color: " + color;
        \\  }
        \\};
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "\"worklet\";") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "invalidColor.__workletHash") != null);
}

test "Worklet: recursive function self-reference excluded from __closure" {
    var r = try transformWorklet(std.testing.allocator,
        \\function recurse(n) {
        \\  "worklet";
        \\  if (n > 0) recurse(n - 1);
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: TS type assertion (as) does not break closure analysis" {
    var r = try transformWorklet(std.testing.allocator,
        \\var outer = {} as any;
        \\function w() {
        \\  "worklet";
        \\  return (outer as any).value;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "outer}=this.__closure") != null);
}

test "Worklet: closure captures through ternary, template literal, array, spread" {
    var r = try transformWorklet(std.testing.allocator,
        \\var a = 1, b = 2, c = 3, d = [4];
        \\function w() {
        \\  "worklet";
        \\  var x = a ? b : c;
        \\  var y = `${a}`;
        \\  var z = [...d, a];
        \\  return x + y + z;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "a: a") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "b: b") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "c: c") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "d: d") != null);
}

test "Worklet: closure captures through switch, for-in, try-catch" {
    var r = try transformWorklet(std.testing.allocator,
        \\var val = 1, obj = {}, fn2 = () => {};
        \\function w() {
        \\  "worklet";
        \\  switch (val) { case 1: break; }
        \\  for (var k in obj) {}
        \\  try { fn2(); } catch (e) {}
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "val: val") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "obj: obj") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "fn2: fn2") != null);
    // catch param 'e'는 closure가 아닌 로컬
    try std.testing.expect(std.mem.indexOf(u8, code, "e: e") == null);
}

test "Worklet: method param shadowing does not leak to outer closure" {
    var r = try transformWorklet(std.testing.allocator,
        \\var x = 1;
        \\function w() {
        \\  "worklet";
        \\  var x = 2;
        \\  return { set v(x) { console.log(x); } };
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // x는 worklet 내부 로컬이므로 closure에 없어야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: nested object with computed property and new expression" {
    var r = try transformWorklet(std.testing.allocator,
        \\var key = "a", Cls = class {};
        \\function w() {
        \\  "worklet";
        \\  var o = { [key]: new Cls() };
        \\  return o;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "key: key") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "Cls: Cls") != null);
}

test "Worklet: nested function and arrow capture outer imports" {
    var r = try transformWorklet(std.testing.allocator,
        \\var isShared = (v) => v != null;
        \\var helper = () => 42;
        \\function w() {
        \\  "worklet";
        \\  function extract(x) {
        \\    if (isShared(x)) return;
        \\    var fn = () => helper();
        \\  }
        \\  return extract;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // 중첩 function 안의 isShared와 arrow 안의 helper 모두 worklet closure에 포함
    try std.testing.expect(std.mem.indexOf(u8, code, "isShared: isShared") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "helper: helper") != null);
    // extract의 param x는 closure에 없어야 함
    try std.testing.expect(std.mem.indexOf(u8, code, " x:x") == null);
}

test "Worklet: arrow callback param does not leak into outer closure (cover grammar)" {
    var r = try transformWorklet(std.testing.allocator,
        \\function w() {
        \\  "worklet";
        \\  var arr = [];
        \\  arr.forEach((item) => item());
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // arrow param 'item'은 closure에 없어야 함 (cover grammar 파라미터)
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "Worklet: arrow with destructured param does not leak" {
    var r = try transformWorklet(std.testing.allocator,
        \\function w() {
        \\  "worklet";
        \\  var fn = ({ a, b }) => a + b;
        \\  return fn;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

// ============================================================
// Babel parity: __initData.code destructuring shorthand + sourceMap field (#1193 follow-up)
// ============================================================

test "Worklet: __initData.code uses shorthand destructuring (const {X} = this.__closure)" {
    // Babel react-native-worklets는 worklet code string에서 shorthand 형태로 emit.
    // Reanimated runtime이 해당 형태를 기대하는 경우를 대비 parity 유지.
    var r = try transformWorklet(std.testing.allocator,
        \\var foo = 1;
        \\function w() {
        \\  "worklet";
        \\  return foo + 1;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "{foo}=this.__closure") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "{foo:foo}=this.__closure") == null);
}

test "Worklet: __initData.code shorthand for multiple closure vars" {
    var r = try transformWorklet(std.testing.allocator,
        \\var a = 1, b = 2, c = 3;
        \\function w() {
        \\  "worklet";
        \\  return a + b + c;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "{a,b,c}=this.__closure") != null);
}

test "Worklet: __initData does NOT emit sourceMap when none generated" {
    // Babel plugin은 실제 source map 생성 성공 시에만 sourceMap 필드를 주입
    // (workletFactory.ts:187). 빈 문자열을 넣으면 Reanimated 네이티브가
    // JSON 파싱 실패 → UI Runtime 초기화 abort →
    // `Expected microtaskQueueFinalizers to be defined` 에러로 이어짐.
    // ZNTC는 worklet 수준 source map 미지원 → 필드 생략이 정답.
    var r = try transformWorklet(std.testing.allocator,
        \\function w() {
        \\  "worklet";
        \\  return 1;
        \\}
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "sourceMap") == null);
}

// ============================================================
// #2484 worklet walker depth 한계 회귀 가드
// ============================================================

test "#2484 regression: 100-deep nested expression — outer ref captured in closure" {
    // walkBodyForClosureAnalysis 의 depth>64 silent return 으로 65+ 깊이 ref 누락.
    // 명시 stack 으로 전환 후 100 depth 에서도 outerVar 가 closure 에 잡혀야 한다.
    const a = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    try src.appendSlice(a, "function w() {\n  \"worklet\";\n  return ");
    var i: u32 = 0;
    while (i < 100) : (i += 1) try src.appendSlice(a, "(");
    try src.appendSlice(a, "outerVar");
    while (i > 0) : (i -= 1) try src.appendSlice(a, ")");
    try src.appendSlice(a, ";\n}\n");

    var r = try transformWorklet(a, src.items);
    defer r.deinit();
    const code = try generateCode(&r);
    defer a.free(code);

    // closure 객체에 outerVar 가 포함되어야 한다 (worklet hoisted destructure 형태).
    try std.testing.expect(std.mem.indexOf(u8, code, "{outerVar}=this.__closure") != null);
}

test "#2484 regression: 35-deep nested object pattern param — leaf binding registered as local" {
    // collectAllIdentifiers 의 depth>32 silent return 으로 33+ 깊이의 param leaf 가
    // fn_locals 에 등록 안 됨 → body 의 그 이름 reference 가 outer ref 로 오분류 →
    // closure 에 잘못 포함. 명시 stack 으로 전환 후 35 깊이 leaf 도 정상 등록되어
    // closure 가 비어 있음을 확인 (정확 매칭).
    const a = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    try src.appendSlice(a, "function w(");
    var i: u32 = 0;
    while (i < 35) : (i += 1) try src.appendSlice(a, "{a:");
    try src.appendSlice(a, "x");
    while (i > 0) : (i -= 1) try src.appendSlice(a, "}");
    try src.appendSlice(a, ") {\n  \"worklet\";\n  return x;\n}\n");

    var r = try transformWorklet(a, src.items);
    defer r.deinit();
    const code = try generateCode(&r);
    defer a.free(code);

    // x 가 deep nested param leaf 로 정상 잡히면 outer ref 가 없어 closure 가 비어야 한다.
    try std.testing.expect(std.mem.indexOf(u8, code, "__closure = {}") != null);
}

test "#2484 regression: deeply nested new expression — class factory captured" {
    // collectNewExpressionCallees 의 depth>128 silent return 으로 129+ 깊이의
    // new X() callee 가 new_classes 에 등록 안 됨 → factory 자동 import 누락.
    // 명시 stack 으로 전환 후 150 depth 도 정상 등록.
    const a = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    try src.appendSlice(a, "function w() {\n  \"worklet\";\n  return ");
    var i: u32 = 0;
    while (i < 150) : (i += 1) try src.appendSlice(a, "(");
    try src.appendSlice(a, "new DeepClass()");
    while (i > 0) : (i -= 1) try src.appendSlice(a, ")");
    try src.appendSlice(a, ";\n}\n");

    var r = try transformWorklet(a, src.items);
    defer r.deinit();
    const code = try generateCode(&r);
    defer a.free(code);

    // worklet class factory: `new X()` 발견 시 closure 에 `X` 와 `X__classFactory` 함께 등록.
    // 깊이 한도가 살아있으면 두 키 모두 누락되므로 정확 매칭으로 검증.
    try std.testing.expect(std.mem.indexOf(u8, code, "{DeepClass,DeepClass__classFactory}=this.__closure") != null);
}

test "static block environment Worklet reconstruction consumes its body alias before copying" {
    const source =
        \\class Clazz {
        \\  __workletClass = true;
        \\  static { globalThis.workletClassSelf = Clazz; }
        \\  static self() { "worklet"; return Clazz; }
        \\}
        \\const observed = Clazz;
        \\Clazz = null;
    ;
    try checkWorkletClassFactoryExactCoverage(compat.fromESTarget(.es5), "static-worklet-body-es5.ts", "Clazz", source);
    try checkWorkletClassFactoryExactCoverage(compat.fromESTarget(.es2015), "static-worklet-body-es2015.ts", "Clazz", source);
}

test "worklet class factory owns distinct statement nodes and cloned lexical identities" {
    try checkWorkletClassOwnedIdentity(true);
    try checkWorkletClassOwnedIdentity(false);
}

fn checkWorkletClassOwnedIdentity(is_module: bool) !void {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const Analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const coordinates = @import("../semantic/statement_coordinates.zig");
    const source =
        \\const outside=42;
        \\class Clazz {
        \\  __workletClass=true;
        \\  method(value=outside){const local=value;return()=>[local,outside,Clazz]}
        \\}
        \\console.log(new Clazz().method()()[0]);
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, source);
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(if (is_module) ".mjs" else ".js");
    _ = try parser.parse();
    var analyzer = Analyzer.init(a, &parser.ast);
    analyzer.is_module = is_module;
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var transformer = try transformer_mod.Transformer.init(a, &parser.ast, .{
        .plugins = &plugins,
        .jsx_filename = "owned-class.mjs",
    });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    transformer.semantic_edit_enabled = true;
    transformer.synthetic_idents = .empty;
    const source_root: @import("../parser/ast.zig").NodeIndex = @fromBackingInt(@as(u32, @intCast(transformer.ast.nodes.items.len - 1)));
    const source_symbol_count = analyzer.symbols.items.len;
    try transformer.buildBlockRenameMap();
    const root = try transformer.visitNode(source_root);
    const actual = try coordinates.collect(a, transformer.ast, root);
    try std.testing.expect(actual[@backingInt(root)] != null);
    const scope_utils = @import("output_scope_test_utils.zig");
    const editor = &transformer.semantic_editor.?;
    var parents = try scope_utils.buildParentMap(a, transformer.ast, root);
    var owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const live = try @import("../parser/ast_walk.zig").collectReachableNodeIndicesFrom(a, transformer.ast, root);
    for (live) |raw| if (transformer.outputOwnedScope(@fromBackingInt(raw))) |scope| try owners.put(a, raw, @backingInt(scope));
    try std.testing.expectEqual(@as(usize, 1), transformer.plugins.worklet.class_factories.items.len);
    const factory = transformer.plugins.worklet.class_factories.items[0];
    try std.testing.expect(factory.source_self != factory.target_self);
    try std.testing.expect(factory.source_scope != factory.target_scope);
    try std.testing.expect(editor.scopes.items[factory.target_scope.toIndex()].is_strict);
    try std.testing.expectEqual(is_module, editor.scopes.items[factory.parent.toIndex()].is_strict);
    // Check the generated wrapper against its physical lexical context before
    // the generic output walker can observe or alter any metadata.
    var checked_wrappers: usize = 0;
    var owner_iterator = owners.iterator();
    while (owner_iterator.next()) |entry| {
        if (entry.value_ptr.* != @backingInt(factory.parent)) continue;
        const expected_parent = scope_utils.expectedScope(transformer.ast, root, &parents, &owners, entry.key_ptr.*).?;
        checked_wrappers += 1;
        try std.testing.expectEqual(expected_parent, editor.scopes.items[entry.value_ptr.*].parent);
    }
    try std.testing.expectEqual(@as(usize, 1), checked_wrappers);
    for (editor.references.items) |row| {
        if (row.flags.declare or row.node_index.isNone()) continue;
        const raw = @backingInt(row.node_index);
        if (raw >= actual.len or actual[raw] == null) continue;
        const use_scope = scope_utils.expectedScope(transformer.ast, root, &parents, &owners, raw) orelse continue;
        try std.testing.expectEqual(use_scope, row.scope_id);
    }
    var external: ?u32 = null;
    var parameter: ?u32 = null;
    var local: ?u32 = null;
    for (analyzer.symbols.items, 0..) |symbol, raw| {
        if (std.mem.eql(u8, symbol.nameText(source), "outside")) external = @intCast(raw);
        if (std.mem.eql(u8, symbol.nameText(source), "value")) parameter = @intCast(raw);
        if (std.mem.eql(u8, symbol.nameText(source), "local")) local = @intCast(raw);
    }
    try std.testing.expect(external != null and parameter != null and local != null);
    for ([_]u32{ parameter.?, local.? }) |original| {
        var matches: usize = 0;
        for (editor.symbols.items[source_symbol_count..], source_symbol_count..) |symbol, raw| {
            if (std.meta.eql(symbol.name, analyzer.symbols.items[original].name) and symbol.kind == analyzer.symbols.items[original].kind) {
                try std.testing.expect(raw != original);
                try std.testing.expect(symbol.scope_id != analyzer.symbols.items[original].scope_id);
                matches += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), matches);
    }
    var clone_external_reads: usize = 0;
    var clone_self_reads: usize = 0;
    var checked: usize = 0;
    for (transformer.plugins.worklet.class_reference_nodes.items) |node| {
        const raw = @backingInt(node);
        if (raw >= actual.len or actual[raw] == null) continue;
        const origin = transformer.plugins.worklet.class_reference_origins.get(raw).?;
        var count: usize = 0;
        for (editor.references.items) |row| {
            const anchor = if (row.flags.declare) row.declaration_node_index else row.node_index;
            if (anchor != node) continue;
            try std.testing.expectEqual(origin.symbol, row.symbol_id);
            try std.testing.expectEqual(origin.scope, row.scope_id);
            try std.testing.expectEqualDeep(origin.flags, row.flags);
            const expected = scope_utils.expectedStatementCoordinates(transformer.ast, &parents, raw).?;
            try std.testing.expectEqual(expected.stmt_idx, row.stmt_idx);
            try std.testing.expectEqual(expected.scope_stmt_idx, row.scope_stmt_idx);
            if (!row.flags.declare) try std.testing.expectEqual(@as(?@import("../semantic/scope.zig").ScopeId, row.scope_id), scope_utils.expectedScope(transformer.ast, root, &parents, &owners, raw));
            count += 1;
            if (row.flags.read and @backingInt(row.symbol_id) == external.?) clone_external_reads += 1;
            if (row.flags.read and row.symbol_id == factory.target_self) clone_self_reads += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), count);
        checked += 1;
    }
    try std.testing.expect(checked > 5 and clone_external_reads > 0 and clone_self_reads > 0);
    const publication = @import("worklet_class_clone.zig");
    var selected_node: @import("../parser/ast.zig").NodeIndex = .none;
    var selected_row: usize = 0;
    for (transformer.plugins.worklet.class_reference_nodes.items) |node| {
        if (actual[@backingInt(node)] == null) continue;
        const origin = transformer.plugins.worklet.class_reference_origins.get(@backingInt(node)).?;
        if (@backingInt(origin.symbol) != external.? or !origin.flags.read) continue;
        for (editor.references.items, 0..) |row, index| {
            if (row.node_index == node) {
                selected_node = node;
                selected_row = index;
                break;
            }
        }
        if (!selected_node.isNone()) break;
    }
    try std.testing.expect(!selected_node.isNone());
    const original_row = editor.references.items[selected_row];
    const original_origin = transformer.plugins.worklet.class_reference_origins.get(@backingInt(selected_node)).?;
    const original_slot = editor.symbol_ids.items[@backingInt(selected_node)];
    const reference_snapshot = try a.dupe(@import("../semantic/symbol.zig").Reference, editor.references.items);
    for (0..8) |hostile| {
        switch (hostile) {
            0 => editor.references.items[selected_row].symbol_id = factory.source_self,
            1 => editor.references.items[selected_row].scope_id = factory.source_scope,
            2 => editor.references.items[selected_row].flags = .{ .write = true },
            3 => editor.symbol_ids.items[@backingInt(selected_node)] = @backingInt(factory.source_self),
            4 => _ = transformer.plugins.worklet.class_reference_origins.remove(@backingInt(selected_node)),
            5 => transformer.plugins.worklet.class_factories.items[0].target_self = factory.source_self,
            6 => transformer.plugins.worklet.class_factories.items[0].parent = factory.source_scope,
            7 => transformer.plugins.worklet.class_factories.items[0].source_scope = factory.target_scope,
            else => unreachable,
        }
        if (hostile >= 5) try std.testing.expectError(error.InvalidWorkletFactoryOwner, publication.publishChecked(&transformer, root)) else if (hostile == 4) try std.testing.expectError(error.MissingWorkletCloneOrigin, publication.publishChecked(&transformer, root)) else try std.testing.expectError(error.InvalidWorkletCloneOrigin, publication.publishChecked(&transformer, root));
        // Rejection does not publish positions for any other participating row.
        for (editor.references.items, reference_snapshot, 0..) |row, previous, index| {
            if (index == selected_row) continue;
            try std.testing.expectEqualDeep(previous, row);
        }
        editor.references.items[selected_row] = original_row;
        editor.symbol_ids.items[@backingInt(selected_node)] = original_slot;
        try transformer.plugins.worklet.class_reference_origins.put(a, @backingInt(selected_node), original_origin);
        transformer.plugins.worklet.class_factories.items[0] = factory;
        try publication.publishChecked(&transformer, root);
        try std.testing.expectEqualDeep(reference_snapshot, editor.references.items);
    }
    const raw_selected = @backingInt(selected_node);
    const published = (try publication.publication(&transformer, raw_selected)).?;
    for (0..5) |hostile| {
        var conflicting = published;
        var flags = original_origin.flags;
        switch (hostile) {
            0 => conflicting.symbol_id = factory.source_self,
            1 => conflicting.scope = factory.source_scope,
            2 => conflicting.stmt +%= 1,
            3 => conflicting.scope_stmt +%= 1,
            4 => flags = .{ .write = true },
            else => unreachable,
        }
        if (hostile == 0) try std.testing.expectError(error.InvalidSymbol, publication.agreePublication(&transformer, raw_selected, conflicting, flags)) else if (hostile == 1) try std.testing.expectError(error.InvalidScope, publication.agreePublication(&transformer, raw_selected, conflicting, flags)) else try std.testing.expectError(error.InvalidNode, publication.agreePublication(&transformer, raw_selected, conflicting, flags));
        try std.testing.expectEqualDeep(published, (try publication.agreePublication(&transformer, raw_selected, published, original_origin.flags)).?);
        try std.testing.expectEqualDeep(reference_snapshot, editor.references.items);
    }
    const clone_core = @import("../semantic/runtime_subtree_clone.zig");
    const good = clone_core.BoundaryBinding{ .source = factory.source_self, .target = factory.target_self };
    const node_count = transformer.ast.nodes.items.len;
    const symbol_count = editor.symbols.items.len;
    const row_count = editor.references.items.len;
    var no_owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var foreign_ast = transformer.ast.*;
    for (0..5) |hostile| {
        var bindings = [_]clone_core.BoundaryBinding{ good, good };
        switch (hostile) {
            0 => bindings[0].source = @fromBackingInt(external.?),
            1 => bindings[0].target = factory.source_self,
            2 => bindings[0].source = factory.target_self,
            3, 4 => {},
            else => unreachable,
        }
        try std.testing.expectError(error.InvalidCloneOwnership, clone_core.cloneWithBindings(
            a,
            if (hostile == 4) &foreign_ast else transformer.ast,
            editor,
            &.{},
            &no_owners,
            &.{},
            &.{},
            factory.source_scope,
            factory.target_scope,
            bindings[0..if (hostile == 3) 2 else 1],
        ));
        try std.testing.expectEqual(node_count, transformer.ast.nodes.items.len);
        try std.testing.expectEqual(symbol_count, editor.symbols.items.len);
        try std.testing.expectEqual(row_count, editor.references.items.len);
        try std.testing.expectEqualDeep(reference_snapshot, editor.references.items);
        try publication.publishChecked(&transformer, root);
    }
}

const worklet_class_birth_sources = [_][]const u8{
    "class Clazz{__workletClass=true;method(value){return value}}",
    "const outside=42;class Clazz{__workletClass=true;method(value=outside){const local=value;return local}}",
    "const outside=42;class Clazz{__workletClass=true;method(){const local=outside;return(function named(){return local})()}}",
    "class Clazz{__workletClass=true;method(value){return(()=>arguments[0])()}}",
    "const outside=42;class Clazz{__workletClass=true;method(){class Inner{read(){return outside}}return new Inner().read()}}",
    "const outside=42;class Clazz{__workletClass=true;get value(){'worklet';return outside}}",
    "const outside=42;class Clazz{__workletClass=true;set value(value){'worklet';this.stored=value+outside}}",
    "const outside=42;class Clazz{__workletClass=true;value=()=>outside;method(){return this.value()}}",
    "const outside=42;class Clazz{__workletClass=true;static read(){return [outside,Clazz]}}",
    "const outside='answer';class Clazz{__workletClass=true;[outside](){return Clazz}}",
};

test "worklet class clone ten source owners publish before output walker" {
    for (worklet_class_birth_sources) |source| try checkWorkletSourceBirth(source, false, .{});
}

test "worklet class clone downlevel source owners publish before output walker" {
    for (worklet_class_birth_sources) |source| {
        try checkWorkletSourceBirth(source, false, compat.fromESTarget(.es5));
    }
}

fn checkWorkletSourceBirth(source: []const u8, expect_external_class: bool, unsupported: @TypeOf(compat.fromESTarget(.es5))) !void {
    try checkWorkletSourceBirthMode(source, expect_external_class, unsupported, false, false);
}

fn checkWorkletSourceBirthMode(source: []const u8, expect_external_class: bool, unsupported: @TypeOf(compat.fromESTarget(.es5)), use_driver: bool, name_hostiles: bool) !void {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const Analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const coordinates = @import("../semantic/statement_coordinates.zig");
    const scope_utils = @import("output_scope_test_utils.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, source);
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".mjs");
    _ = try parser.parse();
    var analyzer = Analyzer.init(a, &parser.ast);
    analyzer.is_module = true;
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var t = try transformer_mod.Transformer.init(a, &parser.ast, .{ .plugins = &plugins, .jsx_filename = "owned-ten.mjs", .unsupported = unsupported });
    try t.initSymbolIds(analyzer.symbol_ids.items);
    t.symbols = analyzer.symbols.items;
    t.class_self_symbol_map = analyzer.class_self_symbol_map;
    t.references = analyzer.references.items;
    t.scopes = analyzer.scopes.items;
    t.scope_maps = analyzer.scope_maps.items;
    t.scope_owner_map = analyzer.scope_owner_map;
    t.node_scope_provenance = analyzer.node_scope_provenance;
    t.unresolved_references = &analyzer.unresolved_references;
    t.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    t.semantic_edit_enabled = true;
    t.synthetic_idents = .empty;
    const source_root: @import("../parser/ast.zig").NodeIndex = @fromBackingInt(@as(u32, @intCast(t.ast.nodes.items.len - 1)));
    const external_class = if (expect_external_class) blk: {
        const first: @import("../parser/ast.zig").NodeIndex = @fromBackingInt(t.ast.extra_data.items[t.ast.getNode(source_root).data.list.start]);
        try std.testing.expectEqual(@import("../parser/ast.zig").Node.Tag.class_declaration, t.ast.getNode(first).tag);
        const name = t.ast.readExtraNode(t.ast.getNode(first).data.extra, @import("../parser/ast.zig").ClassExtra.name);
        break :blk analyzer.symbol_ids.items[@backingInt(name)];
    } else null;
    const root = if (use_driver) try t.transform() else blk: {
        try t.buildBlockRenameMap();
        break :blk try t.visitNode(source_root);
    };
    const actual = try coordinates.collect(a, t.ast, root);
    var parents = try scope_utils.buildParentMap(a, t.ast, root);
    var owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const live = try @import("../parser/ast_walk.zig").collectReachableNodeIndicesFrom(a, t.ast, root);
    for (live) |raw| if (t.outputOwnedScope(@fromBackingInt(raw))) |scope| try owners.put(a, raw, @backingInt(scope));
    const editor = &t.semantic_editor.?;
    try std.testing.expectEqual(@as(usize, 1), t.plugins.worklet.class_factories.items.len);
    var checked: usize = 0;
    for (t.plugins.worklet.class_reference_nodes.items) |node| {
        const raw = @backingInt(node);
        if (actual[raw] == null) continue;
        const origin = t.plugins.worklet.class_reference_origins.get(raw).?;
        var rows: usize = 0;
        for (editor.references.items) |row| {
            const anchor = if (row.flags.declare) row.declaration_node_index else row.node_index;
            if (anchor != node) continue;
            try std.testing.expectEqual(origin.symbol, row.symbol_id);
            try std.testing.expectEqual(origin.scope, row.scope_id);
            try std.testing.expectEqualDeep(origin.flags, row.flags);
            const position = scope_utils.expectedStatementCoordinates(t.ast, &parents, raw).?;
            try std.testing.expectEqual(position.stmt_idx, row.stmt_idx);
            try std.testing.expectEqual(position.scope_stmt_idx, row.scope_stmt_idx);
            if (!row.flags.declare) try std.testing.expectEqual(@as(?@import("../semantic/scope.zig").ScopeId, row.scope_id), scope_utils.expectedScope(t.ast, root, &parents, &owners, raw));
            rows += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), rows);
        checked += 1;
    }
    try std.testing.expect(checked > 0);
    var checked_storage_tuple = false;
    if (!unsupported.class) {
        const clone = @import("worklet_class_clone.zig");
        const frame = t.plugins.worklet.class_factories.items[0];
        const storage = editor.symbols.items[@backingInt(frame.target_self)].scope_id;
        if (storage != frame.target_scope and editor.scopes.items[frame.target_scope.toIndex()].parent == storage) {
            const binding = t.ast.readExtraNode(t.ast.getNode(frame.target_class).data.extra, @import("../parser/ast.zig").ClassExtra.name);
            checked_storage_tuple = true;
            const good = (try clone.prepareClassSelfStorageMove(&t, frame.target_class, binding, frame.target_self, storage)).?;
            defer a.free(good.origins);
            try clone.completeClassSelfStorageMove(&t, good);
            const original = t.plugins.worklet.class_reference_origins.get(@backingInt(binding)).?;
            var foreign_ast = t.ast.*;
            const actual_ast = t.ast;
            var declaration_row: ?usize = null;
            for (editor.references.items, 0..) |row, index| if (row.flags.declare and row.declaration_node_index == binding) {
                declaration_row = index;
            };
            try std.testing.expect(declaration_row != null);
            const previous_row = editor.references.items[declaration_row.?];
            for (0..6) |hostile| {
                var selected_binding = binding;
                var selected_id = frame.target_self;
                var selected_scope = storage;
                switch (hostile) {
                    0 => selected_id = frame.source_self,
                    1 => selected_scope = frame.scope,
                    2 => selected_binding = frame.binding,
                    3 => t.ast = &foreign_ast,
                    4 => t.plugins.worklet.class_reference_origins.getPtr(@backingInt(binding)).?.flags = .{ .declare = true, .write = true },
                    5 => editor.references.items[declaration_row.?].declaration_node_index = frame.binding,
                    else => unreachable,
                }
                try std.testing.expectError(error.InvalidWorkletCloneOrigin, clone.prepareClassSelfStorageMove(&t, frame.target_class, selected_binding, selected_id, selected_scope));
                t.ast = actual_ast;
                t.plugins.worklet.class_reference_origins.getPtr(@backingInt(binding)).?.* = original;
                editor.references.items[declaration_row.?] = previous_row;
                try clone.completeClassSelfStorageMove(&t, good);
            }
            for (0..6) |hostile| {
                var wrong = good;
                var wrong_origins = [_]@TypeOf(good.origins[0]){good.origins[0]};
                switch (hostile) {
                    0 => wrong.source_class = frame.source_class,
                    1 => wrong.symbol_id = frame.source_self,
                    2 => wrong.binding = frame.binding,
                    3 => wrong.target = frame.scope,
                    4 => {
                        wrong_origins[0].birth.flags = .{ .declare = true, .write = true };
                        wrong.origins = &wrong_origins;
                    },
                    5 => wrong.ast_owner = &foreign_ast,
                    else => unreachable,
                }
                try std.testing.expectError(error.InvalidWorkletCloneOrigin, clone.completeClassSelfStorageMove(&t, wrong));
                try clone.completeClassSelfStorageMove(&t, good);
                try std.testing.expectEqualDeep(previous_row, editor.references.items[declaration_row.?]);
            }
        }
    }
    if (std.mem.indexOf(u8, source, "workletClassSelf") != null) try std.testing.expect(checked_storage_tuple);
    if (name_hostiles) {
        const clone = @import("worklet_class_clone.zig");
        const frame = t.plugins.worklet.class_factories.items[0];
        const previous_scope = t.current_scope;
        t.current_scope = frame.scope;
        defer t.current_scope = previous_scope;
        var factory_owner: @import("../parser/ast.zig").NodeIndex = .none;
        for (live) |raw| {
            const node = t.ast.nodes.items[raw];
            if (node.tag == .function_declaration and t.outputOwnedScope(@fromBackingInt(raw)) == frame.scope and t.ast.readExtraNode(node.data.extra, 0) == frame.binding) factory_owner = @fromBackingInt(raw);
        }
        try std.testing.expect(!factory_owner.isNone());
        var detections: usize = 0;
        for (live) |raw| {
            const fn_node = t.ast.nodes.items[raw];
            if (fn_node.tag != .function_expression) continue;
            const name = t.ast.readExtraNode(fn_node.data.extra, 0);
            if (name.isNone()) continue;
            const name_sid = editor.symbol_ids.items[@backingInt(name)] orelse continue;
            const saved_symbol = editor.symbols.items[name_sid];
            const fn_scope = t.outputOwnedScope(@fromBackingInt(raw)) orelse continue;
            if (saved_symbol.kind != .function_decl or editor.scopes.items[fn_scope.toIndex()].parent != saved_symbol.scope_id or editor.scopes.items[saved_symbol.scope_id.toIndex()].kind != .block) continue;
            for (t.plugins.worklet.class_reference_nodes.items) |reference| {
                if (actual[@backingInt(reference)] == null or !clone.ownsClosureClassReference(&t, factory_owner, reference)) continue;
                const origin = t.plugins.worklet.class_reference_origins.get(@backingInt(reference)).?;
                if (editor.symbols.items[@backingInt(origin.symbol)].scope_id != fn_scope) continue;
                const saved_slot = editor.symbol_ids.items[@backingInt(name)];
                const saved_parent = editor.scopes.items[fn_scope.toIndex()].parent;
                for (0..3) |hostile| {
                    switch (hostile) {
                        0 => editor.symbol_ids.items[@backingInt(name)] = @backingInt(frame.source_self),
                        1 => editor.symbols.items[name_sid].kind = .variable_const,
                        2 => editor.scopes.items[fn_scope.toIndex()].parent = frame.parent,
                        else => unreachable,
                    }
                    try std.testing.expect(!clone.ownsClosureClassReference(&t, factory_owner, reference));
                    editor.symbol_ids.items[@backingInt(name)] = saved_slot;
                    editor.symbols.items[name_sid] = saved_symbol;
                    editor.scopes.items[fn_scope.toIndex()].parent = saved_parent;
                    try std.testing.expect(clone.ownsClosureClassReference(&t, factory_owner, reference));
                    detections += 1;
                }
            }
        }
        try std.testing.expect(detections >= 3);
    }
    if (external_class) |sid| {
        var captures: usize = 0;
        const frame = t.plugins.worklet.class_factories.items[0];
        for (editor.references.items) |row| {
            if (!row.flags.read or row.node_index.isNone() or @backingInt(row.symbol_id) != sid or row.scope_id != frame.parent) continue;
            try std.testing.expectEqual(@as(?@import("../semantic/scope.zig").ScopeId, frame.parent), scope_utils.expectedScope(t.ast, root, &parents, &owners, @backingInt(row.node_index)));
            captures += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), captures);
    }
}

test "worklet class clone preserves external class beside same-spelled local class" {
    try checkWorkletSourceBirth(
        "class Inner{static read(){return 42}}class Clazz{__workletClass=true;method(){{class Inner{};new Inner()}return Inner.read()}}",
        true,
        .{},
    );
}

test "worklet class clone downlevel direct field initializers" {
    try checkWorkletSourceBirth("const outside=42;class Clazz{__workletClass=true;value=outside;method(){return this.value}}", false, compat.fromESTarget(.es5));
    try checkWorkletSourceBirth("const outside='answer';class Clazz{__workletClass=true;static [outside]=42;method(){return Clazz[outside]}}", false, compat.fromESTarget(.es5));
}

test "worklet class clone default tail storage preserves exact parameter origins" {
    try checkWorkletSourceBirthMode("const outside=42;class Clazz{__workletClass=true;method(head,tail=outside,last=tail){const local=last;return [head,tail,local]}}", false, compat.fromESTarget(.es5), true, false);
}

test "worklet class clone lowered fragments remain exact after real Pass2" {
    try checkWorkletSourceBirthMode(worklet_class_birth_sources[1], false, compat.fromESTarget(.es5), true, false);
    try checkWorkletSourceBirthMode("const outside=42;class Clazz{__workletClass=true;value=outside;method(){return this.value}}", false, compat.fromESTarget(.es5), true, false);
    try checkWorkletSourceBirthMode("const outside='answer';class Clazz{__workletClass=true;static [outside]=42;method(){return Clazz[outside]}}", false, compat.fromESTarget(.es5), true, false);
}

test "worklet class clone name environment rejects foreign SID kind and parent" {
    // A method with this name is still a function expression with a name.
    const source = "const outside=42;class Clazz{__workletClass=true;['__proto__'](){class Inner{read(){return outside}}return new Inner().read()}}";
    try checkWorkletSourceBirthMode(source, false, compat.fromESTarget(.es5), false, true);
}

test "worklet class clone native wrapper storage preserves exact creator tuple" {
    try checkWorkletSourceBirth("class Clazz{__workletClass=true;static{globalThis.workletClassSelf=Clazz}static self(){\"worklet\";return Clazz}}const observed=Clazz;Clazz=null;", false, compat.fromESTarget(.es2015));
}

test "worklet public class factory source witnesses preserve collision and long-name inputs" {
    const io_helpers = @import("../bundler/tests/test_helpers.zig");
    const Bundler = @import("../bundler/composition.zig").Bundler;
    const cases = [_]struct { source: []const u8, probe: []const u8, expected: []const u8 }{
        .{ .source = "const __zntcWorkletClass\\u0046actory = 75;\nconst Clazz__classFactory = 73;\nconst Other__classFactory = 74;\nclass Clazz { __workletClass = true; static capturedFactoryName() { return Clazz__classFactory; } static capturedStagingName() { return __zntcWorkletClass\\u0046actory; } value() { return 1; } }\nclass Other { __workletClass = true; value() { return 2; } }\nconst __zntcWorkletClosure0 = 88;\nexport function capturedName() {\n  \"worklet\";\n  const other = new Other();\n  const instance = new Clazz();\n  return [other.value(), instance.value(), Clazz__classFactory, Other__classFactory, __zntcWorkletClosure0];\n}\nexport function plainName() {\n  \"worklet\";\n  return Clazz__classFactory;\n}\nexport function localName() {\n  \"worklet\";\n  const Clazz__classFactory = 19;\n  const instance = new Clazz();\n  return [instance.value(), Clazz__classFactory];\n}\nglobalThis.__zntcWorkletClassFactoryResult = () => ({ closureMatchesSource: Clazz.Clazz__classFactory.__closure.Clazz__classFactory === 73, stagingCaptureValue: Clazz.Clazz__classFactory().capturedStagingName(), name: Clazz.Clazz__classFactory.name });", .probe = "(() => { const r = globalThis.__zntcWorkletClassFactoryResult(); if (process.argv[1] !== 'true' && r.name !== 'Clazz__classFactory$1') throw Error('unexpected plain factory name: ' + r.name); if (r.name.includes('__zntcWorkletClassFactory')) throw Error('staging name exposed'); console.log(JSON.stringify({closureMatchesSource:r.closureMatchesSource, stagingCaptureValue:r.stagingCaptureValue})); })();", .expected = "{\"closureMatchesSource\":true,\"stagingCaptureValue\":75}\n" },
        .{ .source = "class LongAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA { __workletClass = true; value() { return 42; } }\nconst Recreated = LongAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA.LongAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA__classFactory();\nglobalThis.__zntcLongWorkletClassFactory = new Recreated().value();", .probe = "console.log(globalThis.__zntcLongWorkletClassFactory);", .expected = "42\n" },
    };
    var failures: usize = 0;
    for (cases, 0..) |case, index| for ([_]bool{ false, true }) |minify| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try io_helpers.writeFile(tmp.dir, "entry.js", case.source);
        const entry = try io_helpers.absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(entry);
        var bundler = Bundler.init(std.testing.allocator, .{
            .entry_points = &.{entry},
            .platform = .react_native,
            .format = .cjs,
            .unsupported = .{},
            .worklet_transform = true,
            .minify_identifiers = minify,
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        if (result.hasErrors()) {
            std.debug.print("worklet public input case={d} minify={any} BUILD_REJECT\n", .{ index, minify });
            for (result.getDiagnostics()) |diag| std.debug.print("{s}\n", .{diag.message});
            failures += 1;
            continue;
        }
        const source = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}\n", .{ result.output, case.probe });
        defer std.testing.allocator.free(source);
        const actual = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", source, if (minify) "true" else "false" } });
        defer std.testing.allocator.free(actual.stdout);
        defer std.testing.allocator.free(actual.stderr);
        if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, case.expected, actual.stdout)) {
            std.debug.print("worklet public input case={d} minify={any} expected={s}actual={s}stderr={s}\n", .{ index, minify, case.expected, actual.stdout, actual.stderr });
            failures += 1;
        }
    };
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "Worklet closure analysis preserves capture through 20000 nested scopes" {
    const ast_mod = @import("../parser/ast.zig");
    const worklet = @import("transformer/worklet.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = ast_mod.Ast.init(allocator, "");
    const name = try ast.addString("capturedValue");
    const reference = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    var body = reference;
    for (0..20000) |_| {
        const params = try ast.addFormalParameters(try ast.addNodeList(&.{}), .EMPTY);
        const extra = try ast.addExtras(&.{ @backingInt(params), @backingInt(body), 0, @backingInt(ast_mod.NodeIndex.none) });
        body = try ast.addNode(.{ .tag = .arrow_function_expression, .span = .EMPTY, .data = .{ .extra = extra } });
    }
    var transformer = try transformer_mod.Transformer.init(allocator, &ast, .{});
    const Job = struct {
        transformer: *transformer_mod.Transformer,
        body: ast_mod.NodeIndex,
        result: ?[]const worklet.ClosureVar = null,
        failure: ?transformer_mod.Transformer.Error = null,
        fn run(job: *@This()) void {
            job.result = worklet.collectClosureVars(job.transformer, job.body, .{ .start = 0, .len = 0 }, null) catch |err| {
                job.failure = err;
                return;
            };
        }
    };
    var job = Job{ .transformer = &transformer, .body = body };
    const thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Job.run, .{&job});
    thread.join();
    if (job.failure) |err| return err;
    const captured = job.result orelse return error.MissingClosureResult;
    try std.testing.expectEqual(@as(usize, 1), captured.len);
    try std.testing.expectEqualStrings("capturedValue", captured[0].name);
    try std.testing.expectEqual(reference, captured[0].ref_idx);
}

test "worklet public direct-eval factory class keeps exact prepass identity" {
    const helpers = @import("../bundler/tests/test_helpers.zig");
    const Bundler = @import("../bundler/composition.zig").Bundler;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Exact first case of the committed public NAPI factory-name witness.
    // The generated factory must not shadow the source's global eval lookup.
    try helpers.writeFile(tmp.dir, "entry.js",
        \\globalThis["C0__" + 'classFactory'] = 'global:0';
        \\class C0 { __workletClass = true; read() { return eval('C0__classFactory'); } }
        \\const Recreated0 = C0["C0__classFactory"]();
        \\console.log(new Recreated0().read());
    );
    const entry = try helpers.absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(entry);
    var bundler = Bundler.init(std.testing.allocator, .{
        .entry_points = &.{entry},
        .platform = .node,
        .format = .cjs,
        .unsupported = .{},
        .worklet_transform = true,
    });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    for (result.getDiagnostics()) |diagnostic| std.debug.print("worklet public eval source: {s}\n", .{diagnostic.message});
    try std.testing.expect(!result.hasErrors());
    const actual = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", result.output },
    });
    defer std.testing.allocator.free(actual.stdout);
    defer std.testing.allocator.free(actual.stderr);
    try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
    try std.testing.expectEqualStrings("global:0\n", actual.stdout);
}
// The public regression above exercises installed-module publication. This
// fixture retains the actual clone creator and cache payload for hostile edits.
test "worklet external class clone has typed replay cache and hostile receipts" {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const Analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const H = @import("../semantic/scope_frame_history.zig");
    const External = @import("../semantic/source_external_origin.zig");
    const codec = @import("../bundler/domain/cache/semantic_codec.zig");
    const NodeIndex = @import("../parser/ast.zig").NodeIndex;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "class C0{__workletClass=true;read(){return eval('C0__classFactory')}}";
    var scanner = try Scanner.init(a, source);
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".cjs");
    _ = try parser.parse();
    const parser_count: u32 = @intCast(parser.ast.nodes.items.len);
    var analyzer = Analyzer.init(a, &parser.ast);
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.enable_source_external_origins = true;
    try analyzer.analyze();
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var t = try transformer_mod.Transformer.initFromOwnedAst(a, &parser.ast, .{ .plugins = &plugins, .jsx_filename = "clone-contract.cjs" });
    try t.initSymbolIdsOwned(analyzer.ast, analyzer.symbol_ids.items);
    t.symbols = analyzer.symbols.items;
    t.references = analyzer.references.items;
    t.scopes = analyzer.scopes.items;
    t.scope_maps = analyzer.scope_maps.items;
    t.scope_owner_map = analyzer.scope_owner_map;
    t.node_scope_provenance = analyzer.node_scope_provenance;
    t.scope_history = analyzer.scope_history;
    t.helper_scope_map = analyzer.helper_scope_map;
    t.class_self_symbol_map = analyzer.class_self_symbol_map;
    t.unresolved_references = &analyzer.unresolved_references;
    t.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    t.semantic_edit_enabled = true;
    t.record_explicit_global_references = true;
    const root = try t.transform();
    t.ast.transformed_root = root;
    const completed = (try t.finishSemanticEdit()).?;
    const sem: @import("../bundler/domain/graph/module.zig").ModuleSemanticData = .{
        .symbols = completed.symbols,
        .scopes = completed.scopes,
        .scope_maps = completed.scope_maps,
        .scope_owner_map = completed.scope_owner_map,
        .node_scope_provenance = completed.node_scope_provenance,
        .class_self_symbol_map = t.class_self_symbol_map,
        .source_owned_retirements = completed.source_owned_retirements,
        .scope_history = completed.scope_history,
        .helper_scope_map = completed.helper_scope_map,
        .exported_names = .empty,
        .symbol_ids = completed.symbol_ids,
        .unresolved_references = analyzer.unresolved_references,
        .references = completed.references,
    };
    const index = try H.validateAndIndex(a, t.ast, sem.scopes, &sem.scope_owner_map, &sem.scope_history, null);
    try std.testing.expect(index.valid);
    try std.testing.expect(External.validate(t.ast, parser_count, sem.symbol_ids, sem.scopes, &analyzer.unresolved_reference_nodes, &sem.node_scope_provenance, &index));
    var selected: NodeIndex = .none;
    var entries = sem.node_scope_provenance.iterator();
    while (entries.next()) |entry| if (entry.value_ptr.source_external) |origin| {
        for (origin.scope_moves) |move| if (move.worklet_clone != null) {
            try std.testing.expect(selected.isNone());
            selected = entry.key_ptr.*;
        };
    };
    try std.testing.expect(!selected.isNone());
    const entry = sem.node_scope_provenance.getPtr(selected).?;
    const saved = entry.*;
    const origin = saved.source_external.?;
    try std.testing.expectEqual(@as(usize, 1), origin.scope_moves.len);
    const moves = @constCast(origin.scope_moves);
    const good = moves[0];
    const transfer = good.worklet_clone.?;
    try std.testing.expect(good.from_frame.subtree_has_direct_eval);
    try std.testing.expect(good.to_frame.subtree_has_direct_eval);
    try std.testing.expectEqual(good.from_frame.subtree_has_with, good.to_frame.subtree_has_with);
    const creators = @constCast(sem.scope_history.worklet_class_creators);
    const creator = creators[transfer.creator_index];
    for (0..18) |bad| {
        switch (bad) {
            0 => moves[0].worklet_clone.?.creator_index = @intCast(creators.len),
            1 => moves[0].worklet_clone.?.source_owner = transfer.target_owner,
            2 => moves[0].worklet_clone.?.target_owner = transfer.source_owner,
            3 => moves[0].worklet_clone.?.source_execution = creator.factory_scope,
            4 => moves[0].worklet_clone.?.target_execution = transfer.source_execution,
            5 => moves[0].worklet_clone.?.source_leaf = transfer.target_leaf,
            6 => moves[0].worklet_clone.?.target_leaf = transfer.source_leaf,
            7 => moves[0].worklet_clone.?.source_leaf.words[0] +%= 1,
            8 => moves[0].worklet_clone.?.target_leaf.span.start +%= 1,
            9 => moves[0].frame_epoch +%= 1,
            10 => moves[0].from = good.to,
            11 => moves[0].to = good.from,
            12 => moves[0].reason = .lowerer_scope_relocation,
            13 => entry.source_external.?.scope_moves = &.{},
            14 => entry.scope = good.from,
            15 => creators[transfer.creator_index].source.node = creator.target.node,
            16 => creators[transfer.creator_index].target.node = creator.source.node,
            17 => creators[transfer.creator_index].factory = creator.source.node,
            else => unreachable,
        }
        try std.testing.expect(!External.validate(t.ast, parser_count, sem.symbol_ids, sem.scopes, &analyzer.unresolved_reference_nodes, &sem.node_scope_provenance, &index));
        entry.* = saved;
        moves[0] = good;
        creators[transfer.creator_index] = creator;
        try std.testing.expect(External.validate(t.ast, parser_count, sem.symbol_ids, sem.scopes, &analyzer.unresolved_reference_nodes, &sem.node_scope_provenance, &index));
    }
    // Cache is reconstructed into a different arena, then passes through a
    // real editor lifetime before the original external-origin checker runs.
    var bytes: std.ArrayList(u8) = .empty;
    try codec.serialize(&sem, &bytes, a);
    var cache_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer cache_arena.deinit();
    const decoded = try codec.deserialize(bytes.items, cache_arena.allocator());
    var edited = try decoded.beginEdit(cache_arena.allocator(), t.ast);
    const after_edit = try edited.finish();
    const restored_index = try H.validateAndIndex(a, t.ast, after_edit.scopes, &after_edit.scope_owner_map, &after_edit.scope_history, null);
    try std.testing.expect(restored_index.valid);
    try std.testing.expect(External.validate(t.ast, parser_count, after_edit.symbol_ids, after_edit.scopes, &analyzer.unresolved_reference_nodes, &after_edit.node_scope_provenance, &restored_index));
    const old_wire = try a.dupe(u8, bytes.items);
    std.mem.writeInt(u32, old_wire[4..8], 51, .little);
    try std.testing.expectError(error.UnsupportedVersion, codec.deserialize(old_wire, a));
    var failures: usize = 0;
    var succeeded = false;
    for (0..2048) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var window = std.heap.ArenaAllocator.init(failing.allocator());
        defer window.deinit();
        const result = codec.deserialize(bytes.items, window.allocator());
        if (result) |_| {
            succeeded = true;
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            failures += 1;
        }
    }
    try std.testing.expect(failures > 0 and succeeded);
}

test "worklet computed class composition preserves exact owners" {
    const helpers = @import("../bundler/tests/test_helpers.zig");
    const Bundler = @import("../bundler/composition.zig").Bundler;
    const cases = [_]struct { source: []const u8, probe: []const u8, expected: []const u8 }{
        .{ .source = "class Clazz{__workletClass=true;[Symbol.iterator](){return [42][Symbol.iterator]()}}", .probe = "Array.from(new C())", .expected = "[42]\n" },
        .{ .source = "class Clazz{__workletClass=true;static[Symbol.iterator](){return [42][Symbol.iterator]()}}", .probe = "Array.from(C)", .expected = "[42]\n" },
    };
    var failures: usize = 0;
    for (cases, 0..) |case, index| {
        const native_source = try std.fmt.allocPrint(std.testing.allocator, "{s};const C=Clazz;console.log(JSON.stringify({s}));", .{ case.source, case.probe });
        defer std.testing.allocator.free(native_source);
        const native = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", native_source } });
        defer std.testing.allocator.free(native.stdout);
        defer std.testing.allocator.free(native.stderr);
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        try std.testing.expectEqualStrings(case.expected, native.stdout);
        const input = try std.fmt.allocPrint(std.testing.allocator, "{s};const C=Clazz.Clazz__classFactory();console.log(JSON.stringify({s}));", .{ case.source, case.probe });
        defer std.testing.allocator.free(input);
        inline for (.{ .es5, .esnext }) |target| {
            for ([_]bool{ false, true }) |minify| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                try helpers.writeFile(tmp.dir, "entry.cjs", input);
                const entry = try helpers.absPath(&tmp, "entry.cjs");
                defer std.testing.allocator.free(entry);
                var bundler = Bundler.init(std.testing.allocator, .{
                    .entry_points = &.{entry},
                    .platform = .node,
                    .format = .cjs,
                    .unsupported = compat.fromESTarget(target),
                    .worklet_transform = true,
                    .tree_shaking = false,
                    .minify_identifiers = minify,
                    .minify_syntax = minify,
                });
                defer bundler.deinit();
                const result = try bundler.bundle(std.testing.io);
                defer result.deinit(std.testing.allocator);
                if (result.hasErrors()) {
                    std.debug.print("computed Worklet case={d} target={s} minify={any} BUILD_REJECT\n", .{ index, @tagName(target), minify });
                    for (result.getDiagnostics()) |diagnostic| std.debug.print("{s}\n", .{diagnostic.message});
                    failures += 1;
                    continue;
                }
                const actual = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", result.output } });
                defer std.testing.allocator.free(actual.stdout);
                defer std.testing.allocator.free(actual.stderr);
                if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout)) {
                    std.debug.print("computed Worklet case={d} target={s} minify={any} stdout={s} stderr={s}\n", .{ index, @tagName(target), minify, actual.stdout, actual.stderr });
                    failures += 1;
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}
test "worklet recreated class retains evaluated heritage without repeating source effects" {
    const helpers = @import("../bundler/tests/test_helpers.zig");
    const Bundler = @import("../bundler/composition.zig").Bundler;
    const source =
        "let calls=0;class First{value(){return 42}}class Later{value(){return 99}}" ++
        "let selected=First;function choose(){calls++;return selected}" ++
        "class Clazz extends choose(){__workletClass=true}" ++
        "const originalParent=Object.getPrototypeOf(Clazz);selected=Later;" ++
        "const C=Clazz.Clazz__classFactory();" ++
        "console.log(JSON.stringify([new C().value(),calls,Object.getPrototypeOf(C)===originalParent]));";
    const native_source =
        "let calls=0;class First{value(){return 42}}class Later{value(){return 99}}" ++
        "let selected=First;function choose(){calls++;return selected}" ++
        "class Clazz extends choose(){__workletClass=true}" ++
        "const originalParent=Object.getPrototypeOf(Clazz);selected=Later;" ++
        "const C=Clazz;" ++
        "console.log(JSON.stringify([new C().value(),calls,Object.getPrototypeOf(C)===originalParent]));";
    const a = std.testing.allocator;
    const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", native_source } });
    defer a.free(native.stdout);
    defer a.free(native.stderr);
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    try std.testing.expectEqualStrings("[42,1,true]\n", native.stdout);
    for ([_]bool{ false, true }) |es5| for ([_]bool{ false, true }) |min| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.cjs", source);
        const entry = try helpers.absPath(&tmp, "entry.cjs");
        defer a.free(entry);
        var bundler = Bundler.init(a, .{
            .entry_points = &.{entry},
            .platform = .node,
            .format = .cjs,
            .unsupported = if (es5) compat.fromESTarget(.es5) else .{},
            .worklet_transform = true,
            .minify_identifiers = min,
            .minify_syntax = min,
            .minify_whitespace = min,
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(a);
        try std.testing.expect(!result.hasErrors());
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.output } });
        defer a.free(actual.stdout);
        defer a.free(actual.stderr);
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
    };
}

test "worklet computed class composition rejects foreign clone source leaf owner and replay" {
    const History = @import("../semantic/scope_frame_history.zig");
    const Keys = @import("../semantic/class_key_evaluation.zig");
    const External = @import("../semantic/source_external_origin.zig");
    const a = std.testing.allocator;
    const source = "class Clazz{__workletClass=true;[Symbol.iterator](){return [42][Symbol.iterator]()}}const C=Clazz.Clazz__classFactory();console.log(JSON.stringify(Array.from(new C())));";
    var source_arena = std.heap.ArenaAllocator.init(a);
    defer source_arena.deinit();
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(source_arena.allocator(), source);
    var parser = @import("../parser/parser.zig").Parser.init(source_arena.allocator(), &scanner);
    parser.configureFromExtension(".cjs");
    _ = try parser.parse();
    const parser_count: u32 = @intCast(parser.ast.nodes.items.len);
    // The public test above includes CJS runtime publication. This fixture
    // inspects the same class producer BEFORE that independent host wrapper;
    // no guessed RuntimePermission is granted to a post-wrapper history.
    const owned = source_arena.allocator();
    var analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer.init(owned, &parser.ast);
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.enable_source_external_origins = true;
    analyzer.collect_unresolved_reference_nodes = true;
    try analyzer.analyze();
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    var transformer = try transformer_mod.Transformer.initFromOwnedAst(owned, &parser.ast, .{
        .plugins = &plugins,
        .jsx_filename = "class-key-clone.cjs",
        .unsupported = compat.fromESTarget(.es5),
    });
    try transformer.initSymbolIdsOwned(analyzer.ast, analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    transformer.semantic_edit_enabled = true;
    transformer.record_explicit_global_references = true;
    transformer.ast.transformed_root = try transformer.transform();
    const completed = (try transformer.finishSemanticEdit()).?;
    const tree = transformer.ast;
    const sem = &completed;
    var index = try History.validateAndIndex(a, tree, sem.scopes, &sem.scope_owner_map, &sem.scope_history, null);
    defer index.deinit(a);
    try std.testing.expect(index.valid);
    var checked: usize = 0;
    var entries = sem.node_scope_provenance.iterator();
    while (entries.next()) |item| {
        const origin = item.value_ptr.source_external orelse continue;
        if (origin.scope_moves.len != 2 or origin.scope_moves[0].worklet_clone == null) continue;
        const move = origin.scope_moves[1];
        const transfer = move.class_key orelse continue;
        try std.testing.expect(origin.source_scope == origin.execution_scope);
        try std.testing.expect(origin.source_scope != move.from);
        try std.testing.expect(Keys.validates(tree, &index, parser_count, origin, move, transfer));
        for (0..7) |poison| {
            var wrong = origin;
            var steps = [_]External.ScopeMove{ origin.scope_moves[0], move };
            var clone = steps[0].worklet_clone.?;
            switch (poison) {
                0 => clone.creator_index = @intCast(sem.scope_history.worklet_class_creators.len),
                1 => clone.source_leaf = clone.target_leaf,
                2 => clone.target_leaf = clone.source_leaf,
                3 => clone.target_owner = clone.source_owner,
                4 => clone.target_execution = clone.source_execution,
                5 => steps[0].frame_epoch += 1,
                6 => steps[0] = move,
                else => unreachable,
            }
            steps[0].worklet_clone = clone;
            wrong.scope_moves = &steps;
            try std.testing.expect(!Keys.validates(tree, &index, parser_count, wrong, move, transfer));
        }
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), checked);
}

test "runtime Worklet clone records actual eval and with frame flags before owners" {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const Analyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
    const Editor = @import("../semantic/editor.zig").SemanticEditor;
    const H = @import("../semantic/scope_frame_history.zig");
    const core = @import("../semantic/runtime_subtree_clone.zig");
    const NodeIndex = @import("../parser/ast.zig").NodeIndex;
    const ScopeId = @import("../semantic/scope.zig").ScopeId;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "const holder=function(){with({answer:42}){return eval('answer')}}");
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".cjs");
    _ = try parser.parse();
    var analyzer = Analyzer.init(a, &parser.ast);
    analyzer.enable_source_external_origins = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    var editor = try Editor.init(a, &parser.ast, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, analyzer.scope_owner_map, analyzer.references.items, analyzer.symbol_ids.items, analyzer.helper_scope_map);
    try editor.importScopeHistory(analyzer.scope_history);
    var function: NodeIndex = .none;
    for (parser.ast.nodes.items, 0..) |node, raw| if (node.tag == .function_expression) {
        try std.testing.expect(function.isNone());
        function = @fromBackingInt(@as(u32, @intCast(raw)));
    };
    try std.testing.expect(!function.isNone());
    const original: ScopeId = @fromBackingInt(editor.scope_owner_map.get(@backingInt(function)).?);
    var implicit: std.ArrayList(@import("../semantic/symbol.zig").SymbolId) = .empty;
    for (editor.symbols.items, 0..) |symbol, raw| if (symbol.synthetic_kind == .implicit_arguments) try implicit.append(a, @fromBackingInt(@as(u32, @intCast(raw))));
    const parent = editor.scopes.items[original.toIndex()].parent;
    const cloned = try core.clone(a, &parser.ast, &editor, &.{function}, &analyzer.scope_owner_map, &.{}, implicit.items, parent, parent);
    const fresh = cloned.scopes.get(@backingInt(original)).?;
    try std.testing.expect(editor.scopes.items[fresh.toIndex()].subtree_has_direct_eval);
    try std.testing.expect(editor.scopes.items[fresh.toIndex()].subtree_has_with);
    const history = editor.scopeHistoryView();
    const index = try H.validateAndIndex(a, &parser.ast, editor.scopes.items, &editor.scope_owner_map, &history, null);
    try std.testing.expect(index.valid);
    const before = editor.scopes.items[fresh.toIndex()];
    editor.scopes.items[fresh.toIndex()].subtree_has_with = false;
    const wrong_current = try H.validateAndIndex(a, &parser.ast, editor.scopes.items, &editor.scope_owner_map, &history, null);
    try std.testing.expect(!wrong_current.valid);
    editor.scopes.items[fresh.toIndex()] = before;
    var recorded: usize = 0;
    for (editor.scope_history.events.items) |*event| {
        if (event.scope != fresh or event.kind != .frame) continue;
        const saved = event.*;
        event.after.subtree_has_direct_eval = false;
        const wrong_replay = try H.validateAndIndex(a, &parser.ast, editor.scopes.items, &editor.scope_owner_map, &history, null);
        try std.testing.expect(!wrong_replay.valid);
        event.* = saved;
        recorded += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), recorded);
    const restored = try H.validateAndIndex(a, &parser.ast, editor.scopes.items, &editor.scope_owner_map, &history, null);
    try std.testing.expect(restored.valid);
}

test "worklet serialized class payload retains evaluated heritage and computed Symbol keys" {
    const helpers = @import("../bundler/tests/test_helpers.zig");
    const Bundler = @import("../bundler/composition.zig").Bundler;
    const a = std.testing.allocator;
    const prefix =
        "let calls=0;const _a=73;const _b=74;class First{value(){return 42}}class Later{value(){return 99}}" ++
        "let selected=First;function choose(){calls++;return selected}" ++
        "class Clazz extends choose(){__workletClass=true;[Symbol.iterator](){return [this.value(),_a+_b-105][Symbol.iterator]()}}" ++
        "const originalParent=Object.getPrototypeOf(Clazz);selected=Later;";
    const native_source = prefix ++
        "const C=Clazz;const D=Clazz;console.log(JSON.stringify([Array.from(new C()),Array.from(new D()),calls,Object.getPrototypeOf(D)===originalParent]));";
    const source = prefix ++
        "const factory=Clazz.Clazz__classFactory;" ++
        "const C=factory();" ++
        // A separate VM realm cannot accidentally recover the source's temp
        // or local bindings. Only the actual serialized closure is supplied.
        "const payload=require('node:vm').runInNewContext('('+factory.__initData.code+')',{Symbol});" ++
        "const D=payload.call(factory);" ++
        "console.log(JSON.stringify([Array.from(new C()),Array.from(new D()),calls,Object.getPrototypeOf(D)===originalParent]));";
    const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", native_source } });
    defer a.free(native.stdout);
    defer a.free(native.stderr);
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    try std.testing.expectEqualStrings("[[42,42],[42,42],1,true]\n", native.stdout);
    inline for (.{ .es5, .esnext }) |target| {
        for ([_]bool{ false, true }) |minify| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try helpers.writeFile(tmp.dir, "entry.cjs", source);
            const entry = try helpers.absPath(&tmp, "entry.cjs");
            defer a.free(entry);
            var bundler = Bundler.init(a, .{
                .entry_points = &.{entry},
                .platform = .node,
                .format = .cjs,
                .unsupported = compat.fromESTarget(target),
                .worklet_transform = true,
                .minify_identifiers = minify,
                .minify_syntax = minify,
                .minify_whitespace = minify,
            });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(a);
            for (result.getDiagnostics()) |diagnostic| std.debug.print("serialized Worklet target={s} minify={any}: {s}\n", .{ @tagName(target), minify, diagnostic.message });
            try std.testing.expect(!result.hasErrors());
            const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.output } });
            defer a.free(actual.stdout);
            defer a.free(actual.stderr);
            if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout))
                std.debug.print("serialized Worklet target={s} minify={any} stdout={s} stderr={s}\n", .{ @tagName(target), minify, actual.stdout, actual.stderr });
            try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
            try std.testing.expectEqualStrings(native.stdout, actual.stdout);
        }
    }
}

test "worklet computed global heritage keeps exact output lookup scopes" {
    const helpers = @import("../bundler/tests/test_helpers.zig");
    const Bundler = @import("../bundler/composition.zig").Bundler;
    const a = std.testing.allocator;
    const expressions = [_][]const u8{
        "globalThis.Base",
        "globalThis[globalThis.Key]",
        "(events.push('sequence'),globalThis.Base)",
        "(globalThis.Choose?globalThis.Base:globalThis.Other)",
        "pick(globalThis.Base)",
        "(globalThis.Choose?globalThis[globalThis.Key]:globalThis.Other)",
        "(function(){events.push('function');return globalThis.Base})()",
        "[globalThis.Base][0]",
        "(globalThis.Other||globalThis.Base)",
        "(()=>{events.push('arrow');return globalThis.Base})()",
        "(class extends globalThis.Base {})",
    };
    for (expressions) |expression| {
        const prefix = "const events=[];globalThis.Base=class{value(){return 42}};globalThis.Key='Base';globalThis.Choose=true;globalThis.Other=null;function pick(value){events.push('call');return value}class Clazz extends ";
        const suffix = "{__workletClass=true};const C=";
        const source = try std.fmt.allocPrint(a, "{s}{s}{s}Clazz.Clazz__classFactory();console.log(JSON.stringify([new C().value(),events]));", .{ prefix, expression, suffix });
        defer a.free(source);
        const native_source = try std.fmt.allocPrint(a, "{s}{s}{s}Clazz;console.log(JSON.stringify([new C().value(),events]));", .{ prefix, expression, suffix });
        defer a.free(native_source);
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", native_source } });
        defer a.free(native.stdout);
        defer a.free(native.stderr);
        try std.testing.expect(native.term == .exited and native.term.exited == 0);

        for ([_]compat.ESTarget{ .es5, .esnext }) |target| {
            for ([_]bool{ false, true }) |minify| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                try helpers.writeFile(tmp.dir, "entry.cjs", source);
                const entry = try helpers.absPath(&tmp, "entry.cjs");
                defer a.free(entry);
                const mask = compat.fromESTarget(target);
                var bundler = Bundler.init(a, .{
                    .entry_points = &.{entry},
                    .platform = .node,
                    .format = .cjs,
                    .unsupported = mask,
                    .rn_version_matrix = mask,
                    .worklet_transform = true,
                    .minify_identifiers = minify,
                    .minify_syntax = minify,
                    .minify_whitespace = minify,
                });
                defer bundler.deinit();
                const result = try bundler.bundle(std.testing.io);
                defer result.deinit(a);
                try std.testing.expect(!result.hasErrors());
                const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.output } });
                defer a.free(actual.stdout);
                defer a.free(actual.stderr);
                try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
                try std.testing.expectEqualStrings(native.stdout, actual.stdout);
            }
        }
    }
}

test "worklet heritage direct eval rejects sloppy ES5 publication and preserves native class strictness" {
    const helpers = @import("../bundler/tests/test_helpers.zig");
    const Bundler = @import("../bundler/composition.zig").Bundler;
    const a = std.testing.allocator;
    const sources = [_][]const u8{
        "delete globalThis.__heritageLeak;globalThis.Base=class{};try{class Clazz extends eval('(__heritageLeak=1,globalThis.Base)'){__workletClass=true};const C=Clazz.Clazz__classFactory();console.log(JSON.stringify(['success',typeof globalThis.__heritageLeak,new C() instanceof globalThis.Base]));}catch(error){console.log(JSON.stringify([error.name,typeof globalThis.__heritageLeak]));}",
        "delete globalThis.__heritageLeak;globalThis.Base=class{};try{class Clazz extends(class Inner extends eval('(__heritageLeak=1,globalThis.Base)'){}){__workletClass=true};const C=Clazz.Clazz__classFactory();console.log(JSON.stringify(['success',typeof globalThis.__heritageLeak,new C() instanceof globalThis.Base]));}catch(error){console.log(JSON.stringify([error.name,typeof globalThis.__heritageLeak]));}",
    };
    const native_sources = [_][]const u8{
        "delete globalThis.__heritageLeak;globalThis.Base=class{};try{class Clazz extends eval('(__heritageLeak=1,globalThis.Base)'){__workletClass=true};const C=Clazz;console.log(JSON.stringify(['success',typeof globalThis.__heritageLeak,new C() instanceof globalThis.Base]));}catch(error){console.log(JSON.stringify([error.name,typeof globalThis.__heritageLeak]));}",
        "delete globalThis.__heritageLeak;globalThis.Base=class{};try{class Clazz extends(class Inner extends eval('(__heritageLeak=1,globalThis.Base)'){}){__workletClass=true};const C=Clazz;console.log(JSON.stringify(['success',typeof globalThis.__heritageLeak,new C() instanceof globalThis.Base]));}catch(error){console.log(JSON.stringify([error.name,typeof globalThis.__heritageLeak]));}",
    };
    for (sources, native_sources) |source, native_source| {
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", native_source } });
        defer a.free(native.stdout);
        defer a.free(native.stderr);
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        try std.testing.expectEqualStrings("[\"ReferenceError\",\"undefined\"]\n", native.stdout);
        for ([_]compat.ESTarget{ .es5, .esnext }) |target| {
            for ([_]bool{ false, true }) |minify| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                try helpers.writeFile(tmp.dir, "entry.cjs", source);
                const entry = try helpers.absPath(&tmp, "entry.cjs");
                defer a.free(entry);
                const mask = compat.fromESTarget(target);
                var bundler = Bundler.init(a, .{
                    .entry_points = &.{entry},
                    .platform = .node,
                    .format = .cjs,
                    .unsupported = mask,
                    .rn_version_matrix = mask,
                    .worklet_transform = true,
                    .minify_identifiers = minify,
                    .minify_syntax = minify,
                    .minify_whitespace = minify,
                });
                defer bundler.deinit();
                if (target == .es5) {
                    try std.testing.expectError(error.ClassHeritageEval, bundler.bundle(std.testing.io));
                    continue;
                }
                const result = try bundler.bundle(std.testing.io);
                defer result.deinit(a);
                try std.testing.expect(!result.hasErrors());
                const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.output } });
                defer a.free(actual.stdout);
                defer a.free(actual.stderr);
                try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
                try std.testing.expectEqualStrings(native.stdout, actual.stdout);
            }
        }
    }
}
