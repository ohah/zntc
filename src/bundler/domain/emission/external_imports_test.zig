const std = @import("std");

test "external exact import identities use name data rather than diagnostic spans" {
    const a = std.testing.allocator;
    const cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "import {value as local} from 'dep';console.log(local);", .expected = "value as local" },
        .{ .source = "import local from 'dep';console.log(local);", .expected = "import local from" },
        .{ .source = "import * as local from 'dep';console.log(local);", .expected = "import * as local from" },
        .{ .source = "import {v\\u0061lue as l\\u006fcal} from 'dep';console.log(local);", .expected = "value as l\\u006fcal" },
    };
    var failures: usize = 0;
    for (cases, 0..) |item, index| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(aa, item.source);
        scanner.is_module = true;
        var parser = @import("../../../parser/parser.zig").Parser.init(aa, &scanner);
        parser.is_module = true;
        _ = try parser.parse();
        var analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer.init(aa, &parser.ast);
        analyzer.is_module = true;
        try analyzer.analyze();
        var module = Module.init(.fromUsize(0), "name-datum.mjs");
        module.source = item.source;
        module.ast = parser.ast;
        module.semantic = .{ .symbols = analyzer.symbols, .scopes = analyzer.scopes.items, .scope_maps = analyzer.scope_maps.items, .exported_names = analyzer.exported_names, .symbol_ids = analyzer.symbol_ids.items, .unresolved_references = analyzer.unresolved_references };
        // Generated identifiers can keep a source-map span while their actual
        // name lives in the string table. This changes diagnostics, not names,
        // source SymbolIds or lexical ownership.
        for (module.ast.?.nodes.items) |*node| switch (node.tag) {
            .identifier_reference, .binding_identifier, .import_default_specifier, .import_namespace_specifier => {
                const name = module.ast.?.identifierNameText(node.*);
                node.data.string_ref = try module.ast.?.addString(name);
                node.span = .{ .start = 0, .end = 6 };
            },
            else => {},
        };
        const scan = try @import("../dependency/import_scanner.zig").extractImportsWithCjsDetection(aa, &module.ast.?);
        module.import_records = scan.records;
        for (module.import_records) |*record| record.is_external = true;
        const bindings = try @import("../symbol/binding_scanner.zig").extractImportBindings(aa, &module.ast.?, module.import_records, null);
        try std.testing.expectEqual(@as(usize, 1), bindings.len);
        for (bindings) |*binding| binding.local_symbol = @import("../symbol/binding_scanner.zig").resolveImportLocalSymbol(binding.*, .{ .module_index = module.index, .ast = &module.ast.?, .symbol_ids = analyzer.symbol_ids.items, .symbols = analyzer.symbols.items });
        module.import_bindings = bindings;
        if (!std.mem.eql(u8, bindings[0].local_name, "local")) failures += 1;
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(aa);
        emitChunkExternalImports(&output, aa, true, &.{&module}, null, null, false) catch {
            failures += 1;
            std.debug.print("IMPORT_NAME_DATUM case={d} result=error\n", .{index});
            continue;
        };
        const matched = std.mem.indexOf(u8, output.items, item.expected) != null;
        std.debug.print("IMPORT_NAME_DATUM case={d} local={s} matched={d}\n", .{ index, bindings[0].local_name, @intFromBool(matched) });
        if (!matched) failures += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}
const testing = std.testing;
const types = @import("../types.zig");
const Module = @import("../graph/module.zig").Module;
const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;
const emitChunkExternalImports = @import("external_imports.zig").emitChunkExternalImports;

