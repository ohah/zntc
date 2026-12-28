//! Statement coordinates from current AST containment; binding and scope IDs are inputs.
const std = @import("std");
const ast_mod = @import("../../../parser/ast.zig");
const NodeIndex = ast_mod.NodeIndex;
const SemanticReference = @import("../../../semantic/symbol.zig").Reference;
pub const Context = @import("../../../semantic/statement_coordinates.zig").Context;
pub const collect = @import("../../../semantic/statement_coordinates.zig").collect;

/// Resolve anchorless namespace and enum declarations from one scan of the
/// current typed owner map. Erased owners keep NO_STMT; malformed or
/// conflicting owners leave their slot unresolved so projection fails closed.
fn projectSourceTsDeclarationContexts(
    allocator: std.mem.Allocator,
    ast: *const ast_mod.Ast,
    contexts: []const ?Context,
    symbols: []const @import("../../../semantic/symbol.zig").Symbol,
    scopes: []const @import("../../../semantic/scope.zig").Scope,
    symbol_ids: []const ?u32,
    owners: *const std.AutoHashMapUnmanaged(u32, u32),
    namespace_declaration_owners: *const std.AutoHashMapUnmanaged(u32, u32),
    pending: *std.AutoHashMapUnmanaged(u32, ?Context),
) !void {
    const Candidate = struct {
        matched_owner: bool = false,
        invalid_owner: bool = false,
        live_context: ?Context = null,
    };
    var candidates: std.AutoHashMapUnmanaged(u32, Candidate) = .empty;
    defer candidates.deinit(allocator);
    var pending_iterator = pending.iterator();
    while (pending_iterator.next()) |entry| {
        if (entry.value_ptr.* != null) continue;
        try candidates.put(allocator, entry.key_ptr.*, .{});
    }
    if (candidates.count() == 0) return;

    var iterator = owners.iterator();
    while (iterator.next()) |entry| {
        const raw = entry.key_ptr.*;
        if (raw >= ast.nodes.items.len or raw >= contexts.len) continue;
        const declaration = ast.nodes.items[raw];
        const name = switch (declaration.tag) {
            .ts_module_declaration => blk: {
                if (declaration.data.binary.flags != 0) continue;
                break :blk declaration.data.binary.left;
            },
            .ts_enum_declaration => blk: {
                if (!ast.hasExtra(declaration.data.extra, ast_mod.EnumExtra.name) or
                    !ast.hasExtra(declaration.data.extra, ast_mod.EnumExtra.flags) or
                    ast.readExtra(declaration.data.extra, ast_mod.EnumExtra.flags) & 2 != 0) continue;
                break :blk ast.readExtraNode(declaration.data.extra, ast_mod.EnumExtra.name);
            },
            else => continue,
        };
        if (name.isNone() or @backingInt(name) >= symbol_ids.len) continue;
        const name_sid = symbol_ids[@backingInt(name)] orelse continue;
        // Merged top-level blocks share one symbol. Merged blocks nested in
        // another namespace each keep a binding of their own as well.
        const canonical_sid = namespace_declaration_owners.get(name_sid) orelse name_sid;
        const declared_sid = if (candidates.contains(canonical_sid)) canonical_sid else name_sid;
        const candidate = candidates.getPtr(declared_sid) orelse continue;
        candidate.matched_owner = true;
        if (declared_sid >= symbols.len) {
            candidate.invalid_owner = true;
            continue;
        }
        const owner_scope = entry.value_ptr.*;
        if (owner_scope >= scopes.len or scopes[owner_scope].kind != .function or
            scopes[owner_scope].parent != symbols[declared_sid].scope_id)
        {
            candidate.invalid_owner = true;
            continue;
        }
        const current = contexts[raw] orelse continue;
        if (candidate.live_context) |previous| {
            if (!std.meta.eql(previous, current)) candidate.invalid_owner = true;
        } else candidate.live_context = current;
    }
    var candidates_iterator = candidates.iterator();
    while (candidates_iterator.next()) |entry| {
        const candidate = entry.value_ptr.*;
        if (!candidate.matched_owner or candidate.invalid_owner) continue;
        const slot = pending.getPtr(entry.key_ptr.*) orelse continue;
        slot.* = candidate.live_context orelse .{};
    }
}

/// Top-level vars live in the program scope, or in the function that wraps a
/// parsed CommonJS module. Neither has an owner node inside a statement.
fn isProgramVarScope(scopes: anytype, scope: @import("../../../semantic/scope.zig").ScopeId) bool {
    return scopes[scope.toIndex()].kind != .function or scope == scopes[0].parent;
}

