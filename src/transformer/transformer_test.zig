const std = @import("std");
const transformer_mod = @import("transformer.zig");
const Transformer = transformer_mod.Transformer;
const TransformOptions = transformer_mod.TransformOptions;
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const Tag = Node.Tag;
const NodeIndex = ast_mod.NodeIndex;
const Ast = ast_mod.Ast;
const Scanner = @import("../lexer/scanner.zig").Scanner;
const Parser = @import("../parser/parser.zig").Parser;
const token_mod = @import("../lexer/token.zig");
const SemanticAnalyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const Scope = @import("../semantic/scope.zig").Scope;
const Span = @import("../lexer/token.zig").Span;
const es_helpers = @import("es_helpers.zig");
const ForOf = @import("es2015_for_of.zig").ES2015ForOf(Transformer);
const import_export_mod = @import("transformer/import_export.zig");

test "define matching preserves the first matching entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "__BUILD__";
    var ast = Ast.init(allocator, source);
    const name = try ast.addString(source);
    const node: Node = .{
        .tag = .identifier_reference,
        .span = .{ .start = 0, .end = @intCast(source.len) },
        .data = .{ .string_ref = name },
    };
    const defines = [_]transformer_mod.DefineEntry{
        .{ .key = "__BUILD__", .value = "\"first\"" },
        .{ .key = "__BUILD__", .value = "\"second\"" },
    };

    try std.testing.expectEqualStrings(
        "\"first\"",
        @import("transformer/define.zig").matchedDefineValue(&ast, node, &defines).?,
    );
}

test "a define matches its key, behind a global root and with optional links, and no longer text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const defines = [_]transformer_mod.DefineEntry{
        .{ .key = "process.env.NODE_ENV", .value = "\"production\"" },
        .{ .key = "DEV", .value = "false" },
    };
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "process.env.NODE_ENV", "\"production\"" },
        .{ "process?.env?.NODE_ENV", "\"production\"" },
        .{ "globalThis.process.env.NODE_ENV", "\"production\"" },
        .{ "globalThis?.process?.env.NODE_ENV", "\"production\"" },
        .{ "window.DEV", "false" },
        .{ "self.DEV", "false" },
        .{ "DEV", "false" },
        .{ "DEVICE", null },
        .{ "process.env", null },
        .{ "process.env.NODE_ENVIRONMENT", null },
        .{ "windows.DEV", null },
        .{ "my.process.env.NODE_ENV", null },
        .{ "D", null },
    };
    for (cases) |case| {
        var ast = Ast.init(arena.allocator(), case[0]);
        const node: Node = .{
            .tag = .static_member_expression,
            .span = .{ .start = 0, .end = @intCast(case[0].len) },
            .data = .{ .extra = 0 },
        };
        const value = @import("transformer/define.zig").matchedDefineValue(&ast, node, &defines);
        if (case[1]) |expected| try std.testing.expectEqualStrings(expected, value.?) else try std.testing.expectEqual(null, value);
    }
}

test "define-use census ignores static import and export names" {
    const Case = struct {
        source: []const u8,
        key: []const u8,
        expected: bool,
    };
    const cases = [_]Case{
        .{ .source = "import { BUILD } from 'dep';", .key = "BUILD", .expected = false },
        .{ .source = "import { BUILD as localBuild } from 'dep'; console.log(localBuild);", .key = "BUILD", .expected = false },
        .{ .source = "import { build as BUILD } from 'dep'; console.log(BUILD);", .key = "BUILD", .expected = true },
        .{ .source = "const BUILD = 'source'; export { BUILD as publicBuild };", .key = "BUILD", .expected = false },
        .{ .source = "const build = 'source'; export { build as BUILD };", .key = "BUILD", .expected = false },
        .{ .source = "const build = 'source'; export { build as BUILD }; console.log(BUILD);", .key = "BUILD", .expected = true },
        .{ .source = "const BUILD = 'source'; export { BUILD as publicBuild }; console.log(BUILD);", .key = "BUILD", .expected = true },
    };
    const ast_uses_define = @import("transformer/define.zig").astUsesDefine;
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var scanner = try Scanner.init(allocator, case.source);
        defer scanner.deinit();
        var parser = Parser.init(allocator, &scanner);
        parser.configureFromExtension(".js");
        defer parser.deinit();
        _ = try parser.parse();
        try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

        const defines = [_]transformer_mod.DefineEntry{.{
            .key = case.key,
            .value = "\"production\"",
        }};
        try std.testing.expectEqual(case.expected, ast_uses_define(&parser.ast, &defines));
    }
}

test "generated lexical references reject a scope-map row owned by an outer shadow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "const shared = 1; function f() { const shared = 2; const decoy = 3; return shared; }");
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    try analyzer.analyze();

    const outer_id = analyzer.scope_maps.items[0].get("shared") orelse return error.MissingOuterShared;
    var inner_id: ?usize = null;
    for (analyzer.symbols.items, 0..) |symbol, raw| {
        if (symbol.scope_id.isNone() or symbol.scope_id.toIndex() == 0) continue;
        const scope_index = symbol.scope_id.toIndex();
        if (scope_index >= analyzer.scope_maps.items.len) continue;
        if (analyzer.scope_maps.items[scope_index].get("shared") == raw) {
            inner_id = raw;
            break;
        }
    }
    const local_id = inner_id orelse return error.MissingInnerShared;
    const local_scope = analyzer.symbols.items[local_id].scope_id;
    const decoy_id = analyzer.scope_maps.items[local_scope.toIndex()].get("decoy") orelse return error.MissingLocalDecoy;
    // Seed the source snapshot before SemanticEditor copies its scope maps.
    try analyzer.scope_maps.items[local_scope.toIndex()].put(allocator, "shared", outer_id);

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;

    const cases = [_]usize{ outer_id, decoy_id, std.math.maxInt(usize) };
    for (cases, 0..) |poisoned_id, index| {
        // A same-spelled outer owner is still lexically visible from the local
        // scope and passes checks that verify ancestry without exact ownership.
        if (index > 0) try transformer.semantic_editor.?.scope_maps.items[local_scope.toIndex()].put(allocator, "shared", poisoned_id);
        const generated = try transformer.makeLexicalScopeRefAtScope("shared", local_scope);
        try std.testing.expectEqual(@as(?u32, @intCast(local_id)), transformer.getSymbolIdAt(generated));
        const reference = (try transformer.semantic_editor.?.referenceForNode(generated)) orelse return error.MissingGeneratedSharedReference;
        try std.testing.expectEqual(local_id, @as(usize, @backingInt(reference.symbol_id)));
        try std.testing.expectEqual(local_scope, reference.scope_id);
    }
}

test "define primitive graph safety accepts only exact values" {
    const is_safe = @import("transformer/define.zig").isGraphSafePrimitiveDefineValue;
    const safe_values = [_][]const u8{ "true", "false", "null", "undefined" };
    for (safe_values) |value| try std.testing.expect(is_safe(value));
    const rejected_values = [_][]const u8{ "True", "falsey", "0", "NaN", "globalThis.value", "(false)" };
    for (rejected_values) |value| try std.testing.expect(!is_safe(value));
}

test "unsupported compound define values are marked opaque" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "console.log(FLAG);");
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    _ = try parser.parse();

    const defines = [_]transformer_mod.DefineEntry{.{
        .key = "FLAG",
        .value = "(function (value) { return value; })(2)",
    }};
    var transformer = try Transformer.init(allocator, &parser.ast, .{ .define = &defines });
    defer transformer.deinit();
    _ = try transformer.transform();
    try std.testing.expect(transformer.has_opaque_define_replacement);
}

test "define replacement removes the exact source reference from semantic graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "const __BUILD__ = 'source'; console.log(__BUILD__);";

    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    parser.is_module = true;
    defer parser.deinit();
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    try analyzer.analyze();

    var source_reference: ?NodeIndex = null;
    var source_symbol_id: ?u32 = null;
    for (analyzer.references.items) |reference| {
        if (reference.node_index.isNone()) continue;
        const node = parser.ast.getNode(reference.node_index);
        if (node.tag != .identifier_reference or
            !std.mem.eql(u8, parser.ast.getText(node.data.string_ref), "__BUILD__")) continue;
        try std.testing.expect(source_reference == null);
        source_reference = reference.node_index;
        source_symbol_id = @backingInt(reference.symbol_id);
    }
    const replaced_reference = source_reference orelse return error.MissingDefineSourceReference;
    const symbol_id = source_symbol_id orelse return error.MissingDefineSourceSymbol;

    const defines = [_]transformer_mod.DefineEntry{
        .{ .key = "__BUILD__", .value = "\"production\"" },
    };
    var transformer = try Transformer.init(allocator, &parser.ast, .{ .define = &defines });
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;

    _ = try transformer.transform();
    const editor = if (transformer.semantic_editor) |*value| value else return error.MissingSemanticEditor;
    for (editor.references.items) |reference| {
        try std.testing.expect(reference.node_index != replaced_reference);
    }
    const edited = (try transformer.finishSemanticEdit()) orelse return error.MissingSemanticEdit;
    for (edited.references) |reference| {
        try std.testing.expect(reference.node_index != replaced_reference);
    }
    try std.testing.expectEqual(@as(u32, 0), edited.symbols.items[symbol_id].reference_count);
}

test "define undefined replacement emits void zero and removes the local edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "const undefined = 'shadowed'; const __BUILD__ = 'source'; console.log(__BUILD__);";

    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    parser.is_module = true;
    defer parser.deinit();
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    try analyzer.analyze();

    var source_reference: ?NodeIndex = null;
    var source_symbol_id: ?u32 = null;
    for (analyzer.references.items) |reference| {
        if (reference.node_index.isNone()) continue;
        const node = parser.ast.getNode(reference.node_index);
        if (node.tag != .identifier_reference or
            !std.mem.eql(u8, parser.ast.getText(node.data.string_ref), "__BUILD__")) continue;
        source_reference = reference.node_index;
        source_symbol_id = @backingInt(reference.symbol_id);
    }
    const replaced_reference = source_reference orelse return error.MissingDefineSourceReference;
    const symbol_id = source_symbol_id orelse return error.MissingDefineSourceSymbol;

    const defines = [_]transformer_mod.DefineEntry{.{ .key = "__BUILD__", .value = "undefined" }};
    var transformer = try Transformer.init(allocator, &parser.ast, .{ .define = &defines });
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    transformer.record_explicit_global_references = true;

    _ = try transformer.transform();
    const editor = if (transformer.semantic_editor) |*value| value else return error.MissingSemanticEditor;
    for (editor.references.items) |reference| {
        try std.testing.expect(reference.node_index != replaced_reference);
    }

    var generated_void_zero: ?u32 = null;
    for (transformer.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .unary_expression or node.data.extra > transformer.ast.extra_data.items.len or
            transformer.ast.extra_data.items.len - node.data.extra < 2) continue;
        const extras = transformer.ast.extra_data.items;
        if (extras[node.data.extra + 1] != @backingInt(token_mod.Kind.kw_void)) continue;
        const operand_raw = extras[node.data.extra];
        if (operand_raw >= transformer.ast.nodes.items.len) continue;
        const operand = transformer.ast.nodes.items[operand_raw];
        if (operand.tag == .numeric_literal and
            std.mem.eql(u8, transformer.ast.getText(operand.span), "0"))
        {
            generated_void_zero = @intCast(raw);
            break;
        }
    }
    const void_zero_raw = generated_void_zero orelse return error.MissingDefineVoidZeroNode;
    try std.testing.expect(transformer.symbol_ids.items[void_zero_raw] == null);
    try std.testing.expectEqual(@as(usize, 0), transformer.explicit_global_reference_nodes.count());

    const edited = (try transformer.finishSemanticEdit()) orelse return error.MissingSemanticEdit;
    for (edited.references) |reference| {
        try std.testing.expect(reference.node_index != replaced_reference);
    }
    try std.testing.expectEqual(@as(u32, 0), edited.symbols.items[symbol_id].reference_count);
}

test "define identifier paths attach their root to the use-site SymbolId" {
    const define_values = [_][]const u8{
        "globalThis.reader.readFlag",
        "globalThis.reader.readFlag()",
        "globalThis.reader.readFlag(argument)",
        "globalThis.reader.readFlag(argument + 1)",
        "globalThis.reader.readFlag(argument ? 1 : 2)",
        "globalThis.reader.readFlag(-argument)",
        "globalThis.reader.readFlag((argument + 1))",
        "globalThis.reader.readFlag(argument ?? 2)",
        "globalThis.reader?.readFlag(argument)",
        "globalThis.reader.readFlag?.(argument)",
        "globalThis.reader.readFlag(`v${argument}`)",
        "globalThis.reader.readFlag([argument, 2])",
        "globalThis.reader.readFlag({ value: argument })",
        "globalThis.reader.readFlag({ argument })",
        "gl\\u006fbalThis.reader.readFlag",
    };
    for (define_values) |define_value| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const source = "function read(globalThis, argument) { console.log(FLAG); }";

        var scanner = try Scanner.init(allocator, source);
        defer scanner.deinit();
        var parser = Parser.init(allocator, &scanner);
        defer parser.deinit();
        _ = try parser.parse();

        var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
        defer analyzer.deinit();
        analyzer.is_module = parser.is_module;
        analyzer.is_strict_mode = parser.is_strict_mode;
        try analyzer.analyze();

        var global_this_symbol: ?u32 = null;
        var argument_symbol: ?u32 = null;
        var replacement_span: ?Span = null;
        for (analyzer.symbols.items, 0..) |symbol, raw| {
            const name = parser.ast.getText(symbol.name);
            if (std.mem.eql(u8, name, "globalThis")) global_this_symbol = @intCast(raw);
            if (std.mem.eql(u8, name, "argument")) argument_symbol = @intCast(raw);
        }
        for (parser.ast.nodes.items) |node| {
            if (node.tag != .identifier_reference or
                !std.mem.eql(u8, parser.ast.getText(node.span), "FLAG")) continue;
            try std.testing.expect(replacement_span == null);
            replacement_span = node.span;
        }
        const expected_symbol = global_this_symbol orelse return error.MissingGlobalThisSymbol;
        const source_define_span = replacement_span orelse return error.MissingDefineSourceReference;

        const defines = [_]transformer_mod.DefineEntry{.{ .key = "FLAG", .value = define_value }};
        var transformer = try Transformer.init(allocator, &parser.ast, .{ .define = &defines });
        defer transformer.deinit();
        try transformer.initSymbolIds(analyzer.symbol_ids.items);
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.node_scope_provenance = analyzer.node_scope_provenance;
        transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
        transformer.namespace_member_owners = &analyzer.namespace_member_owners;
        transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
        transformer.helper_scope_map = analyzer.helper_scope_map;
        transformer.unresolved_references = &analyzer.unresolved_references;
        transformer.semantic_edit_enabled = true;

        const output_root = try transformer.transform();
        const reachable = try @import("../parser/ast_walk.zig").collectReachableNodeIndicesFrom(
            allocator,
            transformer.ast,
            output_root,
        );
        defer allocator.free(reachable);
        var found_ordered_member_chain = false;
        var found_define_call = false;
        for (reachable) |raw| {
            const node = transformer.ast.nodes.items[raw];
            if (node.tag == .call_expression and node.span.start == source_define_span.start and
                node.span.end == source_define_span.end)
            {
                found_define_call = true;
            }
            if (node.tag != .static_member_expression) continue;
            const outer_extra = node.data.extra;
            if (outer_extra >= transformer.ast.extra_data.items.len or
                transformer.ast.extra_data.items.len - outer_extra < 3) continue;
            const outer_property_idx: NodeIndex = @fromBackingInt(
                @intCast(transformer.ast.extra_data.items[outer_extra + 1]),
            );
            if (outer_property_idx.isNone() or @backingInt(outer_property_idx) >= transformer.ast.nodes.items.len or
                !std.mem.eql(u8, transformer.ast.getText(transformer.ast.getNode(outer_property_idx).span), "readFlag"))
                continue;
            const reader_idx: NodeIndex = @fromBackingInt(@intCast(transformer.ast.extra_data.items[outer_extra]));
            if (reader_idx.isNone() or @backingInt(reader_idx) >= transformer.ast.nodes.items.len) continue;
            const reader = transformer.ast.getNode(reader_idx);
            if (reader.tag != .static_member_expression) continue;
            const reader_extra = reader.data.extra;
            if (reader_extra >= transformer.ast.extra_data.items.len or
                transformer.ast.extra_data.items.len - reader_extra < 3) continue;
            const reader_property_idx: NodeIndex = @fromBackingInt(
                @intCast(transformer.ast.extra_data.items[reader_extra + 1]),
            );
            if (reader_property_idx.isNone() or @backingInt(reader_property_idx) >= transformer.ast.nodes.items.len or
                !std.mem.eql(u8, transformer.ast.getText(transformer.ast.getNode(reader_property_idx).span), "reader"))
                continue;
            const root_idx: NodeIndex = @fromBackingInt(@intCast(transformer.ast.extra_data.items[reader_extra]));
            if (root_idx.isNone() or @backingInt(root_idx) >= transformer.ast.nodes.items.len) continue;
            const root_node = transformer.ast.getNode(root_idx);
            if (root_node.tag == .identifier_reference and
                std.mem.eql(u8, transformer.ast.getText(root_node.span), "globalThis"))
            {
                found_ordered_member_chain = true;
            }
        }
        try std.testing.expect(found_ordered_member_chain);
        try std.testing.expectEqual(std.mem.indexOfScalar(u8, define_value, '(') != null, found_define_call);
        const edited = (try transformer.finishSemanticEdit()) orelse return error.MissingSemanticEdit;
        var found_generated_root = false;
        for (edited.references) |reference| {
            if (@backingInt(reference.symbol_id) != expected_symbol) continue;
            const ref_node = transformer.ast.getNode(reference.node_index);
            if (ref_node.tag != .identifier_reference or
                !std.mem.eql(u8, transformer.ast.getText(ref_node.span), "globalThis")) continue;
            found_generated_root = true;
        }
        try std.testing.expect(found_generated_root);
        try std.testing.expectEqual(@as(u32, 1), edited.symbols.items[expected_symbol].reference_count);
        if (std.mem.indexOf(u8, define_value, "argument") != null) {
            const expected_argument = argument_symbol orelse return error.MissingArgumentSymbol;
            var found_generated_argument = false;
            for (edited.references) |reference| {
                if (@backingInt(reference.symbol_id) != expected_argument) continue;
                var reference_is_reachable = false;
                for (reachable) |reachable_node| {
                    if (reachable_node == @backingInt(reference.node_index)) {
                        reference_is_reachable = true;
                        break;
                    }
                }
                if (!reference_is_reachable) continue;
                const ref_node = transformer.ast.getNode(reference.node_index);
                if (ref_node.tag == .identifier_reference and
                    std.mem.eql(u8, transformer.ast.getText(ref_node.span), "argument"))
                {
                    found_generated_argument = true;
                }
            }
            try std.testing.expect(found_generated_argument);
            try std.testing.expectEqual(@as(u32, 1), edited.symbols.items[expected_argument].reference_count);
        }
    }
}

test "#4819 anonymous default class binding lookup fails closed without semantic identity" {
    var ast = Ast.init(std.testing.allocator, "");
    defer ast.deinit();
    var transformer = try Transformer.init(std.testing.allocator, &ast, .{});
    defer transformer.deinit();

    const source_class: NodeIndex = @fromBackingInt(@intCast(17));
    const generated_binding: NodeIndex = @fromBackingInt(@intCast(23));
    transformer.semantic_edit_enabled = true;
    try std.testing.expectError(
        error.MissingExactAnonymousDefaultClassBinding,
        import_export_mod.resolveLoweredAnonymousDefaultClassBinding(&transformer, source_class),
    );

    transformer.semantic_edit_enabled = false;
    try std.testing.expectEqual(
        NodeIndex.none,
        try import_export_mod.resolveLoweredAnonymousDefaultClassBinding(&transformer, source_class),
    );

    transformer.semantic_edit_enabled = true;
    try transformer.lowered_anonymous_class_export_bindings.put(
        transformer.allocator,
        @backingInt(source_class),
        @backingInt(generated_binding),
    );
    try std.testing.expectEqual(
        generated_binding,
        try import_export_mod.resolveLoweredAnonymousDefaultClassBinding(&transformer, source_class),
    );
    try std.testing.expectError(
        error.MissingExactAnonymousDefaultClassBinding,
        import_export_mod.resolveLoweredAnonymousDefaultClassBinding(&transformer, @fromBackingInt(@intCast(18))),
    );
}

test "#4819 exact output reference identity overrides copied source identity" {
    var ast = Ast.init(std.testing.allocator, "");
    defer ast.deinit();
    var transformer = try Transformer.init(std.testing.allocator, &ast, .{});
    defer transformer.deinit();
    transformer.semantic_edit_enabled = true;

    const source_span = try transformer.ast.addString("source");
    const source = try transformer.ast.addNode(.{
        .tag = .identifier_reference,
        .span = source_span,
        .data = .{ .string_ref = source_span },
    });
    const output_span = try transformer.ast.addString("output");
    const output = try transformer.ast.addNode(.{
        .tag = .identifier_reference,
        .span = output_span,
        .data = .{ .string_ref = output_span },
    });
    try transformer.symbol_ids.append(transformer.allocator, 3);
    try transformer.exact_output_ref_symbol_ids.put(
        transformer.allocator,
        @backingInt(output),
        7,
    );

    try transformer.propagateSymbolId(source, output);

    try std.testing.expectEqual(@as(?u32, 7), transformer.getSymbolIdAt(output));
    try std.testing.expectEqual(@as(?u32, @backingInt(source)), transformer.reference_origin_map.get(@backingInt(output)));
}

test "#4819 distinct synthetic bases do not reuse a reserved fallback name" {
    var ast = Ast.init(std.testing.allocator, "var _loop;");
    defer ast.deinit();
    var transformer = try Transformer.init(std.testing.allocator, &ast, .{});
    defer transformer.deinit();

    const first_span = try transformer.ast.addString("_loop");
    try std.testing.expectEqualStrings("_loop", transformer.ast.getText(first_span));
    const first = try es_helpers.makeSyntheticBinding(&transformer, first_span);
    try std.testing.expectEqualStrings("_loop2", transformer.ast.getText(transformer.ast.getNode(first).data.string_ref));

    const second_span = try transformer.ast.addString("_loop2");
    const second = try es_helpers.makeSyntheticBinding(&transformer, second_span);
    try std.testing.expectEqualStrings("_loop22", transformer.ast.getText(transformer.ast.getNode(second).data.string_ref));

    const first_again = try es_helpers.makeSyntheticBinding(&transformer, first_span);
    try std.testing.expectEqualStrings("_loop2", transformer.ast.getText(transformer.ast.getNode(first_again).data.string_ref));

    const exact_ref = try es_helpers.makeExactSyntheticRefFromSpan(&transformer, transformer.ast.getNode(first).data.string_ref);
    try std.testing.expectEqualStrings("_loop2", transformer.ast.getText(transformer.ast.getNode(exact_ref).data.string_ref));
}

