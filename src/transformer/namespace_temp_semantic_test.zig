const std = @import("std");
const Scanner = @import("../lexer/scanner.zig").Scanner;
const Parser = @import("../parser/parser.zig").Parser;
const SemanticAnalyzer = @import("../semantic/analyzer.zig").SemanticAnalyzer;
const Transformer = @import("transformer.zig").Transformer;
const TransformOptions = @import("transformer.zig").TransformOptions;
const ast_walk = @import("../parser/ast_walk.zig");
const Reference = @import("../semantic/symbol.zig").Reference;
const Codegen = @import("../codegen/codegen.zig").Codegen;
const LinkingMetadata = @import("../bundler/domain/linking/linker.zig").LinkingMetadata;

test "#4819 namespace variable uses become member AST nodes with the exact IIFE parameter SymbolId" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "namespace N { const _N = 0; export let x = 1; function bump() { x += x; return x; } function shadow(x) { return x; } export namespace Child { export const y = x; } }";
    var scanner = try Scanner.init(alloc, source);
    var parser = Parser.init(alloc, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(alloc, &parser.ast);
    analyzer.is_ts = true;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var namespace_scope: ?u32 = null;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .ts_module_declaration or node.span.start != 0) continue;
        namespace_scope = analyzer.scope_owner_map.get(@intCast(raw));
        break;
    }
    const namespace_scope_id = namespace_scope orelse return error.MissingNamespaceScope;
    var parameter_sid: ?u32 = null;
    for (analyzer.symbols.items, 0..) |symbol, raw| {
        if (symbol.synthetic_kind == .namespace_iife_parameter and @backingInt(symbol.scope_id) == namespace_scope_id) {
            parameter_sid = @intCast(raw);
            break;
        }
    }
    const expected_parameter_sid = parameter_sid orelse return error.MissingNamespaceParameterSymbol;

    var exported_sid: ?u32 = null;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .binding_identifier or !std.mem.eql(u8, parser.ast.getText(node.data.string_ref), "x")) continue;
        const sid = analyzer.symbol_ids.items[raw] orelse continue;
        if (@backingInt(analyzer.symbols.items[sid].scope_id) == namespace_scope_id) {
            exported_sid = sid;
            break;
        }
    }
    const expected_exported_sid = exported_sid orelse return error.MissingExportedVariableSymbol;
    var shadow_sid: ?u32 = null;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .binding_identifier or !std.mem.eql(u8, parser.ast.getText(node.data.string_ref), "x")) continue;
        const sid = analyzer.symbol_ids.items[raw] orelse continue;
        if (sid != expected_exported_sid and analyzer.symbols.items[sid].kind == .parameter) {
            shadow_sid = sid;
            break;
        }
    }
    const expected_shadow_sid = shadow_sid orelse return error.MissingShadowParameterSymbol;
    try std.testing.expect(!std.mem.eql(u8, analyzer.symbols.items[expected_parameter_sid].synthetic_name, "_N"));

    var transformer = try Transformer.init(alloc, &parser.ast, .{});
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
    const edited = (try transformer.finishSemanticEdit()).?;
    const reachable = try ast_walk.collectReachableNodeIndices(alloc, transformer.ast);

    var member_count: usize = 0;
    for (reachable) |raw| {
        const node = transformer.ast.nodes.items[raw];
        if (node.tag == .identifier_reference or node.tag == .assignment_target_identifier) {
            if (raw < edited.symbol_ids.len and edited.symbol_ids[raw] == expected_exported_sid) {
                return error.ExportedReferenceWasNotRemoved;
            }
        }
        if (node.tag != .static_member_expression) continue;
        const extra = node.data.extra;
        if (extra + 2 >= transformer.ast.extra_data.items.len) continue;
        const object_idx: u32 = transformer.ast.extra_data.items[extra];
        const property_idx: u32 = transformer.ast.extra_data.items[extra + 1];
        if (property_idx >= transformer.ast.nodes.items.len) continue;
        if (object_idx >= edited.symbol_ids.len or edited.symbol_ids[object_idx] != expected_parameter_sid) continue;
        const property = transformer.ast.nodes.items[property_idx];
        if (property.tag != .identifier_reference or !std.mem.eql(u8, transformer.ast.getText(property.data.string_ref), "x")) continue;
        member_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), member_count);

    var shadow_reads: usize = 0;
    for (reachable) |raw| {
        const node = transformer.ast.nodes.items[raw];
        if (node.tag != .identifier_reference or raw >= edited.symbol_ids.len or
            edited.symbol_ids[raw] != expected_shadow_sid) continue;
        shadow_reads += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), shadow_reads);

    var parameter_reads: usize = 0;
    for (edited.references) |reference| {
        if (reference.flags.declare or @backingInt(reference.symbol_id) != expected_parameter_sid) continue;
        const raw = @backingInt(reference.node_index);
        if (std.mem.indexOfScalar(u32, reachable, raw) == null) continue;
        try std.testing.expect(reference.flags.read and !reference.flags.write);
        try std.testing.expectEqual(@as(?u32, expected_parameter_sid), edited.symbol_ids[raw]);
        parameter_reads += 1;
    }
    try std.testing.expectEqual(member_count, parameter_reads);
    try std.testing.expectEqual(@as(u32, 0), edited.symbols.items[expected_exported_sid].reference_count);
    try std.testing.expectEqual(@as(u32, 0), edited.symbols.items[expected_exported_sid].write_count);
    try std.testing.expectEqual(@as(u32, @intCast(member_count)), edited.symbols.items[expected_parameter_sid].reference_count);
    try std.testing.expectEqual(@as(u32, 0), edited.symbols.items[expected_parameter_sid].write_count);

    var linking_metadata: LinkingMetadata = .{
        .skip_nodes = try std.DynamicBitSet.initEmpty(alloc, transformer.ast.nodes.items.len),
        .final_exports = null,
        .symbol_ids = edited.symbol_ids,
        .allocator = alloc,
    };
    defer linking_metadata.deinit();
    try linking_metadata.renames.put(alloc, expected_parameter_sid, "p");

    var codegen = Codegen.initWithOptions(alloc, transformer.ast, .{
        .minify_whitespace = true,
        .linking_metadata = &linking_metadata,
        .semantic_symbols = edited.symbols.items,
        .semantic_scope_maps = edited.scope_maps,
        .generated_iife_scope_owner_map = &edited.scope_owner_map,
    });
    const output = try codegen.generate(root);
    const expected_access = "p.x+=p.x;return p.x";
    try std.testing.expect(std.mem.indexOf(u8, output, expected_access) != null);
}