test "external exact import writer accepts an anchored missing helper SID and rejects foreign identities" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "import { value as local, extra } from 'external'; console.log(local, extra);";
    var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(alloc, source);
    scanner.is_module = true;
    var parser = @import("../../../parser/parser.zig").Parser.init(alloc, &scanner);
    parser.is_module = true;
    _ = try parser.parse();
    var analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer.init(alloc, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();
    const records = try @import("../dependency/import_scanner.zig").extractImports(alloc, &parser.ast);
    const bindings = try @import("../symbol/binding_scanner.zig").extractImportBindings(alloc, &parser.ast, records, null);
    var module = Module.init(.fromUsize(3), "entry.mjs");
    module.ast = parser.ast;
    module.semantic = .{ .symbols = analyzer.symbols, .scopes = analyzer.scopes.items, .scope_maps = analyzer.scope_maps.items, .exported_names = analyzer.exported_names, .symbol_ids = analyzer.symbol_ids.items, .unresolved_references = analyzer.unresolved_references };
    module.import_records = records;
    for (records) |*rec| rec.is_external = true;
    const scanner_mod = @import("../symbol/binding_scanner.zig");
    const original = bindings[0];
    var exact = original;
    exact.local_symbol = scanner_mod.resolveImportLocalSymbol(exact, .{ .module_index = module.index, .ast = &module.ast.?, .symbol_ids = analyzer.symbol_ids.items, .symbols = analyzer.symbols.items });
    exact.is_helper = true;
    var selected = [_]ImportBinding{exact};
    module.import_bindings = &selected;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(a);
    try emitChunkExternalImports(&output, a, true, &.{&module}, null, null, false);
    try testing.expect(std.mem.indexOf(u8, output.items, "value as local") != null);
    const attacks = enum { foreign_owner, other_import_sid, missing_anchor, other_anchor, none_anchor, out_of_bounds_anchor, missing_node_sid, empty_node_map, nonbinding_anchor, missing_declaration, wrong_imported_name, wrong_kind, wrong_source_node };
    inline for (std.meta.tags(attacks)) |attack| {
        selected[0] = exact;
        const raw = @backingInt(exact.local_symbol_node.?);
        const saved_sid = analyzer.symbol_ids.items[raw];
        const saved_ids = module.semantic.?.symbol_ids;
        const saved_source = records[0].source_node;
        switch (attack) {
            .foreign_owner => selected[0].local_symbol = @import("../symbol/symbol.zig").SymbolRef.makeSemantic(.fromUsize(4), exact.local_symbol.semanticIndex().?),
            .other_import_sid => selected[0].local_symbol = scanner_mod.resolveImportLocalSymbol(bindings[1], .{ .module_index = module.index, .ast = &module.ast.?, .symbol_ids = analyzer.symbol_ids.items, .symbols = analyzer.symbols.items }),
            .missing_anchor => selected[0].local_symbol_node = null,
            .other_anchor => selected[0].local_symbol_node = bindings[1].local_symbol_node,
            .none_anchor => selected[0].local_symbol_node = .none,
            .out_of_bounds_anchor => selected[0].local_symbol_node = @fromBackingInt(@as(u32, @intCast(parser.ast.nodes.items.len))),
            .missing_node_sid => analyzer.symbol_ids.items[raw] = null,
            .empty_node_map => module.semantic.?.symbol_ids = &.{},
            .nonbinding_anchor => selected[0].local_symbol_node = records[0].source_node,
            .missing_declaration => selected[0].local_declaration_node = null,
            .wrong_imported_name => selected[0].imported_name = "wrong-property",
            .wrong_kind => selected[0].kind = .default,
            .wrong_source_node => records[0].source_node = exact.local_symbol_node.?,
        }
        output.clearRetainingCapacity();
        const result = emitChunkExternalImports(&output, a, true, &.{&module}, null, null, false);
        analyzer.symbol_ids.items[raw] = saved_sid;
        module.semantic.?.symbol_ids = saved_ids;
        records[0].source_node = saved_source;
        try testing.expectError(error.InvalidImportLocalSymbol, result);
    }
    selected[0] = exact;
    selected[0].local_symbol = .invalid;
    output.clearRetainingCapacity();
    try emitChunkExternalImports(&output, a, true, &.{&module}, null, null, false);
    try testing.expect(std.mem.indexOf(u8, output.items, "value as local") != null);
    try testing.expect(!selected[0].local_symbol.isValid());
    selected[0] = exact;
    // The graph owns only its list shelves here; all Module payloads borrow
    // this test's arena, so do not individually deinit the borrowed modules.
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = @import("../graph/graph.zig").ModuleGraph.init(a, &cache);
    defer graph.modules.deinit(a);
    for (0..3) |i| try graph.modules.append(a, Module.init(.fromUsize(i), "decoy.mjs"));
    try graph.modules.append(a, module);
    var linker = @import("../linking/linker.zig").Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.rename_table.put(a, @import("../symbol/symbol.zig").SymbolID.make(module.index, exact.local_symbol.semanticIndex().?), "chosen_local");
    const installed = graph.getModule(module.index).?;
    output.clearRetainingCapacity();
    try emitChunkExternalImports(&output, a, true, &.{installed}, null, &linker, false);
    try testing.expect(std.mem.indexOf(u8, output.items, "value as chosen_local") != null);
    // The same source, module index and SID in a copied Module do not grant
    // the foreign Linker's canonical-name authority.
    try testing.expectError(error.InvalidExternalImportOwner, emitChunkExternalImports(&output, a, true, &.{&module}, null, &linker, false));
    // A canonical result cannot authorize a malformed stored identity.
    selected[0].local_symbol_node = null;
    try testing.expectError(error.InvalidImportLocalSymbol, emitChunkExternalImports(&output, a, true, &.{installed}, null, &linker, false));
    selected[0] = exact;
    selected[0].is_helper = false;
    selected[0].source_type_only = true;
    selected[0].local_symbol = .invalid;
    selected[0].local_symbol_node = null;
    module.module_type = .ts;
    output.clearRetainingCapacity();
    try emitChunkExternalImports(&output, a, true, &.{&module}, null, null, false);
    try testing.expectEqual(@as(usize, 0), output.items.len);
    // Graphless low-level compatibility stays explicit and helper-only.
    module.semantic = null;
    selected[0] = exact;
    selected[0].local_symbol = .invalid;
    selected[0].local_symbol_node = null;
    output.clearRetainingCapacity();
    try emitChunkExternalImports(&output, a, true, &.{&module}, null, null, false);
    try testing.expect(std.mem.indexOf(u8, output.items, "value as local") != null);
    selected[0].is_helper = false;
    output.clearRetainingCapacity();
    try emitChunkExternalImports(&output, a, true, &.{&module}, null, null, false);
    try testing.expectEqual(@as(usize, 0), output.items.len);
}