// Native Annex B creates a var-entry declaration without a source binding leaf.
// Only a reachable declaration's existing typed alias can select that entry.
fn projectNativeAnnexBEntries(
    allocator: std.mem.Allocator,
    ast: *const ast_mod.Ast,
    contexts: []const ?Context,
    semantic: anytype,
    anchorless: *std.AutoHashMapUnmanaged(u32, ?Context),
) !bool {
    // Most anchorless entries are class/engine roles already handled above.
    // Avoid another AST scan unless an existing native alias needs coordinates.
    const has_native_alias = blk: {
        for (semantic.symbols.items) |symbol| {
            if (!symbol.annex_b_alias.variable.isNone() and symbol.annex_b_alias.state == .native and
                anchorless.contains(@backingInt(symbol.annex_b_alias.variable))) break :blk true;
        }
        break :blk false;
    };
    if (!has_native_alias) return true;
    const ScopeId = @import("../../../semantic/scope.zig").ScopeId;
    const Binding = struct { lexical: u32, scope: ScopeId, rows: usize = 0 };
    var bindings: std.AutoHashMapUnmanaged(u32, Binding) = .empty;
    defer bindings.deinit(allocator);
    const Alias = struct { scope: ScopeId, first_declaration: Context };
    var aliases: std.AutoHashMapUnmanaged(u32, Alias) = .empty;
    defer aliases.deinit(allocator);
    var wanted: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer wanted.deinit(allocator);
    for (contexts, 0..) |context, raw| {
        if (context == null or ast.nodes.items[raw].tag != .function_declaration) continue;
        const declaration: ast_mod.NodeIndex = @fromBackingInt(@intCast(raw));
        const name = ast.readExtraNode(ast.getNode(declaration).data.extra, ast_mod.FunctionExtra.name);
        if (name.isNone()) continue; // Anonymous default declarations have their own role.
        const role = (try @import("../../../semantic/annex_b_function.zig").forDeclaration(ast, semantic.symbol_ids, semantic.symbols.items, declaration)) orelse continue;
        const variable = @backingInt(role.variable);
        if (role.state != .native or !anchorless.contains(variable)) continue;
        const lexical = @backingInt(role.lexical);
        if (!@import("../../../lexer/scanner.zig").Scanner.identifierNamesEqual(
            ast.getText(semantic.symbols.items[lexical].name),
            ast.getText(semantic.symbols.items[variable].name),
        )) return false;
        const variable_scope = semantic.symbols.items[variable].scope_id;
        if (variable_scope.isNone() or variable_scope.toIndex() >= semantic.scopes.len or !semantic.scopes[variable_scope.toIndex()].kind.isVarScope()) return false;
        var owner = semantic.symbols.items[lexical].scope_id;
        var hops: usize = 0;
        while (!owner.isNone() and hops < semantic.scopes.len) : (hops += 1) {
            if (owner.toIndex() >= semantic.scopes.len) return false;
            if (semantic.scopes[owner.toIndex()].kind.isVarScope()) break;
            owner = semantic.scopes[owner.toIndex()].parent;
        }
        if (owner != variable_scope) return false;
        const binding = ast.readExtraNode(ast.getNode(declaration).data.extra, ast_mod.FunctionExtra.name);
        const slot = try bindings.getOrPut(allocator, @backingInt(binding));
        if (slot.found_existing) return false;
        slot.value_ptr.* = .{ .lexical = lexical, .scope = semantic.symbols.items[lexical].scope_id };
        const alias = try aliases.getOrPut(allocator, variable);
        if (!alias.found_existing) {
            alias.value_ptr.* = .{ .scope = variable_scope, .first_declaration = context.? };
        } else if (alias.value_ptr.scope != variable_scope) {
            return false;
        } else if (context.?.stmt_idx < alias.value_ptr.first_declaration.stmt_idx) {
            alias.value_ptr.first_declaration = context.?;
        }
        if (!isProgramVarScope(semantic.scopes, variable_scope)) try wanted.put(allocator, @backingInt(variable_scope), {});
    }
    if (aliases.count() == 0) return true;
    for (semantic.references) |reference| {
        const sid = @backingInt(reference.symbol_id);
        if (!reference.flags.declare) continue;
        if (reference.declaration_node_index.isNone()) {
            if (aliases.get(sid)) |alias| if (reference.scope_id != alias.scope) return false;
            continue;
        }
        const binding = bindings.getPtr(@backingInt(reference.declaration_node_index)) orelse continue;
        if (sid != binding.lexical or reference.scope_id != binding.scope) return false;
        binding.rows += 1;
    }
    var declared = bindings.valueIterator();
    while (declared.next()) |binding| if (binding.rows != 1) return false;
    const Owner = struct { node: u32, context: Context };
    var actual: std.AutoHashMapUnmanaged(u32, Owner) = .empty;
    defer actual.deinit(allocator);
    var owners = semantic.scope_owner_map.iterator();
    while (owners.next()) |entry| {
        if (!wanted.contains(entry.value_ptr.*)) continue;
        const raw = entry.key_ptr.*;
        if (raw >= contexts.len) return false;
        const context = contexts[raw] orelse continue;
        switch (ast.nodes.items[raw].tag) {
            .function_declaration, .function_expression, .arrow_function_expression, .method_definition, .function => {},
            else => continue,
        }
        const owner = try actual.getOrPut(allocator, entry.value_ptr.*);
        if (owner.found_existing and owner.value_ptr.node != raw) return false;
        owner.value_ptr.* = .{ .node = raw, .context = context };
    }
    var entries = aliases.iterator();
    while (entries.next()) |entry| {
        const alias = entry.value_ptr.*;
        // The program has no owner node inside a statement. Its binding is
        // declared by the first top-level statement that holds a declaration;
        // later ones are found through their own alias rows.
        const context: Context = if (isProgramVarScope(semantic.scopes, alias.scope)) .{
            .stmt_idx = alias.first_declaration.stmt_idx,
            .scope_stmt_idx = alias.first_declaration.stmt_idx,
        } else (actual.get(@backingInt(alias.scope)) orelse return false).context;
        const slot = anchorless.getPtr(entry.key_ptr.*) orelse return false;
        if (slot.*) |previous| if (!std.meta.eql(previous, context)) return false;
        slot.* = context;
    }
    return true;
}

