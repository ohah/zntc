const std = @import("std");
const helpers = @import("helpers.zig");
const e2e = helpers.e2e;
const e2eCJS = helpers.e2eCJS;
const e2eJSX = helpers.e2eJSX;
const e2eFull = helpers.e2eFull;
const e2eWithOptions = helpers.e2eWithOptions;
const e2eWithComments = helpers.e2eWithComments;
const e2eSourceMap = helpers.e2eSourceMap;
const TransformOptions = helpers.TransformOptions;
const CodegenOptions = helpers.CodegenOptions;
const ModuleFormat = @import("../options.zig").ModuleFormat;
const Scanner = helpers.Scanner;
const Parser = helpers.Parser;
const Transformer = helpers.Transformer;
const Codegen = helpers.Codegen;
const TestResult = helpers.TestResult;
const Ast = @import("../../parser/ast.zig").Ast;
const NodeIndex = @import("../../parser/ast.zig").NodeIndex;
const SemanticAnalyzer = @import("../../semantic/analyzer.zig").SemanticAnalyzer;
const Symbol = @import("../../semantic/symbol.zig").Symbol;
const LinkingMetadata = @import("../../bundler/domain/linking/linker.zig").LinkingMetadata;

fn expectNamespaceDeclarationSymbolId(
    parent_allocator: std.mem.Allocator,
    source: []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(parent_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    parser.configureFromExtension(".ts");
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    analyzer.is_ts = parser.source_mode == .ts;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    const root = try transformer.transform();
    if (try transformer.finishSemanticEdit()) |edited| {
        analyzer.applyEdit(edited);
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.node_scope_provenance = analyzer.node_scope_provenance;
    }

    const semantic_options: CodegenOptions = .{
        .semantic_symbol_ids = transformer.symbol_ids.items,
        .semantic_symbols = analyzer.symbols.items,
        .semantic_scope_maps = analyzer.scope_maps.items,
        .generated_iife_scope_owner_map = &analyzer.scope_owner_map,
        .require_generated_iife_symbols = true,
        .namespace_declaration_owners = &analyzer.namespace_declaration_owners,
    };
    {
        var valid_cg = Codegen.initWithOptions(allocator, transformer.ast, semantic_options);
        defer valid_cg.deinit();
        const output = try valid_cg.generate(root);
        try std.testing.expect(output.len > 0);
    }

    var namespace_name_count: usize = 0;
    for (transformer.ast.nodes.items) |node| {
        if (node.tag != .ts_module_declaration) continue;
        const name_idx = node.data.binary.left;
        const raw_name = @backingInt(name_idx);
        if (name_idx.isNone() or raw_name >= transformer.symbol_ids.items.len) continue;
        const saved_id = transformer.symbol_ids.items[raw_name] orelse continue;
        const saved_symbol_index: usize = @intCast(saved_id);
        namespace_name_count += 1;

        transformer.symbol_ids.items[raw_name] = null;
        {
            var missing_cg = Codegen.initWithOptions(allocator, transformer.ast, semantic_options);
            defer missing_cg.deinit();
            try std.testing.expectError(error.MissingNamespaceDeclarationSymbol, missing_cg.generate(root));
        }

        transformer.symbol_ids.items[raw_name] = std.math.maxInt(u32);
        {
            var invalid_cg = Codegen.initWithOptions(allocator, transformer.ast, semantic_options);
            defer invalid_cg.deinit();
            try std.testing.expectError(error.InvalidNamespaceDeclarationSymbol, invalid_cg.generate(root));
        }

        var foreign_source_id: ?u32 = null;
        const source_name = transformer.ast.getText(transformer.ast.getNode(name_idx).span);
        for (analyzer.symbols.items, 0..) |symbol, raw_symbol| {
            if (raw_symbol == saved_symbol_index or symbol.synthetic_kind != null or
                std.mem.eql(u8, transformer.ast.getText(symbol.name), source_name)) continue;
            foreign_source_id = @intCast(raw_symbol);
            break;
        }
        if (foreign_source_id) |foreign_id| {
            transformer.symbol_ids.items[raw_name] = foreign_id;
            var foreign_cg = Codegen.initWithOptions(allocator, transformer.ast, semantic_options);
            defer foreign_cg.deinit();
            try std.testing.expectError(error.InvalidNamespaceDeclarationSymbol, foreign_cg.generate(root));
        }

        transformer.symbol_ids.items[raw_name] = saved_id;
        var synthetic_id_found = false;
        for (analyzer.symbols.items, 0..) |symbol, raw_symbol| {
            if (symbol.synthetic_kind == null) continue;
            const saved_synthetic = analyzer.symbols.items[raw_symbol];
            analyzer.symbols.items[raw_symbol].name = analyzer.symbols.items[saved_symbol_index].name;
            transformer.symbol_ids.items[raw_name] = @intCast(raw_symbol);
            var synthetic_cg = Codegen.initWithOptions(allocator, transformer.ast, semantic_options);
            defer synthetic_cg.deinit();
            try std.testing.expectError(error.InvalidNamespaceDeclarationSymbol, synthetic_cg.generate(root));
            analyzer.symbols.items[raw_symbol] = saved_synthetic;
            synthetic_id_found = true;
            break;
        }
        try std.testing.expect(synthetic_id_found);

        const saved_symbol = analyzer.symbols.items[saved_symbol_index];
        analyzer.symbols.items[saved_symbol_index].name = .{
            .start = saved_symbol.name.end + 1,
            .end = saved_symbol.name.end,
        };
        {
            var invalid_span_cg = Codegen.initWithOptions(allocator, transformer.ast, semantic_options);
            defer invalid_span_cg.deinit();
            try std.testing.expectError(error.InvalidNamespaceDeclarationSymbol, invalid_span_cg.generate(root));
        }
        analyzer.symbols.items[saved_symbol_index] = saved_symbol;

        analyzer.symbols.items[saved_symbol_index].name = .{
            .start = saved_symbol.name.start,
            .end = @intCast(source.len + 1),
        };
        {
            var out_of_source_span_cg = Codegen.initWithOptions(allocator, transformer.ast, semantic_options);
            defer out_of_source_span_cg.deinit();
            try std.testing.expectError(error.InvalidNamespaceDeclarationSymbol, out_of_source_span_cg.generate(root));
        }
        analyzer.symbols.items[saved_symbol_index] = saved_symbol;
        transformer.symbol_ids.items[raw_name] = saved_id;
    }
    try std.testing.expect(namespace_name_count > 0);
}

test "#5956 no-linker semantic namespace declarations require exact SymbolIds across ten inputs" {
    const hostile_sources = [_][]const u8{
        "namespace LongSpace { export const value = 1; }",
        "namespace Outer { export namespace Inner { export const value = 2; } }",
        "namespace Outer.Inner { export const value = 3; }",
        "function make() { namespace Local { export const value = 4; } return Local.value; }",
        "namespace N { namespace N { export const value = 5; } export const outer = 6; }",
        "namespace Merge { export const first = 1; } namespace Merge { export const second = 2; }",
        "function Mergeable() { return 2; } namespace Mergeable { export const value = 3; }",
        "class WithNamespace { static base = 2; } namespace WithNamespace { export const value = 3; }",
        "namespace States { export enum State { Ready, Done } }",
        "namespace Root.Middle.Leaf { export const value = 9; } namespace Root.Middle.Leaf { export const next = value + 1; }",
    };
    for (hostile_sources) |source| {
        try expectNamespaceDeclarationSymbolId(std.testing.allocator, source);
    }
}

fn expectAmbiguousGeneratedIifeParameter(
    parent_allocator: std.mem.Allocator,
    source: []const u8,
    owner_kind: enum { namespace, enum_decl },
    expected_error: anyerror,
    expected_output: []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(parent_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    parser.configureFromExtension(".ts");
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    analyzer.is_ts = parser.source_mode == .ts;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    const root = try transformer.transform();
    if (try transformer.finishSemanticEdit()) |edited| {
        analyzer.applyEdit(edited);
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.node_scope_provenance = analyzer.node_scope_provenance;
    }

    const parameter_kind = switch (owner_kind) {
        .namespace => @import("../../semantic/symbol.zig").SyntheticKind.namespace_iife_parameter,
        .enum_decl => @import("../../semantic/symbol.zig").SyntheticKind.enum_iife_parameter,
    };
    var parameter_id: ?usize = null;
    for (analyzer.symbols.items, 0..) |symbol, raw| {
        if (symbol.synthetic_kind != parameter_kind) continue;
        if (parameter_id != null) return error.AmbiguousGeneratedIifeParameterFixture;
        parameter_id = raw;
    }
    const selected_parameter = parameter_id orelse return error.MissingGeneratedIifeParameterFixture;
    const owner_scope = @backingInt(analyzer.symbols.items[selected_parameter].scope_id);

    const semantic_options: CodegenOptions = .{
        .semantic_symbol_ids = transformer.symbol_ids.items,
        .semantic_symbols = analyzer.symbols.items,
        .semantic_scope_maps = analyzer.scope_maps.items,
        .generated_iife_scope_owner_map = &analyzer.scope_owner_map,
        .require_generated_iife_symbols = true,
    };
    {
        var valid_cg = Codegen.initWithOptions(allocator, transformer.ast, semantic_options);
        defer valid_cg.deinit();
        const valid_output = try valid_cg.generate(root);
        try std.testing.expect(std.mem.indexOf(u8, valid_output, expected_output) != null);
    }

    const duplicate_name = "__ambiguousGeneratedIifeParameter";
    const duplicate_name_span = try transformer.ast.addUniqueString(duplicate_name);
    var duplicate = analyzer.symbols.items[selected_parameter];
    duplicate.name = duplicate_name_span;
    duplicate.synthetic_name = duplicate_name;
    try analyzer.symbols.append(allocator, duplicate);
    const duplicate_id = analyzer.symbols.items.len - 1;
    try analyzer.scope_maps.items[owner_scope].put(allocator, duplicate_name, duplicate_id);

    var ambiguous_options = semantic_options;
    ambiguous_options.semantic_symbols = analyzer.symbols.items;
    ambiguous_options.semantic_scope_maps = analyzer.scope_maps.items;
    var ambiguous_cg = Codegen.initWithOptions(allocator, transformer.ast, ambiguous_options);
    defer ambiguous_cg.deinit();
    try std.testing.expectError(expected_error, ambiguous_cg.generate(root));
}

test "Codegen: empty program" {
    var r = try e2e(std.testing.allocator, "");
    defer r.deinit();
    try std.testing.expectEqualStrings("", r.output);
}

test "Codegen: program helper preamble stays before leading source comments" {
    var r = try e2eWithComments(
        std.testing.allocator,
        "// source comment\nconst value = 1;",
        .{ .program_preamble = "var __helper = true;\n" },
        ".js",
    );
    defer r.deinit();
    try std.testing.expectEqualStrings(
        "var __helper = true;\n// source comment\nconst value = 1;\n",
        r.output,
    );
}

test "Codegen: program helper preamble follows directives and preserves following comments" {
    var r = try e2eWithComments(
        std.testing.allocator,
        "\"use strict\";\n// body comment\nconst value = 1;",
        .{ .program_preamble = "var __helper = true;\n" },
        ".js",
    );
    defer r.deinit();
    try std.testing.expectEqualStrings(
        "\"use strict\";\nvar __helper = true;\n// body comment\nconst value = 1;\n",
        r.output,
    );
}

test "Codegen: variable declaration" {
    var r = try e2e(std.testing.allocator, "const x = 1;");
    defer r.deinit();
    try std.testing.expectEqualStrings("const x=1;", r.output);
}

test "Codegen: type stripped" {
    var r = try e2e(std.testing.allocator, "type Foo = string;");
    defer r.deinit();
    try std.testing.expectEqualStrings("", r.output);
}

test "Codegen: JS with TS stripped" {
    var r = try e2e(std.testing.allocator, "const x = 1; type Foo = string;");
    defer r.deinit();
    try std.testing.expectEqualStrings("const x=1;", r.output);
}

test "Codegen: return statement" {
    // D16: top-level return 은 module (TS spec) 에서 invalid 라 function 안으로 wrap.
    var r = try e2e(std.testing.allocator, "function f(){return;}");
    defer r.deinit();
    try std.testing.expectEqualStrings("function f(){return;}", r.output);
}

test "Codegen: enum IIFE" {
    var r = try e2e(std.testing.allocator, "enum Color { Red, Green, Blue }");
    defer r.deinit();
    try std.testing.expectEqualStrings(
        "var Color = /* @__PURE__ */ (function(Color) {\"use strict\";Color[Color[\"Red\"]=0]=\"Red\";Color[Color[\"Green\"]=1]=\"Green\";Color[Color[\"Blue\"]=2]=\"Blue\";return Color;})(Color || {});",
        r.output,
    );
}

test "Codegen: namespace IIFE" {
    var r = try e2e(std.testing.allocator, "namespace Foo { const x = 1; }");
    defer r.deinit();
    // 내부 const는 export 아니므로 Foo.x = x 없음
    try std.testing.expectEqualStrings(
        "var Foo;(function(_Foo) {\"use strict\";const x=1;})(Foo || (Foo = {}));",
        r.output,
    );
}

test "Codegen CJS: export const" {
    var r = try e2eCJS(std.testing.allocator, "export const x = 1;");
    defer r.deinit();
    try std.testing.expectEqualStrings("const x=1;exports.x=x;", r.output);
}

test "Codegen CJS: export default" {
    var r = try e2eCJS(std.testing.allocator, "export default 42;");
    defer r.deinit();
    try std.testing.expectEqualStrings("module.exports=42;", r.output);
}

test "Codegen: TS export = primitive → module.exports = primitive" {
    var r = try e2e(std.testing.allocator, "export = 42;");
    defer r.deinit();
    try std.testing.expectEqualStrings("module.exports=42;", r.output);
}

test "Codegen: TS export = identifier → module.exports = identifier" {
    var r = try e2e(std.testing.allocator,
        \\const value = 42;
        \\export = value;
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("const value=42;module.exports=value;", r.output);
}

test "Codegen: TS export = class expression → module.exports = class" {
    var r = try e2e(std.testing.allocator, "export = class Foo { greet() { return 'hi'; } };");
    defer r.deinit();
    try std.testing.expectEqualStrings("module.exports=class Foo{greet(){return\"hi\";}};", r.output);
}

test "Codegen: TS export = function expression → module.exports = function" {
    var r = try e2e(std.testing.allocator, "export = function add(a: number, b: number) { return a + b; };");
    defer r.deinit();
    try std.testing.expectEqualStrings("module.exports=function add(a,b){return a+b;};", r.output);
}

test "Codegen: TS export = require().default cherry-pick" {
    var r = try e2e(std.testing.allocator, "export = require('foo').default;");
    defer r.deinit();
    try std.testing.expectEqualStrings("module.exports=require(\"foo\").default;", r.output);
}

test "Codegen: drop debugger" {
    var r = try e2eFull(std.testing.allocator, "debugger; const x = 1;", .{ .drop_debugger = true }, .{ .minify_whitespace = true }, ".ts");
    defer r.deinit();
    try std.testing.expectEqualStrings("const x=1;", r.output);
}

test "Codegen: drop console" {
    var r = try e2eFull(std.testing.allocator, "console.log(1); const x = 1;", .{ .drop_console = true }, .{ .minify_whitespace = true }, ".ts");
    defer r.deinit();
    try std.testing.expectEqualStrings("const x=1;", r.output);
}

test "Codegen: drop console preserves required statement bodies" {
    var r = try e2eFull(
        std.testing.allocator,
        "for (var x of xs) console.log(x); while (ok) console.log(ok); if (cond) console.log('then'); else keep(); label: console.log('label'); do console.log('body'); while (ok);",
        .{ .drop_console = true },
        .{ .minify_whitespace = true },
        ".ts",
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("for(var x of xs);while(ok);if(cond);else keep();label:;do ;while(ok);", r.output);
}

test "Codegen: formatted output with tab" {
    var r = try e2eWithOptions(std.testing.allocator, "const x = 1;", .{});
    defer r.deinit();
    try std.testing.expectEqualStrings("const x = 1;\n", r.output);
}

test "Codegen: formatted output with spaces" {
    var r = try e2eWithOptions(std.testing.allocator, "const x = 1;", .{ .indent_char = .space, .indent_width = 4 });
    defer r.deinit();
    try std.testing.expectEqualStrings("const x = 1;\n", r.output);
}

test "Codegen: enum with initializer" {
    var r = try e2e(std.testing.allocator, "enum Status { Active = 1, Inactive = 0 }");
    defer r.deinit();
    try std.testing.expectEqualStrings(
        "var Status = /* @__PURE__ */ (function(Status) {\"use strict\";Status[Status[\"Active\"]=1]=\"Active\";Status[Status[\"Inactive\"]=0]=\"Inactive\";return Status;})(Status || {});",
        r.output,
    );
}

fn e2eWithSemanticSymbolNameOverride(
    backing_allocator: std.mem.Allocator,
    source: []const u8,
    original: []const u8,
    output_name: []const u8,
    ascii_only: bool,
) !TestResult {
    return e2eWithSemanticSymbolNameOverrideMode(
        backing_allocator,
        source,
        original,
        output_name,
        ascii_only,
        false,
        .esm,
    );
}

fn e2eWithModuleSemanticSymbolNameOverride(
    backing_allocator: std.mem.Allocator,
    source: []const u8,
    original: []const u8,
    output_name: []const u8,
    ascii_only: bool,
) !TestResult {
    return e2eWithSemanticSymbolNameOverrideMode(
        backing_allocator,
        source,
        original,
        output_name,
        ascii_only,
        true,
        .esm,
    );
}

fn e2eWithCjsModuleSemanticSymbolNameOverride(
    backing_allocator: std.mem.Allocator,
    source: []const u8,
    original: []const u8,
    output_name: []const u8,
    ascii_only: bool,
) !TestResult {
    return e2eWithSemanticSymbolNameOverrideMode(
        backing_allocator,
        source,
        original,
        output_name,
        ascii_only,
        true,
        .cjs,
    );
}

fn e2eWithSemanticSymbolNameOverrideMode(
    backing_allocator: std.mem.Allocator,
    source: []const u8,
    original: []const u8,
    output_name: []const u8,
    ascii_only: bool,
    is_module: bool,
    module_format: ModuleFormat,
) !TestResult {
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    errdefer arena.deinit();
    const allocator = arena.allocator();

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    if (is_module) parser.configureFromExtension(".mjs");
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    const root = try transformer.transform();

    var binding_sid: ?u32 = null;
    for (transformer.ast.nodes.items, 0..) |node, raw_idx| {
        const node_name = switch (node.tag) {
            .binding_identifier => transformer.ast.getText(node.data.string_ref),
            .identifier_reference, .import_default_specifier, .import_namespace_specifier => transformer.ast.getText(node.span),
            else => continue,
        };
        if (!std.mem.eql(u8, node_name, original)) continue;
        if (raw_idx >= transformer.symbol_ids.items.len) continue;
        binding_sid = transformer.symbol_ids.items[raw_idx] orelse continue;
        break;
    }
    const sid = binding_sid orelse return error.MissingBindingSymbol;
    var names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    try names.put(allocator, sid, output_name);

    var cg = Codegen.initWithOptions(allocator, transformer.ast, .{
        .minify_whitespace = true,
        .module_format = module_format,
        .semantic_symbol_ids = transformer.symbol_ids.items,
        .semantic_symbols = analyzer.symbols.items,
        .semantic_symbol_name_overrides = &names,
    });
    const output = try cg.generate(root);
    const ascii = try @import("../output_text.zig").rewrite(allocator, output, 0, .{ .ascii_only = ascii_only });
    return .{ .output = if (ascii) |result| result.text else output, .arena = arena };
}

test "Codegen: SymbolId output name override reaches bindings and references" {
    var r = try e2eWithSemanticSymbolNameOverride(
        std.testing.allocator,
        "let original=1;original++;",
        "original",
        "chosen",
        false,
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("let chosen=1;chosen++;", r.output);
}

test "Codegen: SymbolId output name override preserves public ESM export names" {
    const Case = struct {
        source: []const u8,
        output_name: []const u8,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{ .source = "export let original=1;export {original as publicName};", .output_name = "chosen", .expected = "let chosen=1;export {chosen as original};export {chosen as publicName};" },
        .{ .source = "export let original=1;export {original};", .output_name = "chosen", .expected = "let chosen=1;export {chosen as original};export {chosen as original};" },
        .{ .source = "export let original=1;export {original as first,original as second};", .output_name = "chosen", .expected = "let chosen=1;export {chosen as original};export {chosen as first,chosen as second};" },
        .{ .source = "export {original as publicName};export let original=1;", .output_name = "chosen", .expected = "export {chosen as publicName};let chosen=1;export {chosen as original};" },
        .{ .source = "export let original=1;export {original as chosen};", .output_name = "chosen", .expected = "let chosen=1;export {chosen as original};export {chosen};" },
        .{ .source = "export let original=1;let other=2;export {original as publicName,other as otherPublic};", .output_name = "chosen", .expected = "let chosen=1;export {chosen as original};let other=2;export {chosen as publicName,other as otherPublic};" },
        .{ .source = "export let original=1;export {original};", .output_name = "original", .expected = "export let original=1;export {original};" },
        .{ .source = "export let original=1;export {original as publicName};", .output_name = "renamedx", .expected = "let renamedx=1;export {renamedx as original};export {renamedx as publicName};" },
        .{ .source = "export let original=1;export {original as publicName};", .output_name = "oChosen", .expected = "let oChosen=1;export {oChosen as original};export {oChosen as publicName};" },
        .{ .source = "export let original=1;export {original as publicName};", .output_name = "chosenl", .expected = "let chosenl=1;export {chosenl as original};export {chosenl as publicName};" },
        .{ .source = "export let original=1;export {original as publicName} from './remote';", .output_name = "chosen", .expected = "let chosen=1;export {chosen as original};export {original as publicName} from \"./remote\";" },
    };

    for (cases) |case| {
        var r = try e2eWithModuleSemanticSymbolNameOverride(
            std.testing.allocator,
            case.source,
            "original",
            case.output_name,
            false,
        );
        defer r.deinit();
        try std.testing.expectEqualStrings(case.expected, r.output);
    }
}

test "Codegen: SymbolId output name override reaches ESM named import local" {
    var r = try e2eWithModuleSemanticSymbolNameOverride(
        std.testing.allocator,
        "import {original} from './dep';original;",
        "original",
        "chosen",
        false,
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("import {original as chosen} from \"./dep\";chosen;", r.output);
}

test "Codegen: SymbolId output name override reaches ESM default import local" {
    var r = try e2eWithModuleSemanticSymbolNameOverride(
        std.testing.allocator,
        "import original from './dep';original;",
        "original",
        "chosen",
        false,
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("import chosen from \"./dep\";chosen;", r.output);
}

test "Codegen: SymbolId output name override reaches ESM namespace import local" {
    var r = try e2eWithModuleSemanticSymbolNameOverride(
        std.testing.allocator,
        "import * as original from './dep';original.value;",
        "original",
        "chosen",
        false,
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("import * as chosen from \"./dep\";chosen.value;", r.output);
}

test "Codegen: SymbolId output name override reaches CJS named import local" {
    var r = try e2eWithCjsModuleSemanticSymbolNameOverride(
        std.testing.allocator,
        "import {original} from './dep';original;",
        "original",
        "chosen",
        false,
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("const {original:chosen}=require(\"./dep\");chosen;", r.output);
}

test "Codegen: SymbolId output name override reaches CJS default import local" {
    var r = try e2eWithCjsModuleSemanticSymbolNameOverride(
        std.testing.allocator,
        "import original from './dep';original;",
        "original",
        "chosen",
        false,
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("const chosen=require(\"./dep\").default;chosen;", r.output);
}

test "Codegen: SymbolId output name override reaches CJS namespace import local" {
    var r = try e2eWithCjsModuleSemanticSymbolNameOverride(
        std.testing.allocator,
        "import * as original from './dep';original.value;",
        "original",
        "chosen",
        false,
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("const chosen=require(\"./dep\");chosen.value;", r.output);
}

test "Codegen: SymbolId output name override follows ESM and CJS import locals" {
    const Case = struct {
        is_cjs: bool = false,
        source: []const u8,
        output_name: []const u8 = "chosen",
        expected: []const u8,
    };
    const cases = [_]Case{
        .{ .source = "import {original} from './dep';original;", .expected = "import {original as chosen} from \"./dep\";chosen;" },
        .{ .source = "import {remote as original} from './dep';original;", .expected = "import {remote as chosen} from \"./dep\";chosen;" },
        .{ .source = "import {\"odd-key\" as original} from './dep';original;", .expected = "import {\"odd-key\" as chosen} from \"./dep\";chosen;" },
        .{ .source = "import {original,other} from './dep';original;other;", .expected = "import {original as chosen,other} from \"./dep\";chosen;other;" },
        .{ .source = "import original,{other} from './dep';original;other;", .expected = "import chosen, {other} from \"./dep\";chosen;other;" },
        .{ .source = "import original from './dep';original;", .expected = "import chosen from \"./dep\";chosen;" },
        .{ .source = "import * as original from './dep';original.value;", .expected = "import * as chosen from \"./dep\";chosen.value;" },
        .{ .source = "import {original} from './dep';function f(original){return original;}original;", .expected = "import {original as chosen} from \"./dep\";function f(original){return original;}chosen;" },
        .{ .source = "import {original as local} from './dep';local;", .output_name = "original", .expected = "import {original as original} from \"./dep\";original;" },
        .{ .source = "import {original} from './dep';original;", .output_name = "renamedx", .expected = "import {original as renamedx} from \"./dep\";renamedx;" },
        .{ .source = "import {original} from './dep';original;", .output_name = "oChosen", .expected = "import {original as oChosen} from \"./dep\";oChosen;" },
        .{ .source = "import {original} from './dep';original;", .output_name = "chosenl", .expected = "import {original as chosenl} from \"./dep\";chosenl;" },
        .{ .source = "import {original} from './dep';export {original as publicName};", .expected = "import {original as chosen} from \"./dep\";export {chosen as publicName};" },
        .{ .source = "import {original} from './dep';original;", .is_cjs = true, .expected = "const {original:chosen}=require(\"./dep\");chosen;" },
        .{ .source = "import {remote as original} from './dep';original;", .is_cjs = true, .expected = "const {remote:chosen}=require(\"./dep\");chosen;" },
        .{ .source = "import {\"odd-key\" as original} from './dep';original;", .is_cjs = true, .expected = "const {\"odd-key\":chosen}=require(\"./dep\");chosen;" },
        .{ .source = "import {original,other} from './dep';original;other;", .is_cjs = true, .expected = "const {original:chosen,other}=require(\"./dep\");chosen;other;" },
        .{ .source = "import original,{other} from './dep';original;other;", .is_cjs = true, .expected = "const {\"default\":chosen,other}=require(\"./dep\");chosen;other;" },
        .{ .source = "import original from './dep';original;", .is_cjs = true, .expected = "const chosen=require(\"./dep\").default;chosen;" },
        .{ .source = "import * as original from './dep';original.value;", .is_cjs = true, .expected = "const chosen=require(\"./dep\");chosen.value;" },
        .{ .source = "import {original} from './dep';function f(original){return original;}original;", .is_cjs = true, .expected = "const {original:chosen}=require(\"./dep\");function f(original){return original;}chosen;" },
        .{ .source = "import {original} from './dep';original;", .output_name = "original", .is_cjs = true, .expected = "const {original}=require(\"./dep\");original;" },
    };

    for (cases) |case| {
        var r = if (case.is_cjs)
            try e2eWithCjsModuleSemanticSymbolNameOverride(
                std.testing.allocator,
                case.source,
                if (std.mem.startsWith(u8, case.source, "import {original as local}")) "local" else "original",
                case.output_name,
                false,
            )
        else
            try e2eWithModuleSemanticSymbolNameOverride(
                std.testing.allocator,
                case.source,
                if (std.mem.startsWith(u8, case.source, "import {original as local}")) "local" else "original",
                case.output_name,
                false,
            );
        defer r.deinit();
        try std.testing.expectEqualStrings(case.expected, r.output);
    }
}

test "Codegen: SymbolId output name override reaches CJS named export local" {
    var r = try e2eWithCjsModuleSemanticSymbolNameOverride(
        std.testing.allocator,
        "const original=1;export {original as publicName};",
        "original",
        "chosen",
        false,
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("const chosen=1;exports.publicName=chosen;", r.output);
}

test "Codegen: SymbolId output name override reaches CJS declaration export local" {
    var r = try e2eWithCjsModuleSemanticSymbolNameOverride(
        std.testing.allocator,
        "export const original=1;original;",
        "original",
        "chosen",
        false,
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("const chosen=1;exports.original=chosen;chosen;", r.output);
}

test "Codegen: SymbolId output name override follows CJS export locals" {
    const Case = struct {
        source: []const u8,
        output_name: []const u8 = "chosen",
        expected: []const u8,
    };
    const cases = [_]Case{
        .{ .source = "const original=1;export {original};", .expected = "const chosen=1;exports.original=chosen;" },
        .{ .source = "const original=1;export {original as publicName};", .expected = "const chosen=1;exports.publicName=chosen;" },
        .{ .source = "const original=1;export {original as publicName,original as otherPublic};", .expected = "const chosen=1;exports.publicName=chosen;exports.otherPublic=chosen;" },
        .{ .source = "const original=1;let other=2;export {original as publicName,other as otherPublic};", .expected = "const chosen=1;let other=2;exports.publicName=chosen;exports.otherPublic=other;" },
        .{ .source = "const original=1;export {original as chosen};", .expected = "const chosen=1;exports.chosen=chosen;" },
        .{ .source = "const original=1;export {original as publicName};", .output_name = "original", .expected = "const original=1;exports.publicName=original;" },
        .{ .source = "const original=1;export {original as publicName};", .output_name = "renamedx", .expected = "const renamedx=1;exports.publicName=renamedx;" },
        .{ .source = "const original=1;export {original as publicName};", .output_name = "oChosen", .expected = "const oChosen=1;exports.publicName=oChosen;" },
        .{ .source = "const original=1;export {original as publicName};", .output_name = "chosenl", .expected = "const chosenl=1;exports.publicName=chosenl;" },
        .{ .source = "const original=1;function f(original){return original;}export {original as publicName};f(original);", .expected = "const chosen=1;function f(original){return original;}exports.publicName=chosen;f(chosen);" },
        .{ .source = "export {original as publicName};const original=1;", .expected = "exports.publicName=chosen;const chosen=1;" },
        .{ .source = "export var original=1;original;", .expected = "var chosen=1;exports.original=chosen;chosen;" },
        .{ .source = "export let original=1;original;", .expected = "let chosen=1;exports.original=chosen;chosen;" },
        .{ .source = "export const original=1;original;", .expected = "const chosen=1;exports.original=chosen;chosen;" },
        .{ .source = "export const original=1,other=2;original;other;", .expected = "const chosen=1,other=2;exports.original=chosen;exports.other=other;chosen;other;" },
        .{ .source = "export function original(){return 1;}original();", .expected = "function chosen(){return 1;}exports.original=chosen;chosen();" },
        .{ .source = "export class original{}", .expected = "class chosen{}exports.original=chosen;" },
        .{ .source = "export const original=1;function f(original){return original;}original;", .expected = "const chosen=1;exports.original=chosen;function f(original){return original;}chosen;" },
        .{ .source = "const original=1;export {original as publicName};original;", .expected = "const chosen=1;exports.publicName=chosen;chosen;" },
        .{ .source = "const original=1;export {original as publicName};", .output_name = "oChosenl", .expected = "const oChosenl=1;exports.publicName=oChosenl;" },
    };

    for (cases) |case| {
        var r = try e2eWithCjsModuleSemanticSymbolNameOverride(
            std.testing.allocator,
            case.source,
            "original",
            case.output_name,
            false,
        );
        defer r.deinit();
        try std.testing.expectEqualStrings(case.expected, r.output);
    }
}

test "Codegen CJS: named source re-export keeps the remote property name" {
    var r = try e2eCJS(std.testing.allocator, "export {remote as publicName} from './dep';");
    defer r.deinit();
    try std.testing.expectEqualStrings("exports.publicName=require(\"./dep\").remote;", r.output);
}

test "Codegen: SymbolId output name override preserves object shorthand key" {
    var r = try e2eWithSemanticSymbolNameOverride(
        std.testing.allocator,
        "let original=1;const obj={original};",
        "original",
        "chosen",
        false,
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("let chosen=1;const obj={original:chosen};", r.output);
}

test "Codegen: SymbolId output name override preserves assignment shorthand key" {
    var r = try e2eWithSemanticSymbolNameOverride(
        std.testing.allocator,
        "let original=1;const obj={original};({original}=obj);",
        "original",
        "chosen",
        false,
    );
    defer r.deinit();
    try std.testing.expectEqualStrings(
        "let chosen=1;const obj={original:chosen};({original:chosen}=obj);",
        r.output,
    );
}

test "Codegen: SymbolId output name override preserves shorthand across hostile contexts" {
    const Case = struct {
        source: []const u8,
        output_name: []const u8,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{ .source = "let original=1;const obj={original};", .output_name = "chosen", .expected = "let chosen=1;const obj={original:chosen};" },
        .{ .source = "let original=1;const obj={nested:{original}};", .output_name = "chosen", .expected = "let chosen=1;const obj={nested:{original:chosen}};" },
        .{ .source = "let original=1;const obj=[{original}];", .output_name = "chosen", .expected = "let chosen=1;const obj=[{original:chosen}];" },
        .{ .source = "let original=1;consume({original});", .output_name = "chosen", .expected = "let chosen=1;consume({original:chosen});" },
        .{ .source = "let original=1;function make(){return {original}}", .output_name = "chosen", .expected = "let chosen=1;function make(){return{original:chosen};}" },
        .{ .source = "let original=1;const obj=flag?{original}:{fallback:0};", .output_name = "chosen", .expected = "let chosen=1;const obj=flag?{original:chosen}:{fallback:0};" },
        .{ .source = "let original=1;const obj={...base,original};", .output_name = "chosen", .expected = "let chosen=1;const obj={...base,original:chosen};" },
        .{ .source = "let original=1;const obj={original};({original}=obj);", .output_name = "chosen", .expected = "let chosen=1;const obj={original:chosen};({original:chosen}=obj);" },
        .{ .source = "let original=1;const obj={get value(){return original},original};", .output_name = "chosen", .expected = "let chosen=1;const obj={get value(){return chosen;},original:chosen};" },
        .{ .source = "let original=1;const obj={original,alias:original};", .output_name = "renamedx", .expected = "let renamedx=1;const obj={original:renamedx,alias:renamedx};" },
        .{ .source = "let original=1;const obj={original};", .output_name = "oChosen", .expected = "let oChosen=1;const obj={original:oChosen};" },
        .{ .source = "let original=1;const obj={original};", .output_name = "chosenl", .expected = "let chosenl=1;const obj={original:chosenl};" },
        .{ .source = "let original=1;const obj={original};", .output_name = "original", .expected = "let original=1;const obj={original};" },
    };

    for (cases) |case| {
        var r = try e2eWithSemanticSymbolNameOverride(
            std.testing.allocator,
            case.source,
            "original",
            case.output_name,
            false,
        );
        defer r.deinit();
        try std.testing.expectEqualStrings(case.expected, r.output);
    }
}

test "Codegen: SymbolId output name override follows identifier escaping options" {
    var r = try e2eWithSemanticSymbolNameOverride(
        std.testing.allocator,
        "let original=1;original++;",
        "original",
        "chosené",
        true,
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "chosen\\u00e9") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "é") == null);
}

fn e2eEnumWithRename(backing_allocator: std.mem.Allocator, source: []const u8, renamed: []const u8) !TestResult {
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    errdefer arena.deinit();
    const allocator = arena.allocator();

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    analyzer.is_ts = parser.source_mode == .ts;
    analyzer.is_flow = parser.is_flow;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.references = analyzer.references.items;
    const root = try transformer.transform();

    const root_node = transformer.ast.getNode(root);
    const list = root_node.data.list;
    var enum_name_idx: NodeIndex = .none;
    for (transformer.ast.extra_data.items[list.start .. list.start + list.len]) |raw_idx| {
        const stmt_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
        const stmt = transformer.ast.getNode(stmt_idx);
        if (stmt.tag == .ts_enum_declaration) {
            enum_name_idx = @fromBackingInt(@intCast(transformer.ast.extra_data.items[stmt.data.extra]));
            break;
        }
    }
    if (enum_name_idx.isNone()) return error.MissingEnumDeclaration;
    const enum_symbol_id = transformer.symbol_ids.items[@backingInt(enum_name_idx)] orelse return error.MissingEnumSymbol;

    const skip = try std.DynamicBitSet.initEmpty(allocator, transformer.ast.nodes.items.len);
    var renames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    try renames.put(allocator, enum_symbol_id, renamed);
    var md: LinkingMetadata = .{
        .skip_nodes = skip,
        .renames = renames,
        .final_exports = null,
        .symbol_ids = transformer.symbol_ids.items,
        .allocator = allocator,
    };
    defer md.deinit();

    var cg = Codegen.initWithOptions(allocator, transformer.ast, .{
        .minify_whitespace = true,
        .esm_var_assign_only = true,
        .linking_metadata = &md,
    });
    const output = try cg.generate(root);
    return .{ .output = output, .arena = arena };
}

test "Codegen: enum IIFE uses renamed binding in esm assignment mode" {
    var r = try e2eEnumWithRename(std.testing.allocator, "enum RuntimeKind { ReactNative = 1, UI = 2 }", "Tv");
    defer r.deinit();

    try std.testing.expect(std.mem.indexOf(u8, r.output, "Tv = /* @__PURE__ */") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, ")(Tv || {});") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "RuntimeKind = /* @__PURE__ */") == null);
}

fn e2eNamespaceBindingWithRename(
    backing_allocator: std.mem.Allocator,
    source: []const u8,
    original: []const u8,
    renamed: []const u8,
) !TestResult {
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    errdefer arena.deinit();
    const allocator = arena.allocator();

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    analyzer.is_ts = parser.source_mode == .ts;
    analyzer.is_flow = parser.is_flow;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.references = analyzer.references.items;
    const root = try transformer.transform();

    var renames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    var renamed_bindings: usize = 0;
    for (transformer.ast.nodes.items, 0..) |node, raw_idx| {
        if (node.tag != .binding_identifier or !std.mem.eql(u8, transformer.ast.getText(node.span), original)) continue;
        const sid = transformer.symbol_ids.items[raw_idx] orelse continue;
        try renames.put(allocator, sid, renamed);
        renamed_bindings += 1;
    }
    if (renamed_bindings != 1) return error.ExpectedUniqueBinding;

    const skip = try std.DynamicBitSet.initEmpty(allocator, transformer.ast.nodes.items.len);
    var md: LinkingMetadata = .{
        .skip_nodes = skip,
        .renames = renames,
        .final_exports = null,
        .symbol_ids = transformer.symbol_ids.items,
        .allocator = allocator,
    };
    defer md.deinit();

    var cg = Codegen.initWithOptions(allocator, transformer.ast, .{
        .minify_whitespace = true,
        .esm_var_assign_only = false,
        .linking_metadata = &md,
    });
    const output = try cg.generate(root);
    return .{ .output = output, .arena = arena };
}

test "Codegen: namespace function export follows renamed local SymbolId" {
    var r = try e2eNamespaceBindingWithRename(std.testing.allocator, "namespace N { export function original() {} }", "original", "fn");
    defer r.deinit();

    try std.testing.expect(std.mem.indexOf(u8, r.output, "function fn()") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "N.original=fn;") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "N.original=original;") == null);
}

test "Codegen: namespace destructuring export follows renamed local SymbolId" {
    var r = try e2eNamespaceBindingWithRename(std.testing.allocator, "namespace N { export const [original] = [1]; }", "original", "binding");
    defer r.deinit();

    try std.testing.expect(std.mem.indexOf(u8, r.output, "[binding]=[1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "N.original=binding;") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "N.original=original;") == null);
}

test "#4819 namespace inline value requires the matching SymbolId rename" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "const ns = 1; Object.keys(ns);";
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    analyzer.is_ts = parser.source_mode == .ts;
    analyzer.is_flow = parser.is_flow;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    const root = try transformer.transform();

    var ns_sid: ?u32 = null;
    for (transformer.ast.nodes.items, 0..) |node, raw_idx| {
        if (node.tag != .identifier_reference or !std.mem.eql(u8, transformer.ast.getText(node.span), "ns")) continue;
        ns_sid = transformer.symbol_ids.items[raw_idx];
        break;
    }
    const sid = ns_sid orelse return error.MissingNamespaceReferenceSymbol;
    const var_name = try allocator.dupe(u8, "ns_alias");
    const object_literal = try allocator.dupe(u8, "{}");
    const inline_entries = try allocator.alloc(LinkingMetadata.NsInlineObjects.Entry, 1);
    inline_entries[0] = .{
        .symbol_id = sid,
        .object_literal = object_literal,
        .var_name = var_name,
    };
    var metadata: LinkingMetadata = .{
        .skip_nodes = try std.DynamicBitSet.initEmpty(allocator, transformer.ast.nodes.items.len),
        .renames = .empty,
        .final_exports = null,
        .symbol_ids = transformer.symbol_ids.items,
        .ns_inline_objects = .{ .entries = inline_entries },
        .allocator = allocator,
    };
    defer metadata.deinit();

    var missing_cg = Codegen.initWithOptions(allocator, transformer.ast, .{ .linking_metadata = &metadata });
    try std.testing.expectError(error.MissingNamespaceInlineObjectRename, missing_cg.generate(root));

    try metadata.renames.put(allocator, sid, "wrong_alias");
    var mismatch_cg = Codegen.initWithOptions(allocator, transformer.ast, .{ .linking_metadata = &metadata });
    try std.testing.expectError(error.InvalidNamespaceInlineObjectRename, mismatch_cg.generate(root));

    try metadata.renames.put(allocator, sid, var_name);
    var valid_cg = Codegen.initWithOptions(allocator, transformer.ast, .{ .linking_metadata = &metadata });
    const output = try valid_cg.generate(root);
    try std.testing.expect(std.mem.indexOf(u8, output, "Object.keys(ns_alias)") != null);
}

test "Codegen: namespace IIFE parameter name resolves from its SymbolId" {
    const allocator = std.testing.allocator;
    var ast = Ast.init(allocator, "");
    defer ast.deinit();

    const skip_nodes = try std.DynamicBitSet.initEmpty(allocator, 0);
    var renames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    try renames.put(allocator, 0, "shortNamespace");
    var metadata: LinkingMetadata = .{
        .skip_nodes = skip_nodes,
        .renames = renames,
        .final_exports = null,
        .symbol_ids = &.{7},
        .allocator = allocator,
    };
    defer metadata.deinit();
    var names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    defer names.deinit(allocator);
    try names.put(allocator, 0, "transformNamespace");
    try names.put(allocator, 1, "mappedNamespace");

    const symbols = [_]Symbol{
        .{
            .name = .{ .start = 0, .end = 0 },
            .scope_id = @fromBackingInt(@intCast(0)),
            .origin_scope = @fromBackingInt(@intCast(0)),
            .kind = .parameter,
            .declaration_span = .{ .start = 0, .end = 0 },
            .synthetic_kind = .namespace_iife_parameter,
            .synthetic_name = "_LongNamespace",
        },
        .{
            .name = .{ .start = 0, .end = 0 },
            .scope_id = @fromBackingInt(@intCast(0)),
            .origin_scope = @fromBackingInt(@intCast(0)),
            .kind = .parameter,
            .declaration_span = .{ .start = 0, .end = 0 },
            .synthetic_kind = .namespace_iife_parameter,
            .synthetic_name = "",
        },
        .{
            .name = .{ .start = 0, .end = 0 },
            .scope_id = @fromBackingInt(@intCast(0)),
            .origin_scope = @fromBackingInt(@intCast(0)),
            .kind = .parameter,
            .declaration_span = .{ .start = 0, .end = 0 },
            .synthetic_kind = .enum_iife_parameter,
            .synthetic_name = "_EnumParameter",
        },
    };

    var cg = Codegen.initWithOptions(allocator, &ast, .{
        .linking_metadata = &metadata,
        .semantic_symbols = &symbols,
        .semantic_symbol_name_overrides = &names,
    });
    defer cg.deinit();
    try std.testing.expectEqualStrings("shortNamespace", try cg.namespacePrefixName(.{ .symbol_id = 0, .fallback_name = "stalePrefix" }));
    try std.testing.expectEqualStrings(
        "mappedNamespace",
        try cg.namespacePrefixName(.{ .symbol_id = 1, .fallback_name = "stalePrefix" }),
    );
    var malformed_symbols = symbols;
    malformed_symbols[0].kind = .variable_const;
    var malformed_cg = Codegen.initWithOptions(allocator, &ast, .{
        .linking_metadata = &metadata,
        .semantic_symbols = &malformed_symbols,
        .semantic_symbol_name_overrides = &names,
    });
    defer malformed_cg.deinit();
    try std.testing.expectError(
        error.InvalidNamespacePrefixSymbol,
        malformed_cg.namespacePrefixName(.{ .symbol_id = 0, .fallback_name = "stalePrefix" }),
    );
    try std.testing.expectError(
        error.InvalidNamespacePrefixSymbol,
        cg.namespacePrefixName(.{ .symbol_id = 2, .fallback_name = "stalePrefix" }),
    );
    try std.testing.expectError(
        error.InvalidNamespacePrefixSymbol,
        cg.namespacePrefixName(.{ .symbol_id = 3, .fallback_name = "stalePrefix" }),
    );
    try std.testing.expectEqualStrings(
        "legacyPrefix",
        try cg.namespacePrefixName(.{ .symbol_id = null, .fallback_name = "legacyPrefix" }),
    );
}

test "#4819 namespace IIFE prefix fails closed when semantic ownership lacks a SymbolId" {
    const allocator = std.testing.allocator;
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var namespace_owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer namespace_owners.deinit(allocator);
    var semantic_owner_cg = Codegen.initWithOptions(allocator, &ast, .{
        .generated_iife_scope_owner_map = &namespace_owners,
    });
    defer semantic_owner_cg.deinit();
    try std.testing.expectError(
        error.InvalidNamespacePrefixSymbol,
        semantic_owner_cg.namespacePrefixName(.{ .symbol_id = null, .fallback_name = "stalePrefix" }),
    );

    var strict_cg = Codegen.initWithOptions(allocator, &ast, .{ .require_generated_iife_symbols = true });
    defer strict_cg.deinit();
    try std.testing.expectError(
        error.InvalidNamespacePrefixSymbol,
        strict_cg.namespacePrefixName(.{ .symbol_id = null, .fallback_name = "stalePrefix" }),
    );
}

test "#4819 Codegen rejects a missing namespace declaration SymbolId in semantic output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "namespace LongSpace { export const value = 1; }";
    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    analyzer.is_ts = parser.source_mode == .ts;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    const root = try transformer.transform();
    if (try transformer.finishSemanticEdit()) |edited| {
        analyzer.applyEdit(edited);
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.node_scope_provenance = analyzer.node_scope_provenance;
    }

    var namespace_name: ?NodeIndex = null;
    for (transformer.ast.nodes.items) |node| {
        if (node.tag == .ts_module_declaration and node.data.binary.flags != 1) {
            namespace_name = node.data.binary.left;
            break;
        }
    }
    const name_idx = namespace_name orelse return error.MissingNamespaceDeclarationNode;
    const namespace_sid = transformer.getSymbolIdAt(name_idx) orelse return error.MissingNamespaceDeclarationSymbol;
    var foreign_sid: ?u32 = null;
    for (analyzer.symbols.items, 0..) |symbol, raw_sid| {
        if (symbol.synthetic_kind == null and !std.mem.eql(u8, symbol.nameText(source), "LongSpace")) {
            foreign_sid = @intCast(raw_sid);
            break;
        }
    }
    const foreign_symbol_sid = foreign_sid orelse return error.MissingNamespaceDeclarationDecoy;

    const name_raw = @backingInt(name_idx);
    var semantic_ids = try allocator.dupe(?u32, transformer.symbol_ids.items);
    const semantic_options: CodegenOptions = .{
        .semantic_symbol_ids = semantic_ids,
        .semantic_symbols = analyzer.symbols.items,
        .semantic_scope_maps = analyzer.scope_maps.items,
        .generated_iife_scope_owner_map = &analyzer.scope_owner_map,
        .require_generated_iife_symbols = true,
        .namespace_declaration_owners = &analyzer.namespace_declaration_owners,
    };
    var semantic_cg = Codegen.initWithOptions(allocator, transformer.ast, semantic_options);
    const semantic_output = try semantic_cg.generate(root);
    try std.testing.expect(std.mem.indexOf(u8, semantic_output, "var LongSpace;") != null);

    semantic_ids[name_raw] = null;
    var missing_semantic_sid_cg = Codegen.initWithOptions(allocator, transformer.ast, semantic_options);
    try std.testing.expectError(error.MissingNamespaceDeclarationSymbol, missing_semantic_sid_cg.generate(root));

    semantic_ids[name_raw] = std.math.maxInt(u32);
    var invalid_semantic_sid_cg = Codegen.initWithOptions(allocator, transformer.ast, semantic_options);
    try std.testing.expectError(error.InvalidNamespaceDeclarationSymbol, invalid_semantic_sid_cg.generate(root));

    var linked_symbol_ids = try allocator.dupe(?u32, transformer.symbol_ids.items);
    const skip_nodes = try std.DynamicBitSet.initEmpty(allocator, transformer.ast.nodes.items.len);
    var renames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    try renames.put(allocator, namespace_sid, "renamedNamespace");
    try renames.put(allocator, foreign_symbol_sid, "foreignNamespace");
    var metadata: LinkingMetadata = .{
        .skip_nodes = skip_nodes,
        .renames = renames,
        .final_exports = null,
        .symbol_ids = linked_symbol_ids,
        .allocator = allocator,
    };

    const options: CodegenOptions = .{
        .linking_metadata = &metadata,
        .semantic_symbol_ids = transformer.symbol_ids.items,
        .semantic_symbols = analyzer.symbols.items,
        .semantic_scope_maps = analyzer.scope_maps.items,
        .generated_iife_scope_owner_map = &analyzer.scope_owner_map,
        .namespace_declaration_owners = &analyzer.namespace_declaration_owners,
    };
    var valid_cg = Codegen.initWithOptions(allocator, transformer.ast, options);
    const output = try valid_cg.generate(root);
    try std.testing.expect(std.mem.indexOf(u8, output, "var renamedNamespace;") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, ")(renamedNamespace || (renamedNamespace = {}));") != null);

    linked_symbol_ids[name_raw] = null;
    var missing_sid_cg = Codegen.initWithOptions(allocator, transformer.ast, options);
    try std.testing.expectError(error.MissingNamespaceDeclarationSymbol, missing_sid_cg.generate(root));

    linked_symbol_ids[name_raw] = std.math.maxInt(u32);
    var invalid_sid_cg = Codegen.initWithOptions(allocator, transformer.ast, options);
    try std.testing.expectError(error.InvalidNamespaceDeclarationSymbol, invalid_sid_cg.generate(root));

    linked_symbol_ids[name_raw] = foreign_symbol_sid;
    var foreign_sid_cg = Codegen.initWithOptions(allocator, transformer.ast, options);
    try std.testing.expectError(error.InvalidNamespaceDeclarationSymbol, foreign_sid_cg.generate(root));
}

test "#4819 Codegen refuses to recover a missing namespace IIFE parameter from text" {
    const allocator = std.testing.allocator;
    const source = "namespace N { export let value = 1; }";
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    parser.configureFromExtension(".ts");
    _ = try parser.parse();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    const root = try transformer.transform();

    // A non-null owner map means semantic ownership was supplied. A missing
    // namespace row must fail instead of falling back to a guessed spelling.
    var missing_namespace_owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var cg = Codegen.initWithOptions(allocator, transformer.ast, .{
        .generated_iife_scope_owner_map = &missing_namespace_owners,
    });
    defer cg.deinit();
    try std.testing.expectError(error.MissingNamespaceIifeParameterSymbol, cg.generate(root));

    var no_owner_cg = Codegen.initWithOptions(allocator, transformer.ast, .{
        .require_generated_iife_symbols = true,
    });
    defer no_owner_cg.deinit();
    try std.testing.expectError(error.MissingNamespaceIifeParameterSymbol, no_owner_cg.generate(root));
}

test "#4819 Codegen rejects ambiguous namespace and enum IIFE parameter SymbolIds" {
    try expectAmbiguousGeneratedIifeParameter(
        std.testing.allocator,
        "namespace N { export let value = 1; }",
        .namespace,
        error.MissingNamespaceIifeParameterSymbol,
        "_N.value",
    );
    try expectAmbiguousGeneratedIifeParameter(
        std.testing.allocator,
        "enum Self { Self = 1 }",
        .enum_decl,
        error.MissingEnumIifeParameterSymbol,
        "_Self[",
    );
}

test "#4819 Codegen keeps namespace text fallback when semantic owners are absent" {
    const allocator = std.testing.allocator;
    const source = "namespace N { export let value = 1; }";
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    parser.configureFromExtension(".ts");
    _ = try parser.parse();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    const root = try transformer.transform();

    var cg = Codegen.init(allocator, transformer.ast);
    defer cg.deinit();
    const output = try cg.generate(root);
    try std.testing.expectEqualStrings("var N;(function(N) {N.value=1;})(N || (N = {}));\n", output);
}

test "#4819 Codegen refuses to recover a missing enum IIFE parameter from text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "enum Self { Self = 1 }";
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    parser.configureFromExtension(".ts");
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    analyzer.is_ts = parser.source_mode == .ts;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.references = analyzer.references.items;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    const root = try transformer.transform();
    if (try transformer.finishSemanticEdit()) |edited| {
        analyzer.applyEdit(edited);
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.node_scope_provenance = analyzer.node_scope_provenance;
    }

    const semantic_options: CodegenOptions = .{
        .semantic_symbol_ids = transformer.symbol_ids.items,
        .semantic_symbols = analyzer.symbols.items,
        .semantic_scope_maps = analyzer.scope_maps.items,
        .generated_iife_scope_owner_map = &analyzer.scope_owner_map,
    };
    var valid_cg = Codegen.initWithOptions(allocator, transformer.ast, semantic_options);
    defer valid_cg.deinit();
    const output = try valid_cg.generate(root);
    try std.testing.expect(std.mem.indexOf(u8, output, "(function(_Self)") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, ")(Self || {});") != null);

    var missing_enum_owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var missing_owner_options = semantic_options;
    missing_owner_options.generated_iife_scope_owner_map = &missing_enum_owners;
    var missing_owner_cg = Codegen.initWithOptions(allocator, transformer.ast, missing_owner_options);
    defer missing_owner_cg.deinit();
    try std.testing.expectError(error.MissingEnumIifeParameterSymbol, missing_owner_cg.generate(root));

    var no_owner_cg = Codegen.initWithOptions(allocator, transformer.ast, .{
        .require_generated_iife_symbols = true,
    });
    defer no_owner_cg.deinit();
    try std.testing.expectError(error.MissingEnumIifeParameterSymbol, no_owner_cg.generate(root));
}

test "#4819 Codegen keeps collision-safe enum fallback without semantic owners" {
    const allocator = std.testing.allocator;
    const source = "enum Self { Self = 1 }";
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    parser.configureFromExtension(".ts");
    _ = try parser.parse();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    const root = try transformer.transform();

    var cg = Codegen.init(allocator, transformer.ast);
    defer cg.deinit();
    const output = try cg.generate(root);
    try std.testing.expect(std.mem.indexOf(u8, output, "(function(_Self)") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, ")(Self || {});") != null);
}

test "#4819 Codegen rejects enum member symbols without their IIFE owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "const A = 41; enum E { A = 1, B = (A + 1) }";
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    parser.configureFromExtension(".ts");
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    analyzer.is_ts = parser.source_mode == .ts;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.references = analyzer.references.items;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    const root = try transformer.transform();
    if (try transformer.finishSemanticEdit()) |edited| {
        analyzer.applyEdit(edited);
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.node_scope_provenance = analyzer.node_scope_provenance;
    }

    const options: CodegenOptions = .{
        .minify_whitespace = true,
        .semantic_symbol_ids = transformer.symbol_ids.items,
        .semantic_symbols = analyzer.symbols.items,
        .semantic_scope_maps = analyzer.scope_maps.items,
        .generated_iife_scope_owner_map = &analyzer.scope_owner_map,
    };
    var valid_cg = Codegen.initWithOptions(allocator, transformer.ast, options);
    defer valid_cg.deinit();
    const output = try valid_cg.generate(root);
    try std.testing.expect(std.mem.indexOf(u8, output, "E.A+1") != null);

    const mutated_symbols = try allocator.dupe(Symbol, analyzer.symbols.items);
    var enum_member_symbol: ?usize = null;
    for (mutated_symbols, 0..) |symbol, raw| {
        if (symbol.synthetic_kind == .enum_iife_member) {
            enum_member_symbol = raw;
            break;
        }
    }
    const member_sid = enum_member_symbol orelse return error.MissingEnumIifeMemberSymbol;
    const actual_owner_sid = @backingInt(analyzer.symbols.items[member_sid].synthetic_owner_id orelse return error.MissingEnumIifeOwnerSymbol);
    mutated_symbols[member_sid].synthetic_owner_id = null;
    var mutated_options = options;
    mutated_options.semantic_symbols = mutated_symbols;
    var mutated_cg = Codegen.initWithOptions(allocator, transformer.ast, mutated_options);
    defer mutated_cg.deinit();
    try std.testing.expectError(error.InvalidEnumIifeMemberSymbol, mutated_cg.generate(root));

    mutated_symbols[member_sid].synthetic_owner_id = @fromBackingInt(@intCast(mutated_symbols.len + 1));
    var out_of_range_cg = Codegen.initWithOptions(allocator, transformer.ast, mutated_options);
    defer out_of_range_cg.deinit();
    try std.testing.expectError(error.InvalidEnumIifeMemberSymbol, out_of_range_cg.generate(root));

    var wrong_owner: ?u32 = null;
    for (mutated_symbols, 0..) |symbol, raw| {
        if (raw != member_sid and symbol.synthetic_kind != .enum_iife_parameter) {
            wrong_owner = @intCast(raw);
            break;
        }
    }
    mutated_symbols[member_sid].synthetic_owner_id = @fromBackingInt(@intCast(wrong_owner orelse return error.MissingInvalidEnumOwnerFixture));
    var wrong_kind_cg = Codegen.initWithOptions(allocator, transformer.ast, mutated_options);
    defer wrong_kind_cg.deinit();
    try std.testing.expectError(error.InvalidEnumIifeMemberSymbol, wrong_kind_cg.generate(root));

    const fake_owner_sid = mutated_symbols.len;
    const fake_owner_symbols = try allocator.alloc(Symbol, fake_owner_sid + 1);
    @memcpy(fake_owner_symbols[0..fake_owner_sid], mutated_symbols);
    // Keep scope resolution valid while corrupting only the member's direct owner identity.
    fake_owner_symbols[fake_owner_sid] = analyzer.symbols.items[actual_owner_sid];
    fake_owner_symbols[fake_owner_sid].kind = .variable_const;
    fake_owner_symbols[fake_owner_sid].synthetic_name = "_StaleEnumOwner";
    fake_owner_symbols[member_sid].synthetic_owner_id = @fromBackingInt(@intCast(fake_owner_sid));
    var wrong_owner_binding_kind_options = mutated_options;
    wrong_owner_binding_kind_options.semantic_symbols = fake_owner_symbols;
    var wrong_owner_binding_kind_cg = Codegen.initWithOptions(allocator, transformer.ast, wrong_owner_binding_kind_options);
    defer wrong_owner_binding_kind_cg.deinit();
    try std.testing.expectError(error.InvalidEnumIifeMemberSymbol, wrong_owner_binding_kind_cg.generate(root));
}

test "Codegen: const enum removed" {
    var r = try e2e(std.testing.allocator, "const enum Dir { Up, Down }");
    defer r.deinit();
    try std.testing.expectEqualStrings("", r.output);
}

// --- enum re-export (semantic analyzer에서 enum을 symbol로 등록) ---

test "Codegen: enum re-export via export specifier" {
    var r = try e2e(std.testing.allocator, "enum Direction { Up, Down }\nexport { Direction };");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Direction") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "export") != null);
}

test "Codegen: enum re-export with alias" {
    var r = try e2e(std.testing.allocator, "enum Fruit { Apple, Banana }\nexport { Fruit as FruitEnum };");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Fruit as FruitEnum") != null);
}

test "Codegen: enum default export" {
    var r = try e2e(std.testing.allocator, "enum Status { Active, Inactive }\nexport default Status;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "export default Status") != null);
}

test "Codegen: export enum declaration" {
    var r = try e2e(std.testing.allocator, "export enum Color { Red = 'RED', Green = 'GREEN' }");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "export var Color") != null);
}

test "Codegen: enum + class + var mixed re-export" {
    var r = try e2e(std.testing.allocator,
        \\enum Direction { Up, Down }
        \\class Store { constructor() {} }
        \\const name = "test";
        \\export { Direction, Store, name };
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Direction") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Store") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "name") != null);
}