test "#4819 merged namespace proxy references become member AST nodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "namespace N { export let value = 1; export function first() { return value; } } namespace N { export let next = value + 2; export function read() { const value = 9; return [value, next, first()]; } export function bump() { return ++value; } }";
    var scanner = try Scanner.init(alloc, source);
    var parser = Parser.init(alloc, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(alloc, &parser.ast);
    analyzer.is_ts = true;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var proxy_symbols: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var owner_symbol: ?u32 = null;
    var member_owners = analyzer.namespace_member_owners.iterator();
    while (member_owners.next()) |entry| {
        const symbol_id = entry.key_ptr.*;
        const symbol_name = analyzer.symbols.items[symbol_id].nameText(source);
        if (std.mem.eql(u8, symbol_name, "value") or std.mem.eql(u8, symbol_name, "first")) {
            try proxy_symbols.put(alloc, symbol_id, {});
            if (owner_symbol == null) owner_symbol = entry.value_ptr.*;
            try std.testing.expectEqual(owner_symbol.?, entry.value_ptr.*);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), proxy_symbols.count());
    const shadow_decl_offset = std.mem.indexOf(u8, source, "const value = 9") orelse return error.MissingShadowDeclaration;
    var shadow_symbol_id: ?u32 = null;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .binding_identifier or node.span.start < shadow_decl_offset or
            !std.mem.eql(u8, parser.ast.getText(node.span), "value")) continue;
        shadow_symbol_id = analyzer.symbol_ids.items[raw];
        break;
    }
    const expected_shadow_symbol = shadow_symbol_id orelse return error.MissingShadowSymbol;

    var transformer = try Transformer.init(alloc, &parser.ast, .{});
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
    _ = try transformer.transform();
    const edited = (try transformer.finishSemanticEdit()).?;
    const reachable = try ast_walk.collectReachableNodeIndices(alloc, transformer.ast);

    var namespace_declaration_count: usize = 0;
    var second_namespace_scope: ?u32 = null;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .ts_module_declaration or node.data.binary.flags == 1) continue;
        const name = node.data.binary.left;
        if (name.isNone() or !std.mem.eql(u8, parser.ast.getText(parser.ast.getNode(name).span), "N")) continue;
        if (namespace_declaration_count == 1) second_namespace_scope = analyzer.scope_owner_map.get(@intCast(raw));
        namespace_declaration_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), namespace_declaration_count);
    const expected_namespace_scope = second_namespace_scope orelse return error.MissingSecondNamespaceScope;
    var expected_parameter_symbol_id: ?u32 = null;
    for (analyzer.symbols.items, 0..) |symbol, raw| {
        if (symbol.synthetic_kind == .namespace_iife_parameter and @backingInt(symbol.scope_id) == expected_namespace_scope) {
            expected_parameter_symbol_id = @intCast(raw);
            break;
        }
    }
    const expected_parameter = expected_parameter_symbol_id orelse return error.MissingSecondNamespaceParameter;

    var remaining_proxy_refs: usize = 0;
    var proxy_member_accesses: usize = 0;
    for (reachable) |raw| {
        const node = transformer.ast.nodes.items[raw];
        if (node.tag == .identifier_reference or node.tag == .assignment_target_identifier) {
            if (raw < edited.symbol_ids.len and edited.symbol_ids[raw] != null and
                proxy_symbols.contains(edited.symbol_ids[raw].?)) remaining_proxy_refs += 1;
        }
        if (node.tag != .static_member_expression or node.data.extra + 1 >= transformer.ast.extra_data.items.len) continue;
        const object_raw = transformer.ast.extra_data.items[node.data.extra];
        const property_raw = transformer.ast.extra_data.items[node.data.extra + 1];
        if (object_raw >= edited.symbol_ids.len or edited.symbol_ids[object_raw] != expected_parameter or
            property_raw >= transformer.ast.nodes.items.len) continue;
        const property = transformer.ast.nodes.items[property_raw];
        const property_name = transformer.ast.getText(property.span);
        if (std.mem.eql(u8, property_name, "value") or std.mem.eql(u8, property_name, "first")) {
            proxy_member_accesses += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), remaining_proxy_refs);
    try std.testing.expectEqual(@as(usize, 3), proxy_member_accesses);

    var shadow_reads: usize = 0;
    for (reachable) |raw| {
        const node = transformer.ast.nodes.items[raw];
        if (node.tag == .identifier_reference and raw < edited.symbol_ids.len and
            edited.symbol_ids[raw] == expected_shadow_symbol) shadow_reads += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), shadow_reads);

    var parameter_reads: usize = 0;
    for (edited.references) |reference| {
        if (reference.flags.declare or @backingInt(reference.symbol_id) != expected_parameter) continue;
        if (std.mem.indexOfScalar(u32, reachable, @backingInt(reference.node_index)) == null) continue;
        try std.testing.expect(reference.flags.read and !reference.flags.write);
        try std.testing.expectEqual(@as(?u32, expected_parameter), edited.symbol_ids[@backingInt(reference.node_index)]);
        parameter_reads += 1;
    }
    try std.testing.expectEqual(proxy_member_accesses + 1, parameter_reads);
}