test "#4819 numbered synthetic names are reserved and carried exactly" {
    var ast = Ast.init(std.testing.allocator, "function f() {}");
    defer ast.deinit();
    var transformer = try Transformer.init(std.testing.allocator, &ast, .{});
    defer transformer.deinit();

    var counter: u32 = 0;
    const first_name = try transformer.buildUniqueName("_loop", &counter);
    const second_name = try transformer.buildUniqueName("_loop", &counter);
    try std.testing.expectEqualStrings("_loop", first_name);
    try std.testing.expectEqualStrings("_loop2", second_name);
    try std.testing.expectEqualStrings("_loop22", try es_helpers.resolveSyntheticName(&transformer, second_name));

    const binding = try es_helpers.makeExactSyntheticBinding(&transformer, second_name);
    const reference = try es_helpers.makeExactSyntheticRef(&transformer, second_name);
    try std.testing.expectEqualStrings(second_name, transformer.ast.getText(transformer.ast.getNode(binding).data.string_ref));
    try std.testing.expectEqualStrings(second_name, transformer.ast.getText(transformer.ast.getNode(reference).data.string_ref));
}

test "#4819 numbered loop names avoid direct eval identifiers" {
    const source = "function f(){ eval('typeof _loop2'); }";
    var ast = Ast.init(std.testing.allocator, source);
    defer ast.deinit();
    const eval_text_start = std.mem.indexOf(u8, source, "'typeof _loop2'").?;
    const eval_text_span = Span{
        .start = @intCast(eval_text_start),
        .end = @intCast(eval_text_start + "'typeof _loop2'".len),
    };
    _ = try ast.addNode(.{
        .tag = .string_literal,
        .span = eval_text_span,
        .data = .{ .string_ref = eval_text_span },
    });

    var transformer = try Transformer.init(std.testing.allocator, &ast, .{});
    defer transformer.deinit();
    const symbol_name_start = std.mem.indexOf(u8, source, "f(").?;
    var symbols = [_]@import("../semantic/symbol.zig").Symbol{.{
        .name = .{ .start = @intCast(symbol_name_start), .end = @intCast(symbol_name_start + 1) },
        .scope_id = .none,
        .kind = .function_decl,
        .declaration_span = .EMPTY,
    }};
    transformer.symbols = &symbols;
    var scopes = [_]Scope{.{
        .parent = .none,
        .kind = .function,
        .is_strict = false,
        .subtree_has_direct_eval = true,
    }};
    transformer.scopes = &scopes;
    var unresolved: std.StringHashMapUnmanaged(void) = .empty;
    defer unresolved.deinit(std.testing.allocator);
    transformer.unresolved_references = &unresolved;

    var counter: u32 = 0;
    const scope: ScopeId = @fromBackingInt(@intCast(0));
    try std.testing.expectEqualStrings("_loop", try transformer.buildUniqueNameAvoidingDynamicEval("_loop", &counter, scope));
    try std.testing.expectEqualStrings("_loop3", try transformer.buildUniqueNameAvoidingDynamicEval("_loop", &counter, scope));
}

test "#6003 scoped synthetic resolver stays stable across dynamic-eval scopes" {
    const names = [_][]const u8{
        "_newTarget", "_super",     "_state",    "_loop", "_ret",
        "_obj",       "_classThis", "_metadata", "_step", "_arguments",
    };
    const suffix_blocked = [_]bool{
        false, true, false, true, false, true, false, true, false, true,
    };
    var ast = Ast.init(std.testing.allocator, "");
    defer ast.deinit();

    for (names, suffix_blocked) |name, block_suffix| {
        const base_literal = try std.fmt.allocPrint(std.testing.allocator, "'typeof {s}'", .{name});
        defer std.testing.allocator.free(base_literal);
        const base_span = try ast.addString(base_literal);
        _ = try ast.addNode(.{
            .tag = .string_literal,
            .span = base_span,
            .data = .{ .string_ref = base_span },
        });
        if (block_suffix) {
            const suffix_literal = try std.fmt.allocPrint(std.testing.allocator, "'typeof {s}2'", .{name});
            defer std.testing.allocator.free(suffix_literal);
            const suffix_span = try ast.addString(suffix_literal);
            _ = try ast.addNode(.{
                .tag = .string_literal,
                .span = suffix_span,
                .data = .{ .string_ref = suffix_span },
            });
        }
    }

    var transformer = try Transformer.init(std.testing.allocator, &ast, .{});
    defer transformer.deinit();
    var scopes = [_]Scope{
        .{ .parent = .none, .kind = .function, .is_strict = false, .subtree_has_direct_eval = false },
        .{ .parent = .none, .kind = .function, .is_strict = false, .subtree_has_direct_eval = true },
        .{ .parent = .none, .kind = .function, .is_strict = false, .subtree_has_direct_eval = true },
    };
    transformer.scopes = &scopes;
    var unresolved: std.StringHashMapUnmanaged(void) = .empty;
    defer unresolved.deinit(std.testing.allocator);
    transformer.unresolved_references = &unresolved;

    const plain_scope: ScopeId = @fromBackingInt(0);
    const dynamic_scope: ScopeId = @fromBackingInt(1);
    const second_dynamic_scope: ScopeId = @fromBackingInt(2);
    for (names, suffix_blocked) |name, block_suffix| {
        const first = try es_helpers.resolveSyntheticNameAvoidingDynamicEval(&transformer, name, plain_scope);
        const dynamic = try es_helpers.resolveSyntheticNameAvoidingDynamicEval(&transformer, name, dynamic_scope);
        const dynamic_again = try es_helpers.resolveSyntheticNameAvoidingDynamicEval(&transformer, name, dynamic_scope);
        const module_wide = try es_helpers.resolveSyntheticName(&transformer, name);
        const second_dynamic = try es_helpers.resolveSyntheticNameAvoidingDynamicEval(&transformer, name, second_dynamic_scope);
        const first_again = try es_helpers.resolveSyntheticNameAvoidingDynamicEval(&transformer, name, plain_scope);
        var expected_buf: [64]u8 = undefined;
        const expected_dynamic = try std.fmt.bufPrint(&expected_buf, "{s}{d}", .{ name, if (block_suffix) @as(u8, 3) else 2 });
        var expected_second_buf: [64]u8 = undefined;
        const expected_second_dynamic = try std.fmt.bufPrint(&expected_second_buf, "{s}{d}", .{ name, if (block_suffix) @as(u8, 4) else 3 });

        try std.testing.expectEqualStrings(name, first);
        try std.testing.expectEqualStrings(expected_dynamic, dynamic);
        try std.testing.expectEqualStrings(dynamic, dynamic_again);
        try std.testing.expectEqualStrings(name, module_wide);
        try std.testing.expectEqualStrings(expected_second_dynamic, second_dynamic);
        try std.testing.expectEqualStrings(first, first_again);
    }

    var unique_counter: u32 = 1;
    try std.testing.expectEqualStrings(
        "_newTarget4",
        try es_helpers.uniqueSyntheticName(&transformer, "_newTarget", &unique_counter),
    );
}

test "#6003 dynamic resolver keeps source and unresolved names reserved per scope" {
    var ast = Ast.init(std.testing.allocator, "");
    defer ast.deinit();
    const eval_literals = [_][]const u8{ "'typeof _super4'", "'typeof _super5'" };
    for (eval_literals) |literal| {
        const span = try ast.addString(literal);
        _ = try ast.addNode(.{
            .tag = .string_literal,
            .span = span,
            .data = .{ .string_ref = span },
        });
    }
    const user_name = try ast.addString("_super");
    const user_suffix = try ast.addString("_super2");

    var transformer = try Transformer.init(std.testing.allocator, &ast, .{});
    defer transformer.deinit();
    var symbols = [_]@import("../semantic/symbol.zig").Symbol{
        .{ .name = user_name, .scope_id = .none, .kind = .function_decl, .declaration_span = .EMPTY },
        .{ .name = user_suffix, .scope_id = .none, .kind = .function_decl, .declaration_span = .EMPTY },
    };
    transformer.symbols = &symbols;
    var scopes = [_]Scope{
        .{ .parent = .none, .kind = .function, .is_strict = false, .subtree_has_direct_eval = false },
        .{ .parent = .none, .kind = .function, .is_strict = false, .subtree_has_direct_eval = true },
    };
    transformer.scopes = &scopes;
    var unresolved: std.StringHashMapUnmanaged(void) = .empty;
    defer unresolved.deinit(std.testing.allocator);
    try unresolved.put(std.testing.allocator, "_super3", {});
    transformer.unresolved_references = &unresolved;

    const plain_scope: ScopeId = @fromBackingInt(0);
    const dynamic_scope: ScopeId = @fromBackingInt(1);
    const first = try es_helpers.resolveSyntheticNameAvoidingDynamicEval(&transformer, "_super", plain_scope);
    const dynamic = try es_helpers.resolveSyntheticNameAvoidingDynamicEval(&transformer, "_super", dynamic_scope);
    const first_again = try es_helpers.resolveSyntheticNameAvoidingDynamicEval(&transformer, "_super", plain_scope);

    try std.testing.expectEqualStrings("_super4", first);
    try std.testing.expectEqualStrings("_super6", dynamic);
    try std.testing.expectEqualStrings(first, first_again);
}

fn expectUnscopedDynamicEvalNameReserved(name: []const u8, source: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".js");
    _ = try parser.parse();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();

    const resolved = try es_helpers.resolveSyntheticNameAvoidingDynamicEval(&transformer, name, .none);
    const expected = try std.fmt.allocPrint(allocator, "{s}3", .{name});
    try std.testing.expectEqualStrings(expected, resolved);
    try std.testing.expect(!try es_helpers.nameAppearsInAnyDynamicEvalString(&transformer, resolved));
}

fn expectUnscopedGeneratedDynamicEvalNameReserved(name: []const u8, source: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".js");
    _ = try parser.parse();

    var transformer = try Transformer.init(std.testing.allocator, &parser.ast, .{});
    defer transformer.deinit();

    const ordinary_name = try es_helpers.resolveGeneratedName(&transformer, name);
    try std.testing.expectEqualStrings(name, ordinary_name);
    try std.testing.expect(try es_helpers.nameAppearsInAnyDynamicEvalString(&transformer, ordinary_name));

    const resolved = try es_helpers.resolveGeneratedNameAvoidingDynamicEval(&transformer, name, .none);
    const expected = try std.fmt.allocPrint(allocator, "{s}3", .{name});
    try std.testing.expectEqualStrings(expected, resolved);
    try std.testing.expect(!try es_helpers.nameAppearsInAnyDynamicEvalString(&transformer, resolved));
    try std.testing.expectEqualStrings(resolved, try es_helpers.resolveGeneratedNameAvoidingDynamicEval(&transformer, name, .none));
    try std.testing.expectEqualStrings(resolved, try es_helpers.resolveGeneratedName(&transformer, name));
    const colliding_name = try es_helpers.resolveGeneratedName(&transformer, resolved);
    try std.testing.expect(!std.mem.eql(u8, resolved, colliding_name));
}

fn expectUnscopedUniqueDynamicEvalNameReserved(name: []const u8, source: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".js");
    _ = try parser.parse();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();

    var counter: u32 = 0;
    const resolved = try es_helpers.uniqueSyntheticNameAvoidingDynamicEval(&transformer, name, &counter, .none);
    const expected = try std.fmt.allocPrint(allocator, "{s}3", .{name});
    try std.testing.expectEqualStrings(expected, resolved);
    try std.testing.expect(!try es_helpers.nameAppearsInAnyDynamicEvalString(&transformer, resolved));
}

test "#6003 graphless synthetic resolver reserves direct-eval names module-wide" {
    const cases = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "_state", .source = "function f(){ eval('typeof _state'); eval('typeof _state2'); }" },
        .{ .name = "_super", .source = "const f = () => { eval('typeof _super'); eval('typeof _super2'); };" },
        .{ .name = "_classThis", .source = "class C { method(){ eval('typeof ' + '_classThis'); eval('typeof _classThis2'); } }" },
        .{ .name = "_metadata", .source = "const object = { method(){ eval(`typeof _metadata`); eval('typeof _metadata2'); } };" },
        .{ .name = "_step", .source = "function f(){ eval('typeof \\u005fstep'); eval('typeof _step2'); }" },
        .{ .name = "_loop", .source = "function f(){ eval(('typeof _loop')); eval('typeof _loop2'); }" },
        .{ .name = "_ret", .source = "try {} catch(error) { eval('typeof _ret'); eval('typeof _ret2'); }" },
        .{ .name = "args", .source = "class C { static { eval('typeof args'); eval('typeof args2'); } }" },
        .{ .name = "_obj", .source = "function outer(){ function inner(){ eval('typeof _obj'); eval('typeof _obj2'); } }" },
        .{ .name = "_newTarget", .source = "function* generator(){ eval('typeof _newTarget'); eval('typeof _newTarget2'); yield 0; }" },
    };

    for (cases) |case| try expectUnscopedDynamicEvalNameReserved(case.name, case.source);
}

test "#6003 graphless generated resolver reserves direct-eval names module-wide" {
    const cases = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "Escaped_withRef", .source = "function f(){ eval('typeof Escaped_\\u0077ithRef'); eval('typeof Escaped_\\u0077ithRef2'); }" },
        .{ .name = "Braced_withRef", .source = "function f(){ eval('typeof Braced_\\u{77}ithRef'); eval('typeof Braced_\\u{77}ithRef2'); }" },
        .{ .name = "Split_withRef", .source = "const f = () => { eval('typeof ' + 'Split_' + 'withRef'); eval('typeof ' + 'Split_' + 'withRef2'); };" },
        .{ .name = "Nested_withRef", .source = "function f(){ eval(('typeof Nested_' + ('with' + 'Ref'))); eval(('typeof Nested_' + ('with' + 'Ref2'))); }" },
        .{ .name = "Template_withRef", .source = "function f(){ eval(`typeof Template_${\"withRef\"}`); eval(`typeof Template_${\"withRef2\"}`); }" },
        .{ .name = "Method_withRef", .source = "const object = { method(){ eval(`typeof Method_${'withRef'}`); eval(`typeof Method_${'withRef2'}`); } };" },
        .{ .name = "Mixed_withRef", .source = "class C { method(){ eval('typeof ' + `Mixed_${\"withRef\"}`); eval('typeof ' + `Mixed_${\"withRef2\"}`); } }" },
        .{ .name = "Suffix_withRef", .source = "try { eval('typeof Suffix_\\u0077ithRef'); } catch(error) { eval('typeof Suffix_\\u0077ithRef2'); }" },
        .{ .name = "ParenTemplate_withRef", .source = "class C { static { eval((`ParenTemplate_${\"withRef\"}`)); eval((`ParenTemplate_${\"withRef2\"}`)); } }" },
        .{ .name = "TemplateExpr_withRef", .source = "function* generator(){ eval(`typeof TemplateExpr_${'with' + 'Ref'}`); eval(`typeof TemplateExpr_${'with' + 'Ref2'}`); yield 0; }" },
        .{ .name = "SourceCollision_withRef", .source = "const SourceCollision_withRef2 = 0; function f(){ eval('typeof SourceCollision_\\u0077ithRef'); }" },
    };

    for (cases) |case| try expectUnscopedGeneratedDynamicEvalNameReserved(case.name, case.source);
}

test "#6003 graphless unique-name allocator reserves direct-eval names module-wide" {
    const cases = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "_state", .source = "function f(){ eval('typeof _state'); eval('typeof _state2'); }" },
        .{ .name = "_super", .source = "const f = () => { eval('typeof _super'); eval('typeof _super2'); };" },
        .{ .name = "_classThis", .source = "class C { method(){ eval('typeof ' + '_classThis'); eval('typeof _classThis2'); } }" },
        .{ .name = "_metadata", .source = "const object = { method(){ eval(`typeof _metadata`); eval('typeof _metadata2'); } };" },
        .{ .name = "_step", .source = "function f(){ eval('typeof \\u005fstep'); eval('typeof _step2'); }" },
        .{ .name = "_loop", .source = "function f(){ eval(('typeof _loop')); eval('typeof _loop2'); }" },
        .{ .name = "_ret", .source = "try {} catch(error) { eval('typeof _ret'); eval('typeof _ret2'); }" },
        .{ .name = "args", .source = "class C { static { eval('typeof args'); eval('typeof args2'); } }" },
        .{ .name = "_obj", .source = "function outer(){ function inner(){ eval('typeof _obj'); eval('typeof _obj2'); } }" },
        .{ .name = "_newTarget", .source = "function* generator(){ eval('typeof _newTarget'); eval('typeof _newTarget2'); yield 0; }" },
    };

    for (cases) |case| try expectUnscopedUniqueDynamicEvalNameReserved(case.name, case.source);
}

test "#4819 for-of step names avoid escaped direct eval identifiers" {
    const source = "function f(){ eval('typeof \\u005fstep'); }";
    var ast = Ast.init(std.testing.allocator, source);
    defer ast.deinit();
    const eval_text_start = std.mem.indexOf(u8, source, "'typeof \\u005fstep'").?;
    const eval_text_span = Span{
        .start = @intCast(eval_text_start),
        .end = @intCast(eval_text_start + "'typeof \\u005fstep'".len),
    };
    _ = try ast.addNode(.{
        .tag = .string_literal,
        .span = eval_text_span,
        .data = .{ .string_ref = eval_text_span },
    });

    var transformer = try Transformer.init(std.testing.allocator, &ast, .{});
    defer transformer.deinit();
    const symbol_name_start = std.mem.indexOf(u8, source, "f(").?;
    var symbols = [_]@import("../semantic/symbol.zig").Symbol{.{
        .name = .{ .start = @intCast(symbol_name_start), .end = @intCast(symbol_name_start + 1) },
        .scope_id = .none,
        .kind = .function_decl,
        .declaration_span = .EMPTY,
    }};
    transformer.symbols = &symbols;
    var scopes = [_]Scope{.{
        .parent = .none,
        .kind = .function,
        .is_strict = false,
        .subtree_has_direct_eval = true,
    }};
    transformer.scopes = &scopes;
    var unresolved: std.StringHashMapUnmanaged(void) = .empty;
    defer unresolved.deinit(std.testing.allocator);
    transformer.unresolved_references = &unresolved;

    const scope: ScopeId = @fromBackingInt(@intCast(0));
    const step = try ForOf.uniqueStepName(&transformer, scope, false);
    try std.testing.expectEqualStrings("_step2", transformer.ast.getText(step));
}

test "Transformer: empty program" {
    const std_lib = @import("std");

    // 빈 프로그램: `program` 노드 하나만 있는 AST
    var old_ast = Ast.init(std_lib.testing.allocator, "");
    defer old_ast.deinit();

    const empty_list = try old_ast.addNodeList(&.{});
    _ = try old_ast.addNode(.{
        .tag = .program,
        .span = .{ .start = 0, .end = 0 },
        .data = .{ .list = empty_list },
    });

    var t = try Transformer.init(std_lib.testing.allocator, &old_ast, .{});
    defer t.deinit();

    const root = try t.transform();
    const result = t.ast.getNode(root);

    try std_lib.testing.expectEqual(Tag.program, result.tag);
    try std_lib.testing.expectEqual(@as(u32, 0), result.data.list.len);
}

test "Transformer: strip type alias declaration" {
    const std_lib = @import("std");

    // program → [type_alias_declaration]
    var old_ast = Ast.init(std_lib.testing.allocator, "type Foo = string;");
    defer old_ast.deinit();

    // type alias node — layout=.extra (strip-target, empty children)
    const type_node = try old_ast.addEmptyExtraNode(
        .ts_type_alias_declaration,
        .{ .start = 0, .end = 18 },
    );

    const list = try old_ast.addNodeList(&.{type_node});
    _ = try old_ast.addNode(.{
        .tag = .program,
        .span = .{ .start = 0, .end = 18 },
        .data = .{ .list = list },
    });

    var t = try Transformer.init(std_lib.testing.allocator, &old_ast, .{});
    defer t.deinit();

    const root = try t.transform();
    const result = t.ast.getNode(root);

    // type alias가 제거되어 빈 program
    try std_lib.testing.expectEqual(Tag.program, result.tag);
    try std_lib.testing.expectEqual(@as(u32, 0), result.data.list.len);
}

test "Transformer: preserve JS expression statement" {
    const std_lib = @import("std");

    const source = "x;";
    var old_ast = Ast.init(std_lib.testing.allocator, source);
    defer old_ast.deinit();

    // identifier_reference "x"
    const id = try old_ast.addNode(.{
        .tag = .identifier_reference,
        .span = .{ .start = 0, .end = 1 },
        .data = .{ .string_ref = .{ .start = 0, .end = 1 } },
    });

    // expression_statement
    const stmt = try old_ast.addNode(.{
        .tag = .expression_statement,
        .span = .{ .start = 0, .end = 2 },
        .data = .{ .unary = .{ .operand = id, .flags = 0 } },
    });

    // program
    const list = try old_ast.addNodeList(&.{stmt});
    _ = try old_ast.addNode(.{
        .tag = .program,
        .span = .{ .start = 0, .end = 2 },
        .data = .{ .list = list },
    });

    var t = try Transformer.init(std_lib.testing.allocator, &old_ast, .{});
    defer t.deinit();

    const root = try t.transform();
    const result = t.ast.getNode(root);

    // program에 statement 1개 보존
    try std_lib.testing.expectEqual(Tag.program, result.tag);
    try std_lib.testing.expectEqual(@as(u32, 1), result.data.list.len);
}