test "external ESM import uses exact source anchor when cached SID is missing" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "import { basename as selected, dirname as second } from 'node:path'; console.log(selected('/a/7'));";
    var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(alloc, source);
    scanner.is_module = true;
    var parser = @import("../../../parser/parser.zig").Parser.init(alloc, &scanner);
    parser.is_module = true;
    _ = try parser.parse();
    var analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer.init(alloc, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();

    const records = try @import("../dependency/import_scanner.zig").extractImports(alloc, &parser.ast);
    for (records) |*record| record.is_external = true;
    const bindings = try @import("../symbol/binding_scanner.zig").extractImportBindings(alloc, &parser.ast, records, null);
    try testing.expectEqual(@as(usize, 2), bindings.len);
    const scanner_mod = @import("../symbol/binding_scanner.zig");
    for (bindings) |*binding| {
        binding.local_symbol = scanner_mod.resolveImportLocalSymbol(binding.*, .{
            .module_index = .fromUsize(0),
            .ast = &parser.ast,
            .symbol_ids = analyzer.symbol_ids.items,
            .symbols = analyzer.symbols.items,
        });
    }

    var module = Module.init(.fromUsize(0), "entry.mjs");
    module.source = source;
    module.ast = parser.ast;
    module.semantic = .{
        .symbols = analyzer.symbols,
        .scopes = analyzer.scopes.items,
        .scope_maps = analyzer.scope_maps.items,
        .exported_names = analyzer.exported_names,
        .symbol_ids = analyzer.symbol_ids.items,
        .unresolved_references = analyzer.unresolved_references,
    };
    module.import_records = records;
    module.import_bindings = bindings;
    const selected_sid = bindings[0].local_symbol.semanticIndex() orelse return error.MissingSelectedSID;
    const second_sid = bindings[1].local_symbol.semanticIndex() orelse return error.MissingSecondSID;
    try testing.expect(selected_sid != second_sid);
    try testing.expectEqualStrings("selected", bindings[0].local_name);
    try testing.expectEqualStrings("second", bindings[1].local_name);

    // A same-spelling root-map row is only a decoy. The source anchor remains
    // the authority for the import local's identity.
    try analyzer.scope_maps.items[0].put(alloc, "selected", second_sid);
    bindings[0].local_symbol = .invalid;

    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = @import("../graph/graph.zig").ModuleGraph.init(a, &cache);
    defer graph.modules.deinit(a);
    try graph.modules.append(a, module);
    var linker = @import("../linking/linker.zig").Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.rename_table.put(a, @import("../symbol/symbol.zig").SymbolID.make(module.index, selected_sid), "chosen_local");

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(a);
    try emitChunkExternalImports(&output, a, true, &.{graph.getModule(module.index).?}, null, &linker, false);
    try testing.expect(std.mem.indexOf(u8, output.items, "basename as chosen_local") != null);
    try testing.expect(std.mem.indexOf(u8, output.items, "basename as second") == null);
    try testing.expect(!bindings[0].local_symbol.isValid());

    // The emitted external binding and the canonical body reference must name
    // the same local. Exercise the generated import with Node's built-in module.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try @import("../../tests/test_helpers.zig").writeFile(tmp.dir, "output.mjs", try std.fmt.allocPrint(alloc, "{s}console.log(chosen_local('/a/7'));\n", .{output.items}));
    const path = try @import("../../tests/test_helpers.zig").absPath(&tmp, "output.mjs");
    defer a.free(path);
    const execution = try std.process.run(a, testing.io, .{ .argv = &.{ "node", path } });
    defer a.free(execution.stdout);
    defer a.free(execution.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, execution.term);
    try testing.expectEqualStrings("7\n", execution.stdout);

    // A valid but wrong same-kind SID cannot override the exact source anchor.
    bindings[0].local_symbol = @import("../symbol/symbol.zig").SymbolRef.makeSemantic(module.index, second_sid);
    output.clearRetainingCapacity();
    try testing.expectError(error.InvalidImportLocalSymbol, emitChunkExternalImports(&output, a, true, &.{graph.getModule(module.index).?}, null, &linker, false));

    // A correct-looking scope-map row cannot recover identity once the exact
    // scanner anchor is gone.
    bindings[0].local_symbol = .invalid;
    const selected_anchor = bindings[0].local_symbol_node.?;
    bindings[0].local_symbol_node = null;
    try analyzer.scope_maps.items[0].put(alloc, "selected", selected_sid);
    output.clearRetainingCapacity();
    try testing.expectError(error.InvalidImportLocalSymbol, emitChunkExternalImports(&output, a, true, &.{graph.getModule(module.index).?}, null, &linker, false));
    bindings[0].local_symbol_node = selected_anchor;
}