test "#4819 nested merged namespace proxy uses the canonical namespace owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "namespace Outer.Inner { export let value = 1; } namespace Outer.Inner { export let next = value + 2; export function bump() { return ++value; } }";
    var scanner = try Scanner.init(alloc, source);
    var parser = Parser.init(alloc, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(alloc, &parser.ast);
    analyzer.is_ts = true;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var proxy_symbol: ?u32 = null;
    var member_owners = analyzer.namespace_member_owners.iterator();
    while (member_owners.next()) |entry| {
        const symbol_id = entry.key_ptr.*;
        if (std.mem.eql(u8, analyzer.symbols.items[symbol_id].nameText(source), "value")) {
            proxy_symbol = symbol_id;
            break;
        }
    }
    const expected_proxy = proxy_symbol orelse return error.MissingNestedMemberProxy;
    var original_proxy_references: usize = 0;
    for (analyzer.references.items) |reference| {
        if (!reference.flags.declare and @backingInt(reference.symbol_id) == expected_proxy) original_proxy_references += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), original_proxy_references);

    var second_inner_scope: ?u32 = null;
    var second_inner_name_symbol: ?u32 = null;
    var inner_count: usize = 0;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .ts_module_declaration or node.data.binary.flags == 1) continue;
        const name = node.data.binary.left;
        if (name.isNone() or !std.mem.eql(u8, parser.ast.getText(parser.ast.getNode(name).span), "Inner")) continue;
        if (inner_count == 1) {
            second_inner_scope = analyzer.scope_owner_map.get(@intCast(raw));
            second_inner_name_symbol = analyzer.symbol_ids.items[@backingInt(name)];
        }
        inner_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), inner_count);
    const expected_inner_scope = second_inner_scope orelse return error.MissingSecondInnerScope;
    const inner_name_symbol = second_inner_name_symbol orelse return error.MissingSecondInnerNameSymbol;
    const canonical_inner_owner = analyzer.namespace_declaration_owners.get(inner_name_symbol) orelse inner_name_symbol;
    try std.testing.expectEqual(analyzer.namespace_member_owners.get(expected_proxy).?, canonical_inner_owner);
    try std.testing.expect(inner_name_symbol != canonical_inner_owner);
    var expected_parameter_symbol_id: ?u32 = null;
    for (analyzer.symbols.items, 0..) |symbol, raw| {
        if (symbol.synthetic_kind == .namespace_iife_parameter and @backingInt(symbol.scope_id) == expected_inner_scope) {
            expected_parameter_symbol_id = @intCast(raw);
            break;
        }
    }
    const expected_parameter = expected_parameter_symbol_id orelse return error.MissingSecondInnerParameter;

    var transformer = try Transformer.init(alloc, &parser.ast, .{});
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
    _ = try transformer.transform();
    const edited = (try transformer.finishSemanticEdit()).?;
    const reachable = try ast_walk.collectReachableNodeIndices(alloc, transformer.ast);

    var remaining_proxy_refs: usize = 0;
    var nested_member_accesses: usize = 0;
    for (reachable) |raw| {
        const node = transformer.ast.nodes.items[raw];
        if ((node.tag == .identifier_reference or node.tag == .assignment_target_identifier) and
            raw < edited.symbol_ids.len and edited.symbol_ids[raw] == expected_proxy)
        {
            remaining_proxy_refs += 1;
        }
        if (node.tag != .static_member_expression or node.data.extra + 1 >= transformer.ast.extra_data.items.len) continue;
        const object_raw = transformer.ast.extra_data.items[node.data.extra];
        const property_raw = transformer.ast.extra_data.items[node.data.extra + 1];
        if (object_raw >= edited.symbol_ids.len or edited.symbol_ids[object_raw] != expected_parameter or
            property_raw >= transformer.ast.nodes.items.len) continue;
        if (std.mem.eql(u8, transformer.ast.getText(transformer.ast.nodes.items[property_raw].span), "value")) {
            nested_member_accesses += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), remaining_proxy_refs);
    try std.testing.expectEqual(@as(usize, 2), nested_member_accesses);
}