/// Path splits keep every source binding/reference identity, but can move
/// statement buckets. Native class-self and anonymous default-facade
/// declarations and native/IIFE entry roles use their exact producers instead of a leaf.
pub fn project(
    allocator: std.mem.Allocator,
    ast: *const ast_mod.Ast,
    root: ast_mod.NodeIndex,
    semantic: anytype,
) !?[]SemanticReference {
    const contexts = collect(allocator, ast, root) catch return null;
    defer allocator.free(contexts);
    return projectAt(allocator, ast, contexts, semantic);
}

/// `contexts` is the result of `collect` for the root of this tree.
pub fn projectAt(
    allocator: std.mem.Allocator,
    ast: *const ast_mod.Ast,
    contexts: []const ?Context,
    semantic: anytype,
) !?[]SemanticReference {
    return projectRows(false, allocator, allocator, ast, contexts, semantic);
}

/// The prepass already owns the input rows in the module arena. Keep them if every
/// coordinate agrees. A changed slice lives in that same arena, independent of work.
pub fn projectAtIfChanged(
    module_allocator: std.mem.Allocator,
    work: std.mem.Allocator,
    ast: *const ast_mod.Ast,
    contexts: []const ?Context,
    semantic: anytype,
) !?[]const SemanticReference {
    return projectRows(true, module_allocator, work, ast, contexts, semantic);
}

fn ProjectedRows(comptime reuse: bool) type {
    return if (reuse) []const SemanticReference else []SemanticReference;
}

fn projectRows(
    comptime reuse: bool,
    output: std.mem.Allocator,
    allocator: std.mem.Allocator,
    ast: *const ast_mod.Ast,
    contexts: []const ?Context,
    semantic: anytype,
) !?ProjectedRows(reuse) {
    var updated: ?[]SemanticReference = if (reuse) null else try output.dupe(SemanticReference, semantic.references);
    var updated_transferred = false;
    defer if (!updated_transferred) {
        if (updated) |rows| output.free(rows);
    };
    var entry_contexts = (try @import("implicit_arguments_statement_owner.zig").collect(
        allocator,
        ast,
        contexts,
        semantic.symbols.items,
        semantic.scopes,
        &semantic.scope_owner_map,
        semantic.references,
    )) orelse return null;
    defer entry_contexts.deinit(allocator);
    var anchorless_contexts: std.AutoHashMapUnmanaged(u32, ?Context) = .empty;
    defer anchorless_contexts.deinit(allocator);
    for (semantic.references) |reference| {
        if (reference.flags.declare and reference.declaration_node_index.isNone()) {
            try anchorless_contexts.put(allocator, @backingInt(reference.symbol_id), null);
        }
    }
    if (anchorless_contexts.count() != 0) {
        var facade_owners: std.AutoHashMapUnmanaged(u32, ast_mod.NodeIndex) = .empty;
        defer facade_owners.deinit(allocator);
        for (ast.nodes.items, 0..) |node, raw| {
            if (node.tag != .export_default_declaration) continue;
            const context = contexts[raw] orelse continue;
            const sid = (try @import("../symbol/default_facade_identity.zig").symbolAt(ast, @fromBackingInt(@as(u32, @intCast(raw))), semantic.symbol_ids, semantic.symbols.items)) orelse continue;
            const slot = anchorless_contexts.getPtr(sid) orelse continue;
            const owner = try facade_owners.getOrPut(allocator, sid);
            const owner_node: ast_mod.NodeIndex = @fromBackingInt(@as(u32, @intCast(raw)));
            if (owner.found_existing and owner.value_ptr.* != owner_node) return null;
            owner.value_ptr.* = owner_node;
            if (slot.*) |previous| if (!std.meta.eql(previous, context)) return null;
            slot.* = context;
        }
        var class_scope_contexts: std.AutoHashMapUnmanaged(u32, Context) = .empty;
        defer class_scope_contexts.deinit(allocator);
        var owners = semantic.scope_owner_map.iterator();
        while (owners.next()) |entry| {
            const raw = entry.key_ptr.*;
            if (raw >= contexts.len) return null;
            const context = contexts[raw] orelse continue;
            const tag = ast.nodes.items[raw].tag;
            if (tag != .class_declaration and tag != .class_expression) continue;
            const slot = try class_scope_contexts.getOrPut(allocator, entry.value_ptr.*);
            if (slot.found_existing and !std.meta.eql(slot.value_ptr.*, context)) return null;
            slot.value_ptr.* = context;
        }
        var classes = semantic.class_self_symbol_map.valueIterator();
        while (classes.next()) |sid| {
            const slot = anchorless_contexts.getPtr(sid.*) orelse continue;
            if (sid.* >= semantic.symbols.items.len) return null;
            const symbol = semantic.symbols.items[sid.*];
            if (symbol.kind != .class_decl or symbol.scope_id.isNone() or
                symbol.scope_id.toIndex() >= semantic.scopes.len) return null;
            if (semantic.scopes[symbol.scope_id.toIndex()].kind != .class_body) return null;
            // The class-self table retains the initial source role; the actual
            // current class node owns that same exact ScopeId after AST copies.
            slot.* = class_scope_contexts.get(@backingInt(symbol.scope_id)) orelse return null;
        }
        // A class expression can lose its source-side class_self_symbol_map
        // key when lowering relocates that entry to the generated wrapper
        // binding. The original inner class declaration row remains
        // anchorless, but its exact class-body ScopeId still has one live AST
        // owner. Project that row by ScopeId even when the sidecar no longer
        // names the original class node.
        var anchorless = anchorless_contexts.iterator();
        while (anchorless.next()) |entry| {
            const slot = entry.value_ptr;
            if (slot.* != null) continue;
            const sid = entry.key_ptr.*;
            if (sid >= semantic.symbols.items.len) continue;
            const symbol = semantic.symbols.items[sid];
            if (symbol.kind != .class_decl or symbol.scope_id.isNone() or
                symbol.scope_id.toIndex() >= semantic.scopes.len or
                semantic.scopes[symbol.scope_id.toIndex()].kind != .class_body) continue;
            slot.* = class_scope_contexts.get(@backingInt(symbol.scope_id)) orelse return null;
        }
        var implicit = entry_contexts.iterator();
        while (implicit.next()) |entry| {
            const slot = anchorless_contexts.getPtr(entry.key_ptr.*) orelse return null;
            if (slot.*) |previous| if (!std.meta.eql(previous, entry.value_ptr.*)) return null;
            slot.* = entry.value_ptr.*;
        }
        if (comptime @hasField(@TypeOf(semantic.*), "namespace_declaration_owners")) {
            try projectSourceTsDeclarationContexts(
                allocator,
                ast,
                contexts,
                semantic.symbols.items,
                semantic.scopes,
                semantic.symbol_ids,
                &semantic.scope_owner_map,
                &semantic.namespace_declaration_owners,
                &anchorless_contexts,
            );
        }
    }
    if (anchorless_contexts.count() != 0 and !try projectNativeAnnexBEntries(allocator, ast, contexts, semantic, &anchorless_contexts)) return null;
    for (semantic.references, 0..) |reference, i| {
        const node = if (reference.flags.declare) reference.declaration_node_index else reference.node_index;
        const context = if (node.isNone() and reference.flags.declare)
            (anchorless_contexts.get(@backingInt(reference.symbol_id)) orelse return null) orelse return null
        else if (!node.isNone() and @backingInt(node) < contexts.len)
            contexts[@backingInt(node)] orelse return null
        else
            return null;
        if (node.isNone() and reference.flags.declare and semantic.symbols.items[@backingInt(reference.symbol_id)].decl_flags.is_default_export and
            reference.scope_id.toIndex() != 0) return null;
        // Validate even unchanged rows. A later rejection discards the private copy.
        if (reuse and reference.stmt_idx == context.stmt_idx and reference.scope_stmt_idx == context.scope_stmt_idx) continue;
        if (updated == null) updated = try output.dupe(SemanticReference, semantic.references);
        updated.?[i].stmt_idx = context.stmt_idx;
        updated.?[i].scope_stmt_idx = context.scope_stmt_idx;
    }
    updated_transferred = true;
    if (reuse) {
        if (updated == null) return semantic.references;
    }
    return updated.?;
}