test "Codegen: exported const enum keeps its declaration (#5594)" {
    var r = try e2e(std.testing.allocator, "const enum Color { Red, Green }\nexport { Color };\nexport const c = Color.Green;");
    defer r.deinit();
    // 다른 모듈이 `Color.Red` 로 읽는다 — tsc --isolatedModules·esbuild 처럼 일반 enum 으로 남기고,
    // 이 파일 안의 참조는 계속 인라인한다.
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Color[Color") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "c = 1") != null or std.mem.indexOf(u8, r.output, "c=1") != null);
}

test "Codegen: exported const enum still inlines its own self-references (#5594)" {
    // 남긴 선언의 본문에서 `E` 는 IIFE 파라미터 심볼로 해석된다 — 그래도 `E.A` 를 평가해 인라인한다.
    var r = try e2e(std.testing.allocator, "export const enum E { A = 1, B = E.A + 1 }\nexport const c = E.B;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "E[E") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "c = 2") != null or std.mem.indexOf(u8, r.output, "c=2") != null);
}

test "Codegen: local const enum is erased (#5594)" {
    var r = try e2e(std.testing.allocator, "const enum Color { Red, Green }\nexport const c = Color.Green;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Color") == null);
}

test "Codegen: string enum re-export" {
    var r = try e2e(std.testing.allocator,
        \\enum HttpMethod { Get = "GET", Post = "POST", Put = "PUT", Delete = "DELETE" }
        \\export { HttpMethod };
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "\"GET\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "\"DELETE\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "export") != null);
}

// #1564 Case 1 회귀 가드: for init 안에 중첩된 for/for-in이 끝나면서
// in_for_init 플래그를 false로 덮어쓰면, 바깥 for의 VariableDeclaration이
// 자체적으로 세미콜론을 찍어 `;;`이 중복 출력되는 문제. save/restore로 해결.
test "Codegen #1564: nested for-in inside outer for-init preserves in_for_init" {
    var r = try e2e(std.testing.allocator,
        \\for (var r, e = (function(n) { var m = {}; for (var k in n) m[k] = n[k]; return m; })({}), u = 0; !r; ) { r = true; }
    );
    defer r.deinit();
    // `;;` (for init 뒤에 세미콜론 2개) 가 절대 출력되지 않아야 한다.
    try std.testing.expect(std.mem.indexOf(u8, r.output, ";;") == null);
}

test "Codegen #1564: nested classic-for inside outer for-init preserves in_for_init" {
    var r = try e2e(std.testing.allocator,
        \\for (var a = (function() { for (var i = 0; i < 1; i++) {} return 0; })(), b = 1; a < 2; ) { a++; }
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, ";;") == null);
}

test "Codegen #1564: triple-nested for-in inside IIFE in outer for-init" {
    // 3중 중첩: outer for init → IIFE body → 인접한 두 for-in
    // 내부 for-in이 각각 종료할 때마다 in_for_init을 덮어쓰지 않아야 한다.
    var r = try e2e(std.testing.allocator,
        \\for (var r, e = (function(n) { var a = []; for (var x in n) for (var y in n[x]) a.push(x+y); return a; })({p:{q:1}}), u = 0; u < e.length; u++) { }
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, ";;") == null);
}

test "Codegen #1564: for-of inside outer for-init preserves in_for_init" {
    // for-in뿐 아니라 for-of도 같은 플래그를 사용하므로 동일 경로 회귀 확인.
    var r = try e2e(std.testing.allocator,
        \\for (var r = 0, arr = (function() { var out = []; for (var v of [1,2,3]) out.push(v); return out; })(), n = arr.length; r < n; r++) { }
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, ";;") == null);
}