test "Transformer: strip ts_as_expression" {
    const std_lib = @import("std");

    const source = "x as number";
    var old_ast = Ast.init(std_lib.testing.allocator, source);
    defer old_ast.deinit();

    // "x"
    const id = try old_ast.addNode(.{
        .tag = .identifier_reference,
        .span = .{ .start = 0, .end = 1 },
        .data = .{ .string_ref = .{ .start = 0, .end = 1 } },
    });

    // "number" type
    const type_node = try old_ast.addNode(.{
        .tag = .ts_number_keyword,
        .span = .{ .start = 5, .end = 11 },
        .data = .{ .none = 0 },
    });
    _ = type_node; // 타입 노드는 as_expression의 일부이지만 operand가 아님

    // x as number → unary { operand = x }
    const as_expr = try old_ast.addNode(.{
        .tag = .ts_as_expression,
        .span = .{ .start = 0, .end = 11 },
        .data = .{ .unary = .{ .operand = id, .flags = 0 } },
    });

    // expression_statement
    const stmt = try old_ast.addNode(.{
        .tag = .expression_statement,
        .span = .{ .start = 0, .end = 11 },
        .data = .{ .unary = .{ .operand = as_expr, .flags = 0 } },
    });

    // program
    const list = try old_ast.addNodeList(&.{stmt});
    _ = try old_ast.addNode(.{
        .tag = .program,
        .span = .{ .start = 0, .end = 11 },
        .data = .{ .list = list },
    });

    var t = try Transformer.init(std_lib.testing.allocator, &old_ast, .{});
    defer t.deinit();

    const root = try t.transform();

    // program → expression_statement → identifier_reference (as 제거됨)
    const prog = t.ast.getNode(root);
    try std_lib.testing.expectEqual(Tag.program, prog.tag);
    try std_lib.testing.expectEqual(@as(u32, 1), prog.data.list.len);

    // expression_statement의 operand가 직접 identifier_reference를 가리킴
    const stmt_indices = t.ast.extra_data.items[prog.data.list.start .. prog.data.list.start + prog.data.list.len];
    const new_stmt = t.ast.getNode(@fromBackingInt(@intCast(stmt_indices[0])));
    try std_lib.testing.expectEqual(Tag.expression_statement, new_stmt.tag);

    const inner = t.ast.getNode(new_stmt.data.unary.operand);
    try std_lib.testing.expectEqual(Tag.identifier_reference, inner.tag);
}

// ============================================================
// 통합 테스트: 파서 → transformer 연동
// ============================================================

/// 통합 테스트 결과. deinit()으로 모든 리소스를 한 번에 해제.
/// `ast` 는 transformer 에서 소유권 이전받은 heap-allocated `*Ast`.
const TestResult = struct {
    ast: *Ast,
    root: NodeIndex,
    scanner: *Scanner,
    parser: *Parser,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *TestResult) void {
        self.ast.deinit();
        self.allocator.destroy(self.ast);
        self.parser.deinit();
        self.allocator.destroy(self.parser);
        self.scanner.deinit();
        self.allocator.destroy(self.scanner);
    }

    /// program의 statement 수를 반환.
    pub fn statementCount(self: *const TestResult) u32 {
        return self.ast.getNode(self.root).data.list.len;
    }
};

/// 테스트 헬퍼: 소스 코드를 파싱 → transformer 실행.
fn parseAndTransform(allocator: std.mem.Allocator, source: []const u8) !TestResult {
    const scanner_ptr = try allocator.create(Scanner);
    errdefer allocator.destroy(scanner_ptr);
    scanner_ptr.* = try Scanner.init(allocator, source);
    errdefer scanner_ptr.deinit();

    const parser_ptr = try allocator.create(Parser);
    errdefer allocator.destroy(parser_ptr);
    parser_ptr.* = Parser.init(allocator, scanner_ptr);
    errdefer parser_ptr.deinit();

    _ = try parser_ptr.parse();

    var t = try Transformer.init(allocator, &parser_ptr.ast, .{});
    const root = try t.transform();
    // AST 외 트랜스포머 리소스를 모두 해제한다(`…WithOpts` 와 동일). 예전엔 scratch 만
    // 풀어서, 다른 목록(예: label_scope — #4722)이 할당되면 누수로 잡혔다.
    t.deinitExceptAst();

    return .{ .ast = t.ast, .root = root, .scanner = scanner_ptr, .parser = parser_ptr, .allocator = allocator };
}

/// `parseAndTransform` 의 변형 — TransformOptions 명시 가능. parser 는 module mode 강제.
fn parseAndTransformWithOpts(
    allocator: std.mem.Allocator,
    source: []const u8,
    opts: TransformOptions,
) !TestResult {
    const scanner_ptr = try allocator.create(Scanner);
    errdefer allocator.destroy(scanner_ptr);
    scanner_ptr.* = try Scanner.init(allocator, source);
    errdefer scanner_ptr.deinit();

    const parser_ptr = try allocator.create(Parser);
    errdefer allocator.destroy(parser_ptr);
    parser_ptr.* = Parser.init(allocator, scanner_ptr);
    parser_ptr.is_module = true;
    errdefer parser_ptr.deinit();

    _ = try parser_ptr.parse();

    var t = try Transformer.init(allocator, &parser_ptr.ast, opts);
    const root = try t.transform();
    t.deinitExceptAst();

    return .{ .ast = t.ast, .root = root, .scanner = scanner_ptr, .parser = parser_ptr, .allocator = allocator };
}

test "Integration: type alias stripped" {
    var r = try parseAndTransform(std.testing.allocator, "type Foo = string;");
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 0), r.statementCount());
}

test "Integration: interface stripped" {
    var r = try parseAndTransform(std.testing.allocator, "interface Foo { bar: string; }");
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 0), r.statementCount());
}

test "Integration: JS preserved alongside TS stripped" {
    var r = try parseAndTransform(std.testing.allocator, "const x = 1; type Foo = string;");
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "Integration: enum preserved for codegen" {
    // enum은 런타임 코드 생성 → 삭제되지 않고 codegen으로 전달
    var r = try parseAndTransform(std.testing.allocator, "enum Color { Red, Green, Blue }");
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "Integration: multiple JS statements preserved" {
    var r = try parseAndTransform(std.testing.allocator, "const x = 1; let y = 2; var z = 3;");
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 3), r.statementCount());
}

test "Transformer: isTypeOnlyNode covers all TS type tags" {
    // TS 타입/선언 태그가 isTypeOnlyNode에 포함되는지 검증
    // ts_as_expression 등 값이 있는 expression은 제외
    const std_lib = @import("std");

    // 값을 포함하는 TS expression은 isTypeOnlyNode이 아님
    try std_lib.testing.expect(!Transformer.isTypeOnlyNode(.ts_as_expression));
    try std_lib.testing.expect(!Transformer.isTypeOnlyNode(.ts_satisfies_expression));
    try std_lib.testing.expect(!Transformer.isTypeOnlyNode(.ts_non_null_expression));
    try std_lib.testing.expect(!Transformer.isTypeOnlyNode(.ts_type_assertion));
    try std_lib.testing.expect(!Transformer.isTypeOnlyNode(.ts_instantiation_expression));

    // TS 타입 키워드는 isTypeOnlyNode
    try std_lib.testing.expect(Transformer.isTypeOnlyNode(.ts_any_keyword));
    try std_lib.testing.expect(Transformer.isTypeOnlyNode(.ts_string_keyword));
    try std_lib.testing.expect(Transformer.isTypeOnlyNode(.ts_number_keyword));

    // TS 선언은 isTypeOnlyNode
    try std_lib.testing.expect(Transformer.isTypeOnlyNode(.ts_type_alias_declaration));
    try std_lib.testing.expect(Transformer.isTypeOnlyNode(.ts_interface_declaration));
    // enum은 런타임 코드를 생성하므로 isTypeOnlyNode이 아님
    try std_lib.testing.expect(!Transformer.isTypeOnlyNode(.ts_enum_declaration));
}

/// 테스트 헬퍼: TransformOptions를 지정하여 파싱 → transformer 실행.
pub fn parseAndTransformWithOptions(allocator: std.mem.Allocator, source: []const u8, options: TransformOptions) !TestResult {
    const scanner_ptr = try allocator.create(Scanner);
    errdefer allocator.destroy(scanner_ptr);
    scanner_ptr.* = try Scanner.init(allocator, source);
    errdefer scanner_ptr.deinit();

    const parser_ptr = try allocator.create(Parser);
    errdefer allocator.destroy(parser_ptr);
    parser_ptr.* = Parser.init(allocator, scanner_ptr);
    errdefer parser_ptr.deinit();

    _ = try parser_ptr.parse();

    // es5 블록 스코핑은 심볼 표로 이름을 정한다(#4760) — 프로덕션처럼 분석기 스코프를 넘긴다.
    var analyzer_storage: ?SemanticAnalyzer = null;
    defer if (analyzer_storage) |*a| a.deinit();
    if (options.unsupported.block_scoping) {
        analyzer_storage = SemanticAnalyzer.init(allocator, &parser_ptr.ast);
        const a = &analyzer_storage.?;
        a.is_strict_mode = parser_ptr.is_strict_mode;
        a.is_module = parser_ptr.is_module;
        try a.analyze();
    }

    var t = try Transformer.init(allocator, &parser_ptr.ast, options);
    if (analyzer_storage) |*a| {
        try t.initSymbolIds(a.symbol_ids.items);
        t.symbols = a.symbols.items;
        t.class_self_symbol_map = a.class_self_symbol_map;
        t.scope_owner_map = a.scope_owner_map;
        t.node_scope_provenance = a.node_scope_provenance;
        t.references = a.references.items;
        t.scopes = a.scopes.items;
        t.scope_maps = a.scope_maps.items;
        t.unresolved_references = &a.unresolved_references;
    }
    const root = try t.transform();
    const moved_ast = t.ast;
    t.deinitExceptAst();

    return .{ .ast = moved_ast, .root = root, .scanner = scanner_ptr, .parser = parser_ptr, .allocator = allocator };
}

// ============================================================
// useDefineForClassFields=false 테스트
// ============================================================

test "useDefineForClassFields=false: instance field moved to constructor" {
    // class Foo { foo = 0 } → class Foo { constructor() { this.foo = 0; } }
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { foo = 0 }",
        .{ .use_define_for_class_fields = false },
    );
    defer r.deinit();
    // program에 class_declaration 1개
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "useDefineForClassFields=false: static field moved outside class" {
    // class Foo { static bar = 1; foo = 2 } → class + Foo.bar = 1;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { static bar = 1; foo = 2 }",
        .{ .use_define_for_class_fields = false },
    );
    defer r.deinit();
    // class declaration + static field assignment = 2 statements
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "useDefineForClassFields=false: with existing constructor" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { x = 1; constructor() { console.log('hi'); } }",
        .{ .use_define_for_class_fields = false },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "ES2015 class: string literal constructor lowers as constructor" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class A { 'constructor'() { return {}; } }",
        .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer r.allocator.free(code);

    try std.testing.expect(std.mem.indexOf(u8, code, "function A()") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "return {};") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "Object.defineProperty(A.prototype, \"constructor\"") == null);
}

test "useDefineForClassFields=false: with super class" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo extends Bar { x = 1 }",
        .{ .use_define_for_class_fields = false },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "useDefineForClassFields=false: multiple static fields" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { static a = 1; static b = 2; static c = 3; }",
        .{ .use_define_for_class_fields = false },
    );
    defer r.deinit();
    // class + 3 static assignments
    try std.testing.expectEqual(@as(u32, 4), r.statementCount());
}

test "useDefineForClassFields=false: static without initializer removed" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { static w; }",
        .{ .use_define_for_class_fields = false },
    );
    defer r.deinit();
    // static w; (no init) → 제거, class만 남음
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "useDefineForClassFields=false: instance field without initializer removed" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { y; }",
        .{ .use_define_for_class_fields = false },
    );
    defer r.deinit();
    // y; (no init) → 제거
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "useDefineForClassFields=false: mixed fields and methods" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { x = 1; method() {} static y = 2; }",
        .{ .use_define_for_class_fields = false },
    );
    defer r.deinit();
    // class (with constructor + method) + Foo.y = 2
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "useDefineForClassFields=false: extends with instance and static" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Base { a = 1; } class Child extends Base { b = 2; static c = 3; }",
        .{ .use_define_for_class_fields = false },
    );
    defer r.deinit();
    // Base class + Child class + Child.c = 3
    try std.testing.expectEqual(@as(u32, 3), r.statementCount());
}

test "derived class with super + private fields (regression #2422)" {
    // Why: postProcessDerivedConstructorBody 의 for-loop 가 extra_data slice 를 캡처한 채
    // insertInstanceFieldsAfterSuper 호출 → 새 노드 build 가 extra_data 를 grow → ArrayList
    // realloc → 캡처된 .ptr 이 freed → 다음 iteration 에서 0xAA (debug uninit) NodeIndex
    // 로 panic. 본 unit test 는 path coverage; 결정적 트리거는 capacity boundary 의존.
    // 결정적 regression 은 es5-rn integration (rn-example-app/ResourceTiming.js).
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        \\class Foo extends Bar {
        \\  #a; #b; #c; #d; #e; #f; #g; #h; #i; #j;
        \\  constructor(init) {
        \\    super(init);
        \\    this.#a = init.a;
        \\    this.#b = init.b;
        \\    this.#c = init.c;
        \\    this.#d = init.d;
        \\    this.#e = init.e;
        \\    this.#f = init.f;
        \\    this.#g = init.g;
        \\    this.#h = init.h;
        \\    this.#i = init.i;
        \\    this.#j = init.j;
        \\  }
        \\}
    ,
        .{ .use_define_for_class_fields = false },
    );
    defer r.deinit();
    // 핵심: crash 없이 통과해야 함. transformed class 가 statement 로 emit.
    try std.testing.expect(r.statementCount() >= 1);
}

test "derived class with constructor returns (regression #2422 — transformDerivedConstructorReturns)" {
    // Why: transformDerivedConstructorReturns 의 .list/.extra arms 도 동일 realloc 패턴.
    // constructor 안에 `return X` 가 있으면 buildPossibleConstructorReturn 호출 → addNode →
    // extra_data grow → 캡처된 slice invalidate. block_statement → if_statement → return
    // 패턴으로 .list/.extra arms 모두 exercise.
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        \\class Child extends Parent {
        \\  a = 1; b = 2; c = 3; d = 4; e = 5;
        \\  constructor(opts) {
        \\    super(opts);
        \\    if (opts.fast) {
        \\      return { x: 1, y: 2 };
        \\    }
        \\    if (opts.slow) {
        \\      return opts;
        \\    }
        \\    return this;
        \\  }
        \\}
    ,
        .{ .use_define_for_class_fields = false },
    );
    defer r.deinit();
    try std.testing.expect(r.statementCount() >= 1);
}

test "derived class with super inside expression (regression #2422 — injectInstanceFieldsAfterSuperExpr)" {
    // Why: injectInstanceFieldsAfterSuperExpr 의 sequence/call/object arms 가 동일 realloc.
    // super() 가 expression context (sequence comma 안 또는 call 인자 안) 에 있으면 진입.
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        \\class Child extends Parent {
        \\  a = 1; b = 2; c = 3;
        \\  constructor(opts) {
        \\    (super(opts), this.x = 1, this.y = 2);
        \\  }
        \\}
    ,
        .{ .use_define_for_class_fields = false },
    );
    defer r.deinit();
    try std.testing.expect(r.statementCount() >= 1);
}

test "useDefineForClassFields=true: default behavior preserves fields" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { foo = 0 }",
        .{ .use_define_for_class_fields = true },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

// ============================================================
// experimentalDecorators 테스트
// ============================================================