fn checkProjectionReuse(scenario: enum { unchanged, moved, rejected }) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The class-self declaration needs an owner map even when no references moved.
    var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(a, "class Named {} const value = 1; consume(value);");
    var parser = @import("../../../parser/parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".mjs");
    const root = try parser.parse();
    var analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_module = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    try std.testing.expect(analyzer.class_self_symbol_map.count() != 0);
    var semantic = .{
        .symbols = analyzer.symbols,
        .scopes = analyzer.scopes.items,
        .scope_owner_map = analyzer.scope_owner_map,
        .class_self_symbol_map = analyzer.class_self_symbol_map,
        .symbol_ids = analyzer.symbol_ids.items,
        .references = analyzer.references.items,
    };
    const contexts = try collect(a, &parser.ast, root);
    const expected = (try projectAt(a, &parser.ast, contexts, &semantic)).?;
    const input = try a.dupe(SemanticReference, expected);
    semantic.references = input;
    try std.testing.expect(input.len >= 3);
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    switch (scenario) {
        .unchanged => {
            const rows = (try projectAtIfChanged(empty.allocator(), std.testing.allocator, &parser.ast, contexts, &semantic)).?;
            try std.testing.expect(rows.ptr == input.ptr);
            try std.testing.expectEqualSlices(SemanticReference, expected, rows);
            // Ordinary callers still receive an independently owned, writable result.
            const owned = (try projectAt(std.testing.allocator, &parser.ast, contexts, &semantic)).?;
            defer std.testing.allocator.free(owned);
            try std.testing.expect(owned.ptr != input.ptr);
            owned[0].stmt_idx +%= 1;
            try std.testing.expectEqualSlices(SemanticReference, expected, input);
        },
        .moved => {
            input[1].scope_stmt_idx +%= 1;
            input[2].stmt_idx +%= 1;
            const before = try a.dupe(SemanticReference, input);
            try std.testing.expectError(error.OutOfMemory, projectAtIfChanged(empty.allocator(), std.testing.allocator, &parser.ast, contexts, &semantic));
            var scratch: [16384]u8 = undefined;
            var work = std.heap.FixedBufferAllocator.init(&scratch);
            const rows = (try projectAtIfChanged(std.testing.allocator, work.allocator(), &parser.ast, contexts, &semantic)).?;
            defer std.testing.allocator.free(rows);
            try std.testing.expect(rows.ptr != input.ptr);
            @memset(&scratch, 0xa5);
            try std.testing.expectEqualSlices(SemanticReference, expected, rows);
            try std.testing.expectEqualSlices(SemanticReference, before, input);
        },
        .rejected => {
            input[0].stmt_idx +%= 1;
            const before = try a.dupe(SemanticReference, input);
            for (input[1..]) |ref| {
                if (ref.flags.declare or ref.node_index.isNone()) continue;
                contexts[@backingInt(ref.node_index)] = null;
                break;
            } else return error.MissingRead;
            try std.testing.expect(try projectAtIfChanged(std.testing.allocator, std.testing.allocator, &parser.ast, contexts, &semantic) == null);
            try std.testing.expectEqualSlices(SemanticReference, before, input);
        },
    }
}