test "#4819 namespace destructuring temp has one IIFE binding and exact read reference" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "namespace N { export const { value } = { value: 1 }; } namespace N { export const next = value + 2; }";
    var scanner = try Scanner.init(alloc, source);
    var parser = Parser.init(alloc, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(alloc, &parser.ast);
    analyzer.is_ts = true;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var first_namespace_scope: ?u32 = null;
    var scope_it = analyzer.scope_owner_map.iterator();
    while (scope_it.next()) |entry| {
        const owner = parser.ast.nodes.items[entry.key_ptr.*];
        if (owner.tag != .ts_module_declaration or owner.span.start != 0) continue;
        first_namespace_scope = entry.value_ptr.*;
    }
    const expected_scope = first_namespace_scope orelse return error.MissingNamespaceScope;
    const original_symbol_count = analyzer.symbols.items.len;

    var transformer = try Transformer.init(alloc, &parser.ast, .{
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
        .emit_runtime_helper_imports = true,
    });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    _ = try transformer.transform();
    const edited = (try transformer.finishSemanticEdit()).?;
    try std.testing.expectEqual(@as(usize, 0), transformer.pending_temp_ref_chains.count());

    const reachable = try ast_walk.collectReachableNodeIndices(alloc, transformer.ast);
    var temp_count: usize = 0;
    for (edited.symbols.items[original_symbol_count..], original_symbol_count..) |symbol, si| {
        if (!std.mem.eql(u8, symbol.synthetic_name, "_a")) continue;
        temp_count += 1;
        try std.testing.expectEqual(expected_scope, @backingInt(symbol.scope_id));
        try std.testing.expectEqual(@as(?usize, si), edited.scope_maps[expected_scope].get("_a"));
        var binding_count: usize = 0;
        for (reachable) |raw| {
            if (transformer.ast.nodes.items[raw].tag != .binding_identifier) continue;
            if (raw < edited.symbol_ids.len and edited.symbol_ids[raw] == @as(u32, @intCast(si))) binding_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), binding_count);
        var read_count: usize = 0;
        for (edited.references) |ref| {
            if (@backingInt(ref.symbol_id) != si or ref.flags.declare) continue;
            try std.testing.expect(std.mem.indexOfScalar(u32, reachable, @backingInt(ref.node_index)) != null);
            var use_scope = ref.scope_id;
            var resolves_temp = false;
            while (!use_scope.isNone()) {
                if (@backingInt(use_scope) == expected_scope) {
                    resolves_temp = true;
                    break;
                }
                use_scope = edited.scopes[use_scope.toIndex()].parent;
            }
            try std.testing.expect(resolves_temp);
            try std.testing.expect(ref.flags.read and !ref.flags.write);
            try std.testing.expectEqual(Reference.NO_STMT, ref.stmt_idx);
            try std.testing.expectEqual(@as(?u32, @intCast(si)), edited.symbol_ids[@backingInt(ref.node_index)]);
            read_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), read_count);
        try std.testing.expectEqual(@as(u32, 1), symbol.reference_count);
        try std.testing.expectEqual(@as(u32, 0), symbol.write_count);
    }
    try std.testing.expectEqual(@as(usize, 1), temp_count);
}