test "experimentalDecorators: class decorator" {
    // @sealed class Foo {} → let Foo = class Foo {}; Foo = __decorateClass([sealed], Foo);
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "@sealed class Foo {}",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    // let Foo = class Foo {}; + Foo = __decorateClass([sealed], Foo);
    // → 2 statements (let decl + assignment)
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators: method decorator" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { @log greet() {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    // class Foo { greet() {} } + __decorateClass([log], Foo.prototype, "greet", 1);
    // 하지만 method decorator만 있으면 class는 그대로, pending에 decorator call 추가
    // → class_declaration + decorator call = 2 statements
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators: preserves class without decorators" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { greet() {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    // decorator 없으면 그대로 1개
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "experimentalDecorators: parameter decorator" {
    // class Foo { method(@track a) {} }
    // → class Foo { method(a) {} } + __decorateClass([__decorateParam(0, track)], Foo.prototype, "method", 1);
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { method(@track a: number) {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    // class_declaration + __decorateClass call = 2 statements
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators: parameter decorator + method decorator" {
    // class Foo { @log method(@track a) {} }
    // → class Foo { method(a) {} } + __decorateClass([__decorateParam(0, track), log], Foo.prototype, "method", 1);
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { @log method(@track a: number) {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    // class_declaration + __decorateClass call = 2 statements
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators: multiple parameter decorators" {
    // class Foo { method(@a x, @b y) {} }
    // → __decorateClass([__decorateParam(0, a), __decorateParam(1, b)], ...)
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { method(@a x: number, @b y: string) {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators: constructor parameter decorator" {
    // class C { constructor(@dec p: number) {} }
    // → let C = class C { constructor(p) {} }; C = __decorateClass([__decorateParam(0, dec)], C);
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class C { constructor(@dec p: number) {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    // let C = class C {...}; + C = __decorateClass(...) = 2 statements
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators: constructor param + class decorator" {
    // @sealed class C { constructor(@dec p: number) {} }
    // → let C = class C {...}; C = __decorateClass([__decorateParam(0, dec), sealed], C);
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "@sealed class C { constructor(@dec p: number) {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators: decorator call expression @dec(arg)" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { method(@dec(true) p: number) {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators: derived class constructor param" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Base {} class C extends Base { constructor(@foo prop: any) { super(); } }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    // class Base {} + let C = class C extends Base {...} + C = __decorateClass(...) = 3 statements
    try std.testing.expectEqual(@as(u32, 3), r.statementCount());
}

test "experimentalDecorators: static method param decorator" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class C { static method(@dec p: number) {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    // class C {...} + __decorateClass([__decorateParam(0, dec)], C, "method", 1) = 2 statements
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators: multiple decorators on single param" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class C { method(@a @b p: number) {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators: param with default value" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class C { method(@dec p: number = 42) {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators: class + method + param all combined" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "@sealed class C { @log method(@validate p: number) { return p; } }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    // let C = class C {...} + __decorateClass member + C = __decorateClass class = 3 statements
    try std.testing.expectEqual(@as(u32, 3), r.statementCount());
}

test "experimentalDecorators: inline arrow decorator" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class C { method(@((t: any, k: any, i: any) => {}) p: number) {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators: decorator + parameter property modifier" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class C { constructor(@dec public p: number) {} }",
        .{ .experimental_decorators = true },
    );
    defer r.deinit();
    // let C = class C { constructor(p) { this.p = p; } } + C = __decorateClass([__decorateParam(0, dec)], C) = 2
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators + es5: inheritance + all decorators" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Base {} @sealed class C extends Base { constructor(@dec p: any) { super(); } @log greet() {} }",
        .{ .experimental_decorators = true, .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    // var Base = IIFE + var C = IIFE (extends+proto inside) + __decorateClass member + C = __decorateClass class = 4 statements
    try std.testing.expectEqual(@as(u32, 4), r.statementCount());
}

// stage3(TC39) 데코레이터의 access 객체 getter 멤버 이름이 손상되지 않는다.
// 회귀: buildAccessObject 가 멤버 이름을 string_table 슬라이스로 잡은 뒤 `obj`
// 파라미터 등 후속 addString 이 string_table 을 realloc 시켜 슬라이스가 dangling
// → `get: (obj) => obj.<0xaa…>` 로 출력 (debug/safe 전용). 안정 owned
// 복사로 캡처해 수정. `"method" in obj`(Span 직접 재사용)는 원래 안전했고
// `obj.method`(이름 재-addString)만 깨졌었다.
test "stage3 decorator: access getter 멤버 이름이 손상되지 않는다 (string_table UAF)" {
    var r = try parseAndTransform(
        std.testing.allocator,
        "export default class { @dec method() {} }",
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer r.allocator.free(code);

    // 데코레이터가 __esDecorate 로 lower 되어 access 객체가 생성됐는지 확인.
    try std.testing.expect(std.mem.indexOf(u8, code, "__esDecorate") != null);
    // get 접근자가 정확한 멤버 이름을 참조한다.
    try std.testing.expect(std.mem.indexOf(u8, code, "obj.method") != null);
    // undefined(0xaa) poison 바이트가 출력에 새지 않는다.
    try std.testing.expect(std.mem.indexOf(u8, code, "\xaa") == null);
}

test "#4819 Stage 3 semantic-less lowering keeps early member names collision-free" {
    // parseAndTransform intentionally does not run SemanticAnalyzer. This is
    // the low-level fallback boundary: generated Stage 3 locals keep readable
    // names, but must still avoid source bindings and one another.
    var r = try parseAndTransform(
        std.testing.allocator,
        "const _same_decorators = 17, _same_decorators2 = 18, " ++
            "_same_initializers = 19, _same_initializers2 = 20, " ++
            "_same_extraInitializers = 23, _same_extraInitializers2 = 24; " ++
            "function dec(value, context) { return value; } " ++
            "class Example { @dec same = 1; @dec static same = 2; }",
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer r.allocator.free(code);

    try std.testing.expect(std.mem.indexOf(u8, code, "_same_decorators2 = 18") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "_same_initializers2 = 20") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "_same_extraInitializers2 = 24") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "_same_decorators3") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "_same_decorators_1") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "_same_initializers3") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "_same_initializers_1") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "_same_extraInitializers3") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "_same_extraInitializers_1") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "let _same_decorators3;") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "let _same_decorators_1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "let _same_initializers3 = [];") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "let _same_initializers_1 = [];") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "let _same_extraInitializers3 = [];") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "let _same_extraInitializers_1 = [];") != null);

    inline for (.{
        "_same_decorators3",
        "_same_decorators_1",
        "_same_initializers3",
        "_same_initializers_1",
        "_same_extraInitializers3",
        "_same_extraInitializers_1",
    }) |name| {
        try std.testing.expect(std.mem.count(u8, code, name) >= 2);
    }
}

// ============================================================
// 두 옵션 동시 활성화 테스트
// ============================================================

test "both options: useDefineForClassFields=false + experimentalDecorators" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { x = 1; @log greet() {} }",
        .{ .use_define_for_class_fields = false, .experimental_decorators = true },
    );
    defer r.deinit();
    // class with constructor (x moved) + __decorateClass call for greet
    // → class_declaration + decorator call = 2 statements
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

// ============================================================
// decorator + ES5 target (#436)
// ============================================================

test "experimentalDecorators + es5: class decorator" {
    // @tag class Foo { greet() {} }
    // → function Foo() {} Foo.prototype.greet = ...; Foo = __decorateClass([tag], Foo);
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "@tag class Foo { greet() { return 'hi'; } }",
        .{ .experimental_decorators = true, .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    // var Foo = IIFE (proto inside) + Foo = __decorateClass(...) = 2 statements
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators + es5: method decorator" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { @log greet() {} }",
        .{ .experimental_decorators = true, .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    // var Foo = IIFE (proto inside) + __decorateClass member call = 2 statements
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

test "experimentalDecorators + es5: ctor param decorator" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class Foo { constructor(@dec p: number) {} }",
        .{ .experimental_decorators = true, .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    // function Foo(p) {} + Foo = __decorateClass([__decorateParam(0, dec)], Foo) = 2 statements
    try std.testing.expectEqual(@as(u32, 2), r.statementCount());
}

// ============================================================
// ES2015 arrow this/arguments 캡처 테스트
// ============================================================

test "ES2015 arrow: this capture inserts var _this = this" {
    // function outer() { const fn = () => this.x; }
    // → function body에 var _this = this; 가 삽입되어야 함
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "function outer() { const fn = () => this.x; }",
        .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    // program → 1 statement (function declaration)
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "ES2015 arrow: arguments capture inserts var _arguments = arguments" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "function outer() { const fn = () => arguments[0]; }",
        .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "ES2015 arrow: no this → no capture variable" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "function outer() { const fn = () => 42; }",
        .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "ES2015 arrow: nested arrow shares same _this" {
    // arrow 안의 arrow도 같은 _this를 공유해야 함
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "function outer() { const a = () => { const b = () => this.x; }; }",
        .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

test "ES2015 arrow: inner function resets this scope" {
    // 내부 일반 함수는 자체 this 바인딩 → 별도 _this 스코프
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "function outer() { const a = () => { function inner() { const c = () => this.w; } }; }",
        .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

// ============================================================
// Worklet 변환 테스트
// ============================================================

const Codegen = @import("../codegen/codegen.zig").Codegen;
const Plugin = transformer_mod.Plugin;
const worklet_plugin_mod = @import("plugins/worklet_plugin.zig");

/// 테스트 헬퍼: 소스 코드를 파싱 → worklet 변환 → codegen으로 JS 출력.
pub fn transformWorklet(allocator: std.mem.Allocator, source: []const u8) !TestResult {
    const plugins = [_]Plugin{worklet_plugin_mod.plugin()};
    return parseAndTransformWithOptions(allocator, source, .{
        .plugins = &plugins,
        .jsx_filename = "test.ts",
    });
}

/// TestResult에서 codegen 출력을 얻는 헬퍼.
/// 반환값은 r.allocator로 할당된 복제본 — r.deinit() 후에도 안전하지만 별도 free 필요.
/// 테스트에서는 allocator가 GPA이므로 검사됨.
pub fn generateCode(r: *TestResult) ![]const u8 {
    var codegen = Codegen.init(r.allocator, r.ast);
    const code = try codegen.generate(r.root);
    // 코드를 복제 후 codegen 해제 (buf 누수 방지)
    const duped = try r.allocator.dupe(u8, code);
    codegen.deinit();
    return duped;
}

// ================================================================
// Visitor hooks infrastructure tests (Plugin.visitor)
// ================================================================

const plugin_mod = @import("../bundler/ports/plugin.zig");
const VisitorPlugin = plugin_mod.Plugin;
const AstTransformCtx = plugin_mod.AstTransformCtx;
const PluginError = plugin_mod.PluginError;

test "onFunction trailing-code APIs reject expression and method owners" {
    const State = struct {
        callbacks: usize = 0,
        parse_rejections: usize = 0,
        binding_rejections: usize = 0,
        append_rejections: usize = 0,

        fn hook(context: ?*anyopaque, api: *AstTransformCtx, info: plugin_mod.FunctionInfo) PluginError!void {
            const state: *@This() = @ptrCast(@alignCast(context.?));
            state.callbacks += 1;

            if (api.parseAndInjectStatements("const injectedValue = 1; injectedValue;")) |statements| {
                defer api.getAllocator().free(statements);
                for (statements) |statement| try api.addTrailingStatement(statement);
            } else |err| {
                if (err == error.PluginFailed) {
                    state.parse_rejections += 1;
                } else {
                    return err;
                }
            }

            const name_span = try api.addString("syntheticBinding");
            const binding = try api.addNode(.{
                .tag = .binding_identifier,
                .span = name_span,
                .data = .{ .string_ref = name_span },
            });
            if (api.registerSyntheticBinding(binding, @import("../semantic/symbol.zig").SymbolKind.variable_const)) |symbol| {
                _ = symbol;
            } else |err| {
                if (err == error.PluginFailed) {
                    state.binding_rejections += 1;
                } else {
                    return err;
                }
            }

            const statement = try api.addNode(.{
                .tag = .empty_statement,
                .span = api.getNode(info.node_idx).span,
                .data = .{ .none = 0 },
            });
            api.addTrailingStatement(statement) catch |err| {
                if (err == error.PluginFailed) {
                    state.append_rejections += 1;
                } else {
                    return err;
                }
            };
        }
    };
    const sources = [_][]const u8{
        "const holder = { read() {} };",
        "class Holder { read() {} }",
        "class Holder { static read() {} }",
        "const read = function read() {};",
        "const read = () => {};",
        "const holder = { get read() {} };",
        "const holder = { set read(value) {} };",
        "const holder = { [\"read\"]() {} };",
        "class Holder { async read() {} }",
        "class Holder { *read() {} }",
    };
    for (sources) |source| {
        var state: State = .{};
        const plugins = [_]plugin_mod.Plugin{.{
            .name = "reject-non-statement-trailing-code",
            .context = @ptrCast(&state),
            .onFunction = State.hook,
        }};
        var result = try parseAndTransformWithOptions(std.testing.allocator, source, .{ .plugins = &plugins });
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 1), state.callbacks);
        try std.testing.expectEqual(@as(usize, 1), state.parse_rejections);
        try std.testing.expectEqual(@as(usize, 1), state.binding_rejections);
        try std.testing.expectEqual(@as(usize, 1), state.append_rejections);

        const code = try generateCode(&result);
        defer result.allocator.free(code);
        try std.testing.expect(std.mem.indexOf(u8, code, "injectedValue") == null);
        try std.testing.expect(std.mem.indexOf(u8, code, "syntheticBinding") == null);

        var scanner = try Scanner.init(std.testing.allocator, code);
        defer scanner.deinit();
        var parser = Parser.init(std.testing.allocator, &scanner);
        defer parser.deinit();
        _ = try parser.parse();
        try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    }
}

/// 테스트용 플러그인: object_expression을 string_literal로 교체.
fn testOnObjectExpression(ctx: ?*anyopaque, api: *AstTransformCtx, node_idx: NodeIndex) PluginError!?NodeIndex {
    _ = ctx;
    _ = node_idx;
    const span = try api.addString("\"replaced\"");
    return try api.addNode(.{
        .tag = .string_literal,
        .span = span,
        .data = .{ .string_ref = span },
    });
}

test "Visitor: on_object_expression hook replaces node" {
    // plugin의 on_object_expression 훅이 non-null 반환 시 default 방문 skip + 반환값 사용.
    const test_plugin = VisitorPlugin{
        .name = "test-visitor",
        .visitor = .{ .on_object_expression = testOnObjectExpression },
    };
    const plugins = [_]VisitorPlugin{test_plugin};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "const x = { a: 1 };",
        .{ .plugins = &plugins, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // object literal이 "replaced" 문자열로 교체되었는지 확인.
    try std.testing.expect(std.mem.indexOf(u8, code, "\"replaced\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "a:") == null);
}

/// null 반환 훅 — default 방문이 그대로 진행되어야 함.
fn testOnObjectNoOp(ctx: ?*anyopaque, api: *AstTransformCtx, node_idx: NodeIndex) PluginError!?NodeIndex {
    _ = ctx;
    _ = api;
    _ = node_idx;
    return null;
}

test "Visitor: on_object_expression returning null falls through to default" {
    const test_plugin = VisitorPlugin{
        .name = "test-noop",
        .visitor = .{ .on_object_expression = testOnObjectNoOp },
    };
    const plugins = [_]VisitorPlugin{test_plugin};
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "const x = { a: 1, b: 2 };",
        .{ .plugins = &plugins, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "a: 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "b: 2") != null);
}

test "Visitor: no plugins registered — dispatchVisitor short-circuits" {
    // 빈 plugins slice일 때 visitor dispatch가 noop이어야 함.
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "const x = { a: 1 };",
        .{ .plugins = &.{}, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "a: 1") != null);
}

/// 첫 훅은 null, 두 번째 훅이 교체 — first-wins 검증 (둘 다 반환하면 첫 번째가 우승이지만,
/// 첫 번째가 null이면 두 번째 기회).
fn testOnCallReturnTrue(ctx: ?*anyopaque, api: *AstTransformCtx, node_idx: NodeIndex) PluginError!?NodeIndex {
    _ = ctx;
    _ = node_idx;
    const span = try api.addString("true");
    return try api.addNode(.{
        .tag = .boolean_literal,
        .span = span,
        .data = .{ .string_ref = span },
    });
}

test "Visitor: multiple plugins — null-returning plugin lets next plugin handle" {
    const p1 = VisitorPlugin{ .name = "skip", .visitor = .{} }; // no hooks
    const p2 = VisitorPlugin{ .name = "replace", .visitor = .{ .on_call_expression = testOnCallReturnTrue } };
    const plugins = [_]VisitorPlugin{ p1, p2 };
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "const y = foo();",
        .{ .plugins = &plugins, .jsx_filename = "test.ts" },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "const y = true") != null);
}

// ============================================================
// ES5 다운레벨: labeled for-of의 `continue LABEL`/`break LABEL` 보존
// ============================================================
//
// for-of를 iterator protocol(try-catch-finally)로 내리면 원본 for-of 는
// block_statement 로 치환된다. 상위의 `LABEL: for (x of it) {...}` 를 그대로 두면
// label이 iteration statement가 아닌 block을 가리켜
// "SyntaxError: Illegal continue statement" 를 유발한다.
// 수정: labeled_statement가 lowered for-of를 감쌀 때 label을 inner for_statement 에 부여.

fn assertLabelPrecedesFor(code: []const u8, label: []const u8) !void {
    // `LABEL:` 은 반드시 for_statement를 직접 수식해야 한다 (block `{` 앞이면 안 됨).
    // 즉 code 내에서 label 등장 위치가 다음 `try {` 보다 먼저 `for` 가 나와야 한다.
    const label_pos = std.mem.indexOf(u8, code, label) orelse return error.LabelNotFound;
    const for_pos = std.mem.indexOfPos(u8, code, label_pos, "for") orelse return error.ForNotFound;
    if (std.mem.indexOfPos(u8, code, label_pos, "try {")) |try_pos| {
        try std.testing.expect(for_pos < try_pos);
    }
    // label 직후(공백 skip) 다음 토큰이 `for` 여야 한다 — 즉 `LABEL:<ws>for`.
    var i: usize = label_pos + label.len;
    while (i < code.len and (code[i] == ' ' or code[i] == '\n' or code[i] == '\t' or code[i] == '\r')) : (i += 1) {}
    try std.testing.expect(i + 3 <= code.len);
    try std.testing.expectEqualStrings("for", code[i .. i + 3]);
}

test "ES5 downlevel: labeled for-of retains label on inner for_statement" {
    const source =
        \\OUTER: for (const row of data) {
        \\  for (const x of row) {
        \\    if (x === 3) continue OUTER;
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try assertLabelPrecedesFor(code, "OUTER:");
    try std.testing.expect(std.mem.indexOf(u8, code, "continue OUTER") != null);
}

test "#4396 template literal: 치환 expression ES 다운레벨이 list.start==0 에서도 적용" {
    // `${a ?? b}` 가 파일 첫 노드면 template 의 list.start 가 0 이 될 수 있다.
    // 과거 node_dispatch 의 `data.none == 0`(= list.start==0 와 alias) 체크가 이를
    // no-substitution 리프로 오판해 expression 의 nullish 다운레벨이 통째로 누락됐다.
    const source = "`${a ?? b}`;";
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .nullish_coalescing = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // ?? 가 다운레벨돼야 한다 (`!= null` ternary). raw ?? 가 남으면 miscompile.
    try std.testing.expect(std.mem.indexOf(u8, code, "??") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "!= null") != null);
}

test "ES5 downlevel: nested labeled for-of preserves `break OUTER`" {
    const source =
        \\OUTER: for (const row of data) {
        \\  INNER: for (const x of row) {
        \\    if (x === 0) break OUTER;
        \\    if (x < 0) continue INNER;
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try assertLabelPrecedesFor(code, "OUTER:");
    try assertLabelPrecedesFor(code, "INNER:");
    try std.testing.expect(std.mem.indexOf(u8, code, "break OUTER") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "continue INNER") != null);
}

test "ES5 downlevel: labeled for-of with assignment-form lvalue" {
    const source =
        \\let x;
        \\LBL: for (x of it) { if (x) break LBL; }
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try assertLabelPrecedesFor(code, "LBL:");
    try std.testing.expect(std.mem.indexOf(u8, code, "break LBL") != null);
}

test "ES5 downlevel: labeled for-of with destructuring binding" {
    const source =
        \\LBL: for (const {a, b} of arr) { if (a) continue LBL; }
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try assertLabelPrecedesFor(code, "LBL:");
    try std.testing.expect(std.mem.indexOf(u8, code, "continue LBL") != null);
}

test "ES5 downlevel: regular labeled `for (;;)` loop unaffected by for-of lowering" {
    const source =
        \\LBL: for (let i = 0; i < n; i++) { if (i === 3) break LBL; }
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try assertLabelPrecedesFor(code, "LBL:");
    try std.testing.expect(std.mem.indexOf(u8, code, "break LBL") != null);
    // for-of lowering의 흔적(Symbol.iterator) 이 나오면 안 된다.
    try std.testing.expect(std.mem.indexOf(u8, code, "Symbol.iterator") == null);
}

test "ES5 downlevel: labeled non-for-of statement unchanged" {
    const source =
        \\LOOP: while (cond) { if (x) break LOOP; }
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "LOOP:") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "break LOOP") != null);
}

// ================================================================
// #1797 for-of + let closure capture — ES5 down-level 시 per-iteration fresh
// binding semantics 유지 (body 를 `var _loopN = function(key){...}` 로 추출).
// 회귀 시 `for (let k of ...) arr.push(() => k)` 가 모든 클로저에서 마지막
// k 를 공유 → bungae 의 `@radix-ui/react-slot __copyProps` 가 getter 로
// 마지막 key 만 반환해 `React.forwardRef is not a function (it is '19.2.0')`.
// ================================================================

test "#1797 for-of + let + arrow closure: body 를 _loop 함수로 추출" {
    const source =
        \\for (let key of keys) {
        \\  arr.push(() => from[key]);
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // body 가 _loop 함수로 추출되고 루프 내부는 _loop() 호출만 남음. for-of 는 반복자 for 로
    // 풀리며 루프 변수가 본문 첫 선언이 되므로(#4746) key 는 _loop 안에서 선언된다.
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    const fn_at = std.mem.indexOf(u8, code, "_loop = function()") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOfPos(u8, code, fn_at, "var key = ") != null);
    // 루프 내부에 arr.push 가 직접 emit 되면 회귀 — _loop 안으로 들어가야.
    const push_pos = std.mem.indexOf(u8, code, "arr.push") orelse unreachable;
    const loop_pos = std.mem.indexOf(u8, code, "_loop") orelse unreachable;
    try std.testing.expect(push_pos > loop_pos);
}

test "#1797 for-of + let + function expression closure: 동일 변환" {
    const source =
        \\for (let k of arr) {
        \\  cbs.push(function() { return k; });
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // k 는 반복마다 _loop 안에서 새로 선언된다(#4746 — 예전엔 파라미터로 전달).
    const fn_at = std.mem.indexOf(u8, code, "_loop = function()") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOfPos(u8, code, fn_at, "var k = ") != null);
}

test "#1797 for-of + const + closure: const 도 lexical 이므로 동일 변환" {
    const source =
        \\for (const k of arr) {
        \\  cbs.push(() => k);
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
}

test "#1797 for-of + let destructuring + closure: 여러 binding 모두 params" {
    const source =
        \\for (let { a, b } of arr) {
        \\  cbs.push(() => a + b);
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // 두 binding (a, b) 모두 _loop 파라미터로.
    try std.testing.expect(std.mem.indexOf(u8, code, "a, b") != null or
        std.mem.indexOf(u8, code, "a,b") != null);
}

test "#1797 for-of + let + closure + break: 제어흐름 처리" {
    const source =
        \\for (let k of arr) {
        \\  if (k === 'stop') break;
        \\  cbs.push(() => k);
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // buildLoopClosureWithFlow 가 break 를 return sentinel 로 변환.
    try std.testing.expect(std.mem.indexOf(u8, code, "return") != null);
}

test "#1797 for-of + let + closure + return: return expression 안의 closure 도 정상 변환" {
    // 이전 알려진 제약: object_property 와 unary_expression 의 data layout 을
    // 잘못 생성해 codegen panic / 잘못된 typeof emit. buildReturnObject 와
    // buildControlFlowCheck 의 layout 수정으로 해소.
    const source =
        \\function find(arr) {
        \\  for (let k of arr) {
        \\    if (k === 'target') return () => k;
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // _loop 함수로 body 추출됨.
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // return sentinel 경로: typeof _ret === "object" 체크 emit.
    try std.testing.expect(std.mem.indexOf(u8, code, "typeof _ret") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "\"object\"") != null);
    // sentinel 객체 `{ v: ... }` 형태 — object_property 정상 emit.
    try std.testing.expect(std.mem.indexOf(u8, code, "v:") != null or
        std.mem.indexOf(u8, code, "v :") != null);
}

test "#1797 for-of + const + closure + return: const 도 동일 변환" {
    const source =
        \\function findConst(arr) {
        \\  for (const x of arr) {
        \\    if (x === 1) return () => x;
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "typeof _ret") != null);
}

test "#1797 for-loop + let + closure + return: for-loop 경로에도 동일 fix 적용" {
    // visitForStatement 경로도 buildReturnObject / buildControlFlowCheck 를
    // 공유하므로 같은 fix 로 panic 해소. 기존 숨어있던 버그.
    const source =
        \\function indexFind(arr) {
        \\  for (let i = 0; i < arr.length; i++) {
        \\    if (arr[i] === 'x') return () => arr[i];
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "typeof _ret") != null);
}

test "#1797 negative: for-of + let 인데 closure 없으면 _loop 변환 안 함" {
    // body 내부가 직접 값 사용 — closure capture 없음 → 기존 경로 유지.
    const source =
        \\for (let k of arr) {
        \\  total = total + k;
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") == null);
    // body 는 여전히 var k = _e.value; total = total + k; 형태.
    try std.testing.expect(std.mem.indexOf(u8, code, "var k") != null);
}

test "#1797 negative: for-of + var (non-lexical) + closure → 변환 안 함" {
    // var 는 function scope 이므로 원래 per-iteration fresh binding 이 없다.
    // 개발자가 var 를 쓴 의도 존중 — _loop 변환 비활성.
    const source =
        \\for (var k of arr) {
        \\  cbs.push(() => k);
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") == null);
}

test "#1797 negative: for-of down-level 꺼져있으면 변환 자체 비활성" {
    // for_of=false 이면 ES2015 native for-of 유지 — closure capture 변환 불필요.
    const source =
        \\for (let k of arr) cbs.push(() => k);
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = false } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "for (let k of") != null);
}

test "block scoping: dot member property names are not lexical references" {
    // 입력은 블록 안 바인딩이 함수 안의 바깥 같은 이름 참조와 겹쳐 실제로 이름을 바꿔야 하는 모양(#4760: 함수 최상위 const 는 var 가 돼도 같은 함수 스코프라 바꾸지 않는다).
    // AxiosHeaders.accessor 패턴 축소. inner const `prototype` 은 rename 되어도
    // `this.prototype` 의 property key 는 Metro/Babel 처럼 그대로 유지해야 한다.
    const source =
        \\class Outer {}
        \\let prototype = Outer.prototype;
        \\class Headers {
        \\  static accessor() {
        \\    { const prototype = this.prototype; use(prototype); }
        \\    return prototype;
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);

    try std.testing.expect(std.mem.indexOf(u8, code, "this.prototype$") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "this.prototype") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "prototype$") != null);
}

test "block scoping: optional chain property names are not lexical references" {
    // 입력은 블록 안 바인딩이 함수 안의 바깥 같은 이름 참조와 겹쳐 실제로 이름을 바꿔야 하는 모양(#4760: 함수 최상위 const 는 var 가 돼도 같은 함수 스코프라 바꾸지 않는다).
    // `?.foo` 는 같은 `static_member_expression` tag 의 flag bit 라 dot fix 와
    // 같은 경로. inner `prototype` 이 rename 되어도 property key 는 유지.
    const source =
        \\let prototype = null;
        \\function read(o) {
        \\  { const prototype = 1; use(o?.prototype ?? prototype); }
        \\  return prototype;
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);

    try std.testing.expect(std.mem.indexOf(u8, code, "o?.prototype$") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "o?.prototype") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "prototype$") != null);
}

test "codegen: 타입 래퍼로 감싼 optional chain 의 괄호는 체인을 끊으므로 보존 ((a?.b as T).c)" {
    // ECMAScript: `(a?.b).c` 는 a 가 nullish 면 `.c` 에서 throw 인데 `a?.b.c` 는 전체
    // short-circuit → undefined. 타입 래퍼(as/satisfies/non-null/type-assertion/flow)를
    // 벗길 때 괄호까지 떼면 optional chain 이 이어져 의미가 바뀐다(silent miscompile). 또
    // `(a?.b as T)`x`` 는 괄호를 떼면 `a?.b`x`` 라는 우리 파서마저 거부하는 출력이 된다.
    // 따라서 래퍼 안쪽이 optional chain 이면 괄호를 유지한 채 타입만 스트립한다.
    const Case = struct { src: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{ .src = "(a?.b as any).c;", .want = "(a?.b).c" },
        .{ .src = "(a?.b satisfies any).c;", .want = "(a?.b).c" },
        .{ .src = "(a?.b!).c;", .want = "(a?.b).c" },
        .{ .src = "(a?.b as any)`x`;", .want = "(a?.b)`x`" },
        .{ .src = "(a?.b as any)();", .want = "(a?.b)()" },
        .{ .src = "(a?.b as any)[c];", .want = "(a?.b)[c]" },
        .{ .src = "(a?.b.c as any).d;", .want = "(a?.b.c).d" },
        .{ .src = "(a.b?.c as any).d;", .want = "(a.b?.c).d" },
        .{ .src = "(a?.() as any).c;", .want = "(a?.()).c" },
        // mid-spine `!`(TS non-null)도 체인을 끊지 않으므로 spine 을 통과해 optional 검출.
        .{ .src = "(a?.b!.c as any).d;", .want = "(a?.b.c).d" },
        .{ .src = "(a?.b!() as any).c;", .want = "(a?.b()).c" },
        .{ .src = "(a?.b![k] as any).c;", .want = "(a?.b[k]).c" },
        .{ .src = "(a?.b!.c! as any).d;", .want = "(a?.b.c).d" },
    };
    for (cases) |c| {
        var r = try parseAndTransform(std.testing.allocator, c.src);
        defer r.deinit();
        const code = try generateCode(&r);
        defer std.testing.allocator.free(code);
        try std.testing.expect(std.mem.indexOf(u8, code, c.want) != null);
    }
}

test "codegen: optional chain 이 아닌 타입 래퍼 괄호는 종전처럼 제거 ((a.b as T).c → a.b.c)" {
    // 괄호 유지는 optional chain 일 때만. 일반 멤버/호출은 괄호가 의미 없으므로 제거 유지
    // (esbuild parity). `(a?.b).c`(paren 으로 이미 끊긴 체인) 도 .c 가 비-optional 이라 제거 OK.
    const Case = struct { src: []const u8, want: []const u8, deny: []const u8 };
    const cases = [_]Case{
        .{ .src = "(a.b as any).c;", .want = "a.b.c", .deny = "(a.b)" },
        .{ .src = "(f() as any).c;", .want = "f().c", .deny = "(f())" },
        .{ .src = "((a?.b).c as any).d;", .want = "(a?.b).c.d", .deny = "(a?.b).c).d" },
        // optional 이 computed key / call 인자 안이면 spine 이 아니므로 괄호 제거 (false-positive 가드).
        .{ .src = "(a[b?.c] as any).d;", .want = "a[b?.c].d", .deny = "(a[" },
        .{ .src = "(f(a?.b) as any).c;", .want = "f(a?.b).c", .deny = "(f(" },
        // 래퍼가 감싼 *소스* 괄호(`((a?.b) as T).c`)는 그 안쪽 괄호가 이미 체인을 끊으므로
        // 바깥 타입-래퍼 괄호를 새로 만들지 않는다 — 이중 괄호 `((a?.b)).c` 금지.
        .{ .src = "((a?.b) as any).c;", .want = "(a?.b).c", .deny = "((a?.b)).c" },
        .{ .src = "((a?.b)! as any).c;", .want = "(a?.b).c", .deny = "((a?.b)).c" },
    };
    for (cases) |c| {
        var r = try parseAndTransform(std.testing.allocator, c.src);
        defer r.deinit();
        const code = try generateCode(&r);
        defer std.testing.allocator.free(code);
        try std.testing.expect(std.mem.indexOf(u8, code, c.want) != null);
        try std.testing.expect(std.mem.indexOf(u8, code, c.deny) == null);
    }
}

test "codegen: TS `(X as T)` 괄호 — numeric/statement-start/arrow 등 load-bearing 보존" {
    // node_dispatch paren 핸들러도 castOperandNeedsParen 공용. optional chain 외에:
    //   - numeric: `(42 as T).x` → `(42).x` (`42.x` 는 float 오파싱 invalid)
    //   - statement-start: `({x:1} as T).c` → `({x:1}).c` (`{x:1}.c` 는 블록 오파싱)
    //   - arrow/function callee: `(function(){} as T)()` 등
    const Keep = struct { src: []const u8, want: []const u8 };
    const keep = [_]Keep{
        // numeric-then-dot: 괄호 대신 `42 .x` 공백(esbuild needSpaceBeforeDot)으로 보존.
        .{ .src = "(42 as number).toFixed(2);", .want = "42 .toFixed(2)" },
        .{ .src = "(255 as number).toString(16);", .want = "255 .toString(16)" },
        .{ .src = "({x:1} as any).c;", .want = "({ x: 1 }).c" },
        .{ .src = "(function(){} as any)();", .want = "(function() {" },
        .{ .src = "(<any>42).x;", .want = "42 .x" },
    };
    for (keep) |c| {
        var r = try parseAndTransform(std.testing.allocator, c.src);
        defer r.deinit();
        const code = try generateCode(&r);
        defer std.testing.allocator.free(code);
        try std.testing.expect(std.mem.indexOf(u8, code, c.want) != null);
    }
    // bigint 은 `n` 접미사가 리터럴을 끝내 `42n.x` 가 유효 → 괄호 제거(최소).
    var r = try parseAndTransform(std.testing.allocator, "(42n as any).x;");
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "42n.x") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "(42n)") == null);
}

test "codegen: Flow colon-cast `(expr: T)` 는 load-bearing 괄호만 보존 (paren absorb 경로)" {
    // Flow `(expr: T)` 는 괄호를 노드에 흡수한 단일 flow_type_cast_expression 이라 paren 핸들러를
    // 우회한다. codegen 은 paren-node 기반이라 우선순위로 괄호를 재유도하지 않으므로,
    // visitTsExpression 에서 operand 가 load-bearing 이면(precedence/optional-chain/statement-start/
    // numeric-then-dot) paren 노드를 합성해 보존하고, 안전한 primary/postfix 면 제거(최소 출력).
    const Case = struct { src: []const u8, want: []const u8 };
    const keep = [_]Case{
        // optional chain (괄호가 체인을 끊음)
        .{ .src = "// @flow\n(a?.b: any).c;", .want = "(a?.b).c" },
        .{ .src = "// @flow\n(a?.b: any)`x`;", .want = "(a?.b)`x`" },
        .{ .src = "// @flow\n(a?.b!.c: any).d;", .want = "(a?.b.c).d" }, // mid-spine `!`
        .{ .src = "// @flow\n(a?.b(): any).c;", .want = "(a?.b()).c" },
        // operator precedence
        .{ .src = "// @flow\n(a + b: any) * c;", .want = "(a + b) * c" },
        .{ .src = "// @flow\n(a || b: any) && c;", .want = "(a || b) && c" },
        .{ .src = "// @flow\n(c ? x : y: any).z;", .want = "(c ? x : y).z" },
        // statement-start 모호성 (object literal / new)
        .{ .src = "// @flow\n({x:1}: any).c;", .want = "({ x: 1 }).c" },
        .{ .src = "// @flow\n(new C: any).x;", .want = "new C().x" },
        // numeric-then-dot: `42.x` 는 float 오파싱 → invalid. `42 .x` 공백으로 보존.
        .{ .src = "// @flow\n(42: any).x;", .want = "42 .x" },
    };
    for (keep) |c| {
        var r = try parseAndTransform(std.testing.allocator, c.src);
        defer r.deinit();
        const code = try generateCode(&r);
        defer std.testing.allocator.free(code);
        try std.testing.expect(std.mem.indexOf(u8, code, c.want) != null);
    }
    // 안전한 primary/postfix 는 괄호 제거(최소 출력, babel 동형).
    const DropCase = struct { src: []const u8, want: []const u8, deny: []const u8 };
    const drop = [_]DropCase{
        .{ .src = "// @flow\n(a.b: any).c;", .want = "a.b.c", .deny = "(a.b)" },
        .{ .src = "// @flow\n(f(): any).c;", .want = "f().c", .deny = "(f())" },
        .{ .src = "// @flow\nlet x = (obj: any);", .want = "let x = obj", .deny = "(obj)" },
        .{ .src = "// @flow\n(\"s\": any).length;", .want = "\"s\".length", .deny = "(\"s\")" },
    };
    for (drop) |c| {
        var r = try parseAndTransform(std.testing.allocator, c.src);
        defer r.deinit();
        const code = try generateCode(&r);
        defer std.testing.allocator.free(code);
        try std.testing.expect(std.mem.indexOf(u8, code, c.want) != null);
        try std.testing.expect(std.mem.indexOf(u8, code, c.deny) == null);
    }
    // 중첩 Flow colon-cast 는 레벨마다 괄호를 쌓지 않는다 — `((a?.b: U): T).c` → `(a?.b).c` 단일.
    var nr = try parseAndTransform(std.testing.allocator, "// @flow\n((a?.b: U): T).c;");
    defer nr.deinit();
    const ncode = try generateCode(&nr);
    defer std.testing.allocator.free(ncode);
    try std.testing.expect(std.mem.indexOf(u8, ncode, "(a?.b).c") != null);
    try std.testing.expect(std.mem.indexOf(u8, ncode, "((a?.b)).c") == null);
}

test "codegen: TS `<T>(expr)` prefix-assertion 도 load-bearing 괄호만 제거" {
    // `<T>(x)` 특수케이스는 x 가 안전하면 괄호까지 제거(`<T>(obj)`→`obj`). load-bearing 이면
    // 괄호 유지 — 아니면 `<T>(a+b)*c`→`a+b*c`(precedence), `<T>(a?.b).c`→`a?.b.c`(chain) miscompile.
    const Keep = struct { src: []const u8, want: []const u8 };
    const keep = [_]Keep{
        .{ .src = "<T>(a + b) * c;", .want = "(a + b) * c" },
        .{ .src = "(<T>(a?.b)).c;", .want = "(a?.b).c" },
        .{ .src = "<T>(a, b);", .want = "a,b" }, // sequence: statement-level 이라 괄호 불필요
    };
    for (keep) |c| {
        var r = try parseAndTransform(std.testing.allocator, c.src);
        defer r.deinit();
        const code = try generateCode(&r);
        defer std.testing.allocator.free(code);
        try std.testing.expect(std.mem.indexOf(u8, code, c.want) != null);
    }
    // 안전한 operand 는 괄호 제거(최소).
    var r = try parseAndTransform(std.testing.allocator, "let x = <T>(obj);");
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "let x = obj") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "(obj)") == null);
}

test "block scoping: super member property names are not lexical references" {
    // 입력은 블록 안 바인딩이 함수 안의 바깥 같은 이름 참조와 겹쳐 실제로 이름을 바꿔야 하는 모양(#4760: 함수 최상위 const 는 var 가 돼도 같은 함수 스코프라 바꾸지 않는다).
    // `super.foo` 도 `static_member_expression` 이고 left 가 super_expression.
    // outer `value` 와 method body 의 inner `value` 가 shadow 될 때 inner
    // 가 rename 되어도 `super.value` 의 property key 는 유지되어야 한다.
    const source =
        \\let value = "outer";
        \\class Base {
        \\  get value() { return "base"; }
        \\}
        \\class Derived extends Base {
        \\  read() {
        \\    { const value = "inner"; use(super.value + value); }
        \\    return value;
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);

    // 핵심: super 의 property key 는 rename 되면 안 됨. inner binding 자체는
    // rename 되어야 — shadowing 이 실제로 트리거됐는지 함께 잠금.
    try std.testing.expect(std.mem.indexOf(u8, code, "super.value$") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "super.value") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "value$") != null);
}

test "block scoping: computed member key is renamed (negative)" {
    // 입력은 블록 안 바인딩이 함수 안의 바깥 같은 이름 참조와 겹쳐 실제로 이름을 바꿔야 하는 모양(#4760: 함수 최상위 const 는 var 가 돼도 같은 함수 스코프라 바꾸지 않는다).
    // computed_member_expression 의 right 는 lexical reference 이므로 inner
    // rename 이 그대로 적용되어야 한다. 위 dot/private/super fix 의 negative
    // 가드.
    const source =
        \\let key = "a";
        \\function pick(o) {
        \\  { const key = "b"; use(o[key]); }
        \\  return key;
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);

    // rename 형식은 `{base}${n}` (lists.zig:238) — 항상 `$` suffix.
    // computed access 의 key 가 inner shadow 로 rename 되어야 함.
    try std.testing.expect(std.mem.indexOf(u8, code, "o[key$") != null);
}

test "block scoping: private field property names are not lexical references" {
    // `obj.#foo` 는 `private_field_expression` 이고 right 는 `#`-prefixed
    // private_identifier 라 block_rename 키 (`foo`) 와 사실상 매칭되지
    // 않는다. 그래도 명시적으로 잠가둠.
    const source =
        \\let value = "outer";
        \\class C {
        \\  #value = 1;
        \\  read() {
        \\    const value = 2;
        \\    return this.#value + value;
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);

    // private field name 은 `#value` 그대로 유지되어야 함 (다운레벨 가도 WeakMap
    // hoist name 으로 들어가야지 block rename 으로 바뀌면 안 됨).
    try std.testing.expect(std.mem.indexOf(u8, code, "#value") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "#value$") == null);
}

test "block scoping + object_extensions: shorthand key kept as property name" {
    // 입력은 블록 안 바인딩이 함수 안의 바깥 같은 이름 참조와 겹쳐 실제로 이름을 바꿔야 하는 모양(#4760: 함수 최상위 const 는 var 가 돼도 같은 함수 스코프라 바꾸지 않는다).
    // `{ routes }` shorthand 의 key 는 property name 이라 block_rename 대상이
    // 아니다. inner `routes` 가 outer `routes` 와 shadow 돼 `routes$N` 으로
    // rename 되더라도 emit 결과는 `{ routes: routes$N }` 이어야 함.
    // object_extensions + block_scoping 콤보에서 expandShorthand 가 key 도
    // visitNode 로 rename 하던 누락을 가드한다.
    const source =
        \\let routes = "outer";
        \\function f() {
        \\  { const routes = "inner"; use({ routes }); }
        \\  return routes;
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{
            .block_scoping = true,
            .object_extensions = true,
        } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);

    // shadowing 으로 inner binding 이 rename 되어야 한다 (전제 확인).
    try std.testing.expect(std.mem.indexOf(u8, code, "routes$") != null);
    // key 는 원래 이름 (`routes`), value 는 rename 된 식별자.
    // codegen 이 minified 또는 expanded 어느 쪽으로 emit 해도 잠근다.
    try std.testing.expect(std.mem.indexOf(u8, code, "routes:routes$") != null or
        std.mem.indexOf(u8, code, "routes: routes$") != null);
    // 버그 형태 — key 자체가 rename 된 출력은 안 나와야 한다.
    try std.testing.expect(std.mem.indexOf(u8, code, "routes$1:") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "routes$1 :") == null);
}

test "#1797 native for-of + block scoping: let 캡처 시 _loop 함수로 추출" {
    // RN preset은 for-of 문법은 유지하지만 block_scoping으로 let/const를 var로 낮춘다.
    // 이때 getter/closure가 loop binding을 캡처하면 native for-of 경로에서도 fresh binding
    // 의미를 보존해야 한다.
    const source =
        \\for (let key of keys) {
        \\  arr.push(() => from[key]);
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "for (var key of") != null);
    const push_pos = std.mem.indexOf(u8, code, "arr.push") orelse unreachable;
    const loop_pos = std.mem.indexOf(u8, code, "_loop") orelse unreachable;
    try std.testing.expect(push_pos > loop_pos);
}

test "#1797 native for-of + block scoping: closure 없으면 _loop 변환 안 함" {
    const source =
        \\for (let key of keys) {
        \\  total += key;
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "for (var key of") != null);
}

test "#1797 native for-of + block scoping: const 도 capture 시 _loop 변환" {
    const source =
        \\for (const key of keys) {
        \\  arr.push(() => from[key]);
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "for (var key of") != null);
}

test "#1797 native for-in + block scoping: let capture → _loop 변환" {
    const source =
        \\for (let key in obj) {
        \\  arr.push(() => obj[key]);
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "for (var key in") != null);
}