test "statement projection reuse keeps matching rows without an output allocation" {
    try checkProjectionReuse(.unchanged);
}

test "statement projection reuse copies only changed coordinates into module storage" {
    try checkProjectionReuse(.moved);
}

test "statement projection reuse discards a partial copy when a later context is missing" {
    try checkProjectionReuse(.rejected);
}

test "anchorless class self follows the exact current class body owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(allocator, "class Named {}");
    var parser = @import("../../../parser/parser.zig").Parser.init(allocator, &scanner);
    parser.configureFromExtension(".mjs");
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var source_class: ?u32 = null;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .class_declaration) {
            source_class = @intCast(raw);
            break;
        }
    }
    const source_class_raw = source_class orelse return error.MissingSourceClass;
    const source_class_node = parser.ast.nodes.items[source_class_raw];
    const source_name_raw = parser.ast.extra_data.items[source_class_node.data.extra + ast_mod.ClassExtra.name];
    const outer_sid = analyzer.symbol_ids.items[source_name_raw] orelse return error.MissingOuterClassSymbol;
    const inner_sid = analyzer.class_self_symbol_map.get(source_class_raw) orelse return error.MissingInnerClassSymbol;
    try std.testing.expect(outer_sid != inner_sid);

    const source_name_node = parser.ast.nodes.items[source_name_raw];
    const output_name = try parser.ast.addLeafNode(
        .binding_identifier,
        source_name_node.span,
        .{ .string_ref = source_name_node.data.string_ref },
    );
    var class_extra = try allocator.dupe(u32, parser.ast.extra_data.items[source_class_node.data.extra..][0..8]);
    class_extra[ast_mod.ClassExtra.name] = @backingInt(output_name);
    const class_extra_start = try parser.ast.addExtras(class_extra);
    const output_class = try parser.ast.addExtraNode(.class_declaration, source_class_node.span, class_extra_start);
    const output_class_raw = @backingInt(output_class);
    const source_root_span = parser.ast.getNode(root).span;
    const output_body = try parser.ast.addNodeList(&.{output_class});
    const output_root = try parser.ast.addListNode(.program, source_root_span, output_body);
    parser.ast.transformed_root = output_root;

    var symbol_ids = try allocator.alloc(?u32, parser.ast.nodes.items.len);
    @memset(symbol_ids, null);
    @memcpy(symbol_ids[0..analyzer.symbol_ids.items.len], analyzer.symbol_ids.items);
    symbol_ids[@backingInt(output_name)] = outer_sid;
    const references = try allocator.dupe(@TypeOf(analyzer.references.items[0]), analyzer.references.items);
    var reanchored_outer = false;
    for (references) |*reference| {
        if (reference.flags.declare and @backingInt(reference.symbol_id) == outer_sid) {
            reference.declaration_node_index = output_name;
            reanchored_outer = true;
        }
    }
    try std.testing.expect(reanchored_outer);

    const class_scope = analyzer.scope_owner_map.get(source_class_raw) orelse return error.MissingClassScopeOwner;
    var scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    try scope_owner_map.put(allocator, output_class_raw, class_scope);
    var semantic = .{
        .symbols = analyzer.symbols,
        .scopes = analyzer.scopes.items,
        .scope_owner_map = scope_owner_map,
        .class_self_symbol_map = @TypeOf(analyzer.class_self_symbol_map).empty,
        .symbol_ids = symbol_ids,
        .references = references,
    };

    const projected = (try project(std.testing.allocator, &parser.ast, output_root, &semantic)) orelse return error.ClassSelfProjectionRejected;
    defer std.testing.allocator.free(projected);
    try std.testing.expectEqual(references.len, projected.len);
    var found_inner_declaration = false;
    for (projected) |reference| {
        if (!reference.flags.declare or @backingInt(reference.symbol_id) != inner_sid) continue;
        found_inner_declaration = true;
        try std.testing.expectEqual(@as(u32, 0), reference.stmt_idx);
        try std.testing.expectEqual(@as(u32, 0), reference.scope_stmt_idx);
    }
    try std.testing.expect(found_inner_declaration);

    var allocation_failures: usize = 0;
    var completed_without_failure = false;
    for (0..256) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const candidate = project(failing.allocator(), &parser.ast, output_root, &semantic) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            allocation_failures += 1;
            continue;
        };
        if (candidate) |references_out| {
            failing.allocator().free(references_out);
            completed_without_failure = true;
            break;
        }
        allocation_failures += 1;
    }
    try std.testing.expect(allocation_failures > 0);
    try std.testing.expect(completed_without_failure);

    // A missing output class-scope owner must still fail closed.
    semantic.scope_owner_map = .empty;
    try std.testing.expect((try project(std.testing.allocator, &parser.ast, output_root, &semantic)) == null);
}