test "#4819 empty namespace destructuring temps retain SymbolId and IIFE scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "namespace N { export const {} = { ignored: 1 }; export const [] = []; }";
    var scanner = try Scanner.init(alloc, source);
    var parser = Parser.init(alloc, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(alloc, &parser.ast);
    analyzer.is_ts = true;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var namespace_scope: ?u32 = null;
    var scope_it = analyzer.scope_owner_map.iterator();
    while (scope_it.next()) |entry| {
        const owner = parser.ast.nodes.items[entry.key_ptr.*];
        if (owner.tag == .ts_module_declaration and owner.span.start == 0) namespace_scope = entry.value_ptr.*;
    }
    const expected_scope = namespace_scope orelse return error.MissingNamespaceScope;

    var transformer = try Transformer.init(alloc, &parser.ast, .{
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
        .emit_runtime_helper_imports = true,
    });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    _ = try transformer.transform();
    const edited = (try transformer.finishSemanticEdit()).?;
    try std.testing.expectEqual(@as(usize, 0), transformer.pending_temp_ref_chains.count());

    const reachable = try ast_walk.collectReachableNodeIndices(alloc, transformer.ast);
    var temp_count: usize = 0;
    var read_count: usize = 0;
    for (reachable) |raw| {
        if (!transformer.destructuring_temp_bindings.contains(raw)) continue;
        try std.testing.expect(transformer.ast.nodes.items[raw].tag == .binding_identifier);
        const sid = if (raw < edited.symbol_ids.len) edited.symbol_ids[raw] orelse return error.MissingNamespaceTempSymbol else return error.MissingNamespaceTempSymbol;
        const symbol = edited.symbols.items[sid];
        try std.testing.expectEqual(expected_scope, @backingInt(symbol.scope_id));
        try std.testing.expectEqual(@as(?usize, sid), edited.scope_maps[expected_scope].get(symbol.synthetic_name));
        try std.testing.expectEqual(@as(u32, 0), symbol.write_count);
        var references: u32 = 0;
        for (edited.references) |ref| {
            if (!ref.flags.declare and @backingInt(ref.symbol_id) == sid) references += 1;
        }
        try std.testing.expectEqual(symbol.reference_count, references);
        read_count += references;
        temp_count += 1;
    }
    // `{}` stores its value and the result of the null check, which reads the
    // value twice. `[]` stores its value.
    try std.testing.expectEqual(@as(usize, 3), temp_count);
    try std.testing.expectEqual(@as(usize, 2), read_count);
}