test "#1797 native for-of + block scoping: object destructuring 모든 binding 이 params" {
    const source =
        \\for (let { a, b } of pairs) {
        \\  arr.push(() => a + b);
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // 두 binding 모두 _loop param 으로 전달돼야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop(a, b)") != null);
}

test "#1797 native for-of + block scoping: nested loops — 외부/내부 모두 wrap" {
    const source =
        \\for (let x of xs) {
        \\  for (let y of ys) {
        \\    handlers.push(() => x + y);
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // 내부 루프는 y 만 capture (x 는 외부 scope, 내부 _loop 안 들어가도 외부 _loop 으로 fresh)
    // 외부 루프는 x 를 transitive 하게 capture (내부 closure 가 x 사용)
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, code, pos, "_loop")) |found| {
        count += 1;
        pos = found + 5;
    }
    try std.testing.expect(count >= 2); // 외부 _loop fn + 내부 _loop fn 최소 2회 등장
    try std.testing.expect(std.mem.indexOf(u8, code, "for (var x of") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "for (var y of") != null);
}

test "#1797 native for-of + block scoping: continue → return; 으로 변환" {
    const source =
        \\for (let key of keys) {
        \\  if (skip(key)) continue;
        \\  arr.push(() => from[key]);
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // continue 가 return; 으로 변환되어야 — 안 그러면 SyntaxError ("Illegal continue: no surrounding iteration")
    try std.testing.expect(std.mem.indexOf(u8, code, "continue;") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "return;") != null);
}

test "#1797 native for-of + block scoping: break → outer 종료 ret 체인" {
    const source =
        \\for (let key of keys) {
        \\  if (done(key)) break;
        \\  arr.push(() => from[key]);
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // break 검사용 _ret 변수가 호출부에 있어야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "_ret") != null);
}

test "#1797 native for-of + block scoping: return value 보존" {
    const source =
        \\function findValue(keys) {
        \\  for (let key of keys) {
        \\    if (matches(key)) return () => from[key];
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // return value 캡처용 { v: ... } 객체가 있어야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "v:") != null);
}

test "#1797 native for-of + block scoping: labeled break OUTER" {
    const source =
        \\OUTER: for (let key of keys) {
        \\  for (let v of values) {
        \\    if (skip(v)) break OUTER;
        \\    arr.push(() => from[key]);
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // labeled break 가 처리되면 _ret 체인 + label 보존
    try std.testing.expect(std.mem.indexOf(u8, code, "_ret") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "OUTER") != null);
}

// ─── async marker propagation: body 에 await 가 있으면 _loop 도 async + 호출부 await wrap ───

test "#1797 native for-of + block scoping: body await + capture → _loop source-only await driver" {
    const source =
        \\async function f(items) {
        \\  for (let key of items) {
        \\    handlers.push(() => from[key]);
        \\    await use(key);
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // The outer source function remains async.
    try std.testing.expect(std.mem.indexOf(u8, code, "async function") != null);
    // The driver awaits only values yielded by source await expressions.
    try std.testing.expect(std.mem.indexOf(u8, code, "function*") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "await _awaitStep") != null);
}

test "#1797 native for-of + block scoping: body 에 await 없으면 sync _loop" {
    const source =
        \\async function f(items) {
        \\  for (let key of items) {
        \\    handlers.push(() => from[key]);
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "await _loop") == null);
}

test "#1797 native for-of + block scoping: class method capture → _loop 변환" {
    // method_definition 도 closure boundary. body 안의 lexical reference 는
    // capture 로 인식되어야 — per-iteration fresh binding 보존.
    const source =
        \\for (let i = 0; i < n; i++) {
        \\  class C {
        \\    m() { return i; }
        \\  }
        \\  arr.push(C);
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // class method m() 안의 i 가 capture 로 인식되어 _loop wrap
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
}

test "#1797 native for-of + block scoping: class method 안 await → sync _loop (method 책임)" {
    // class method 도 closure boundary — 안의 await 는 method 의 async-ness
    // 책임. enclosing for-of 의 _loop 는 sync 여야 함.
    const source =
        \\function f(items) {
        \\  for (let key of items) {
        \\    class C {
        \\      async m() { await use(key); }
        \\    }
        \\    arr.push(C);
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // class method 안의 await — _loop 는 sync 여야
    try std.testing.expect(std.mem.indexOf(u8, code, "await _loop") == null);
}

test "#1797 native for-of + block scoping: closure 안 await 는 무시 (그 closure 책임)" {
    const source =
        \\async function f(items) {
        \\  for (let key of items) {
        \\    handlers.push(async () => await use(key));
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // body 의 직접 await 가 아닌 inner closure 의 await — _loop 는 sync 여야 함
    try std.testing.expect(std.mem.indexOf(u8, code, "await _loop") == null);
}

test "#1797 native for-await-of + block scoping: capture + body await → _loop source-only await driver" {
    const source =
        \\async function f(stream) {
        \\  for await (let chunk of stream) {
        \\    parts.push(() => chunk);
        \\    await consume(chunk);
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "async function") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "function*") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "await _awaitStep") != null);
    // for-await-of 는 그대로 보존
    try std.testing.expect(std.mem.indexOf(u8, code, "for await (var chunk of") != null);
}

test "#1797 classic for-loop + block scoping: body await + capture → _loop source-only await driver" {
    const source =
        \\async function f(n) {
        \\  for (let i = 0; i < n; i++) {
        \\    fns.push(() => i);
        \\    await tick(i);
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "async function") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "function*") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "await _awaitStep") != null);
}

test "#1797 ES5 down-level for-of + block scoping: body await → _loop source-only await driver" {
    const source =
        \\async function f(items) {
        \\  for (let key of items) {
        \\    handlers.push(() => from[key]);
        \\    await use(key);
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "async function") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "function*") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "await _awaitStep") != null);
}

test "#1797 native for-of + block scoping: try/catch body await → _loop source-only await driver" {
    const source =
        \\async function f(items) {
        \\  for (let key of items) {
        \\    handlers.push(() => from[key]);
        \\    try { await use(key); } catch (e) { log(e); }
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "async function") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "function*") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "await _awaitStep") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "try {") != null);
}

test "#1797 native for-of + block scoping: Promise.then (no await) → sync _loop" {
    const source =
        \\function f(items) {
        \\  for (let key of items) {
        \\    handlers.push(() => from[key]);
        \\    use(key).then(() => log(key));
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // body 에 await 없음 — sync _loop, await wrap 없음
    try std.testing.expect(std.mem.indexOf(u8, code, "async function") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "await _loop") == null);
}

test "#1797 classic for-loop + multiple lexical bindings (i, j) capture" {
    const source =
        \\function f() {
        \\  for (let i = 0, j = 100; i < n; i++, j--) {
        \\    fns.push(() => i + j);
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // 두 binding 모두 _loop param 으로 (순서 결정적)
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop(i, j)") != null);
}

test "#1797 native for-of + block scoping: async closure body 안의 await 는 무시 (negative 강화)" {
    const source =
        \\function f(items) {
        \\  for (let key of items) {
        \\    handlers.push(async function () {
        \\      await use(key);
        \\      return from[key];
        \\    });
        \\  }
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // function expression closure 안 await — _loop 자체는 sync (그 closure 책임)
    try std.testing.expect(std.mem.indexOf(u8, code, "await _loop") == null);
}

test "#1797 native for-of + block scoping: async iife body await → _loop source-only await driver" {
    // 흔치 않지만 실제 RN/web 코드에서 본 패턴 — async function 안 for-of 가 await 사용
    const source =
        \\const result = (async () => {
        \\  for (let item of stream) {
        \\    queue.push(() => item);
        \\    const v = await fetch(item);
        \\    queue.push(v);
        \\  }
        \\})();
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = false, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "async ") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "function*") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "await _awaitStep") != null);
}

test "#1797 bungae __copyProps pattern: getter 가 iteration-local key 캡처" {
    // @radix-ui/react-slot 이 esbuild 로 빌드한 `__copyProps` 의 정확한 패턴.
    // RN Hermes 에서 `React$250 = '19.2.0'` crash 를 재현한 입력.
    const source =
        \\for (let key of __getOwnPropNames(from)) {
        \\  if (!__hasOwnProp.call(to, key) && key !== except)
        \\    __defProp(to, key, {
        \\      get: () => from[key],
        \\      enumerable: true,
        \\    });
        \\}
    ;
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .for_of = true, .block_scoping = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "_loop") != null);
    // 루프 body 에서 직접 __defProp 가 호출되면 회귀 (closure 공유) — _loop 함수 내부로.
    const defprop_pos = std.mem.indexOf(u8, code, "__defProp") orelse unreachable;
    const loop_pos = std.mem.indexOf(u8, code, "_loop") orelse unreachable;
    try std.testing.expect(defprop_pos > loop_pos);
}