const Module = @import("../graph/module.zig").Module;
const Updates = @import("../analysis/statement_updates.zig").Updates;

/// Statement metadata may change; SymbolId/ScopeId and source read identities do not.
pub fn refresh(module: *Module, shaker: ?Updates, newly_live: []const NodeIndex) !void {
    if (try rebuild(module, shaker, newly_live)) |statements| try publish(module, shaker, statements);
}

pub const Statements = struct {
    infos: @import("../analysis/stmt_info.zig").ModuleStmtInfos,
    kept: ?std.DynamicBitSet,
};

/// The first half of `refresh`. It reads and writes this module only, so it can run for several
/// modules at once.
pub fn rebuild(module: *const Module, shaker: ?Updates, newly_live: []const NodeIndex) !?Statements {
    const a = module.parse_arena.?.allocator();
    const ast = &module.ast.?;
    const sem = &module.semantic.?;
    const infos = try @import("../analysis/stmt_info.zig").buildFromSemantic(a, ast, sem.symbols.items, sem.scopes, sem.references, &sem.unresolved_references, false, false) orelse return null;
    return .{ .infos = infos, .kept = if (shaker) |state| try state.kept(module, infos, newly_live) else null };
}

/// The second half: the shaker keeps the state of all modules together.
pub fn publish(module: *Module, shaker: ?Updates, statements: Statements) !void {
    if (statements.kept) |kept| try shaker.?.publish(module, statements.infos, kept);
    module.prebuilt_stmt_info = statements.infos;
}

test "native Annex B alias entry projection requires exact declaration scope and unique owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "function run(flag){const values=[];for(let index=0;index<2;index++){function local(){let eval=value=>value+4;return eval(index);}values.push(local());}return values;}console.log(JSON.stringify([run(false),run(true)]));function sibling(){var local=9;return local}";
    var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(a, source);
    var parser = @import("../../../parser/parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".cjs");
    const root = try parser.parse();
    var analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    var lexical: ?u32 = null;
    var variable: ?u32 = null;
    var foreign: ?u32 = null;
    for (analyzer.symbols.items, 0..) |symbol, id| {
        if (!symbol.annex_b_alias.variable.isNone()) {
            lexical = @intCast(id);
            variable = @backingInt(symbol.annex_b_alias.variable);
        } else if (symbol.kind == .variable_var and std.mem.eql(u8, parser.ast.getText(symbol.name), "local")) foreign = @intCast(id);
    }
    const local = lexical orelse return error.MissingNativeAnnexBRole;
    const alias = variable.?;
    const scope = analyzer.symbols.items[alias].scope_id;
    try std.testing.expect(scope != analyzer.symbols.items[local].scope_id);
    var alias_row: ?usize = null;
    for (analyzer.references.items, 0..) |reference, index| {
        if (reference.flags.declare and @backingInt(reference.symbol_id) == alias and reference.declaration_node_index.isNone()) alias_row = index;
    }
    const row = alias_row orelse return error.MissingNativeAnnexBEntry;
    const references = try a.dupe(SemanticReference, analyzer.references.items);
    var semantic = .{
        .symbols = analyzer.symbols,
        .scopes = analyzer.scopes.items,
        .scope_owner_map = analyzer.scope_owner_map,
        .class_self_symbol_map = analyzer.class_self_symbol_map,
        .symbol_ids = analyzer.symbol_ids.items,
        .references = references,
    };
    const projected = (try project(a, &parser.ast, root, &semantic)) orelse return error.NativeAnnexBEntryRejected;
    try std.testing.expectEqualDeep(references[row].scope_id, projected[row].scope_id);
    try std.testing.expectEqual(references[row].symbol_id, projected[row].symbol_id);
    try std.testing.expect(projected[row].declaration_node_index.isNone());
    var original_owner: ?u32 = null;
    var other_owner: ?u32 = null;
    var owners = analyzer.scope_owner_map.iterator();
    while (owners.next()) |entry| {
        if (parser.ast.nodes.items[entry.key_ptr.*].tag != .function_declaration) continue;
        if (entry.value_ptr.* == @backingInt(scope)) original_owner = entry.key_ptr.*;
        if (entry.value_ptr.* == @backingInt(analyzer.symbols.items[foreign.?].scope_id)) other_owner = entry.key_ptr.*;
    }
    const contexts = try collect(a, &parser.ast, root);
    try std.testing.expectEqualDeep(contexts[original_owner.?].?, Context{ .stmt_idx = projected[row].stmt_idx, .scope_stmt_idx = projected[row].scope_stmt_idx });
    var explicit_parameter_row: ?usize = null;
    for (references, 0..) |reference, index| {
        const symbol = semantic.symbols.items[@backingInt(reference.symbol_id)];
        if (reference.flags.declare and !reference.declaration_node_index.isNone() and symbol.kind == .parameter and symbol.synthetic_kind == null) {
            explicit_parameter_row = index;
            break;
        }
    }
    const parameter_row = explicit_parameter_row orelse return error.MissingActualFormal;
    const original_parameter = references[parameter_row];
    references[parameter_row].declaration_node_index = .none;
    try std.testing.expect((try project(a, &parser.ast, root, &semantic)) == null);
    references[parameter_row] = original_parameter;
    try std.testing.expect(foreign.? != alias);
    try std.testing.expect(analyzer.symbols.items[foreign.?].scope_id != scope);
    const old_role = semantic.symbols.items[local].annex_b_alias;
    semantic.symbols.items[local].annex_b_alias.variable = @fromBackingInt(foreign.?);
    try std.testing.expect((try project(a, &parser.ast, root, &semantic)) == null);
    semantic.symbols.items[local].annex_b_alias = old_role;
    references[row].scope_id = semantic.symbols.items[local].scope_id;
    try std.testing.expect((try project(a, &parser.ast, root, &semantic)) == null);
    references[row] = analyzer.references.items[row];
    const old_other_scope = semantic.scope_owner_map.get(other_owner.?).?;
    try semantic.scope_owner_map.put(a, other_owner.?, @backingInt(scope));
    try std.testing.expect((try project(a, &parser.ast, root, &semantic)) == null);
    try semantic.scope_owner_map.put(a, other_owner.?, old_other_scope);
    try std.testing.expect((try project(a, &parser.ast, root, &semantic)) != null);
}