test "Codegen: for-init context does not leak into nested function body" {
    var r = try e2eWithOptions(
        std.testing.allocator,
        "for (var a = function () { var b = g(); if (Object(b) === b) { return b; } return this; }, i = 0; i < 1; i++) {}",
        .{ .minify_whitespace = true, .minify_syntax = true },
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "g()return") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "var b=g();return") != null);
}

test "Codegen #1564: let/const mixed with nested for-in" {
    // `let`, `const` kind도 VariableDeclaration emit 경로를 공유하므로 동일 가드.
    var r = try e2e(std.testing.allocator,
        \\for (let r = 0, e = (function(n) { const m = {}; for (const k in n) m[k] = n[k]; return m; })({a:1}), keys = Object.keys(e); r < keys.length; r++) { }
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, ";;") == null);
}

// ============================================================
// Peephole (#1552 P3): minify_syntax — boolean 축약
// ============================================================

test "Codegen minify_syntax: true → !0, false → !1" {
    var r = try e2eWithOptions(
        std.testing.allocator,
        "const a = true; const b = false; if (a) console.log(b);",
        .{ .minify_syntax = true },
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "!0") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "!1") != null);
    // 식별자 true/false 자체가 출력에 없어야
    try std.testing.expect(std.mem.indexOf(u8, r.output, "= true") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "= false") == null);
}