// ================================================================
// ES2022 top-level await (#1384)
// ================================================================

/// 모듈 모드로 파싱 (top-level await 허용).
fn parseAsModuleAndTransform(allocator: std.mem.Allocator, source: []const u8, options: TransformOptions) !TestResult {
    const scanner_ptr = try allocator.create(Scanner);
    scanner_ptr.* = try Scanner.init(allocator, source);
    scanner_ptr.is_module = true;

    const parser_ptr = try allocator.create(Parser);
    parser_ptr.* = Parser.init(allocator, scanner_ptr);
    parser_ptr.is_module = true;

    _ = try parser_ptr.parse();

    var t = try Transformer.init(allocator, &parser_ptr.ast, options);
    const root = try t.transform();
    const moved_ast = t.ast;
    t.deinitExceptAst();
    return .{ .ast = moved_ast, .root = root, .scanner = scanner_ptr, .parser = parser_ptr, .allocator = allocator };
}

test "TLA: es2022+ no-op (top_level_await supported)" {
    // TLA 가 지원되는 타겟에서는 await 가 그대로 유지된다.
    const source = "await foo();";
    var r = try parseAsModuleAndTransform(
        std.testing.allocator,
        source,
        .{ .unsupported = .{} },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "await foo()") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "async (") == null);
}

test "TLA: wraps top-level await in async IIFE when unsupported" {
    // top_level_await 만 unsupported: `await` → `(async () => { await ... })()`
    const source = "await foo(); console.log(x);";
    var r = try parseAsModuleAndTransform(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .top_level_await = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // 본문 문 두 개가 async arrow IIFE 안으로 이동한다.
    try std.testing.expect(std.mem.indexOf(u8, code, "async") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "await foo()") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "console.log(x)") != null);
    // bare yield 가 leak 되지 않아야 한다.
    try std.testing.expect(std.mem.indexOf(u8, code, "yield") == null);
}

test "TLA: an async __esm factory keeps the module unsplit when exports can be deferred" {
    // The bundler evaluates such a module inside an async `__esm` factory, so
    // no inner async IIFE splits exports from the locals they read (#5570).
    const source = "const items = [1]; await Promise.resolve(); export const OUT = { items };";
    var r = try parseAsModuleAndTransform(
        std.testing.allocator,
        source,
        .{
            .tla_export_decl_deferrable = true,
            .unsupported = .{ .top_level_await = true },
        },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);

    try std.testing.expect(std.mem.indexOf(u8, code, "async") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "await Promise.resolve()") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "export const OUT = { items }") != null);
}

test "TLA: no top-level await → no wrapping" {
    // TLA 가 없으면 wrap 을 적용하지 않는다 (불필요한 IIFE 생성 방지).
    const source = "console.log(1);";
    var r = try parseAsModuleAndTransform(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .top_level_await = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "async") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "console.log(1)") != null);
}

test "TLA: await inside async function is not wrapped" {
    // 함수 안쪽의 await 는 TLA 가 아니므로 wrap 하지 않는다.
    const source = "async function f() { await g(); }";
    var r = try parseAsModuleAndTransform(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .top_level_await = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // top-level IIFE wrapper 를 추가하지 않았어야 한다.
    try std.testing.expect(std.mem.indexOf(u8, code, "(async () =>") == null);
    // async function 자체는 유지.
    try std.testing.expect(std.mem.indexOf(u8, code, "async function") != null);
}

test "TLA: import declarations are kept outside of wrapper" {
    // ESM 규칙상 import 는 module top-level 에만 올 수 있으므로 IIFE 바깥으로 보존.
    const source =
        \\import { x } from "./x.js";
        \\await x();
    ;
    var r = try parseAsModuleAndTransform(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .top_level_await = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    const import_pos = std.mem.indexOf(u8, code, "import") orelse return error.ImportMissing;
    const async_pos = std.mem.indexOf(u8, code, "async") orelse return error.AsyncMissing;
    try std.testing.expect(import_pos < async_pos);
}

test "#4337 generator for-in 은 native for-in 으로 키 수집 (Object.keys 아님)" {
    // generator 안 for-in 다운레벨: Object.keys(own-only/shadow 취약) 대신 native for-in 으로
    // own+상속 enumerable 키를 수집해야 한다(for-in 의미 보존).
    const source = "function* g(o){ for (var k in o) yield k; }";
    var r = try parseAsModuleAndTransform(
        std.testing.allocator,
        source,
        .{ .unsupported = .{ .generator = true } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // Object.keys 미사용(own-only/shadow). native for-in 으로 객체 `o` 의 키 수집 + push.
    try std.testing.expect(std.mem.indexOf(u8, code, "Object.keys") == null);
    // 객체를 임시 변수에 먼저 담고 그 키를 native for-in 으로 모은다 (#4746 풀이).
    try std.testing.expect(std.mem.indexOf(u8, code, " = o;") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "_keys.push(") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "for (_") != null);
}

test "TLA: ES5 downlevel produces __async + __generator wrap, no bare yield" {
    // target=es5 (async_await + top_level_await + generator 전부 unsupported) 에서
    // bare yield leak 이 없어야 한다 (#1384 재현 케이스).
    const source = "await Promise.resolve(1);";
    var r = try parseAsModuleAndTransform(
        std.testing.allocator,
        source,
        .{ .unsupported = .{
            .top_level_await = true,
            .async_await = true,
            .generator = true,
            .arrow = true,
        } },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // __async 경로를 탔으므로 `yield` 자체는 남지 않고 state machine 으로 변환된다.
    try std.testing.expect(std.mem.indexOf(u8, code, "__async") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "__generator") != null);
    // bare yield 는 없어야 함.
    try std.testing.expect(std.mem.indexOf(u8, code, "yield ") == null);
}

// ============================================================
// verbatimModuleSyntax 테스트 (TS 5.0+)
// ============================================================
//
// 주의: elision 은 semantic analyzer 가 populated symbols 를 만든 뒤에만 발동한다.
// 단위 헬퍼(parseAsModuleAndTransform)는 semantic 을 건너뛰므로 여기서는 transpile 모듈을
// 경유해 end-to-end 로 검증한다.

const transpile_mod = @import("../transpile.zig");

test "verbatimModuleSyntax=false (default): unused value import is elided" {
    var result = try transpile_mod.transpile(
        std.testing.allocator,
        \\import { foo } from "./bar";
    ,
        "input.ts",
        .{},
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "import") == null);
}

test "verbatimModuleSyntax=true: unused value import is preserved" {
    var result = try transpile_mod.transpile(
        std.testing.allocator,
        \\import { foo } from "./bar";
    ,
        "input.ts",
        .{ .verbatim_module_syntax = true },
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "import") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "\"./bar\"") != null);
}

test "verbatimModuleSyntax=true: type-only named specifier 는 여전히 제거" {
    var result = try transpile_mod.transpile(
        std.testing.allocator,
        \\import { type T, foo } from "./bar";
        \\const x = foo;
    ,
        "input.ts",
        .{ .verbatim_module_syntax = true },
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "foo") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "type T") == null);
}

test "verbatimModuleSyntax=true: `import type` 전체 선언은 여전히 drop" {
    // `import type` 은 parse 단계에서 NodeIndex.none 으로 elide 되므로 flag 와 무관.
    var result = try transpile_mod.transpile(
        std.testing.allocator,
        \\import type { T } from "./bar";
    ,
        "input.ts",
        .{ .verbatim_module_syntax = true },
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "import") == null);
}

test "side-effect import 는 verbatim 과 무관하게 항상 보존" {
    // `import "./bar"` 은 binding 이 없어 elision 대상이 아님.
    var result = try transpile_mod.transpile(
        std.testing.allocator,
        \\import "./bar";
    ,
        "input.ts",
        .{},
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "\"./bar\"") != null);
}

test "verbatimModuleSyntax=true: 미사용 default import 보존" {
    var result = try transpile_mod.transpile(
        std.testing.allocator,
        \\import foo from "./bar";
    ,
        "input.ts",
        .{ .verbatim_module_syntax = true },
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "import") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "foo") != null);
}

// ============================================================
// type-only import binding elision (#1791)
//
// analyzer 가 TS type node 에 진입할 때 `type_context_depth` 를 올려 내부 식별자의
// Reference 에 `flags.type_context=true` 를 기록한다. Phase D 는 이 flag 를 근거로
// **named specifier** 에 한정해 "value 참조 0" 인 binding 을 drop.
//
// 회귀 방지 설계 (#1793 revert 원인):
// - default/namespace import 는 JSX pragma / CSS-in-JS default export / namespace
//   member access 같은 implicit value use 가 많아 elision 대상에서 제외
// - `export { X }` re-export 의 local 은 analyzer 가 value 참조로 등록 (이전에는
//   검증만 하고 Reference 를 만들지 않아 Phase D 가 오판)
// - `typeof X` / `keyof X` 는 `value_as_type` bit 로 구분 — type 전용 사용 간주
// ============================================================

test "#1791 type-only elision: positive + negative cases" {
    const Case = struct {
        name: []const u8,
        src: []const u8,
        path: []const u8 = "input.ts",
        verbatim: bool = false,
        must_contain: []const []const u8 = &.{},
        must_not_contain: []const []const u8 = &.{},
    };
    const cases = [_]Case{
        // ---------- POSITIVE: elide 되어야 할 것 ----------
        .{
            .name = "named mixed: type-only specifier 만 drop",
            .src =
            \\import { A, B } from "./lib";
            \\export function f(x: A): void {}
            \\export const v = B();
            ,
            .must_contain = &.{"import { B } from \"./lib\""},
            .must_not_contain = &.{ " A,", ", A ", "{ A," },
        },
        .{
            .name = "named all type-only → declaration 전체 drop",
            .src =
            \\import { A, B } from "./lib";
            \\export function f(x: A): B { return undefined; }
            ,
            .must_not_contain = &.{ "import", "./lib" },
        },
        .{
            .name = "named alias: local 이 type-only 면 해당 specifier 만 drop",
            .src =
            \\import { X as Y, Z } from "./lib";
            \\export function f(x: Y): void {}
            \\export const v = Z();
            ,
            .must_contain = &.{"import { Z } from \"./lib\""},
            .must_not_contain = &.{ "X as Y", " Y,", "{ Y," },
        },
        .{
            .name = "nested generic: Array<Map<string, A>> 안의 A 는 type-only",
            .src =
            \\import { A, Util } from "./lib";
            \\export type T = Array<Map<string, A>>;
            \\export const v = Util();
            ,
            .must_contain = &.{"import { Util } from \"./lib\""},
            .must_not_contain = &.{"{ A,"},
        },
        .{
            .name = "typeof X: value_as_type 로 분류되어 drop",
            .src =
            \\import { X, Used } from "./lib";
            \\export type T = typeof X;
            \\export const v = Used();
            ,
            .must_contain = &.{"import { Used } from \"./lib\""},
            .must_not_contain = &.{"{ X,"},
        },

        // ---------- NEGATIVE: keep 되어야 할 것 (false positive 방지) ----------
        .{
            // #1793 revert 의 직접 원인 — `export { React }` 의 React 가 value 참조.
            // analyzer 가 이 local 을 resolveIdentifier 로 등록하므로 Phase D 가 유지.
            .name = "export re-export: named specifier 는 유지",
            .src =
            \\import { A, B } from "./lib";
            \\export { A, B };
            ,
            .must_contain = &.{"import { A, B } from \"./lib\""},
        },
        .{
            // #5595: tsc·esbuild 처럼 타입으로만 쓴 default/namespace 도 지운다.
            .name = "default binding: type-only 사용이면 drop",
            .src =
            \\import Foo from "./lib";
            \\export function f(x: Foo): void {}
            ,
            .must_not_contain = &.{"./lib"},
        },
        .{
            .name = "namespace binding: type-only 사용이면 drop",
            .src =
            \\import * as NS from "./lib";
            \\export function f(x: NS.Foo): void {}
            ,
            .must_not_contain = &.{"./lib"},
        },
        .{
            // JS 의 import 는 모듈을 평가한다 — 쓰지 않아도 유지.
            .name = "JS default/namespace binding: 미사용이어도 유지",
            .path = "input.js",
            .src =
            \\import Foo from "./lib";
            \\import * as NS from "./lib";
            \\export const x = 1;
            ,
            .must_contain = &.{ "import Foo from \"./lib\"", "import * as NS from \"./lib\"" },
        },
        .{
            .name = "namespace member access: value 참조로 유지",
            .src =
            \\import * as React from "react";
            \\export const C = React.forwardRef((a: any, r: any) => null);
            ,
            .must_contain = &.{"import * as React from \"react\""},
        },
        .{
            .name = "class extends: base 는 value 참조로 유지",
            .src =
            \\import { Base } from "./lib";
            \\export class Derived extends Base {}
            ,
            .must_contain = &.{"import { Base } from \"./lib\""},
        },
        .{
            // 함수 호출의 인자 — 가장 일반적인 value 참조.
            .name = "function argument: value 참조로 유지",
            .src =
            \\import { handler, Token } from "./di";
            \\export const result = handler(Token);
            ,
            .must_contain = &.{"import { handler, Token } from \"./di\""},
        },
        .{
            // 조건식 / 연산 — value 참조.
            .name = "conditional expression: value 참조로 유지",
            .src =
            \\import { flag, fallback } from "./lib";
            \\export const v = flag ? 1 : fallback();
            ,
            .must_contain = &.{"import { flag, fallback } from \"./lib\""},
        },
        .{
            // `import type { X }` 전체 type-only 는 parse 단계에서 drop.
            .name = "import type 전체 선언은 parse 단계에서 drop",
            .src =
            \\import type { A } from "./lib";
            \\export const x = 1;
            ,
            .must_not_contain = &.{ "import", "./lib" },
        },
        .{
            // `import { type X, Y }` inline type modifier — X 만 drop.
            .name = "inline type modifier: 해당 specifier 만 drop",
            .src =
            \\import { type A, B } from "./lib";
            \\export function f(x: A): void { B(); }
            ,
            .must_contain = &.{"import { B } from \"./lib\""},
            .must_not_contain = &.{ "type A", "{ A,", ", A }" },
        },

        // ---------- VERBATIM: 명시적 보존 ----------
        .{
            .name = "verbatim=true: named type-only 도 보존",
            .src =
            \\import { A, B } from "./lib";
            \\export function f(x: A): void { B(); }
            ,
            .verbatim = true,
            .must_contain = &.{"import { A, B } from \"./lib\""},
        },
        .{
            .name = "verbatim=true: 완전 unused named 도 보존",
            .src =
            \\import { A } from "./lib";
            \\export const x = 1;
            ,
            .verbatim = true,
            .must_contain = &.{"import { A } from \"./lib\""},
        },

        // ---------- UNUSED (Phase D 가 value-unused 도 포괄) ----------
        .{
            // named binding 이 아예 참조되지 않은 경우 — declare Reference 만 존재.
            // value read 가 없으므로 elide. value-unused 경로 검증.
            .name = "named completely unused: drop",
            .src =
            \\import { A } from "./lib";
            \\export const x = 1;
            ,
            .must_not_contain = &.{ "import", "./lib" },
        },

        // ---------- SIDE-EFFECT IMPORT: 항상 유지 ----------
        .{
            .name = "side-effect import: 항상 유지",
            .src =
            \\import "./side-effect";
            \\export const x = 1;
            ,
            .must_contain = &.{"./side-effect"},
        },

        // ---------- JSX: default import 유지 확인 (.tsx) ----------
        .{
            // JSX classic transform 은 `React.createElement` 를 주입 — React 가 value
            // 참조. Phase D 가 default 를 건드리지 않으므로 직접 드롭되지 않지만,
            // 회귀 방지 차원에서 명시 확인.
            .name = "JSX pragma: default React 는 JSX 있는 파일에서 유지",
            .src =
            \\import React from "react";
            \\export const App = () => <div />;
            ,
            .path = "input.tsx",
            .must_contain = &.{"import React from \"react\""},
        },
    };
    for (cases) |c| {
        var result = try transpile_mod.transpile(
            std.testing.allocator,
            c.src,
            c.path,
            .{ .verbatim_module_syntax = c.verbatim },
        );
        defer result.deinit(std.testing.allocator);
        for (c.must_contain) |needle| {
            std.testing.expect(std.mem.indexOf(u8, result.code, needle) != null) catch |e| {
                std.debug.print("case '{s}': expected substring '{s}' in {s}\n", .{ c.name, needle, result.code });
                return e;
            };
        }
        for (c.must_not_contain) |forbidden| {
            std.testing.expect(std.mem.indexOf(u8, result.code, forbidden) == null) catch |e| {
                std.debug.print("case '{s}': forbidden substring '{s}' found in {s}\n", .{ c.name, forbidden, result.code });
                return e;
            };
        }
    }
}

// ============================================================
// #3063: classic JSX factory(named import) 가 elision 되지 않아야 한다
//
// classic JSX lowering 은 `<App/>` 를 `h(App, null)` 로 바꾸지만, elision 이 보는
// reference/binding_lite 스캔은 lowering 전 AST 를 본다 — factory `h` 가 import 의
// 유일한 사용처면 specifier 가 잘못 제거되어 `h(...)` 가 ReferenceError 가 됐다.
// ============================================================

test "#3063 classic JSX factory named import 보존 / non-JSX 는 그대로 elide" {
    // factory(h) 가 유일 사용처 — 보존되어야 함.
    {
        var result = try transpile_mod.transpile(
            std.testing.allocator,
            \\import { h } from "preact";
            \\export const App = () => <p>x</p>;
        ,
            "input.jsx",
            .{ .jsx_runtime = .classic, .jsx_factory = "h", .jsx_fragment = "Fragment" },
        );
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "\"preact\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "h(\"p\"") != null);
    }
    // fragment(Fragment) 도 보존 — `<>...</>` lowering 이 참조.
    {
        var result = try transpile_mod.transpile(
            std.testing.allocator,
            \\import { h, Fragment } from "preact";
            \\export const App = () => <><p>a</p><p>b</p></>;
        ,
            "input.jsx",
            .{ .jsx_runtime = .classic, .jsx_factory = "h", .jsx_fragment = "Fragment" },
        );
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "\"preact\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "h(Fragment") != null);
    }
    // JSX 없는 파일 — 같은 이름이어도 정상 elide (over-keep 회귀 방지).
    {
        var result = try transpile_mod.transpile(
            std.testing.allocator,
            \\import { h } from "preact";
            \\export const x = 1;
        ,
            "input.ts",
            .{ .jsx_runtime = .classic, .jsx_factory = "h", .jsx_fragment = "Fragment" },
        );
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "import") == null);
    }
}

// ============================================================
// D026: per-file JSX pragma 주석 — `@jsx` / `@jsxFrag` / `@jsxRuntime` / `@jsxImportSource`
//
// lexer 가 주석에서 감지(scanner.jsx_*_pragma) → AST 로 carry → transform 단계에서
// `TransformOptions.withModuleJsxPragmas` 가 module 단위로 jsx 설정 override.
// 우선순위: file pragma > tsconfig/CLI (esbuild/TypeScript 동일).
// ============================================================

test "D026 per-file JSX pragma override" {
    // `@jsx` / `@jsxFrag` → classic factory/fragment override (default `React.createElement` 무시).
    {
        var result = try transpile_mod.transpile(
            std.testing.allocator,
            \\/** @jsx h */
            \\/** @jsxFrag Fragment */
            \\import { h, Fragment } from "preact";
            \\export const App = () => <><p>a</p></>;
        ,
            "input.jsx",
            .{},
        );
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "h(Fragment") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "React.createElement") == null);
        // #3063 elision 연동 — pragma 가 effective factory/fragment 를 정하므로 specifier 도 보존.
        try std.testing.expect(std.mem.indexOf(u8, result.code, "\"preact\"") != null);
    }
    // single-line `// @jsx h` 도 동일.
    {
        var result = try transpile_mod.transpile(
            std.testing.allocator,
            \\// @jsx h
            \\import { h } from "preact";
            \\export const App = () => <div>c</div>;
        ,
            "input.jsx",
            .{},
        );
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "h(\"div\"") != null);
    }
    // `@jsxImportSource` → automatic import source override.
    {
        var result = try transpile_mod.transpile(
            std.testing.allocator,
            \\/** @jsxImportSource preact */
            \\export const App = () => <p>x</p>;
        ,
            "input.jsx",
            .{ .jsx_runtime = .automatic },
        );
        defer result.deinit(std.testing.allocator);
        // `"preact/jsx-runtime"` 가 `react/jsx-runtime` 을 substring 으로 포함하므로
        // 음성 단언은 `from "react/jsx-runtime"` 처럼 quote 까지 포함해 검사.
        try std.testing.expect(std.mem.indexOf(u8, result.code, "\"preact/jsx-runtime\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "from \"react/jsx-runtime\"") == null);
    }
    // `@jsxImportSource @emotion/react` → scoped 패키지 전체 경로 보존 (#3615).
    // 이전엔 `/` 가 pragma 값 종료로 오인되어 `@emotion` 으로 잘려 `@emotion/jsx-runtime`
    // (존재하지 않는 패키지) import 가 생성, 번들 시 `require()` fallback → 브라우저 크래시.
    {
        var result = try transpile_mod.transpile(
            std.testing.allocator,
            \\/** @jsxImportSource @emotion/react */
            \\export const App = () => <p>x</p>;
        ,
            "input.jsx",
            .{ .jsx_runtime = .automatic },
        );
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "\"@emotion/react/jsx-runtime\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "\"@emotion/jsx-runtime\"") == null);
    }
    // `@jsxRuntime classic` → automatic 기본 프로젝트를 classic 으로 전환.
    {
        var result = try transpile_mod.transpile(
            std.testing.allocator,
            \\/** @jsxRuntime classic */
            \\/** @jsx h */
            \\import { h } from "preact";
            \\export const App = () => <div>d</div>;
        ,
            "input.jsx",
            .{ .jsx_runtime = .automatic },
        );
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "h(\"div\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "jsx-runtime") == null);
    }
    // `@jsx h` 만 + effective runtime automatic → factory 무시 (automatic transform 그대로).
    // (warning 도 함께 emit 되지만 std.log.warn 은 여기서 단언 불가 — 동작만 검증.)
    {
        var result = try transpile_mod.transpile(
            std.testing.allocator,
            \\/** @jsx h */
            \\export const App = () => <p>x</p>;
        ,
            "input.jsx",
            .{ .jsx_runtime = .automatic },
        );
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "jsx-runtime") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "h(\"p\"") == null);
    }
}