const ErasedTsDeclarationMutation = enum {
    none,
    namespace_name_missing,
    enum_name_missing,
    namespace_name_foreign,
    enum_name_foreign,
    namespace_owner_missing,
    enum_owner_missing,
    namespace_owner_scope_out_of_range,
    enum_owner_scope_out_of_range,
    namespace_owner_wrong_kind,
    enum_owner_wrong_kind,
    namespace_owner_wrong_parent,
    enum_owner_wrong_parent,
    enum_owner_map_foreign,
};

fn erasedTsDeclarationProjectionAccepted(source: []const u8, mutation: ErasedTsDeclarationMutation) !bool {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Parser = @import("../../../parser/parser.zig").Parser;
    const Analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer;
    const Reference = @import("../../../semantic/symbol.zig").Reference;

    var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(a, source);
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".ts");
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = Analyzer.init(a, &parser.ast);
    analyzer.is_module = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var namespace_node: ?u32 = null;
    var enum_node: ?u32 = null;
    var namespace_binding: ?NodeIndex = null;
    var enum_binding: ?NodeIndex = null;
    for (parser.ast.nodes.items, 0..) |node, raw| switch (node.tag) {
        .ts_module_declaration => {
            if (namespace_node == null and node.data.binary.flags == 0) {
                namespace_node = @intCast(raw);
                namespace_binding = node.data.binary.left;
            }
        },
        .ts_enum_declaration => {
            if (enum_node == null and parser.ast.hasExtra(node.data.extra, @import("../../../parser/ast.zig").EnumExtra.name)) {
                enum_node = @intCast(raw);
                enum_binding = parser.ast.readExtraNode(node.data.extra, @import("../../../parser/ast.zig").EnumExtra.name);
            }
        },
        else => {},
    };
    const namespace_raw = namespace_node orelse return error.MissingNamespaceOwner;
    const enum_raw = enum_node orelse return error.MissingConstEnumOwner;
    const namespace_name = namespace_binding orelse return error.MissingNamespaceBinding;
    const enum_name = enum_binding orelse return error.MissingConstEnumBinding;
    const namespace_name_sid = analyzer.symbol_ids.items[@backingInt(namespace_name)] orelse return error.MissingNamespaceSymbol;
    const enum_name_sid = analyzer.symbol_ids.items[@backingInt(enum_name)] orelse return error.MissingConstEnumSymbol;
    const namespace_sid = analyzer.namespace_declaration_owners.get(namespace_name_sid) orelse namespace_name_sid;
    const enum_sid = analyzer.namespace_declaration_owners.get(enum_name_sid) orelse enum_name_sid;
    try std.testing.expect(namespace_sid != enum_sid);
    const namespace_owner_scope = analyzer.scope_owner_map.get(namespace_raw) orelse return error.MissingNamespaceOwnerScope;
    const enum_owner_scope = analyzer.scope_owner_map.get(enum_raw) orelse return error.MissingConstEnumOwnerScope;

    parser.ast.nodes.items[@backingInt(root)].data.list = try parser.ast.addNodeList(&.{});
    switch (mutation) {
        .none => {},
        .namespace_name_missing => analyzer.symbol_ids.items[@backingInt(namespace_name)] = null,
        .enum_name_missing => analyzer.symbol_ids.items[@backingInt(enum_name)] = null,
        .namespace_name_foreign => analyzer.symbol_ids.items[@backingInt(namespace_name)] = enum_sid,
        .enum_name_foreign => analyzer.symbol_ids.items[@backingInt(enum_name)] = namespace_sid,
        .namespace_owner_missing => _ = analyzer.scope_owner_map.remove(namespace_raw),
        .enum_owner_missing => _ = analyzer.scope_owner_map.remove(enum_raw),
        .namespace_owner_scope_out_of_range => try analyzer.scope_owner_map.put(a, namespace_raw, std.math.maxInt(u32)),
        .enum_owner_scope_out_of_range => try analyzer.scope_owner_map.put(a, enum_raw, std.math.maxInt(u32)),
        .namespace_owner_wrong_kind => analyzer.scopes.items[namespace_owner_scope].kind = .block,
        .enum_owner_wrong_kind => analyzer.scopes.items[enum_owner_scope].kind = .block,
        .namespace_owner_wrong_parent => analyzer.scopes.items[namespace_owner_scope].parent = .none,
        .enum_owner_wrong_parent => analyzer.scopes.items[enum_owner_scope].parent = .none,
        .enum_owner_map_foreign => try analyzer.namespace_declaration_owners.put(a, enum_name_sid, namespace_sid),
    }

    var references: std.ArrayList(Reference) = .empty;
    // The post-transform declaration rows retain their source SymbolIds but
    // can lose their AST declaration anchors when the TS owners are erased.
    try references.append(a, .{
        .node_index = .none,
        .symbol_id = @fromBackingInt(namespace_sid),
        .scope_id = analyzer.symbols.items[namespace_sid].scope_id,
        .flags = .{ .declare = true },
    });
    try references.append(a, .{
        .node_index = .none,
        .symbol_id = @fromBackingInt(enum_sid),
        .scope_id = analyzer.symbols.items[enum_sid].scope_id,
        .flags = .{ .declare = true },
    });
    const semantic = .{
        .symbols = analyzer.symbols,
        .scopes = analyzer.scopes.items,
        .scope_maps = analyzer.scope_maps.items,
        .scope_owner_map = analyzer.scope_owner_map,
        .class_self_symbol_map = analyzer.class_self_symbol_map,
        .namespace_declaration_owners = analyzer.namespace_declaration_owners,
        .symbol_ids = analyzer.symbol_ids.items,
        .references = references.items,
    };
    const projected = try project(a, &parser.ast, root, &semantic);
    if (projected) |rows| {
        defer a.free(rows);
        if (mutation != .none) return true;
        try std.testing.expectEqual(references.items.len, rows.len);
        for (rows) |reference| {
            try std.testing.expect(reference.flags.declare and reference.node_index.isNone() and reference.declaration_node_index.isNone());
            try std.testing.expectEqual(Reference.NO_STMT, reference.stmt_idx);
            try std.testing.expectEqual(Reference.NO_STMT, reference.scope_stmt_idx);
        }
        return true;
    }
    return false;
}