test "Codegen minify_syntax off: boolean 리터럴 유지 (anti-regression)" {
    var r = try e2eWithOptions(
        std.testing.allocator,
        "const a = true;",
        .{},
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "true") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "!0") == null);
}

test "Codegen: 원본 소스의 !0/!1은 minify_syntax와 무관하게 유지" {
    // 안티 회귀: 소스가 이미 `!0`(unary_expression)이면 boolean_literal 분기를
    // 타지 않으므로 변형이 없어야 한다.
    var r = try e2eWithOptions(
        std.testing.allocator,
        "const x = !0; const y = !1;",
        .{ .minify_syntax = true },
    );
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "!0") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "!1") != null);
}

// ============================================================
// #3097: binary `+` / `-` 연산자 공백 — minify_whitespace 시 tight
//   `a + b` → `a+b`, 단 `+`/`-` 다음에 `+`/`-`/`++`/`--` 로 시작하는 RHS 가
//   오면 `++`/`--` 로 토큰이 잘못 합쳐지므로 한 칸만 삽입.
// ============================================================

test "Codegen #3097: minify 시 binary +/- tight" {
    var r = try e2e(std.testing.allocator, "var z = a + b - c;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var z=a+b-c;", r.output);
}

test "Codegen #3097: minify 시 * / 는 기존대로 tight (anti-regression)" {
    var r = try e2e(std.testing.allocator, "var z = a * b / c;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var z=a*b/c;", r.output);
}