fn checkExternalRuntime(imports: []const u8, body: []const u8) !void {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = try std.fmt.allocPrint(alloc, "{s}{s}", .{ imports, body });
    var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(alloc, source);
    scanner.is_module = true;
    var parser = @import("../../../parser/parser.zig").Parser.init(alloc, &scanner);
    parser.is_module = true;
    _ = try parser.parse();
    var analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer.init(alloc, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();
    const records = try @import("../dependency/import_scanner.zig").extractImports(alloc, &parser.ast);
    const bindings = try @import("../symbol/binding_scanner.zig").extractImportBindings(alloc, &parser.ast, records, null);
    var module = Module.init(.fromUsize(3), "entry.mjs");
    module.ast = parser.ast;
    module.semantic = .{ .symbols = analyzer.symbols, .scopes = analyzer.scopes.items, .scope_maps = analyzer.scope_maps.items, .exported_names = analyzer.exported_names, .symbol_ids = analyzer.symbol_ids.items, .unresolved_references = analyzer.unresolved_references };
    module.import_records = records;
    module.import_bindings = bindings;
    for (records) |*rec| rec.is_external = true;
    for (bindings) |*binding| binding.local_symbol = @import("../symbol/binding_scanner.zig").resolveImportLocalSymbol(binding.*, .{ .module_index = module.index, .ast = &module.ast.?, .symbol_ids = analyzer.symbol_ids.items, .symbols = analyzer.symbols.items });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try @import("../../tests/test_helpers.zig").writeFile(tmp.dir, "native.mjs", source);
    const native_path = try @import("../../tests/test_helpers.zig").absPath(&tmp, "native.mjs");
    defer a.free(native_path);
    const native = try std.process.run(a, testing.io, .{ .argv = &.{ "node", native_path } });
    defer a.free(native.stdout);
    defer a.free(native.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, native.term);
    try testing.expectEqualStrings("7\n", native.stdout);
    for ([_]bool{ false, true }) |minify| {
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(a);
        try emitChunkExternalImports(&output, a, true, &.{&module}, null, null, minify);
        try output.appendSlice(a, body);
        try @import("../../tests/test_helpers.zig").writeFile(tmp.dir, "output.mjs", output.items);
        const path = try @import("../../tests/test_helpers.zig").absPath(&tmp, "output.mjs");
        defer a.free(path);
        const actual = try std.process.run(a, testing.io, .{ .argv = &.{ "node", path } });
        defer a.free(actual.stdout);
        defer a.free(actual.stderr);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, actual.term);
        try testing.expectEqualStrings(native.stdout, actual.stdout);
    }
    if (bindings.len > 0) {
        const saved = bindings[0].imported_name;
        defer bindings[0].imported_name = saved;
        bindings[0].imported_name = "wrong-property";
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(a);
        try testing.expectError(error.InvalidImportLocalSymbol, emitChunkExternalImports(&output, a, true, &.{&module}, null, null, false));
    }
}