test "namespace generated references retain their declaration owner through two fresh semantic passes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source =
        \\const _N = 10, _N1 = 20;
        \\namespace N {
        \\    export let first = _N;
        \\    export function bump() { first += _N1; return first; }
        \\    export namespace N {
        \\        export let inner = first;
        \\        export function read() { return inner + first; }
        \\    }
        \\}
        \\namespace N {
        \\    export let second = _N1;
        \\    export function bumpAgain() { second += _N; return second; }
        \\    export namespace N {
        \\        export let other = second;
        \\        export function readAgain() { return other + second; }
        \\    }
        \\}
    ;
    var scanner = try Scanner.init(alloc, source);
    var parser = Parser.init(alloc, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(alloc, &parser.ast);
    analyzer.is_ts = true;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var transformer = try Transformer.init(alloc, &parser.ast, .{});
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;
    _ = try transformer.transform();
    const edited = (try transformer.finishSemanticEdit()).?;
    const reachable = try ast_walk.collectReachableNodeIndices(alloc, transformer.ast);

    const NamespaceReferences = struct {
        owner: u32,
        parameter_name: []const u8,
        nodes: std.ArrayListUnmanaged(u32) = .empty,
    };
    var expected: std.ArrayListUnmanaged(NamespaceReferences) = .empty;
    for (reachable) |raw| {
        if (transformer.ast.nodes.items[raw].tag != .ts_module_declaration) continue;
        const scope = edited.scope_owner_map.get(raw) orelse return error.MissingNamespaceScope;
        var parameter_sid: ?u32 = null;
        for (edited.symbols.items, 0..) |symbol, sid| {
            if (symbol.synthetic_kind == .namespace_iife_parameter and @backingInt(symbol.scope_id) == scope) {
                parameter_sid = @intCast(sid);
                break;
            }
        }
        const sid = parameter_sid orelse return error.MissingNamespaceParameterSymbol;
        var refs: NamespaceReferences = .{ .owner = raw, .parameter_name = edited.symbols.items[sid].synthetic_name };
        try std.testing.expect(!std.mem.eql(u8, refs.parameter_name, "_N"));
        try std.testing.expect(!std.mem.eql(u8, refs.parameter_name, "_N1"));
        for (reachable) |ref_raw| {
            const node = transformer.ast.nodes.items[ref_raw];
            if (node.tag != .identifier_reference or ref_raw >= edited.symbol_ids.len or edited.symbol_ids[ref_raw] != sid) continue;
            try std.testing.expectEqualStrings(refs.parameter_name, transformer.ast.identifierNameText(node));
            try refs.nodes.append(alloc, ref_raw);
        }
        // Each merged/nested declaration contributes real transformed reads;
        // a missing rewrite must not make the reanalysis assertions vacuous.
        try std.testing.expect(refs.nodes.items.len > 0);
        try expected.append(alloc, refs);
    }
    try std.testing.expectEqual(@as(usize, 4), expected.items.len);

    var preserved_names = try SemanticAnalyzer.collectNamespaceIifeParameterNames(
        alloc,
        transformer.ast,
        edited.symbols.items,
        &edited.scope_owner_map,
    );
    for (0..2) |_| {
        var fresh = SemanticAnalyzer.init(alloc, transformer.ast);
        fresh.is_ts = true;
        fresh.preserved_namespace_iife_parameter_names = &preserved_names;
        try fresh.analyze();
        try std.testing.expectEqual(@as(usize, 0), fresh.errors.items.len);

        for (expected.items) |refs| {
            // Merged declarations share the source namespace binding, but each
            // generated IIFE parameter belongs to its own declaration's scope.
            const scope = fresh.scope_owner_map.get(refs.owner) orelse return error.MissingFreshNamespaceScope;
            const maybe_sid = fresh.scope_maps.items[scope].get(refs.parameter_name);
            try std.testing.expect(maybe_sid != null);
            const sid = maybe_sid.?;
            const symbol = fresh.symbols.items[sid];
            try std.testing.expect(symbol.synthetic_kind == .namespace_iife_parameter);
            try std.testing.expect(symbol.kind == .parameter);
            try std.testing.expectEqual(scope, @backingInt(symbol.scope_id));
            try std.testing.expect(!fresh.unresolved_references.contains(refs.parameter_name));
            for (refs.nodes.items) |raw| {
                try std.testing.expectEqual(@as(?u32, @intCast(sid)), fresh.symbol_ids.items[raw]);
                var reference_count: usize = 0;
                for (fresh.references.items) |reference| {
                    if (reference.flags.declare or @backingInt(reference.node_index) != raw) continue;
                    try std.testing.expectEqual(sid, @backingInt(reference.symbol_id));
                    try std.testing.expect(reference.flags.read and !reference.flags.write);
                    var use_scope = reference.scope_id;
                    while (!use_scope.isNone() and @backingInt(use_scope) != scope) {
                        use_scope = fresh.scopes.items[use_scope.toIndex()].parent;
                    }
                    try std.testing.expect(!use_scope.isNone());
                    reference_count += 1;
                }
                try std.testing.expectEqual(@as(usize, 1), reference_count);
            }
        }
        // A second resync must use the immediately preceding graph, whose
        // SymbolIds need not be the transformer's original SymbolIds.
        preserved_names = try SemanticAnalyzer.collectNamespaceIifeParameterNames(
            alloc,
            transformer.ast,
            fresh.symbols.items,
            &fresh.scope_owner_map,
        );
    }
}