// ============================================================
// --define 치환 (#1552)
// ============================================================

test "define: optional chaining + global root prefix 매칭" {
    const Case = struct {
        name: []const u8,
        src: []const u8,
        must_contain: []const []const u8,
        must_not_contain: []const []const u8,
    };
    const defines = [_]transformer_mod.DefineEntry{
        .{ .key = "process.env.NODE_ENV", .value = "\"production\"" },
    };
    const cases = [_]Case{
        .{
            .name = "simple chain",
            .src = "const x = process.env.NODE_ENV;",
            .must_contain = &.{"\"production\""},
            .must_not_contain = &.{"process.env"},
        },
        .{
            .name = "optional chaining (?.)",
            .src = "const x = process?.env?.NODE_ENV;",
            .must_contain = &.{"\"production\""},
            .must_not_contain = &.{"?."},
        },
        .{
            .name = "globalThis + optional chaining",
            .src = "const x = globalThis.process?.env?.NODE_ENV;",
            .must_contain = &.{"\"production\""},
            .must_not_contain = &.{"globalThis"},
        },
        .{
            // anti-regression: 이름이 비슷하지만 다른 식은 치환하지 않아야.
            .name = "unrelated identifiers preserved",
            .src = "const a = process.env.PORT; const b = other.env.NODE_ENV;",
            .must_contain = &.{ "process.env.PORT", "other.env.NODE_ENV" },
            .must_not_contain = &.{"\"production\""},
        },
    };
    for (cases) |c| {
        var result = try transpile_mod.transpile(
            std.testing.allocator,
            c.src,
            "input.ts",
            .{ .define = &defines },
        );
        defer result.deinit(std.testing.allocator);
        for (c.must_contain) |needle| {
            std.testing.expect(std.mem.indexOf(u8, result.code, needle) != null) catch |e| {
                std.debug.print("case '{s}': expected substring '{s}' in {s}\n", .{ c.name, needle, result.code });
                return e;
            };
        }
        for (c.must_not_contain) |forbidden| {
            std.testing.expect(std.mem.indexOf(u8, result.code, forbidden) == null) catch |e| {
                std.debug.print("case '{s}': forbidden substring '{s}' found in {s}\n", .{ c.name, forbidden, result.code });
                return e;
            };
        }
    }
}

// ─────────────────────────────────────────────────────────────────
// HMR regression guard
//
// 같은 parser ast 로 Transformer.init → transform 을 여러 번 호출할 때 parser
// 노드 영역이 변경되지 않음을 보장. HMR rebuild 2회차에서 stale 상태를 읽어
// Ast.getNode OOB 가 나는 시나리오 (번개 ExampleApp 1172 모듈에서 재현됨) 를
// 유닛 단에서 포착. 현재 구현은 `source_ast: *const Ast` 로 타입 레벨에서
// 보호하지만 D1 in-place 경로 재도입 시엔 이 검증이 필수다.
// ─────────────────────────────────────────────────────────────────

/// 테스트 전용 — Ast 내부 배열 bit-identical 비교용 스냅샷.
const AstSnapshot = struct {
    nodes: []Node,
    extra_data: []u32,
    string_table: []u8,
    string_interns_count: u32,

    fn take(allocator: std.mem.Allocator, ast: *const Ast) !AstSnapshot {
        return .{
            .nodes = try allocator.dupe(Node, ast.nodes.items),
            .extra_data = try allocator.dupe(u32, ast.extra_data.items),
            .string_table = try allocator.dupe(u8, ast.string_table.items),
            .string_interns_count = ast.string_interns.count(),
        };
    }

    fn deinit(self: *AstSnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.nodes);
        allocator.free(self.extra_data);
        allocator.free(self.string_table);
    }

    fn assertMatches(self: AstSnapshot, ast: *const Ast) !void {
        try std.testing.expectEqual(self.extra_data.len, ast.extra_data.items.len);
        try std.testing.expectEqual(self.string_table.len, ast.string_table.items.len);
        try std.testing.expectEqual(self.string_interns_count, ast.string_interns.count());
        try std.testing.expectEqualSlices(u32, self.extra_data, ast.extra_data.items);
        try std.testing.expectEqualSlices(u8, self.string_table, ast.string_table.items);
        // Node 는 extern struct 라 padding 없는 bit-identical 비교 가능.
        try std.testing.expectEqualSlices(
            u8,
            std.mem.sliceAsBytes(self.nodes),
            std.mem.sliceAsBytes(ast.nodes.items),
        );
    }
};

fn runTransformTwiceAndAssertParserUnchanged(allocator: std.mem.Allocator, source: []const u8) !void {
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    _ = try parser.parse();

    var snap = try AstSnapshot.take(allocator, &parser.ast);
    defer snap.deinit(allocator);

    var t1 = try Transformer.init(allocator, &parser.ast, .{});
    _ = try t1.transform();
    t1.deinit();
    try snap.assertMatches(&parser.ast);

    // 2회차: 1회차가 오염됐다면 여기서 stale state 위에서 시작해 OOB/오답 유발.
    var t2 = try Transformer.init(allocator, &parser.ast, .{});
    _ = try t2.transform();
    t2.deinit();
    try snap.assertMatches(&parser.ast);
}

test "HMR guard: plain module — transform twice, parser ast unchanged" {
    try runTransformTwiceAndAssertParserUnchanged(
        std.testing.allocator,
        "export const x = 1; export function foo() { return x; }",
    );
}

test "HMR guard: function with default + destructuring + rest params" {
    // function parameter lowering (default/rest/destructuring) 이 parser function
    // 노드의 params/body 참조를 새 노드로 바꾸는 대표 경로.
    try runTransformTwiceAndAssertParserUnchanged(std.testing.allocator,
        \\export function foo(a = 1, [b, c], ...rest) {
        \\  const { x, y } = bar();
        \\  return a + b + c + x + y + rest.length;
        \\}
    );
}

test "HMR guard: class with private field + method" {
    // class lowering 이 method body 와 private 필드 접근을 재작성하는 경로.
    try runTransformTwiceAndAssertParserUnchanged(std.testing.allocator,
        \\export class K extends Base {
        \\  #secret = 1;
        \\  method() { return this.#secret; }
        \\  static factory(x = 1) { return new K(x); }
        \\}
    );
}

test "HMR guard: export default with function + async" {
    // default export wrapper + async 조합 — OOB 스택에 visitExportDefaultDeclaration 로 자주 등장.
    try runTransformTwiceAndAssertParserUnchanged(std.testing.allocator,
        \\export default async function main(opts = {}) {
        \\  const { count = 3, name } = opts;
        \\  for (let i = 0; i < count; i++) await work(name, i);
        \\}
    );
}

test "HMR guard: variable declaration with complex initializers" {
    // downgradeToVar / mergeDecls 가 variable_declaration 의 kind/list 를 건드리는 경로.
    try runTransformTwiceAndAssertParserUnchanged(std.testing.allocator,
        \\const x = { a: 1, b: [2, 3], c: foo() };
        \\const y = (n) => n * 2;
        \\const z = typeof x === "object";
    );
}

// ===== module_specifier_map: cherry-pick split tests =====

const lodash_map: []const transformer_mod.ModuleSpecifierMapEntry = &.{
    .{ .module = "lodash", .template = "lodash/{name}" },
};

fn assertSplitImport(
    result: *const TestResult,
    expected_name: []const u8,
    expected_path: []const u8,
    stmt_idx: u32,
) !void {
    const program = result.ast.getNode(result.root);
    const list = program.data.list;
    try std.testing.expect(stmt_idx < list.len);
    const decl_idx: NodeIndex = @fromBackingInt(@intCast(result.ast.extra_data.items[list.start + stmt_idx]));
    const decl = result.ast.getNode(decl_idx);
    try std.testing.expectEqual(Tag.import_declaration, decl.tag);

    const e = decl.data.extra;
    const specs_start = result.ast.extra_data.items[e];
    const specs_len = result.ast.extra_data.items[e + 1];
    const source_idx: NodeIndex = @fromBackingInt(@intCast(result.ast.extra_data.items[e + 2]));
    try std.testing.expectEqual(@as(u32, 1), specs_len);

    const spec_idx: NodeIndex = @fromBackingInt(@intCast(result.ast.extra_data.items[specs_start]));
    const spec = result.ast.getNode(spec_idx);
    try std.testing.expectEqual(Tag.import_default_specifier, spec.tag);
    try std.testing.expectEqualStrings(expected_name, result.ast.getText(spec.data.string_ref));

    const source = result.ast.getNode(source_idx);
    try std.testing.expectEqual(Tag.string_literal, source.tag);
    const source_text = result.ast.getText(source.data.string_ref);
    // quoted ('lodash/map') — strip
    try std.testing.expect(source_text.len >= 2);
    try std.testing.expectEqualStrings(expected_path, source_text[1 .. source_text.len - 1]);
}

test "module_specifier_map: single named import → default + path" {
    var r = try parseAndTransformWithOpts(
        std.testing.allocator,
        "import { map } from 'lodash';",
        .{ .module_specifier_map = lodash_map },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
    try assertSplitImport(&r, "map", "lodash/map", 0);
}

test "module_specifier_map: multi named import → split into N defaults" {
    var r = try parseAndTransformWithOpts(
        std.testing.allocator,
        "import { map, filter, reduce } from 'lodash';",
        .{ .module_specifier_map = lodash_map },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 3), r.statementCount());
    try assertSplitImport(&r, "map", "lodash/map", 0);
    try assertSplitImport(&r, "filter", "lodash/filter", 1);
    try assertSplitImport(&r, "reduce", "lodash/reduce", 2);
}

test "module_specifier_map: unmapped source unchanged" {
    var r = try parseAndTransformWithOpts(
        std.testing.allocator,
        "import { foo } from 'react';",
        .{ .module_specifier_map = lodash_map },
    );
    defer r.deinit();
    // 'react' 는 매핑 안 됨 — 원본 named 형태 유지 (1 statement, 1 named specifier)
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
    const program = r.ast.getNode(r.root);
    const decl_idx: NodeIndex = @fromBackingInt(@intCast(r.ast.extra_data.items[program.data.list.start]));
    const decl = r.ast.getNode(decl_idx);
    const specs_start = r.ast.extra_data.items[decl.data.extra];
    const spec_idx: NodeIndex = @fromBackingInt(@intCast(r.ast.extra_data.items[specs_start]));
    try std.testing.expectEqual(Tag.import_specifier, r.ast.getNode(spec_idx).tag);
}

test "module_specifier_map: aliased specifier left unchanged" {
    // alias (`{ map as m }`) 는 분해 X — caller 가 path import 후 추가 alias 필요한 케이스 회피.
    var r = try parseAndTransformWithOpts(
        std.testing.allocator,
        "import { map as m } from 'lodash';",
        .{ .module_specifier_map = lodash_map },
    );
    defer r.deinit();
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
    const program = r.ast.getNode(r.root);
    const decl_idx: NodeIndex = @fromBackingInt(@intCast(r.ast.extra_data.items[program.data.list.start]));
    const decl = r.ast.getNode(decl_idx);
    const specs_start = r.ast.extra_data.items[decl.data.extra];
    const spec_idx: NodeIndex = @fromBackingInt(@intCast(r.ast.extra_data.items[specs_start]));
    try std.testing.expectEqual(Tag.import_specifier, r.ast.getNode(spec_idx).tag);
}

test "module_specifier_map: default + named mix unchanged" {
    var r = try parseAndTransformWithOpts(
        std.testing.allocator,
        "import _, { map } from 'lodash';",
        .{ .module_specifier_map = lodash_map },
    );
    defer r.deinit();
    // default import 가 섞이면 분해 조건 미충족 — unchanged
    try std.testing.expectEqual(@as(u32, 1), r.statementCount());
}

// ============================================================
// #2475 audit — stack-bounded buffer 회귀 가드
// ============================================================

test "#2470 regression: 50 TS parameter properties — all this.aN assignments emitted" {
    // 이전 32-stack-cap 시 33번째부터 silently drop → this.a32 ~ this.a49 누락.
    // dynamic ArrayList 로 전환 후 50개 모두 emit 되는지 확인.
    const allocator = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(allocator);
    try src.appendSlice(allocator, "class Service { constructor(");
    var i: u32 = 0;
    while (i < 50) : (i += 1) {
        if (i > 0) try src.appendSlice(allocator, ", ");
        try src.print(allocator, "public a{d}", .{i});
    }
    try src.appendSlice(allocator, ") {} }");

    var r = try parseAndTransform(allocator, src.items);
    defer r.deinit();
    const code = try generateCode(&r);
    defer allocator.free(code);

    var idx: u32 = 0;
    while (idx < 50) : (idx += 1) {
        var needle_buf: [32]u8 = undefined;
        const needle = try std.fmt.bufPrint(&needle_buf, "this.a{d}", .{idx});
        try std.testing.expect(std.mem.indexOf(u8, code, needle) != null);
    }
}

test "#2471 regression: 100-key object destructuring + rest — all keys excluded" {
    // 이전 64-stack-cap 시 65번째부터 silently drop → __rest exclude list 가 짧아져
    // rest 안에 누락돼야 할 키가 들어감. dynamic ArrayList 로 전환 후 100 키 모두 등록.
    const allocator = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(allocator);
    try src.appendSlice(allocator, "var { ");
    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        if (i > 0) try src.appendSlice(allocator, ", ");
        try src.print(allocator, "k{d}", .{i});
    }
    try src.appendSlice(allocator, ", ...rest } = obj;");

    // ES2018 object rest 는 target<es2018 에서 __rest 로 lowering. es5 target 사용.
    var r = try parseAndTransformWithOptions(allocator, src.items, .{
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
    });
    defer r.deinit();
    const code = try generateCode(&r);
    defer allocator.free(code);

    // exclude list 의 모든 "kN" 문자열 리터럴이 출력에 등장해야 한다.
    var idx: u32 = 0;
    while (idx < 100) : (idx += 1) {
        var needle_buf: [32]u8 = undefined;
        const needle = try std.fmt.bufPrint(&needle_buf, "\"k{d}\"", .{idx});
        try std.testing.expect(std.mem.indexOf(u8, code, needle) != null);
    }
}

// ============================================================
// experimentalDecorators + private member 다운레벨 (#3/#4 회귀)
// experimental_decorators(또는 useDefineForClassFields:false) 경로는
// visitClassWithAssignSemantics 를 타는데, 이 경로가 lowerPrivateMembers 를
// 호출하지 않아 es2021 타깃에서도 private member 가 raw `#` 로 남던 버그.
// ============================================================

test "experimentalDecorators + private: static #field update 다운레벨 (es2021)" {
    // class C { static #n=0; @dec f=1; static inc(){ return C.#n++ } }
    // es2021 타깃 → static private field 와 그 update(C.#n++)가 다운레벨돼야 한다.
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "class C { static #n = 0; @dec f = 1; static inc() { return C.#n++; } }",
        .{ .experimental_decorators = true, .unsupported = TransformOptions.compat.fromESTarget(.es2021) },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    // raw `#n` 이 남으면 es2021 런타임에서 실행 불가 — 다운레벨 누락.
    try std.testing.expect(std.mem.indexOf(u8, code, "#n") == null);
}

test "experimentalDecorators + private: class expression private method 다운레벨 (es2021)" {
    // const C = class { #m(){return 1} run(){return this.#m()} @dec f=1 }
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "const C = class { #m() { return 1; } run() { return this.#m(); } @dec f = 1; };",
        .{ .experimental_decorators = true, .unsupported = TransformOptions.compat.fromESTarget(.es2021) },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "#m") == null);
}

// #3680 회귀 가드: experimental_decorators + private member 동반 시 public field decorator 가
// silent drop 되지 않아야 한다. lowerPrivateMembers 의 lower_fields 분기가 deco_len>0 인 field 를
// ctor 로 이동하면(decorator 정보 손실) classifyClassMember 가 못 보고 __decorateClass 가 미emit.
test "experimentalDecorators + private: @dec field 가 private 동반에도 emit (#3680)" {
    var r = try parseAndTransformWithOptions(
        std.testing.allocator,
        "function dec(t,k){return t} class C { #p = 1; @dec f = 2; }",
        .{ .experimental_decorators = true, .unsupported = TransformOptions.compat.fromESTarget(.es2021) },
    );
    defer r.deinit();
    const code = try generateCode(&r);
    defer std.testing.allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "__decorateClass") != null);
}

// ============================================================
// RFC_TRANSFORMER_OWN_AST PR-1: Transformer.initFromOwnedAst
// cloneForTransformer 회피 — caller 가 ast 인스턴스의 lifetime 보유, transformer 가
// *동일 instance* 를 직접 mutate. transpile path 전용 (bundler 는 원본 보존 의무라 init 유지).
// ============================================================

/// helper — 빈 program 노드 한 개를 가진 pristine parser AST 를 만든다.
fn buildEmptyProgramAst(allocator: std.mem.Allocator) !Ast {
    var ast = Ast.init(allocator, "");
    errdefer ast.deinit();
    const empty_list = try ast.addNodeList(&.{});
    _ = try ast.addNode(.{
        .tag = .program,
        .span = .{ .start = 0, .end = 0 },
        .data = .{ .list = empty_list },
    });
    return ast;
}

/// helper — type alias 한 개만 있는 program (strip 검증용 fixture).
fn buildTypeAliasProgramAst(allocator: std.mem.Allocator) !Ast {
    var ast = Ast.init(allocator, "type Foo = string;");
    errdefer ast.deinit();
    const ta = try ast.addEmptyExtraNode(.ts_type_alias_declaration, .{ .start = 0, .end = 18 });
    const list = try ast.addNodeList(&.{ta});
    _ = try ast.addNode(.{
        .tag = .program,
        .span = .{ .start = 0, .end = 18 },
        .data = .{ .list = list },
    });
    return ast;
}

test "initFromOwnedAst: transformer.ast 가 source_ast 와 동일 instance" {
    // clone 하지 않으므로 transformer.ast 의 포인터가 호출자가 넘긴 ast 와 같아야 한다.
    var src_ast = try buildEmptyProgramAst(std.testing.allocator);
    defer src_ast.deinit();

    var t = try Transformer.initFromOwnedAst(std.testing.allocator, &src_ast, .{});
    defer t.deinit();

    // 핵심 invariant: clone 안 함 → 동일 인스턴스.
    try std.testing.expectEqual(@as(*Ast, &src_ast), t.ast);
    // boundary 가 호출 시점 nodes.items.len 으로 스냅샷 (init 의 clone-after 와 동일 의미).
    try std.testing.expectEqual(
        @as(u32, @intCast(src_ast.nodes.items.len)),
        src_ast.transform_boundary.?,
    );
}

test "initFromOwnedAst: type_alias_declaration strip → init 과 동일 결과" {
    // strip 동작이 own path 에서도 정확히 작동하는지 init (clone) 과 cross-check.

    var ast_a = try buildTypeAliasProgramAst(std.testing.allocator);
    defer ast_a.deinit();
    var t_a = try Transformer.init(std.testing.allocator, &ast_a, .{});
    defer t_a.deinit();
    const root_a = try t_a.transform();
    const res_a = t_a.ast.getNode(root_a);

    var ast_b = try buildTypeAliasProgramAst(std.testing.allocator);
    defer ast_b.deinit();
    var t_b = try Transformer.initFromOwnedAst(std.testing.allocator, &ast_b, .{});
    defer t_b.deinit();
    const root_b = try t_b.transform();
    const res_b = t_b.ast.getNode(root_b);

    // 둘 다 program 이고 list 가 비어야 (type alias 제거) + 동등성.
    try std.testing.expectEqual(Tag.program, res_a.tag);
    try std.testing.expectEqual(res_a.tag, res_b.tag);
    try std.testing.expectEqual(@as(u32, 0), res_a.data.list.len);
    try std.testing.expectEqual(res_a.data.list.len, res_b.data.list.len);
}

test "initFromOwnedAst: deinit 이 caller 의 ast 를 건드리지 않는다" {
    // ownership 이 호출자에 있으므로 transformer.deinit 후에도 src_ast 가 valid.
    // src_ast.deinit() 가 호출되기 *전* 에 t.deinit() 만 실행한 시점에서 src_ast 가
    // 살아있어야 하므로, defer 가 아닌 명시적 t.deinit() 로 호출 순서를 통제한다.
    // (Transformer.deinit 이 self.ast 에 손대면 다음 ast 접근에서 testing.allocator
    // 가 use-after-free 또는 stale data 로 검출.)
    var src_ast = try buildEmptyProgramAst(std.testing.allocator);
    defer src_ast.deinit();

    var t = try Transformer.initFromOwnedAst(std.testing.allocator, &src_ast, .{});
    _ = try t.transform();
    t.deinit();

    // t.deinit 후 src_ast.nodes 접근 — testing.allocator 가 free 된 메모리 read 를 감지.
    try std.testing.expect(src_ast.nodes.items.len > 0);
    const root_node = src_ast.getNode(@fromBackingInt(@intCast(src_ast.nodes.items.len - 1)));
    try std.testing.expectEqual(Tag.program, root_node.tag);
}

// ============================================================
// (#4596) 합성(주입) import 노드의 span 불변식
// ============================================================

// transformer 가 주입하는 import_declaration (JSX automatic runtime / runtime helper) 은
// 대응하는 원본 소스 텍스트가 없다. 그런데 호출자(`driver.zig`)는 prepend 대상인 program root
// 의 span = **파일 전체 범위** 를 넘긴다. 이를 노드 span 으로 그대로 쓰면, span 포함 관계로
// "이 참조가 선언 안에 있나" 를 판정하는 소비자에게 이 import 가 *모듈 전체를 덮는 선언 범위*
// 로 보인다 (`NamespaceAccessIndex.decl_ranges` → `isInDecl`). 그러면 그 모듈의 모든 namespace
// 참조가 "선언 내부라 참조 아님" 으로 skip 되어 멤버 사용이 0건으로 집계되고, tree-shaker 가
// 살아있는 export 를 제거한다 → 출력엔 `_jsx(Root)` 참조만 남는 dangling ReferenceError (#4596).
// 그래서 합성 노드 span 은 zero-length anchor 여야 한다.
//
// arena allocator 사용: JSX lowering 의 임시 버퍼(quoteString/processJSXText)는 개별 free 하지
// 않는 arena 전제 코드다 (production 은 transpile.zig / emitter.zig / transform_prepass.zig 모두
// arena_alloc 전달). GPA 로 돌리면 그 임시 버퍼가 leak 으로 잡힌다.
/// 합성(transformer 생성) import 판별 — 소스 specifier 리터럴의 span 이 string_table 참조면
/// transformer 가 `ast.addString` 으로 만든 노드다. 원본 import 의 specifier 는 실제 소스 범위다.
/// specifier **텍스트**로 나누면(`"jsx-runtime"` 포함 여부 등) runtime helper import 가 원본으로
/// 오분류돼, 정작 같이 고친 injector 가 무검증으로 남고 반대 단언에 걸린다.
fn isSyntheticImport(source_span_start: u32) bool {
    return (source_span_start & Ast.STRING_TABLE_BIT) != 0;
}