test "Codegen #3097: + 다음 unary + 는 한 칸 (a+ +b)" {
    var r = try e2e(std.testing.allocator, "var z = a + +b;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var z=a+ +b;", r.output);
}

test "Codegen #3097: - 다음 unary - 는 한 칸 (a- -b)" {
    var r = try e2e(std.testing.allocator, "var z = a - -b;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var z=a- -b;", r.output);
}

test "Codegen #3097: + 다음 unary - 는 공백 불필요 (a+-b)" {
    var r = try e2e(std.testing.allocator, "var z = a + -b;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var z=a+-b;", r.output);
}

test "Codegen #3097: - 다음 unary + 는 공백 불필요 (a-+b)" {
    var r = try e2e(std.testing.allocator, "var z = a - +b;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var z=a-+b;", r.output);
}

test "Codegen #3097: + 다음 prefix ++ 는 한 칸 (a+ ++b)" {
    var r = try e2e(std.testing.allocator, "var z = a + ++b;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var z=a+ ++b;", r.output);
}

test "Codegen #3097: - 다음 prefix -- 는 한 칸 (a- --b)" {
    var r = try e2e(std.testing.allocator, "var z = a - --b;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var z=a- --b;", r.output);
}

test "Codegen #3097: postfix ++ 좌측은 공백 불필요 (a+++b == (a++)+b)" {
    var r = try e2e(std.testing.allocator, "var z = a++ + b;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var z=a+++b;", r.output);
}