test "external exact import writer preserves ten hostile source inputs without canonical rename" {
    const cases = [_]struct { imports: []const u8, body: []const u8 }{
        .{ .imports = "import{basename as local}from'node:path';", .body = "console.log(local('/a/7'));" },
        .{ .imports = "import path from'node:path';", .body = "console.log(path.basename('/a/7'));" },
        .{ .imports = "import*as path from'node:path';", .body = "console.log(path.basename('/a/7'));" },
        .{ .imports = "import{basename,dirname}from'node:path';", .body = "console.log(basename(dirname('/7/a')));" },
        .{ .imports = "import{basename as left}from'node:path';import{basename as right}from'node:path';", .body = "console.log(left('/7')===right('/7')?left('/7'):'bad');" },
        .{ .imports = "import{basename as v\\u0061lue}from'node:path';", .body = "console.log(value('/a/7'));" },
        .{ .imports = "import{default as value}from'node:path';", .body = "console.log(value.basename('/a/7'));" },
        .{ .imports = "import'node:path';import{basename}from'node:path';", .body = "console.log(basename('/a/7'));" },
        .{ .imports = "import{basename as __generator}from'node:path';", .body = "const basename=17;console.log(__generator('/a/7'));" },
        .{ .imports = "import{basename}from'node:path';import{fileURLToPath}from'node:url';", .body = "console.log(basename(fileURLToPath('file:///a/7')));" },
    };
    for (cases) |case| try checkExternalRuntime(case.imports, case.body);
}

fn checkPairedForeignImportCarrier(source: []const u8) !void {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(alloc, source);
    scanner.is_module = true;
    var parser = @import("../../../parser/parser.zig").Parser.init(alloc, &scanner);
    parser.is_module = true;
    _ = try parser.parse();
    var analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer.init(alloc, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();
    const records = try @import("../dependency/import_scanner.zig").extractImports(alloc, &parser.ast);
    const bindings = try @import("../symbol/binding_scanner.zig").extractImportBindings(alloc, &parser.ast, records, null);
    try testing.expectEqual(@as(usize, 2), bindings.len);
    var module = Module.init(.fromUsize(3), "entry.mjs");
    module.ast = parser.ast;
    module.semantic = .{ .symbols = analyzer.symbols, .scopes = analyzer.scopes.items, .scope_maps = analyzer.scope_maps.items, .exported_names = analyzer.exported_names, .symbol_ids = analyzer.symbol_ids.items, .unresolved_references = analyzer.unresolved_references };
    module.import_records = records;
    for (records) |*rec| rec.is_external = true;
    for (bindings) |*binding| binding.local_symbol = @import("../symbol/binding_scanner.zig").resolveImportLocalSymbol(binding.*, .{ .module_index = module.index, .ast = &module.ast.?, .symbol_ids = analyzer.symbol_ids.items, .symbols = analyzer.symbols.items });
    try testing.expect(bindings[0].local_symbol.isValid() and bindings[1].local_symbol.isValid());
    try testing.expect(!bindings[0].local_symbol.eql(bindings[1].local_symbol));
    var selected = [_]ImportBinding{bindings[0]};
    module.import_bindings = &selected;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(a);
    try emitChunkExternalImports(&output, a, true, &.{&module}, null, null, false);
    // Both values are genuine scanner/analyzer identities. Preserve the first
    // record/source/declaration/imported key while substituting the second pair.
    selected[0].local_symbol_node = bindings[1].local_symbol_node;
    selected[0].local_symbol = bindings[1].local_symbol;
    try testing.expectEqual(bindings[0].local_declaration_node, selected[0].local_declaration_node);
    try testing.expectEqual(bindings[0].import_record_index, selected[0].import_record_index);
    try testing.expectEqualStrings(bindings[0].imported_name, selected[0].imported_name);
    output.clearRetainingCapacity();
    try testing.expectError(error.InvalidImportLocalSymbol, emitChunkExternalImports(&output, a, true, &.{&module}, null, null, false));
}

test "external exact import writer rejects paired foreign declaration anchor and SID" {
    try checkPairedForeignImportCarrier("import{basename as local}from'node:path';import{fileURLToPath as other}from'node:url';console.log(local,other);");
}

test "external exact import writer rejects paired same-specifier declaration anchor and SID" {
    try checkPairedForeignImportCarrier("import{basename as local}from'node:path';import{dirname as other}from'node:path';console.log(local,other);");
}

test "external exact import writer rejects paired aliases of the same imported property" {
    try checkPairedForeignImportCarrier("import{basename as local,basename as other}from'node:path';console.log(local,other);");
}

test "external exact import writer preserves quoted and escaped imported property roles" {
    try checkExternalRuntime("import{b\\u0061sename as local}from'node:path';", "console.log(local('/a/7'));");
    try checkExternalRuntime("import{'base\\u006eame' as local}from'node:path';", "console.log(local('/a/7'));");
}