test "namespace canonical body reservation preserves source lexical frontier before output walker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ScopeId = @import("../semantic/scope.zig").ScopeId;
    var scanner = try Scanner.init(a, "namespace N{{let left=1;const right=2;}export const value=3;}");
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".ts");
    const root = try parser.parse();
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_module = true;
    analyzer.is_ts = true;
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);
    var lexical_scope: ?u32 = null;
    var source_owners = analyzer.scope_owner_map.iterator();
    while (source_owners.next()) |owner| {
        if (parser.ast.nodes.items[owner.key_ptr.*].tag != .block_statement or analyzer.scopes.items[owner.value_ptr.*].kind != .block) continue;
        try std.testing.expect(lexical_scope == null);
        lexical_scope = owner.value_ptr.*;
    }
    const source_scope = lexical_scope orelse return error.MissingSourceLexicalFrontier;
    const source_parent = analyzer.scopes.items[source_scope].parent;
    var t = try Transformer.init(a, &parser.ast, .{});
    try t.initSymbolIds(analyzer.symbol_ids.items);
    t.symbols = analyzer.symbols.items;
    t.references = analyzer.references.items;
    t.scopes = analyzer.scopes.items;
    t.scope_maps = analyzer.scope_maps.items;
    t.scope_owner_map = analyzer.scope_owner_map;
    t.namespace_member_owners = &analyzer.namespace_member_owners;
    t.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    t.unresolved_references = &analyzer.unresolved_references;
    t.semantic_edit_enabled = true;
    const output = try t.visitNode(root);
    // No output scope walker or finish may manufacture either of these owners.
    var iifes: usize = 0;
    var lexical_owners: usize = 0;
    for (try ast_walk.collectReachableNodeIndicesFrom(a, t.ast, output)) |raw| {
        const node = t.ast.nodes.items[raw];
        if (node.tag == .ts_module_declaration) {
            const owner = t.outputOwnedScope(@fromBackingInt(raw)) orelse return error.MissingNamespacePrimary;
            try std.testing.expectEqual(@as(?ScopeId, owner), t.outputOwnedScope(node.data.binary.right));
            try std.testing.expectEqual(source_parent, owner);
            iifes += 1;
        } else if (node.tag == .block_statement and t.outputOwnedScope(@fromBackingInt(raw)) == @as(?ScopeId, @fromBackingInt(source_scope))) {
            lexical_owners += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), iifes);
    try std.testing.expectEqual(@as(usize, 1), lexical_owners);
    const editor = &t.semantic_editor.?;
    try std.testing.expectEqual(source_parent, editor.scopes.items[source_scope].parent);
    var bindings: usize = 0;
    for (analyzer.symbols.items, 0..) |symbol, sid| {
        if (symbol.scope_id != @as(ScopeId, @fromBackingInt(source_scope))) continue;
        try std.testing.expect(symbol.kind == .variable_let or symbol.kind == .variable_const);
        try std.testing.expectEqual(symbol.scope_id, editor.symbols.items[sid].scope_id);
        try std.testing.expectEqual(symbol.kind, editor.symbols.items[sid].kind);
        bindings += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), bindings);
}