test "Codegen #3097: 더 높은 우선순위 RHS 의 leftmost 가 unary - (a- -b*c)" {
    var r = try e2e(std.testing.allocator, "var z = a - -b * c;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var z=a- -b*c;", r.output);
}

test "Codegen #3097: non-minify 는 ` + ` 공백 유지 (anti-regression)" {
    var r = try e2eWithOptions(std.testing.allocator, "var z = a + b;", .{});
    defer r.deinit();
    try std.testing.expectEqualStrings("var z = a + b;\n", r.output);
}

// ============================================================
// #3098: const → let 다운그레이드 — minify_syntax 시 함수/블록 스코프 const 도
//   3자 `let` 으로. `using` / `await using` 은 disposal 의미가 달라 그대로.
// ============================================================

test "Codegen #3098: minify_syntax 시 const → let" {
    var r = try e2eWithOptions(std.testing.allocator, "{ const x = 1; }", .{ .minify_syntax = true });
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "let x = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "const") == null);
}

test "Codegen #4819: cloned immutable aliases survive syntax and cycle demotion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "const x = 1;");
    var parser = Parser.init(allocator, &scanner);
    _ = try parser.parse();
    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    const root = try transformer.transform();

    for (transformer.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .variable_declaration) {
            try transformer.ast.preserve_lexical_declaration_indices.append(allocator, @intCast(raw));
        }
    }

    var cloned = try @import("../../parser/ast.zig").Ast.cloneForTransformer(transformer.ast, allocator);
    try std.testing.expectEqualSlices(u32, transformer.ast.preserve_lexical_declaration_indices.items, cloned.preserve_lexical_declaration_indices.items);
    try std.testing.expect(cloned.preserve_lexical_declaration_indices.items.ptr != transformer.ast.preserve_lexical_declaration_indices.items.ptr);
    transformer.ast.preserve_lexical_declaration_indices.clearRetainingCapacity();
    var cg = Codegen.initWithOptions(allocator, &cloned, .{ .minify_whitespace = true, .minify_syntax = true, .force_var_for_cycle = true });
    const result = try cg.generate(root);
    const trimmed = std.mem.trimEnd(u8, result, "\n");
    try std.testing.expectEqualStrings("const x=1;", trimmed);
}

test "Codegen #4819: cloned lexical private storage survive syntax and cycle demotion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "let x = 1;");
    var parser = Parser.init(allocator, &scanner);
    _ = try parser.parse();
    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    const root = try transformer.transform();

    for (transformer.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .variable_declaration) {
            try transformer.ast.preserve_lexical_declaration_indices.append(allocator, @intCast(raw));
        }
    }

    var cloned = try @import("../../parser/ast.zig").Ast.cloneForTransformer(transformer.ast, allocator);
    try std.testing.expectEqualSlices(u32, transformer.ast.preserve_lexical_declaration_indices.items, cloned.preserve_lexical_declaration_indices.items);
    try std.testing.expect(cloned.preserve_lexical_declaration_indices.items.ptr != transformer.ast.preserve_lexical_declaration_indices.items.ptr);
    transformer.ast.preserve_lexical_declaration_indices.clearRetainingCapacity();
    var cg = Codegen.initWithOptions(allocator, &cloned, .{ .minify_whitespace = true, .minify_syntax = true, .force_var_for_cycle = true });
    const result = try cg.generate(root);
    const trimmed = std.mem.trimEnd(u8, result, "\n");
    try std.testing.expectEqualStrings("let x=1;", trimmed);
}

test "Codegen #3098: minify_syntax off → const 유지 (anti-regression)" {
    var r = try e2eWithOptions(std.testing.allocator, "{ const x = 1; }", .{});
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "const x = 1") != null);
}

test "Codegen #3098: let / var 는 그대로 (anti-regression)" {
    var r = try e2eWithOptions(std.testing.allocator, "{ let a = 1; var b = 2; }", .{ .minify_syntax = true });
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "let a = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "var b = 2") != null);
}

test "Codegen #3098: for-of const → let" {
    var r = try e2eWithOptions(std.testing.allocator, "for (const x of arr) console.log(x);", .{ .minify_syntax = true });
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "for (let x of arr)") != null);
}

test "Codegen #3098: using 은 const 로 안 바뀜 (그대로 using)" {
    var r = try e2eWithOptions(std.testing.allocator, "{ using x = getResource(); }", .{ .minify_syntax = true });
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "using x = getResource()") != null);
}

// ============================================================
// #3096: single-param arrow 의 불필요한 괄호 제거 — minify_whitespace 시
//   `(x) => ...` → `x => ...`. 단일 plain identifier 파라미터일 때만
//   (default / rest / destructuring / 0개 / 2개+ 는 괄호 유지).
// ============================================================

test "Codegen #3096: minify 시 single-param arrow 괄호 제거" {
    var r = try e2e(std.testing.allocator, "var f = (x) => x;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var f=x=>x;", r.output);
}

test "Codegen #3096: 이미 괄호 없는 single-param 은 그대로 (anti-regression)" {
    var r = try e2e(std.testing.allocator, "var f = x => x + 1;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var f=x=>x+1;", r.output);
}

test "Codegen #3096: 0개 파라미터는 () 유지" {
    var r = try e2e(std.testing.allocator, "var f = () => 1;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var f=()=>1;", r.output);
}

test "Codegen #3096: 2개 이상 파라미터는 () 유지" {
    var r = try e2e(std.testing.allocator, "var f = (a, b) => a;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var f=(a,b)=>a;", r.output);
}

test "Codegen #3096: rest 파라미터는 () 유지" {
    var r = try e2e(std.testing.allocator, "var f = (...args) => args;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var f=(...args)=>args;", r.output);
}

test "Codegen #3096: default 파라미터는 () 유지" {
    var r = try e2e(std.testing.allocator, "var f = (x = 1) => x;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var f=(x=1)=>x;", r.output);
}

test "Codegen #3096: destructuring 파라미터는 () 유지" {
    var r = try e2e(std.testing.allocator, "var f = ({ x }) => x;");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "f=({") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "})=>x") != null);
}

test "Codegen #3096: async single-param 은 괄호 제거하되 async 공백 유지" {
    var r = try e2e(std.testing.allocator, "var f = async (x) => x;");
    defer r.deinit();
    try std.testing.expectEqualStrings("var f=async x=>x;", r.output);
}

test "Codegen #3096: non-minify 는 (x) 유지 (anti-regression)" {
    var r = try e2eWithOptions(std.testing.allocator, "var f = (x) => x;", .{});
    defer r.deinit();
    try std.testing.expectEqualStrings("var f = (x) => x;\n", r.output);
}