test "erased namespace and const enum declarations require exact owners across ten inputs and thirteen hostile mutations" {
    const sources = [_][]const u8{
        "namespace N { export const enum F { D = 1 } }",
        "namespace N { export const enum F { D = `y` } }",
        "namespace N { export const enum F { D = 'y' } }",
        "namespace N { export const enum F { D = 1, E = 2 } }",
        "namespace N { export const enum F { D = 1 } export const v = F.D; }",
        "namespace O.I { export const enum F { D = 2, E = D * 3 } }",
        "namespace N { export namespace M { export const enum F { D = 1 } } }",
        "namespace N { export const enum F { D = 1 } } namespace N { export const enum G { D = 2 } }",
        "export namespace N { export const enum F { D = 1 } }",
        "namespace N { export function f() { return F.D; } export const enum F { D = 1 } }",
    };
    var admitted_inputs: usize = 0;
    for (sources) |source| {
        try std.testing.expect(try erasedTsDeclarationProjectionAccepted(source, .none));
        admitted_inputs += 1;
    }
    try std.testing.expectEqual(@as(usize, 10), admitted_inputs);

    const mutations = [_]ErasedTsDeclarationMutation{
        .namespace_name_missing,
        .enum_name_missing,
        .namespace_name_foreign,
        .enum_name_foreign,
        .namespace_owner_missing,
        .enum_owner_missing,
        .namespace_owner_scope_out_of_range,
        .enum_owner_scope_out_of_range,
        .namespace_owner_wrong_kind,
        .enum_owner_wrong_kind,
        .namespace_owner_wrong_parent,
        .enum_owner_wrong_parent,
        .enum_owner_map_foreign,
    };
    var rejected_mutations: usize = 0;
    for (mutations) |mutation| {
        try std.testing.expect(!try erasedTsDeclarationProjectionAccepted(sources[0], mutation));
        rejected_mutations += 1;
    }
    try std.testing.expectEqual(@as(usize, 13), rejected_mutations);
}

test "native Annex B shadow eval CJS full minify preserves original runtime" {
    const helpers = @import("../../tests/test_helpers.zig");
    const compat = @import("../../../transformer/compat.zig");
    const source = "function run(flag){const values=[];for(let index=0;index<2;index++){function local(){let eval=value=>value+4;return eval(index);}values.push(local());}return values;}\nconsole.log(JSON.stringify([run(false),run(true)]));";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    try std.testing.expectEqualStrings("[[4,5],[4,5]]\n", native.stdout);
    for ([_]compat.UnsupportedFeatures{ compat.fromESTarget(.es5), compat.unsupportedFeatures(&.{.{ .engine = .chrome, .major = 49, .minor = 0 }}) }) |unsupported| {
        for ([_]bool{ false, true }) |minify| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try helpers.writeFile(tmp.dir, "input.cjs", source);
            const entry = try helpers.absPath(&tmp, "input.cjs");
            defer std.testing.allocator.free(entry);
            var bundler = @import("../../composition.zig").Bundler.init(std.testing.allocator, .{
                .entry_points = &.{entry},
                .format = .cjs,
                .platform = .node,
                .unsupported = unsupported,
                .minify_identifiers = minify,
                .minify_syntax = minify,
                .minify_whitespace = minify,
            });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(std.testing.allocator);
            try std.testing.expect(!result.hasErrors());
            try helpers.writeFile(tmp.dir, "output.cjs", result.output);
            const output = try helpers.absPath(&tmp, "output.cjs");
            defer std.testing.allocator.free(output);
            const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", output } });
            try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
            try std.testing.expectEqualStrings(native.stdout, actual.stdout);
            try std.testing.expectEqualStrings(native.stderr, actual.stderr);
        }
    }
}