test "namespace escaped name parameter does not capture a known outer binding" {
    const sources = [_][]const u8{
        "const _N=10;namespace \\u004e{export const value=_N}console.log(N.value);",
        "const _\\u004e=10;namespace \\u004e{export const value=_\\u004e}console.log(N.value);",
        "const _\\u004e=10;namespace N{export const value=_\\u004e}console.log(N.value);",
        "const _N=10;namespace N{export const value=_N}console.log(N.value);",
    };
    for (sources) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var scanner = try Scanner.init(alloc, source);
        var parser = Parser.init(alloc, &scanner);
        parser.configureFromExtension(".ts");
        _ = try parser.parse();
        var analyzer = SemanticAnalyzer.init(alloc, &parser.ast);
        analyzer.is_ts = true;
        try analyzer.analyze();
        var parameter: ?u32 = null;
        var parameter_count: usize = 0;
        var outer: ?u32 = null;
        for (analyzer.symbols.items, 0..) |symbol, raw| {
            if (symbol.synthetic_kind == .namespace_iife_parameter) {
                parameter = @intCast(raw);
                parameter_count += 1;
            }
        }
        for (parser.ast.nodes.items, 0..) |node, raw| {
            if (node.tag == .binding_identifier and Scanner.identifierValueEquals(parser.ast.identifierNameText(node), "_N")) outer = analyzer.symbol_ids.items[raw];
        }
        try std.testing.expectEqual(@as(usize, 1), parameter_count);
        const p = parameter orelse return error.MissingNamespaceParameter;
        const o = outer orelse return error.MissingOuterBinding;
        const symbol = analyzer.symbols.items[p];
        try std.testing.expectEqualStrings("_N1", symbol.synthetic_name);
        try std.testing.expect(p != o);
        var reads: usize = 0;
        for (analyzer.references.items) |row| {
            if (!row.flags.declare and @backingInt(row.symbol_id) == o) reads += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), reads);
        std.debug.print("namespace-capture-proof parameterSID={d} outerSID={d} kind={t} storage={d} origin={d} nameSpan={d}:{d} candidate={s}\n", .{ p, o, symbol.kind, @backingInt(symbol.scope_id), @backingInt(symbol.origin_scope), symbol.name.start, symbol.name.end, symbol.synthetic_name });
        var transformer = try Transformer.init(alloc, &parser.ast, .{});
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
        const edited = (try transformer.finishSemanticEdit()).?;
        var codegen = Codegen.initWithOptions(alloc, transformer.ast, .{ .semantic_symbols = edited.symbols.items, .semantic_scope_maps = edited.scope_maps, .generated_iife_scope_owner_map = &edited.scope_owner_map });
        const output = try codegen.generate(root);
        std.debug.print("namespace-capture-output-begin\n{s}\nnamespace-capture-output-end\n", .{output});
        try std.testing.expect(!Scanner.identifierValueEquals(symbol.synthetic_name, "_N"));
    }
}