// ============================================================
// #3094: single-statement block 의 불필요한 `{}` 제거 — minify_whitespace 시
//   `if(x){f()}` → `if(x)f()`. 본문이 출력되는 statement 1개뿐이고 그게
//   expression/return/throw/break/continue/debugger/var 일 때만 (let/const/class/
//   function 선언 · if/for/while 류 · 빈 block · 2개+ 는 `{}` 유지).
// ============================================================

test "Codegen #3094: if 본문 단일 statement → {} 제거" {
    var r = try e2e(std.testing.allocator, "if (a) { f(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("if(a)f();", r.output);
}

test "Codegen #3094: if/else 양쪽 단일 statement → {} 제거" {
    var r = try e2e(std.testing.allocator, "if (a) { f(); } else { g(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("if(a)f();else g();", r.output);
}

test "Codegen #3094: if/else return → return c;else return d;" {
    var r = try e2e(std.testing.allocator, "function h(){ if (a) { return 1; } else { return 2; } }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(a)return 1;else return 2;}", r.output);
}

test "Codegen #3094: var 선언은 본문으로 valid → {} 제거" {
    var r = try e2e(std.testing.allocator, "if (a) { var x = 1; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("if(a)var x=1;", r.output);
}

test "Codegen #3094: let 선언은 {} 유지 (lexical decl)" {
    var r = try e2e(std.testing.allocator, "if (a) { let x = 1; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("if(a){let x=1;}", r.output);
}

test "Codegen #3094: class 선언은 {} 유지" {
    var r = try e2e(std.testing.allocator, "if (a) { class C {} }");
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "if(a){class C") != null);
}

test "Codegen #3094: for 본문 단일 statement → {} 제거" {
    var r = try e2e(std.testing.allocator, "for (;;) { f(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("for(;;)f();", r.output);
}

test "Codegen #3094: for-of 본문 → {} 제거" {
    var r = try e2e(std.testing.allocator, "for (const x of arr) { g(x); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("for(const x of arr)g(x);", r.output);
}

test "Codegen #3094: while 본문 → {} 제거" {
    var r = try e2e(std.testing.allocator, "while (c) { f(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("while(c)f();", r.output);
}

test "Codegen #3094: 2개 이상 statement 는 {} 유지" {
    var r = try e2e(std.testing.allocator, "if (a) { f(); g(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("if(a){f();g();}", r.output);
}

test "Codegen #3094: 본문이 if statement 면 {} 유지 (dangling-else 회피, 보수적)" {
    var r = try e2e(std.testing.allocator, "if (a) { if (b) c(); } else d();");
    defer r.deinit();
    try std.testing.expectEqualStrings("if(a){if(b)c();}else d();", r.output);
}

test "Codegen #3094: 빈 block 은 {} 유지" {
    var r = try e2e(std.testing.allocator, "if (a) {}");
    defer r.deinit();
    try std.testing.expectEqualStrings("if(a){}", r.output);
}

test "Codegen #3094: throw 본문 → {} 제거" {
    var r = try e2e(std.testing.allocator, "if (a) { throw e; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("if(a)throw e;", r.output);
}

test "Codegen #3094: 중첩 — for 안 if 안 expr" {
    var r = try e2e(std.testing.allocator, "for (const x of arr) { if (x) { use(x); } }");
    defer r.deinit();
    try std.testing.expectEqualStrings("for(const x of arr){if(x)use(x);}", r.output);
}

test "Codegen #3094: non-minify 는 {} 유지 (anti-regression)" {
    var r = try e2eWithOptions(std.testing.allocator, "if (a) { f(); }", .{});
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "{") != null);
}

test "Codegen #3094: break/continue 본문 → {} 제거" {
    var r = try e2e(std.testing.allocator, "for (;;) { if (a) { break; } else { continue; } }");
    defer r.deinit();
    try std.testing.expectEqualStrings("for(;;){if(a)break;else continue;}", r.output);
}

// ============================================================
// #3095: if/return 평탄화 — minify_syntax 시 `if(c){return A}else{return B}` →
//   `return c?A:B;`. c 가 paren 없이 ?: test 자리에 올 수 있고 A/B 가 sequence
//   (comma) 가 아닐 때만. else-if 체인은 미지원 (else 분기가 다시 변환됨).
// ============================================================

fn e2eMinAll(allocator: std.mem.Allocator, source: []const u8) !helpers.TestResult {
    return e2eWithOptions(allocator, source, .{ .minify_whitespace = true, .minify_syntax = true });
}

test "Codegen #3095: if/else return block → return c?A:B" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) { return 1; } else { return 2; } }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){return c?1:2}", r.output);
}

test "Codegen #3095: bare return 양쪽도 → return c?A:B" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) return a; else return b; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){return c?a:b}", r.output);
}

test "Codegen #3095: member / logical cond 안전" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (x.y && z) return a; else return b; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){return x.y&&z?a:b}", r.output);
}

test "Codegen #3095: assignment cond 는 변환 안 함 (paren 필요)" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (a = b) return x; else return y; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(a=b)return x;else return y}", r.output);
}

test "Codegen #3095: 한쪽이 return 아니면 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) { return 1; } else { f(); } }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(c)return 1;else f()}", r.output);
}

test "Codegen #3095: return 인자 없으면 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) { return; } else { return 2; } }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(c)return;else return 2}", r.output);
}

test "Codegen #3095: else 없으면 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) { return 1; } g(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(c)return 1;g()}", r.output);
}

test "Codegen #3109: else-if return 체인 전체를 ternary 로 (right-assoc)" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (a) return 1; else if (b) return 2; else return 3; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){return a?1:b?2:3}", r.output);
}

test "Codegen #3109: return arg 가 conditional 이어도 paren 불필요" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (a) return x ? y : z; else return 1; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){return a?x?y:z:1}", r.output);
}

test "Codegen #3109: 체인 중간 cond 가 unsafe(assignment) 면 전체 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (a) return 1; else if (c = d) return 2; else return 3; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(a)return 1;else if(c=d)return 2;else return 3}", r.output);
}

test "Codegen #3109: 체인 마지막 else 가 return 아니면 전체 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (a) return 1; else if (b) return 2; else f(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(a)return 1;else if(b)return 2;else f()}", r.output);
}

test "Codegen #3095: cond 앞 leading comment 가 있어도 return ASI 안 됨 (minify_syntax only)" {
    // legal comment 는 minify_whitespace 없으면 보존되며 newline 을 끼움 → emitNode 로
    // 그대로 emit 하면 `return /*!c*/\n c?1:2` 가 되어 ASI 로 `return;` — emitNoLineTerminatorOperand 로 방지.
    var r = try e2eWithOptions(std.testing.allocator, "function h(){ if (/*! note */ c) return 1; else return 2; }", .{ .minify_syntax = true });
    defer r.deinit();
    // `return` 과 cond 사이에 newline 이 없어야 함 (ASI 방지)
    try std.testing.expect(std.mem.indexOf(u8, r.output, "return\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "?") != null);
}

test "Codegen #3095: minify_syntax off → 변환 안 함 (anti-regression)" {
    var r = try e2eWithOptions(std.testing.allocator, "function h(){ if (c) { return 1; } else { return 2; } }", .{ .minify_whitespace = true });
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(c)return 1;else return 2;}", r.output);
}

// ============================================================
// #3107: if → 논리/삼항 식 변환 — minify_syntax 시
//   `if(c){a()}else{b()}` → `c?a():b();`, `if(c){a()}` → `c&&a();`.
//   양쪽 본문이 단일 expression statement 이고 paren-safety 충족 시만.
// ============================================================

test "Codegen #3107: if/else expr → c?a():b()" {
    var r = try e2eMinAll(std.testing.allocator, "if (c) { a(); } else { b(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("c?a():b();", r.output);
}

test "Codegen #3107: bare expr 양쪽도 → c?a():b()" {
    var r = try e2eMinAll(std.testing.allocator, "if (c) a(); else b();");
    defer r.deinit();
    try std.testing.expectEqualStrings("c?a():b();", r.output);
}

test "Codegen #3107: 양쪽 assignment → c?x=1:x=2" {
    var r = try e2eMinAll(std.testing.allocator, "if (c) x = 1; else x = 2;");
    defer r.deinit();
    try std.testing.expectEqualStrings("c?x=1:x=2;", r.output);
}

test "Codegen #3107: else 없음 → c&&a()" {
    var r = try e2eMinAll(std.testing.allocator, "if (c) { a(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("c&&a();", r.output);
}

test "Codegen #3107: bare 본문 else 없음 → c&&a()" {
    var r = try e2eMinAll(std.testing.allocator, "if (x.y) a();");
    defer r.deinit();
    try std.testing.expectEqualStrings("x.y&&a();", r.output);
}

test "Codegen #3107: logical cond 은 ?: test 로는 안전 (x.y&&z?a():b())" {
    var r = try e2eMinAll(std.testing.allocator, "if (x.y && z) a(); else b();");
    defer r.deinit();
    try std.testing.expectEqualStrings("x.y&&z?a():b();", r.output);
}

test "Codegen #3107: logical cond + else 없음 은 && 변환 안 함 (paren 필요)" {
    var r = try e2eMinAll(std.testing.allocator, "if (a || b) f();");
    defer r.deinit();
    try std.testing.expectEqualStrings("if(a||b)f();", r.output);
}

test "Codegen #3107: 본문이 assignment + else 없음 은 && 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "if (c) x = 1;");
    defer r.deinit();
    try std.testing.expectEqualStrings("if(c)x=1;", r.output);
}

test "Codegen #3107: 본문이 logical expr + else 없음 은 && 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "if (c) a || b;");
    defer r.deinit();
    try std.testing.expectEqualStrings("if(c)a||b;", r.output);
}

test "Codegen #3107: if-else multi-expr block — ternary 로 합침 (S6)" {
    // S6: minify_syntax 시 if-else 의 양쪽 본문이 expression statement (single 또는
    // multi-expr block) 면 `c?(a,b):x;` ternary 로 합침. comma sequence 는 paren 보호.
    var r = try e2eMinAll(std.testing.allocator, "if (c) { a(); b(); } else { x(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("c?(a(),b()):x();", r.output);
}

test "Codegen: do-while 본문 multi-expr block — sequence unwrap + 키워드 spacing" {
    // do-while 도 emits_braces 체크에 multi-expr unwrap 가드 — 안 하면 `dof(),g();while`
    // 처럼 `do` 와 첫 식별자가 fuse → 미선언 변수 호출 (회귀 #M11).
    var r = try e2eMinAll(std.testing.allocator, "do { f(); g(); } while (c);");
    defer r.deinit();
    try std.testing.expectEqualStrings("do f(),g();while(c);", r.output);
}

test "Codegen #3107: else-if 체인 — 안쪽부터 부분 적용" {
    var r = try e2eMinAll(std.testing.allocator, "if (p) a(); else if (q) b(); else f();");
    defer r.deinit();
    try std.testing.expectEqualStrings("if(p)a();else q?b():f();", r.output);
}

test "Codegen #3107: 한쪽이 expr 아니면(return) 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) { a(); } else { return 1; } }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(c)a();else return 1}", r.output);
}

test "Codegen #3107: minify_syntax off → 변환 안 함 (anti-regression)" {
    var r = try e2eWithOptions(std.testing.allocator, "if (c) a(); else b();", .{ .minify_whitespace = true });
    defer r.deinit();
    try std.testing.expectEqualStrings("if(c)a();else b();", r.output);
}

// ============================================================
// #3111: do-while 본문 / if(true)·if(false) DCE 분기 의 single-statement {} 제거
//   (#3094 후속 — emitStatementBody 인프라 재사용).
// ============================================================

test "Codegen #3111: do-while 본문 단일 statement → {} 제거" {
    var r = try e2e(std.testing.allocator, "do { f(); } while (c);");
    defer r.deinit();
    try std.testing.expectEqualStrings("do f();while(c);", r.output);
}

test "Codegen #3111: do-while 2개 statement 면 {} 유지" {
    var r = try e2e(std.testing.allocator, "do { f(); g(); } while (c);");
    defer r.deinit();
    try std.testing.expectEqualStrings("do{f();g();}while(c);", r.output);
}

test "Codegen #3111: do-while let 본문은 {} 유지" {
    var r = try e2e(std.testing.allocator, "do { let x = 1; } while (c);");
    defer r.deinit();
    try std.testing.expectEqualStrings("do{let x=1;}while(c);", r.output);
}