/// 주입 import 의 span 불변식 검사 — `(합성 건수, 원본 건수)` 반환.
fn checkInjectedImportSpans(ast: *Ast) !struct { synthetic: usize, original: usize } {
    const module_mod = @import("../parser/module.zig");
    var synthetic: usize = 0;
    var original: usize = 0;
    for (ast.nodes.items) |node| {
        if (node.tag != .import_declaration) continue;
        const extras = module_mod.readImportDeclExtras(ast, node.data.extra);
        const source_node = ast.getNode(extras.source);
        if (isSyntheticImport(source_node.span.start)) {
            synthetic += 1;
            // 합성 노드: zero-length anchor 여야 한다.
            try std.testing.expectEqual(node.span.start, node.span.end);
        } else {
            original += 1;
            // 원본 import 는 실제 소스 범위를 유지해야 한다 (전부 접어버리는 회귀 방지).
            try std.testing.expect(node.span.end > node.span.start);
        }
    }
    return .{ .synthetic = synthetic, .original = original };
}

// transformer 가 주입하는 import_declaration (JSX automatic runtime / runtime helper) 은
// 대응하는 원본 소스 텍스트가 없다. 그런데 호출자(`driver.zig`)는 prepend 대상인 program root
// 의 span = **파일 전체 범위** 를 넘긴다. 이를 노드 span 으로 그대로 쓰면, span 포함 관계로
// "이 참조가 선언 안에 있나" 를 판정하는 소비자에게 이 import 가 *모듈 전체를 덮는 선언 범위*
// 로 보인다 (`NamespaceAccessIndex.decl_ranges` → `isInDecl`). 그러면 그 모듈의 모든 namespace
// 참조가 "선언 내부라 참조 아님" 으로 skip 되어 멤버 사용이 0건으로 집계되고, tree-shaker 가
// 살아있는 export 를 제거한다 → 출력엔 `_jsx(Root)` 참조만 남는 dangling ReferenceError (#4596).
// 그래서 합성 노드 span 은 zero-length anchor 여야 한다.
//
// arena allocator 사용: JSX lowering 의 임시 버퍼(quoteString/processJSXText)는 개별 free 하지
// 않는 arena 전제 코드다 (production 은 transpile.zig / emitter.zig / transform_prepass.zig 모두
// arena_alloc 전달). GPA 로 돌리면 그 임시 버퍼가 leak 으로 잡힌다.
test "Transformer: injected jsx runtime import span must not span the module (#4596)" {
    const src =
        \\import * as NS from "./ns";
        \\export const App = () => <NS.Root>hi</NS.Root>;
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scanner = try Scanner.init(alloc, src);
    var parser = Parser.init(alloc, &scanner);
    parser.is_module = true;
    parser.is_jsx = true;
    _ = try parser.parse();

    var t = try Transformer.init(alloc, &parser.ast, .{
        .jsx_transform = true,
        .jsx_runtime = .automatic,
        .emit_runtime_helper_imports = true,
    });
    _ = try t.transform();

    const counts = try checkInjectedImportSpans(t.ast);
    // 주입/원본이 실제로 관측돼야 위 단언이 공허하지 않다. transformer 는 노드를 새로 만들고
    // 옛 노드를 배열에 남기므로(orphan) 개수는 1 이상으로만 단언한다.
    try std.testing.expect(counts.synthetic >= 1);
    try std.testing.expect(counts.original >= 1);
}

// (#4596) 같은 불변식을 **runtime helper import** injector 로도 검증한다. 위 테스트만 있으면
// `runtime_helper_imports.zig` 의 동일 수정은 커버되지 않는다(그 specifier 는 helper module id
// 라서 JSX 픽스처에서는 한 건도 안 나온다) — 되돌려도 테스트가 green 하게 남는다.
test "Transformer: injected runtime helper import span must not span the module (#4596)" {
    // generator 다운레벨 → `__generator` helper import 주입.
    const src =
        \\export function* gen() { yield 1; }
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scanner = try Scanner.init(alloc, src);
    var parser = Parser.init(alloc, &scanner);
    parser.is_module = true;
    _ = try parser.parse();

    var t = try Transformer.init(alloc, &parser.ast, .{
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
        .emit_runtime_helper_imports = true,
    });
    _ = try t.transform();

    const counts = try checkInjectedImportSpans(t.ast);
    // helper import 가 실제로 주입됐는지 (안 됐으면 단언이 공허 — 위 테스트의 실패 원인이었다).
    try std.testing.expect(counts.synthetic >= 1);
}

// (#4596) 합성 top-level prepend 의 span 불변식 — 주입 import 뿐 아니라 hoistTempVars 의
// `var _a;` 와 tagged-template `_templateObject` 함수도 같은 규칙을 지켜야 한다.
// (`driver.zig::anchorSyntheticTopLevel` 의 doc 참고: 파일 전체 범위는 `isInDecl` 을,
// 파일 중간 범위는 `findStmtForPos` 의 정렬 전제를 깨뜨린다.)
//
// 문장 span 이 program 순서로 비내림차순인지 검사한다 — prepend 된 합성 문장이 원본 span 을
// 들고 맨 앞에 오면 이 단언이 깨진다. 실측으로 사용자 가시 파손을 재현하진 못했지만
// (출력은 적용 전후 바이트 동일), 불변식을 절반만 적용해 두면 다시 드리프트한다.
test "Transformer: prepended synthetic top-level stmts keep stmt-span ordering (#4596)" {
    const Case = struct { src: []const u8, opts: TransformOptions };
    const cases = [_]Case{
        // optional chaining 다운레벨 → hoistTempVars 가 `var _a;` prepend
        .{
            .src = "export const v = globalThis?.a?.b;\nexport const w = 1;\n",
            .opts = .{ .unsupported = TransformOptions.compat.fromESTarget(.es2019) },
        },
        // tagged template 다운레벨 → `_templateObject` 함수 prepend
        .{
            .src = "const tag = (s) => s;\nexport const t = tag`aaa${1}bbb`;\n",
            .opts = .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
        },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var scanner = try Scanner.init(alloc, c.src);
        var parser = Parser.init(alloc, &scanner);
        parser.is_module = true;
        _ = try parser.parse();

        var t = try Transformer.init(alloc, &parser.ast, c.opts);
        const root = try t.transform();

        const prog = t.ast.getNode(root);
        try std.testing.expectEqual(Tag.program, prog.tag);
        const list = prog.data.list;
        try std.testing.expect(list.len >= 2); // 합성 문장 + 원본 문장이 실제로 있어야 의미 있음

        var prev_start: u32 = 0;
        var saw_synthetic_anchor = false;
        for (0..list.len) |i| {
            const stmt_idx: NodeIndex = @fromBackingInt(@intCast(t.ast.extra_data.items[list.start + i]));
            const span = t.ast.getNode(stmt_idx).span;
            // string_table 참조 span 은 소스 좌표가 아니므로 순서 비교 대상이 아니다.
            if ((span.start & Ast.STRING_TABLE_BIT) != 0) continue;
            if (span.end == span.start) saw_synthetic_anchor = true;
            try std.testing.expect(span.start >= prev_start);
            prev_start = span.start;
        }
        // prepend 된 합성 문장이 zero-length anchor 로 접혔는지 (안 접혔으면 위 단언이 공허).
        try std.testing.expect(saw_synthetic_anchor);
    }
}

// ============================================================
// graph pre-pass 게이트 ↔ 런타임 헬퍼 불변식 (#4727)
// ============================================================

/// 번들러는 `requiresGraphPrePass` 가 참인 모듈만 graph 단계에서 변환하고, 그때만 헬퍼
/// 모듈 import 를 그래프에 등록한다. 게이트가 거짓인데 변환이 헬퍼를 쓰면 emit 단계
/// 변환이 **호출만** 남기고 정의는 빠져 실행 즉시 ReferenceError 가 난다(minify 는
/// 게이트를 무조건 켜서 가려졌다). 그래서 "헬퍼 비트가 하나라도 켜지면 게이트도 참" 을
/// 코퍼스 × 타겟으로 검사한다. 새 헬퍼를 추가했는데 게이트 스캔을 빠뜨리면 여기서 걸린다.
fn expectGateCoversHelpers(src: []const u8, unsupported: @import("compat.zig").UnsupportedFeatures, label: []const u8) !void {
    const allocator = std.testing.allocator;
    var scanner = try Scanner.init(allocator, src);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    parser.is_module = true;
    _ = try parser.parse();

    const opts: TransformOptions = .{ .unsupported = unsupported };
    // 게이트는 변환 **전** AST 로 판정한다(번들러와 같은 순서).
    const gate = opts.requiresGraphPrePass(&parser.ast);

    var t = try Transformer.init(allocator, &parser.ast, opts);
    _ = try t.transform();
    const helpers = t.runtime_helpers;
    const moved_ast = t.ast;
    t.deinitExceptAst();
    if (moved_ast != &parser.ast) {
        moved_ast.deinit();
        allocator.destroy(moved_ast);
    }

    if (helpers.hasAny() and !gate) {
        std.debug.print("\n게이트 누락: target={s} src=`{s}` helpers=0x{x}\n", .{ label, src, @as(u64, @bitCast(helpers)) });
        return error.TestUnexpectedResult;
    }
}

test "graph pre-pass 게이트는 변환이 헬퍼를 쓰는 모든 모듈을 덮는다 (#4727)" {
    const compat = @import("compat.zig");
    const corpus = [_][]const u8{
        // 함수 모양 × async/generator 조합 — 메서드는 method_definition 에 비트가 있다.
        "async function f(){ await 0; }",
        "function* g(){ yield 1; }",
        "async function* ag(){ yield 1; }",
        "const ag = async function*(){ yield 1; };",
        "async function* ag(){ yield* [1]; }",
        "const f = async () => 1;",
        "const o = { async m(){ return 1; } };",
        "const o = { *m(){ yield 1; } };",
        "const o = { async *m(){ yield 1; } };",
        "const o = { async *[Symbol.asyncIterator](){ yield 1; } };",
        "class C { async m(){ return 1; } }",
        "class C { *m(){ yield 1; } }",
        "class C { async *m(){ yield 1; } }",
        "class C { static async m(){ return 1; } }",
        "const o = { m(){ return (async function*(){ yield 1; })(); } };",
        // 그 밖의 헬퍼 사용 문법
        "async function f(s){ for await (const x of s) x; }",
        "function f(...a){ return a; }",
        "const { a, ...r } = { a: 1 };",
        "function f({ a, ...r }){ return r; }",
        "const [x, y] = new Set([1, 2]);",
        "const a = [...new Set([1])];",
        "function t(s){ return s; } t`a${1}`;",
        "const n = 1; const s = `a${n}`;",
        "const s = `a`;",
        "const k = 'a'; const o = { [k]: 1 };",
        "const k = 'a'; class C { [k] = 1; static [k] = 2; }",
        "class A {} class B extends A { constructor(){ super(); } }",
        "const o = { __proto__: { m(){} }, n(){ return super.m(); } };",
        "const o = { get g(){ return super.x; } };",
        "const o = { s(v){ super.y = v; } };",
        "const o = { n(){ return super.v?.w; } };",
        "const o = { async n(){ return super.m(); } };",
        "class C { x = 1; static y = 2; }",
        "class C { #x = 1; g(){ return this.#x; } }",
        "class C { #m(){} g(){ return this.#m(); } }",
        "class C { static #x = 1; static g(){ return C.#x; } }",
        "const re = /(?<y>\\d+)/;",
        "for (const x of new Set([1])) x;",
        "{ using x = null; }",
    };
    const es_targets = std.enums.values(compat.ESTarget);
    const engines = [_][]const u8{ "chrome49", "chrome55", "chrome60", "chrome70", "node8", "node10", "safari10", "safari11", "firefox52" };
    for (corpus) |src| {
        for (es_targets) |target| {
            try expectGateCoversHelpers(src, compat.fromESTarget(target), @tagName(target));
        }
        for (engines) |e| {
            try expectGateCoversHelpers(src, compat.unsupportedFeatures(&.{compat.EngineVersion.fromString(e).?}), e);
        }
        try expectGateCoversHelpers(src, compat.fromHermesPreset(), "hermes");
    }
}

test "stableName: string_table 조각은 복사해 표가 옮겨져도 유효하고, 원문 조각은 그대로" {
    // 이름 조각을 블록 스코핑 목록에 보관하는 동안 `addString` 이 `string_table` 을 옮기면
    // 표 안을 가리키던 조각은 해제된 메모리가 된다.
    var ast = Ast.init(std.testing.allocator, "let source_name;");
    defer ast.deinit();
    var t = try Transformer.init(std.testing.allocator, &ast, .{});
    defer t.deinit();

    const from_source = t.ast.source[4..15];
    try std.testing.expectEqual(from_source.ptr, (try t.stableName(from_source)).ptr);

    const raw = t.ast.getText(try t.ast.addString("_synthetic"));
    const kept = try t.stableName(raw);
    try std.testing.expect(kept.ptr != raw.ptr);
    // 표를 강제로 새 버퍼로 옮긴다.
    try t.ast.string_table.ensureTotalCapacity(t.ast.allocator, t.ast.string_table.capacity * 4 + 64);
    try std.testing.expectEqualStrings("_synthetic", kept);
}

test "decoded source temp collision names preserve identifier StringValues" {
    const cases = [_]struct { source: []const u8, candidate: []const u8, collides: bool }{
        .{ .source = "const _\\u0061=7;try{throw 13}catch{console.log(_\\u0061);eval('0')}", .candidate = "_a", .collides = true },
        .{ .source = "const _\\u{61}=7;", .candidate = "_a", .collides = true },
        .{ .source = "const \\u005fa=7;", .candidate = "_a", .collides = true },
        .{ .source = "const _a\\u0032=7;", .candidate = "_a2", .collides = true },
        .{ .source = "const _a=7;", .candidate = "_a", .collides = true },
        .{ .source = "const data={'_a':7};const text='\\\\u0061';", .candidate = "_a", .collides = false },
    };
    for (cases) |case| {
        var scanner = try Scanner.init(std.testing.allocator, case.source);
        defer scanner.deinit();
        var parser = Parser.init(std.testing.allocator, &scanner);
        _ = try parser.parse();
        defer parser.deinit();
        var analyzer = SemanticAnalyzer.init(std.testing.allocator, &parser.ast);
        defer analyzer.deinit();
        try analyzer.analyze();
        var transformer = try Transformer.init(std.testing.allocator, &parser.ast, .{});
        defer transformer.deinit();
        transformer.symbols = analyzer.symbols.items;
        transformer.unresolved_references = &analyzer.unresolved_references;
        // Every symbol and its raw name span comes from the real analyzer;
        // strings/property keys do not become declarations or collision roots.
        try std.testing.expectEqual(case.collides, try es_helpers.collidesWithUserSymbol(&transformer, case.candidate));
    }
    // The explicit semantic-less path keeps its source spelling contract.
    var ast = Ast.init(std.testing.allocator, "var _a;");
    defer ast.deinit();
    var transformer = try Transformer.init(std.testing.allocator, &ast, .{});
    defer transformer.deinit();
    try std.testing.expect(try es_helpers.collidesWithUserSymbol(&transformer, "_a"));
}

fn n4ExpectCollision(source: []const u8, candidate: []const u8, expected: bool, graphless: bool) !void {
    var scanner = try Scanner.init(std.testing.allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(std.testing.allocator, &scanner);
    defer parser.deinit();
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = SemanticAnalyzer.init(std.testing.allocator, &parser.ast);
    defer analyzer.deinit();
    try analyzer.analyze();
    var transformer = try Transformer.init(std.testing.allocator, &parser.ast, .{});
    defer transformer.deinit();
    if (!graphless) {
        transformer.symbols = analyzer.symbols.items;
        transformer.unresolved_references = &analyzer.unresolved_references;
    }
    try std.testing.expectEqual(expected, try es_helpers.collidesWithUserSymbol(&transformer, candidate));
}

test "N4 temp reservation covers raw source and every declared candidate" {
    try n4ExpectCollision("const _a=7;const _b=8;", "_a", true, false);
    try n4ExpectCollision("const _a=7;const _b=8;", "_b", true, false);
}

test "N4 temp reservation keeps numbered decoded candidates" {
    try n4ExpectCollision("const _a\\u0032=7;", "_a2", true, false);
}

test "N4 temp reservation preserves actual unresolved global references" {
    try n4ExpectCollision("console.log(_a);", "_a", true, false);
}

test "N4 temp reservation preserves graphless escaped names and identifier boundaries" {
    try n4ExpectCollision("const _\\u0061=7;", "_a", true, true);
    try n4ExpectCollision("const _ab=7;", "_a", false, true);
}

fn n4ExpectGeneratedRuntime(source: []const u8) !void {
    const transpile = @import("../transpile.zig");
    var result = try transpile.transpile(std.testing.allocator, source, "input.cjs", .{
        .module_format = .cjs,
        .unsupported = TransformOptions.compat.fromESTarget(.es2018),
    });
    defer result.deinit(std.testing.allocator);
    const generated = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "node", "-e", result.code },
        .stdout_limit = .limited(16384),
        .stderr_limit = .limited(16384),
    });
    defer std.testing.allocator.free(generated.stdout);
    defer std.testing.allocator.free(generated.stderr);
    try std.testing.expectEqualStrings("", generated.stderr);
    try std.testing.expectEqualStrings("7\n", generated.stdout);
}

test "N4 temp optional catch consumer preserves decoded lexical outer reads" {
    try n4ExpectGeneratedRuntime("const _\\u0061=7;try{throw 13}catch{console.log(_\\u0061);eval('0')}");
}

test "N4 temp optional catch consumer preserves direct eval string reads" {
    try n4ExpectGeneratedRuntime("globalThis._a=7;try{throw 13}catch{console.log(eval('_a'))}");
}

test "N4 temp reservation heap OOM does not publish a partial collision cache" {
    const source = "const _\\u0061=7,_\\u0062=8;";
    var scanner = try Scanner.init(std.testing.allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(std.testing.allocator, &scanner);
    defer parser.deinit();
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(std.testing.allocator, &parser.ast);
    defer analyzer.deinit();
    try analyzer.analyze();
    var failures: usize = 0;
    var completed = false;
    for (0..32) |offset| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
        var transformer = try Transformer.init(failing.allocator(), &parser.ast, .{});
        defer transformer.deinit();
        transformer.symbols = analyzer.symbols.items;
        transformer.unresolved_references = &analyzer.unresolved_references;
        failing.fail_index = failing.alloc_index + offset;
        const collision = es_helpers.collidesWithUserSymbol(&transformer, "_b") catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(transformer.temp_collision_set == null);
            failures += 1;
            continue;
        };
        try std.testing.expect(collision);
        completed = true;
        break;
    }
    try std.testing.expect(failures > 0);
    try std.testing.expect(completed);
}

test "loop capture collectors propagate callback OOM without partial success" {
    const Block = @import("es2015_block_scoping.zig").ES2015BlockScoping(Transformer);
    inline for (.{ true, false }) |lexical| {
        var observed_callback_failure = false;
        for (0..8) |failure_index| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var scanner = try Scanner.init(a, if (lexical) "{let value=1;}" else "{var value=1;}");
            var parser = Parser.init(a, &scanner);
            _ = try parser.parse();
            var transformer = try Transformer.init(a, &parser.ast, .{});
            var body: NodeIndex = .none;
            for (transformer.ast.nodes.items, 0..) |node, raw| {
                if (node.tag == .block_statement) {
                    body = @fromBackingInt(@intCast(raw));
                    break;
                }
            }
            try std.testing.expect(!body.isNone());
            // Only collector-owned lists use this non-arena allocator. AST and
            // Transformer backing remain owned by the outer arena.
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = failure_index });
            transformer.allocator = failing.allocator();
            var names: std.ArrayList([]const u8) = .empty;
            defer names.deinit(std.testing.allocator);
            var bindings: std.ArrayList(NodeIndex) = .empty;
            defer bindings.deinit(std.testing.allocator);
            try names.ensureTotalCapacity(std.testing.allocator, 8);
            try bindings.ensureTotalCapacity(std.testing.allocator, 8);
            const result = if (lexical)
                Block.collectLoopBodyLexicalNames(&transformer, body, false, &names)
            else
                Block.collectLoopBodyVarBindings(&transformer, body, &bindings);
            if (result) |_| {
                try std.testing.expect(!failing.has_induced_failure);
                try std.testing.expectEqual(@as(usize, 1), if (lexical) names.items.len else bindings.items.len);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                if (failure_index == 2) observed_callback_failure = true;
            }
        }
        try std.testing.expect(observed_callback_failure);
    }
}

test "loop capture init releases partial collector storage on OOM" {
    const Capture = @import("transformer/control_flow.zig").LoopCapture;
    // Class names exercise the separate temporary name list; the final var
    // list exercises init failure after lexical/head storage already exists.
    for ([_][]const u8{ "{class Local{}let captured=1;var lifted=2;}", "{let captured=1;var lifted=2;}" }) |source| {
        var completed = false;
        var failures: usize = 0;
        for (0..64) |failure_index| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var scanner = try Scanner.init(a, source);
            var parser = Parser.init(a, &scanner);
            _ = try parser.parse();
            var transformer = try Transformer.init(a, &parser.ast, .{});
            var body: NodeIndex = .none;
            for (transformer.ast.nodes.items, 0..) |node, raw| {
                if (node.tag == .block_statement) {
                    body = @fromBackingInt(@intCast(raw));
                    break;
                }
            }
            try std.testing.expect(!body.isNone());
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = failure_index });
            transformer.allocator = failing.allocator();
            var capture = Capture.init(&transformer, &.{"header"}, body) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                failures += 1;
                continue;
            };
            defer capture.deinit(&transformer);
            try std.testing.expect(!failing.has_induced_failure);
            try std.testing.expect(capture.names.items.len >= 2);
            try std.testing.expectEqual(@as(usize, 1), capture.var_bindings.items.len);
            completed = true;
            break;
        }
        try std.testing.expect(failures > 2);
        try std.testing.expect(completed);
    }
}