test "Codegen #3111: if(true) DCE 분기 {} 제거" {
    var r = try e2e(std.testing.allocator, "if (true) { f(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("f();", r.output);
}

test "Codegen #3111: if(false)/else DCE 분기 {} 제거" {
    var r = try e2e(std.testing.allocator, "if (false) { bad(); } else { g(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("g();", r.output);
}

test "Codegen: string literal DCE decodes unicode escapes" {
    var r = try e2e(std.testing.allocator, "if (\"Ā\" !== \"\\u0100\") { console.error(\"bad\"); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("", r.output);
}

test "Codegen: string literal DCE decodes hex escapes" {
    var r = try e2e(std.testing.allocator, "if (\"\\x41\" === \"A\") { good(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("good();", r.output);
}

test "Codegen #3111: if(true) DCE 분기 let 은 {} 유지" {
    var r = try e2e(std.testing.allocator, "if (true) { let x = 1; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("{let x=1;}", r.output);
}

test "Codegen #3111: non-minify 는 do {} 유지 (anti-regression)" {
    var r = try e2eWithOptions(std.testing.allocator, "do { f(); } while (c);", .{});
    defer r.deinit();
    try std.testing.expect(std.mem.indexOf(u8, r.output, "{") != null);
}

// ============================================================
// #3110: list-level — `if(c)return A;` 바로 다음 형제가 `return B;` 면 `return c?A:B;`.
//   (early-return inversion 등 나머지 list-level 평탄화는 후속.)
// ============================================================

test "Codegen #3110: if-return + 다음 return → return c?A:B" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) return a; return b; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){return c?a:b}", r.output);
}

test "Codegen #3110: block then-branch도 → return c?A:B" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) { return a; } return b; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){return c?a:b}", r.output);
}

test "Codegen #3110: member cond" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (x.y) return 1; return 2; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){return x.y?1:2}", r.output);
}

test "Codegen #3110: assignment cond 는 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c = d) return a; return b; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(c=d)return a;return b}", r.output);
}

test "Codegen #3110: then-branch 2개 statement 면 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) { return a; x(); } return b; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(c){return a;x()}return b}", r.output);
}

test "Codegen #3110: if 에 else 가 있으면 list-level 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) return a; else d(); return b; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(c)return a;else d();return b}", r.output);
}

test "Codegen #3110: return; (인자 없음) 은 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) return; return b; }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(c)return;return b}", r.output);
}

test "Codegen #3110: 다음 형제가 return 아니면 변환 안 함" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) return a; f(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(c)return a;f()}", r.output);
}

test "Codegen #3110: return 뒤 dead code 는 그대로 (별도 DCE)" {
    var r = try e2eMinAll(std.testing.allocator, "function h(){ if (c) return a; return b; x(); }");
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){return c?a:b;x()}", r.output);
}

test "Codegen #3110: minify_syntax off → 변환 안 함 (anti-regression)" {
    var r = try e2eWithOptions(std.testing.allocator, "function h(){ if (c) return a; return b; }", .{ .minify_whitespace = true });
    defer r.deinit();
    try std.testing.expectEqualStrings("function h(){if(c)return a;return b;}", r.output);
}

test "Codegen: enum runtime prelude keeps native local declarations in ESM factories" {
    const cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "enum E{A=arguments.length}", .expected = "1 7\n" },
        .{ .source = "enum E{A=(()=>arguments.length)()}", .expected = "1 7\n" },
        .{ .source = "enum E{A=Number(arguments[0]===E)}", .expected = "1 7\n" },
        .{ .source = "enum E{A=Number((()=>arguments[0])()===E)}", .expected = "1 7\n" },
        .{ .source = "enum E{A=(arguments[0].marker=7)}", .expected = "7 7\n" },
        .{ .source = "enum E{A=Number(this===undefined)}", .expected = "1 7\n" },
        .{ .source = "enum E{A=Number((()=>this)()===undefined)}", .expected = "1 7\n" },
        .{ .source = "enum E{A=arguments.length+arguments.length}", .expected = "2 7\n" },
        .{ .source = "enum E{A=Number(arguments[0]===E),B=Number((()=>arguments[0])()===E)}", .expected = "1 7\n" },
        .{ .source = "enum E{A=Number((()=>arguments)()[0]===E)}", .expected = "1 7\n" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |minify| {
        errdefer std.debug.print("enum ESM prelude source={s} minify={}\n", .{ case.source, minify });
        const source = try std.fmt.allocPrint(std.testing.allocator, "{s}{s}", .{ case.source[0 .. case.source.len - 1], ",Z=(()=>arguments.length)()};let after=7;" });
        defer std.testing.allocator.free(source);
        var result = try e2eFull(std.testing.allocator, source, .{ .unsupported = @import("../../transformer/compat.zig").fromESTarget(.es5) }, .{ .esm_var_assign_only = true, .minify_whitespace = minify }, ".ts");
        defer result.deinit();
        // The outer factory's bindings are supplied by its hoist scan. The
        // enum's actual ordinary IIFE must still declare its own locals.
        try std.testing.expect(std.mem.indexOf(u8, result.output, "var after") == null);
        const script = try std.fmt.allocPrint(std.testing.allocator, "\"use strict\";var E,after;{s}console.log(E.A,after);", .{result.output});
        defer std.testing.allocator.free(script);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const native = try std.process.run(arena.allocator(), std.testing.io, .{ .argv = &.{ "node", "-e", script } });
        if (native.term != .exited or native.term.exited != 0 or !std.mem.eql(u8, case.expected, native.stdout))
            std.debug.print("enum ESM output={s}\nstdout={s}stderr={s}\n", .{ result.output, native.stdout, native.stderr });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        try std.testing.expectEqualStrings(case.expected, native.stdout);
    };
}

test "Codegen: folded conditional keyword operands use the actual emitted token" {
    const sources = [_][]const u8{
        "function read(){return 'number'==='function'?0:42}console.log(read());",
        "function read(){return 'number'!=='function'?42:0}console.log(read());",
        "try{throw 'number'==='function'?0:42}catch(error){console.log(error)}",
        "function read(){return 'number'==='function'?42:'ok'}console.log(read());",
        "function read(){return 'number'==='function'?0:('a'==='b'?0:42)}console.log(read());",
        "function read(){return ('a'==='a')&&42}console.log(read());",
        "function read(){return ('a'==='b')||42}console.log(read());",
        "function read(){return !('a'==='b')}console.log(read());",
        "try{throw !('a'==='b')}catch(error){console.log(error)}",
        "function read(){return (('a'==='b'?0:42),43)}console.log(read());",
        "function read(){return ((('a'==='b'?0:42)))}console.log(read());",
        "const events=[];function rhs(){events.push('rhs');return 42}function boom(){throw Error('unselected')}function read(){return 'a'==='a'?rhs():boom()}console.log(JSON.stringify([read(),events]));",
        "const events=[];function rhs(){events.push('rhs');return 7}function read(){return ('a'==='b'&&rhs())||42}console.log(JSON.stringify([read(),events]));",
        "const events=[];function left(){events.push('left');return false}function rhs(){events.push('rhs');return 42}function read(){return left()&&rhs()}console.log(JSON.stringify([read(),events]));",
        "const events=[];function read(){return !(events.push('left'),0)}console.log(JSON.stringify([read(),events]));",
        "const events=[];function rhs(){events.push('rhs');return 7}try{throw 42||rhs()}catch(error){console.log(JSON.stringify([error,events]))}",
    };
    for (sources) |source| for ([_]bool{ false, true }) |minify| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var scanner = try Scanner.init(allocator, source);
        var parser = Parser.init(allocator, &scanner);
        const root = try parser.parse();
        try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
        var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
        try analyzer.analyze();
        try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);
        var metadata: LinkingMetadata = .{
            .skip_nodes = try std.DynamicBitSet.initEmpty(allocator, parser.ast.nodes.items.len),
            .renames = .empty,
            .final_exports = null,
            .symbol_ids = analyzer.symbol_ids.items,
            .allocator = allocator,
        };
        var generator = Codegen.initWithOptions(allocator, &parser.ast, .{
            .minify_whitespace = minify,
            .linking_metadata = &metadata,
            .semantic_symbols = analyzer.symbols.items,
        });
        const output = try generator.generate(root);
        const native = try std.process.run(allocator, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
        const actual = try std.process.run(allocator, std.testing.io, .{ .argv = &.{ "node", "-e", output } });
        if (actual.term != .exited or actual.term.exited != 0)
            std.debug.print("folded conditional source={s} output={s} stderr={s}\n", .{ source, output, actual.stderr });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("", actual.stderr);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
        if (minify and std.mem.indexOf(u8, source, "'ok'") != null)
            try std.testing.expect(std.mem.indexOf(u8, output, "return(0,") != null);
    };
}

test "Codegen: folded logical values preserve operands and lazy effects" {
    const values = [_][]const u8{ "undefined", "null", "0", "''", "NaN", "false", "'truthy'", "0n", "2n", "42" };
    for ([_][]const u8{ "&&", "||", "??" }) |op| for (values) |value| for ([_]bool{ false, true }) |minify| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const source = try std.fmt.allocPrint(allocator, "const events=[];function rhs(){{events.push('rhs');return 7}}function read(){{return {s}{s}rhs()}}const value=read();console.log(JSON.stringify([typeof value,String(value),events]));", .{ value, op });
        var scanner = try Scanner.init(allocator, source);
        var parser = Parser.init(allocator, &scanner);
        const root = try parser.parse();
        try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
        var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
        try analyzer.analyze();
        try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);
        var metadata: LinkingMetadata = .{
            .skip_nodes = try std.DynamicBitSet.initEmpty(allocator, parser.ast.nodes.items.len),
            .renames = .empty,
            .final_exports = null,
            .symbol_ids = analyzer.symbol_ids.items,
            .allocator = allocator,
        };
        var generator = Codegen.initWithOptions(allocator, &parser.ast, .{ .minify_whitespace = minify, .linking_metadata = &metadata, .semantic_symbols = analyzer.symbols.items });
        const output = try generator.generate(root);
        const native = try std.process.run(allocator, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
        const actual = try std.process.run(allocator, std.testing.io, .{ .argv = &.{ "node", "-e", output } });
        if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout))
            std.debug.print("folded logical source={s} output={s} native={s} actual={s} stderr={s}\n", .{ source, output, native.stdout, actual.stdout, actual.stderr });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("", actual.stderr);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
    };
}

test "Codegen: folded values preserve GetValue and anonymous names" {
    const sources = [_][]const u8{
        "const obj={method(){return this===obj}};function other(){return 0}console.log(JSON.stringify([(true?obj.method:other)(),(true&&obj.method)()]));",
        "function run(){const hidden=42;return (true?eval:function(){})('typeof hidden')}console.log(run());",
        "function run(){const hidden=42;return (true&&eval)('typeof hidden')}console.log(run());",
        "let hits=0;const obj={get value(){hits++;return 42}};const result=delete(true?obj.value:0);console.log(JSON.stringify([result,Object.hasOwn(obj,'value'),hits]));",
        "let hits=0;const obj={get value(){hits++;return 42}};const result=delete(true&&obj.value);console.log(JSON.stringify([result,Object.hasOwn(obj,'value'),hits]));",
        "try{console.log(typeof(true?missing:0))}catch(error){console.log(error.name)}",
        "try{console.log(typeof(true&&missing))}catch(error){console.log(error.name)}",
        "const fn=true?function(){}:null;const arrow=true&&(()=>0);const Constructor=true?class{}:null;console.log(JSON.stringify([fn.name,arrow.name,Constructor.name]));",
        "const obj={method(){return this===obj}};console.log((true?obj.method:null)?.());",
        "const obj={tag(){return this===obj}};console.log((true?obj.tag:null)`text`);",
        "const Constructor=true?class{}:null;console.log(JSON.stringify([new(true?Constructor:null)() instanceof Constructor,Constructor.name]));",
    };
    for (sources) |source| for ([_]bool{ false, true }) |minify| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var scanner = try Scanner.init(allocator, source);
        var parser = Parser.init(allocator, &scanner);
        const root = try parser.parse();
        try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
        var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
        try analyzer.analyze();
        try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);
        var metadata: LinkingMetadata = .{
            .skip_nodes = try std.DynamicBitSet.initEmpty(allocator, parser.ast.nodes.items.len),
            .renames = .empty,
            .final_exports = null,
            .symbol_ids = analyzer.symbol_ids.items,
            .allocator = allocator,
        };
        var generator = Codegen.initWithOptions(allocator, &parser.ast, .{ .minify_whitespace = minify, .linking_metadata = &metadata, .semantic_symbols = analyzer.symbols.items });
        const output = try generator.generate(root);
        const native = try std.process.run(allocator, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
        const actual = try std.process.run(allocator, std.testing.io, .{ .argv = &.{ "node", "-e", output } });
        if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout))
            std.debug.print("folded GetValue source={s} output={s} native={s} actual={s} stderr={s}\n", .{ source, output, native.stdout, actual.stdout, actual.stderr });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("", actual.stderr);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
    };
}
