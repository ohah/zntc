//! A single self-namespace holder with real declaration/reference authority.
//! All fallible preparation precedes publication; source arena backing survives.
const std = @import("std");
const ast_mod = @import("../../../../parser/ast.zig");
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const sem_mod = @import("../../../../semantic/symbol.zig");
const ScopeId = @import("../../../../semantic/scope.zig").ScopeId;
const Module = @import("../../graph/module.zig").Module;
const Semantic = @import("../../graph/module.zig").ModuleSemanticData;
const Graph = @import("../../graph/graph.zig").ModuleGraph;
const walk = @import("../../../../parser/ast_walk.zig");

const ProviderSnapshot = struct {
    module: *const Module,
    owner: @import("../../graph/module.zig").SemanticOwnerToken,
    root: NodeIndex,
    exported_name: []const u8,
    exported: u32,
    export_anchor: NodeIndex,
    nodes: []const ast_mod.Node,
    expected_nodes: []const ast_mod.Node,
    extras: []const u32,
    expected_extras: []const u32,
    source: []const u8,
    expected_source: []const u8,
    module_source: []const u8,
    expected_module_source: []const u8,
    strings: []const u8,
    expected_strings: []const u8,
    ids: []const ?u32,
    expected_ids: []const ?u32,
    symbols: []const sem_mod.Symbol,
    expected_symbols: []const sem_mod.Symbol,
    scopes: []const @import("../../../../semantic/scope.zig").Scope,
    expected_scopes: []const @import("../../../../semantic/scope.zig").Scope,
    references: []const sem_mod.Reference,
    expected_references: []const sem_mod.Reference,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    root_map: std.StringHashMapUnmanaged(usize),
    owner_map: std.AutoHashMapUnmanaged(u32, u32),

    fn capture(a: std.mem.Allocator, module: *const Module, semantic: *const Semantic, exported_name: []const u8) !ProviderSnapshot {
        const ast = module.ast orelse return error.InvalidNamespaceProvider;
        const witness = @import("../../symbol/namespace_export_witness.zig").resolveName(module, exported_name) orelse return error.InvalidNamespaceProvider;
        return .{
            .module = module,
            .owner = semantic.owner_token,
            .root = @fromBackingInt(@as(u32, @intCast(ast.nodes.items.len - 1))),
            .exported_name = try a.dupe(u8, witness.exported_name),
            .exported = @backingInt(witness.symbol.inner),
            .export_anchor = witness.local_symbol_node,
            .nodes = ast.nodes.items,
            .expected_nodes = try a.dupe(ast_mod.Node, ast.nodes.items),
            .extras = ast.extra_data.items,
            .expected_extras = try a.dupe(u32, ast.extra_data.items),
            .source = ast.source,
            .expected_source = try a.dupe(u8, ast.source),
            .module_source = module.source,
            .expected_module_source = try a.dupe(u8, module.source),
            .strings = ast.string_table.items,
            .expected_strings = try a.dupe(u8, ast.string_table.items),
            .ids = semantic.symbol_ids,
            .expected_ids = try a.dupe(?u32, semantic.symbol_ids),
            .symbols = semantic.symbols.items,
            .expected_symbols = try a.dupe(sem_mod.Symbol, semantic.symbols.items),
            .scopes = semantic.scopes,
            .expected_scopes = try a.dupe(@import("../../../../semantic/scope.zig").Scope, semantic.scopes),
            .references = semantic.references,
            .expected_references = try a.dupe(sem_mod.Reference, semantic.references),
            .scope_maps = semantic.scope_maps,
            .root_map = semantic.scope_maps[0],
            .owner_map = semantic.scope_owner_map,
        };
    }

    fn validate(self: ProviderSnapshot, graph: *const Graph, target: @import("../../symbol/binding_scanner.zig").CallsiteTarget) !void {
        const module = graph.getModule(target.symbol.module) orelse return error.InvalidSelfNamespaceHolder;
        const ast = if (module.ast) |*value| value else return error.InvalidSelfNamespaceHolder;
        const semantic = if (module.semantic) |*value| value else return error.InvalidSelfNamespaceHolder;
        if (module != self.module or target.owner != self.owner or semantic.owner_token != self.owner or
            target.symbol.inner != @as(@TypeOf(target.symbol.inner), @fromBackingInt(self.exported)) or
            ast.nodes.items.ptr != self.nodes.ptr or ast.nodes.items.len != self.nodes.len or
            ast.extra_data.items.ptr != self.extras.ptr or ast.extra_data.items.len != self.extras.len or
            ast.source.ptr != self.source.ptr or ast.source.len != self.source.len or
            ast.string_table.items.ptr != self.strings.ptr or ast.string_table.items.len != self.strings.len or
            semantic.symbol_ids.ptr != self.ids.ptr or semantic.symbol_ids.len != self.ids.len or
            semantic.symbols.items.ptr != self.symbols.ptr or semantic.symbols.items.len != self.symbols.len or
            semantic.scopes.ptr != self.scopes.ptr or semantic.scopes.len != self.scopes.len or
            semantic.references.ptr != self.references.ptr or semantic.references.len != self.references.len or
            semantic.scope_maps.ptr != self.scope_maps.ptr or semantic.scope_maps.len != self.scope_maps.len or
            !std.meta.eql(semantic.scope_owner_map, self.owner_map) or
            !std.mem.eql(u8, std.mem.sliceAsBytes(ast.nodes.items), std.mem.sliceAsBytes(self.expected_nodes)) or
            !std.mem.eql(u32, ast.extra_data.items, self.expected_extras) or
            module.source.ptr != self.module_source.ptr or module.source.len != self.module_source.len or
            !std.mem.eql(u8, module.source, self.expected_module_source) or !std.mem.eql(u8, ast.source, self.expected_source) or
            !std.mem.eql(u8, ast.string_table.items, self.expected_strings) or
            !std.mem.eql(?u32, semantic.symbol_ids, self.expected_ids) or
            self.exported >= semantic.symbols.items.len or semantic.scope_owner_map.count() != 1 or
            semantic.scope_owner_map.get(@backingInt(self.root)) != 0 or
            semantic.scope_maps[0].metadata != self.root_map.metadata or semantic.scope_maps[0].count() != semantic.symbols.items.len or
            semantic.scope_maps[0].get(ast.getText(semantic.symbols.items[self.exported].name)) != @as(?usize, self.exported))
            return error.InvalidSelfNamespaceHolder;
        for (semantic.symbols.items, 0..) |symbol, sid| {
            if (symbol.scope_id.toIndex() != 0 or semantic.scope_maps[0].get(ast.getText(symbol.name)) != @as(?usize, sid))
                return error.InvalidSelfNamespaceHolder;
        }
        for (semantic.references, self.expected_references) |current, expected| if (!std.meta.eql(current, expected)) return error.InvalidSelfNamespaceHolder;
        for (semantic.scopes, self.expected_scopes) |current, expected| if (!std.meta.eql(current, expected)) return error.InvalidSelfNamespaceHolder;
        for (semantic.symbols.items, self.expected_symbols) |current, expected| {
            if (!std.meta.eql(current.name, expected.name) or current.kind != expected.kind or current.scope_id != expected.scope_id or
                current.origin_scope != expected.origin_scope or !std.meta.eql(current.decl_flags, expected.decl_flags) or
                current.synthetic_kind != expected.synthetic_kind or current.synthetic_owner_id != expected.synthetic_owner_id or
                !std.mem.eql(u8, current.synthetic_name, expected.synthetic_name)) return error.InvalidSelfNamespaceHolder;
        }
        const witness = @import("../../symbol/namespace_export_witness.zig").resolveName(module, self.exported_name) orelse return error.InvalidSelfNamespaceHolder;
        if (witness.symbol.inner != @as(@TypeOf(witness.symbol.inner), @fromBackingInt(self.exported)) or
            witness.local_symbol_node != self.export_anchor or !std.mem.eql(u8, witness.exported_name, self.exported_name))
            return error.InvalidSelfNamespaceHolder;
    }
};

pub const Options = struct {
    format: @import("../../types.zig").Format,
    scope_hoist: bool,
    minify_syntax: bool,
};

pub const CompletedAlias = struct {
    holder: u32,
    binding: NodeIndex,
    declarator: NodeIndex,
    statement: NodeIndex,
    initializer: NodeIndex,
};

pub const CompletedGetter = struct {
    source_export: SourceExport,
    key: NodeIndex,
    params: NodeIndex,
    body: NodeIndex,
    getter: NodeIndex,
    scope: ScopeId,
    read: NodeIndex,
    exported: u32,
    map: std.StringHashMapUnmanaged(usize),
};

/// Graph-local output proof. This is never serialized or recovered by name.
pub const Completed = struct {
    module: *const Module,
    owner: @import("../../graph/module.zig").SemanticOwnerToken,
    root: NodeIndex,
    root_scope: ScopeId,
    holder: u32,
    binding: NodeIndex,
    declarator: NodeIndex,
    statement: NodeIndex,
    getters: []const CompletedGetter,
    aliases: []const CompletedAlias = &.{},
    nodes: []const ast_mod.Node,
    ids: []const ?u32,
    references: []const sem_mod.Reference,
    expected_nodes: []const ast_mod.Node,
    expected_extras: []const u32,
    expected_ids: []const ?u32,
    source_bytes: []const u8,
    scopes: []const @import("../../../../semantic/scope.zig").Scope,
    expected_scopes: []const @import("../../../../semantic/scope.zig").Scope,
    expected_symbols: []const sem_mod.Symbol,
    strings: []const u8,
    expected_strings: []const u8,
    expected_lexical: []const u32,
    boundary: u32,
    maps: []const std.StringHashMapUnmanaged(usize),
    root_map: std.StringHashMapUnmanaged(usize),
    cache: @import("../../graph/module.zig").TransformCache,
    foreign_target: ?@import("../../symbol/binding_scanner.zig").CallsiteTarget = null,
    foreign_provider: ?ProviderSnapshot = null,
};

/// An actual decoded source pair installed into one Module by the disk loader.
/// Header addresses are not authority: this arena-owned proof names backing.
pub const RestoredSourceReceipt = struct {
    module: *const Module,
    index: @import("../../types.zig").ModuleIndex,
    arena: *std.heap.ArenaAllocator,
    key: u64,
    root: NodeIndex,
    owner: @import("../../graph/module.zig").SemanticOwnerToken,
    winning_source: []const u8,
    decoded_source: []const u8,
    source_hash: u64,
    nodes: []const ast_mod.Node,
    extras: []const u32,
    strings: []const u8,
    ids: []const ?u32,
    symbols: []const sem_mod.Symbol,
    scopes: []const @import("../../../../semantic/scope.zig").Scope,
    references: []const sem_mod.Reference,
    maps: []const std.StringHashMapUnmanaged(usize),
    owners: std.AutoHashMapUnmanaged(u32, u32),
};

fn sameBacking(comptime T: type, left: []const T, right: []const T) bool {
    return left.ptr == right.ptr and left.len == right.len;
}

/// Only the successful dc.load -> Module installation calls this creator.
/// OOM leaves the installed source pair intact and the receipt unpublished.
pub fn captureInstalledDiskSource(module: *Module, pair: *const @import("../../cache/module_codec.zig").DeserializedModule) void {
    if (module.self_namespace_source_receipt != null) return;
    const arena = module.parse_arena orelse return;
    const ast = if (module.ast) |*value| value else return;
    const sem = if (module.semantic) |*value| value else return;
    if (ast.nodes.items.len == 0 or ast.is_typescript or ast.has_jsx or ast.has_decorator or
        sem.scopes.len != 1 or (sem.symbols.items.len < 1 or sem.symbols.items.len > 3) or
        ast.getNode(@fromBackingInt(@as(u32, @intCast(ast.nodes.items.len - 1)))).tag != .program or
        !sameBacking(ast_mod.Node, ast.nodes.items, pair.ast.nodes.items) or
        !sameBacking(u32, ast.extra_data.items, pair.ast.extra_data.items) or
        !sameBacking(u8, ast.string_table.items, pair.ast.string_table.items) or
        !sameBacking(u8, ast.source, pair.ast.source) or
        !sameBacking(?u32, sem.symbol_ids, pair.semantic.symbol_ids) or
        !sameBacking(sem_mod.Symbol, sem.symbols.items, pair.semantic.symbols.items) or
        !sameBacking(@import("../../../../semantic/scope.zig").Scope, sem.scopes, pair.semantic.scopes) or
        !sameBacking(sem_mod.Reference, sem.references, pair.semantic.references) or
        !sameBacking(std.StringHashMapUnmanaged(usize), sem.scope_maps, pair.semantic.scope_maps) or
        !std.meta.eql(sem.scope_owner_map, pair.semantic.scope_owner_map) or
        sem.owner_token != pair.semantic.owner_token or !std.mem.eql(u8, module.source, ast.source)) return;
    const receipt = arena.allocator().create(RestoredSourceReceipt) catch return;
    receipt.* = .{
        .module = module,
        .index = module.index,
        .arena = arena,
        .key = module.disk_cache_key,
        .root = @fromBackingInt(@as(u32, @intCast(ast.nodes.items.len - 1))),
        .owner = sem.owner_token,
        .winning_source = module.source,
        .decoded_source = ast.source,
        .source_hash = std.hash.Wyhash.hash(0, module.source),
        .nodes = ast.nodes.items,
        .extras = ast.extra_data.items,
        .strings = ast.string_table.items,
        .ids = sem.symbol_ids,
        .symbols = sem.symbols.items,
        .scopes = sem.scopes,
        .references = sem.references,
        .maps = sem.scope_maps,
        .owners = sem.scope_owner_map,
    };
    module.self_namespace_source_receipt = receipt;
}

fn matchesRestoredSource(module: *const Module, ast: *const Ast, sem: *const Semantic) bool {
    const receipt = module.self_namespace_source_receipt orelse return false;
    const arena = module.parse_arena orelse return false;
    return receipt.module == module and receipt.index == module.index and receipt.arena == arena and
        receipt.key == module.disk_cache_key and receipt.owner == sem.owner_token and
        ast.nodes.items.len > 0 and @backingInt(receipt.root) == ast.nodes.items.len - 1 and
        ast.getNode(receipt.root).tag == .program and
        sameBacking(u8, receipt.winning_source, module.source) and sameBacking(u8, receipt.decoded_source, ast.source) and
        receipt.source_hash == std.hash.Wyhash.hash(0, module.source) and
        receipt.source_hash == std.hash.Wyhash.hash(0, ast.source) and std.mem.eql(u8, module.source, ast.source) and
        sameBacking(ast_mod.Node, receipt.nodes, ast.nodes.items) and sameBacking(u32, receipt.extras, ast.extra_data.items) and
        sameBacking(u8, receipt.strings, ast.string_table.items) and sameBacking(?u32, receipt.ids, sem.symbol_ids) and
        sameBacking(sem_mod.Symbol, receipt.symbols, sem.symbols.items) and
        sameBacking(@import("../../../../semantic/scope.zig").Scope, receipt.scopes, sem.scopes) and
        sameBacking(sem_mod.Reference, receipt.references, sem.references) and
        sameBacking(std.StringHashMapUnmanaged(usize), receipt.maps, sem.scope_maps) and std.meta.eql(receipt.owners, sem.scope_owner_map);
}

const SourceExport = struct {
    exported: u32,
    name: []const u8,
    binding: NodeIndex,
    declaration_row: ?usize = null,
    statement: NodeIndex = .none,
};

const Source = struct {
    root: NodeIndex,
    scope: ScopeId,
    specifier: NodeIndex,
    declaration: NodeIndex,
    holder: u32,
    row: usize,
    exports: [2]SourceExport,
    export_count: usize,
};

const SourceAlias = struct {
    specifier: NodeIndex,
    declaration: NodeIndex,
    holder: u32,
    row: usize,
};

const ForeignInput = struct {
    consumer: Source,
    aliases: []const SourceAlias = &.{},
    provider: *Module,
    provider_semantic: Semantic,
    target: @import("../../symbol/symbol.zig").SymbolID,
    exported_name: []const u8,
};

fn asciiIdentifier(name: []const u8) bool {
    if (name.len == 0 or (!std.ascii.isAlphabetic(name[0]) and name[0] != '_' and name[0] != '$')) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '$') return false;
    return true;
}

const ReflectGet = struct { receiver: u32, exported_name: []const u8 };

fn reflectGet(ast: *const Ast, sem: *const Semantic, call: ast_mod.Node) ?ReflectGet {
    if (call.tag != .call_expression or !ast.hasExtra(call.data.extra, 3)) return null;
    const extra = ast.extra_data.items;
    if (extra[call.data.extra + 2] != 2 or extra[call.data.extra + 3] != 0) return null;
    const callee_raw = extra[call.data.extra];
    const start = extra[call.data.extra + 1];
    if (callee_raw >= ast.nodes.items.len or start > extra.len or extra.len - start < 2) return null;
    const callee = ast.nodes.items[callee_raw];
    if (callee.tag != .static_member_expression or !ast.hasExtra(callee.data.extra, 2) or extra[callee.data.extra + 2] != 0) return null;
    const base_raw = extra[callee.data.extra];
    const property_raw = extra[callee.data.extra + 1];
    const receiver_raw = extra[start];
    const key_raw = extra[start + 1];
    if (base_raw >= ast.nodes.items.len or property_raw >= ast.nodes.items.len or key_raw >= ast.nodes.items.len or
        base_raw >= sem.symbol_ids.len or receiver_raw >= ast.nodes.items.len) return null;
    const base = ast.nodes.items[base_raw];
    const property = ast.nodes.items[property_raw];
    const key = ast.nodes.items[key_raw];
    if (base.tag != .identifier_reference or sem.symbol_ids[base_raw] != null or
        !sem.unresolved_references.contains("Reflect") or !std.mem.eql(u8, ast.getText(base.span), "Reflect") or
        property.tag != .identifier_reference or !std.mem.eql(u8, ast.getText(property.span), "get") or key.tag != .string_literal) return null;
    return .{ .receiver = receiver_raw, .exported_name = Ast.stripStringQuotes(ast.getText(key.span)) };
}

fn isReflectGet(ast: *const Ast, sem: *const Semantic, call: ast_mod.Node, exported_name: []const u8) bool {
    const parsed = reflectGet(ast, sem, call) orelse return false;
    return std.mem.eql(u8, parsed.exported_name, exported_name);
}

fn source(graph: *Graph, module: *const Module) !?Source {
    const export_count = module.export_bindings.len;
    if (graph.moduleCount() != 1 or module.index.toU32() != 0 or module.wrap_kind != .none or module.transform_cache != null or module.import_bindings.len != 1 or
        module.import_records.len != 1 or (export_count != 1 and export_count != 2) or module.dynamic_imports.items.len != 0 or
        module.reachable_stmts != null or module.symbol_to_stmt != null) return null;
    if (module.parse_arena == null) return null;
    const ast = if (module.ast) |*value| value else return null;
    const sem = if (module.semantic) |*value| value else return null;
    if (ast.nodes.items.len == 0 or
        (!sameBacking(u8, ast.source, module.source) and !matchesRestoredSource(module, ast, sem))) return null;
    if (ast.transformed_root != null or ast.transform_boundary != null or ast.is_typescript or ast.has_jsx or ast.has_decorator or
        sem.scopes.len != 1 or sem.symbols.items.len != export_count + 1 or sem.runtime_identities != null or
        sem.strict_output_context.functions.len != 0 or graph.shouldRunTransformerPrePass(module, false)) return null;
    for (sem.scopes) |scope| if (scope.blocksMangling()) return null;
    const root: NodeIndex = @fromBackingInt(@as(u32, @intCast(ast.nodes.items.len - 1)));
    if (ast.getNode(root).tag != .program) return null;
    const root_scope: ScopeId = @fromBackingInt(sem.scope_owner_map.get(@backingInt(root)) orelse return null);
    if (root_scope.isNone() or root_scope.toIndex() >= sem.scopes.len or sem.scopes[root_scope.toIndex()].kind != .module or
        !sem.scopes[root_scope.toIndex()].parent.isNone()) return null;
    const binding = module.import_bindings[0];
    if (binding.kind != .namespace or binding.is_helper or binding.callsite_target != null or binding.local_role != .import_binding or binding.import_record_index != 0) return null;
    const record = module.import_records[0];
    if (record.kind != .static_import or record.resolved != module.index or graph.getModule(record.resolved) != module or record.ts_elided or record.is_lazy_resolved) return null;
    const specifier = binding.local_symbol_node orelse return null;
    const declaration = binding.local_declaration_node orelse return null;
    if (@backingInt(specifier) >= sem.symbol_ids.len) return null;
    const holder = sem.symbol_ids[@backingInt(specifier)] orelse return null;
    if (holder >= sem.symbols.items.len) return null;
    const holder_symbol = sem.symbols.items[holder];
    const holder_span = holder_symbol.name;
    if (holder_span.start & Ast.STRING_TABLE_BIT != 0 or holder_span.start > holder_span.end or holder_span.end > ast.source.len or
        !asciiIdentifier(ast.getText(holder_span))) return null;
    if (sem.scope_maps.len != sem.scopes.len or sem.scope_maps[root_scope.toIndex()].count() != export_count + 1 or
        sem.scope_maps[root_scope.toIndex()].get(ast.getText(holder_symbol.name)) != @as(?usize, holder)) return null;
    var scratch = std.heap.ArenaAllocator.init(graph.allocator);
    defer scratch.deinit();
    const scratch_allocator = scratch.allocator();
    const source_contexts = try @import("../../../../semantic/statement_coordinates.zig").collect(scratch_allocator, ast, root);
    var exports: [2]SourceExport = undefined;
    var last_export_statement: u32 = 0;
    for (module.export_bindings, 0..) |exported, i| {
        if (exported.public_key_origin != null or exported.public_key_literal != null or exported.public_key_binding_value != null or
            exported.has_public_key_literal or !asciiIdentifier(exported.exported_name) or !asciiIdentifier(exported.local_name)) return null;
        const export_node = exported.local_symbol_node orelse return null;
        if (@backingInt(export_node) >= sem.symbol_ids.len or @backingInt(export_node) >= source_contexts.len) return null;
        const export_sid = sem.symbol_ids[@backingInt(export_node)] orelse return null;
        if (export_sid == holder or export_sid >= sem.symbols.items.len or
            sem.symbols.items[export_sid].kind != .variable_const or sem.symbols.items[export_sid].scope_id != root_scope) return null;
        const span = sem.symbols.items[export_sid].name;
        if (span.start & Ast.STRING_TABLE_BIT != 0 or span.start > span.end or span.end > ast.source.len or !asciiIdentifier(ast.getText(span)) or
            !std.mem.eql(u8, exported.exported_name, ast.getText(span)) or !std.mem.eql(u8, exported.local_name, ast.getText(span)) or
            ast.getNode(export_node).tag != .binding_identifier or !std.meta.eql(ast.getNode(export_node).data.string_ref, span) or
            sem.scope_maps[root_scope.toIndex()].get(ast.getText(span)) != @as(?usize, export_sid)) return null;
        for (exports[0..i]) |previous| if (previous.exported == export_sid or previous.binding == export_node or
            std.mem.eql(u8, previous.name, exported.exported_name)) return null;
        const context = source_contexts[@backingInt(export_node)] orelse return null;
        last_export_statement = @max(last_export_statement, context.stmt_idx);
        var declaration_row: ?usize = null;
        for (sem.references, 0..) |reference, row_index| {
            if (!reference.flags.declare or
                (@backingInt(reference.symbol_id) != export_sid and reference.declaration_node_index != export_node)) continue;
            if (declaration_row != null or @backingInt(reference.symbol_id) != export_sid or reference.declaration_node_index != export_node or
                !reference.node_index.isNone() or !std.meta.eql(reference.flags, sem_mod.ReferenceFlags{ .declare = true }) or
                reference.scope_id != root_scope or reference.stmt_idx != context.stmt_idx or reference.scope_stmt_idx != context.scope_stmt_idx) return null;
            declaration_row = row_index;
        }
        if (declaration_row == null) return null;
        exports[i] = .{ .exported = export_sid, .name = exported.exported_name, .binding = export_node, .declaration_row = declaration_row };
    }
    const reachable = try walk.collectReachableNodeIndicesFrom(scratch_allocator, ast, root);
    const parents = try scratch_allocator.alloc(u32, ast.nodes.items.len);
    @memset(parents, 0);
    var arguments: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    for (reachable) |raw| {
        const parent = ast.nodes.items[raw];
        var children = walk.children(ast, parent);
        while (children.next()) |child| {
            if (child.isNone()) continue;
            if (@backingInt(child) >= parents.len) return null;
            parents[@backingInt(child)] += 1;
        }
        switch (parent.tag) {
            .assignment_expression, .update_expression, .new_expression, .import_expression => return null,
            else => {},
        }
        const read = reflectGet(ast, sem, parent) orelse continue;
        if (read.receiver >= sem.symbol_ids.len or sem.symbol_ids[read.receiver] != holder) continue;
        var selected: ?usize = null;
        for (exports[0..export_count], 0..) |exported, i| if (std.mem.eql(u8, exported.name, read.exported_name)) {
            selected = i;
        };
        try arguments.put(scratch_allocator, read.receiver, selected orelse return null);
    }
    var row: ?usize = null;
    var reads: usize = 0;
    var key_reads = [_]usize{ 0, 0 };
    for (sem.references, 0..) |reference, index| {
        if (@backingInt(reference.symbol_id) != holder) continue;
        if (reference.flags.declare) {
            if (row != null or reference.declaration_node_index != specifier) return null;
            row = index;
        } else {
            if (!std.meta.eql(reference.flags, sem_mod.ReferenceFlags{ .read = true }) or reference.scope_id != root_scope) return null;
            const raw = @backingInt(reference.node_index);
            if (raw >= parents.len or parents[raw] != 1) return null;
            const key_index = arguments.get(raw) orelse return null;
            const context = source_contexts[raw] orelse return null;
            if (reference.stmt_idx != context.stmt_idx or reference.scope_stmt_idx != context.scope_stmt_idx or context.stmt_idx <= last_export_statement) return null;
            reads += 1;
            key_reads[key_index] += 1;
        }
    }
    if (reads == 0 or (export_count == 2 and (reads != 2 or key_reads[0] != 1 or key_reads[1] != 1))) return null;
    var scalar_exports: usize = 0;
    var ordered_exports: [2]SourceExport = undefined;
    const statements = walk.topLevelStatementIndices(ast) orelse return null;
    for (statements) |raw| {
        const node = ast.getNode(@fromBackingInt(raw));
        switch (node.tag) {
            .directive, .expression_statement => {},
            .import_declaration => if (raw != @backingInt(declaration)) return null,
            .export_named_declaration => {
                if (scalar_exports >= export_count or !ast.hasExtra(node.data.extra, 5)) return null;
                const decl_raw = ast.extra_data.items[node.data.extra];
                if (decl_raw >= ast.nodes.items.len) return null;
                const decl = ast.nodes.items[decl_raw];
                if (decl.tag != .variable_declaration or !ast.hasExtra(decl.data.extra, 2) or
                    ast.extra_data.items[decl.data.extra] != @backingInt(ast_mod.VariableDeclarationKind.@"const") or ast.extra_data.items[decl.data.extra + 2] != 1) return null;
                const declarations_start = ast.extra_data.items[decl.data.extra + 1];
                if (declarations_start >= ast.extra_data.items.len) return null;
                const declarator_raw = ast.extra_data.items[declarations_start];
                if (declarator_raw >= ast.nodes.items.len) return null;
                const item = ast.nodes.items[declarator_raw];
                if (item.tag != .variable_declarator or !ast.hasExtra(item.data.extra, 2) or
                    ast.extra_data.items[item.data.extra + 1] != @backingInt(NodeIndex.none)) return null;
                var selected: ?SourceExport = null;
                for (exports[0..export_count]) |known| if (@backingInt(known.binding) == ast.extra_data.items[item.data.extra]) {
                    if (selected != null) return null;
                    selected = known;
                };
                const known = selected orelse return null;
                for (ordered_exports[0..scalar_exports]) |previous| if (previous.exported == known.exported) return null;
                ordered_exports[scalar_exports] = known;
                ordered_exports[scalar_exports].statement = @fromBackingInt(raw);
                const initializer = ast.extra_data.items[item.data.extra + 2];
                if (initializer >= ast.nodes.items.len) return null;
                switch (ast.nodes.items[initializer].tag) {
                    .numeric_literal, .string_literal, .boolean_literal, .null_literal => scalar_exports += 1,
                    else => return null,
                }
            },
            else => return null,
        }
    }
    if (scalar_exports != export_count) return null;
    return .{ .root = root, .scope = root_scope, .specifier = specifier, .declaration = declaration, .holder = holder, .row = row orelse return null, .exports = ordered_exports, .export_count = export_count };
}

/// A foreign consumer is admitted with namespace imports from one provider,
/// exact Reflect.get reads of one provider export, and direct strict equality
/// checks between imported namespace bindings. Other binding behavior is rejected.
fn foreignSource(graph: *Graph, consumer: *Module, provider: *Module) !?ForeignInput {
    if (consumer.index.toU32() != 0 or provider.index.toU32() != 1 or graph.moduleCount() != 2 or
        consumer.wrap_kind != .none or consumer.transform_cache != null or
        consumer.import_bindings.len == 0 or
        consumer.import_records.len != consumer.import_bindings.len or consumer.export_bindings.len != 0 or consumer.dynamic_imports.items.len != 0 or
        consumer.reachable_stmts != null or consumer.symbol_to_stmt != null or consumer.parse_arena == null) return null;
    const ast = if (consumer.ast) |*value| value else return null;
    const sem = if (consumer.semantic) |*value| value else return null;
    if (ast.nodes.items.len == 0 or
        (!sameBacking(u8, ast.source, consumer.source) and !matchesRestoredSource(consumer, ast, sem)) or
        ast.transformed_root != null or ast.transform_boundary != null or ast.is_typescript or ast.has_jsx or ast.has_decorator or
        sem.scopes.len != 1 or sem.symbols.items.len != consumer.import_bindings.len or sem.runtime_identities != null or
        sem.strict_output_context.functions.len != 0 or graph.shouldRunTransformerPrePass(consumer, false)) return null;
    for (sem.scopes) |scope| if (scope.blocksMangling()) return null;
    const root: NodeIndex = @fromBackingInt(@as(u32, @intCast(ast.nodes.items.len - 1)));
    if (ast.getNode(root).tag != .program) return null;
    const root_scope: ScopeId = @fromBackingInt(sem.scope_owner_map.get(@backingInt(root)) orelse return null);
    if (root_scope.isNone() or root_scope.toIndex() != 0 or sem.scopes[0].kind != .module or !sem.scopes[0].parent.isNone()) return null;
    const namespace_count = consumer.import_bindings.len;
    if (sem.scope_maps.len != 1 or sem.scope_maps[0].count() != sem.symbols.items.len) return null;
    var scratch = std.heap.ArenaAllocator.init(graph.allocator);
    defer scratch.deinit();
    const scratch_allocator = scratch.allocator();
    const holders = try scratch_allocator.alloc(u32, namespace_count);
    @memset(holders, 0);
    const specifiers = try scratch_allocator.alloc(NodeIndex, namespace_count);
    @memset(specifiers, .none);
    const declarations = try scratch_allocator.alloc(NodeIndex, namespace_count);
    @memset(declarations, .none);
    const declaration_rows = try scratch_allocator.alloc(?usize, namespace_count);
    @memset(declaration_rows, null);
    for (0..namespace_count) |index| {
        const binding = consumer.import_bindings[index];
        if (binding.kind != .namespace or binding.is_helper or binding.callsite_target != null or
            binding.local_role != .import_binding or binding.import_record_index != index) return null;
        const record = consumer.import_records[index];
        if (record.kind != .static_import or record.resolved != provider.index or graph.getModule(record.resolved) != provider or
            record.ts_elided or record.is_lazy_resolved or record.callsite_lowered) return null;
        const specifier = binding.local_symbol_node orelse return null;
        const declaration = binding.local_declaration_node orelse return null;
        if (specifier.isNone() or @backingInt(specifier) >= sem.symbol_ids.len or
            declaration.isNone() or @backingInt(declaration) >= ast.nodes.items.len or
            ast.getNode(declaration).tag != .import_declaration) return null;
        const holder = sem.symbol_ids[@backingInt(specifier)] orelse return null;
        if (holder >= sem.symbols.items.len or sem.symbols.items[holder].kind != .import_binding or
            sem.symbols.items[holder].scope_id != root_scope or
            sem.scope_maps[0].get(ast.getText(sem.symbols.items[holder].name)) != @as(?usize, holder)) return null;
        for (holders[0..index]) |previous| if (holder == previous) return null;
        for (declarations[0..index]) |previous| if (declaration == previous) return null;
        holders[index] = holder;
        specifiers[index] = specifier;
        declarations[index] = declaration;
    }
    const provider_ast = if (provider.ast) |*value| value else return null;
    const provider_sem = if (provider.semantic) |*value| value else return null;
    if ((!sameBacking(u8, provider_ast.source, provider.source) and !matchesRestoredSource(provider, provider_ast, provider_sem)) or
        graph.shouldRunTransformerPrePass(provider, false)) return null;

    const source_contexts = try @import("../../../../semantic/statement_coordinates.zig").collect(scratch_allocator, ast, root);
    const import_stmt = try scratch_allocator.alloc(u32, namespace_count);
    @memset(import_stmt, 0);
    for (0..namespace_count) |index| {
        const declaration = declarations[index];
        if (@backingInt(declaration) >= source_contexts.len) return null;
        const context = source_contexts[@backingInt(declaration)] orelse return null;
        import_stmt[index] = context.stmt_idx;
    }
    const reachable = try walk.collectReachableNodeIndicesFrom(scratch_allocator, ast, root);
    const parents = try scratch_allocator.alloc(u32, ast.nodes.items.len);
    @memset(parents, 0);
    var arguments: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var requested_export: ?[]const u8 = null;
    const Token = @import("../../../../lexer/token.zig").Kind;
    for (reachable) |raw| {
        const parent = ast.nodes.items[raw];
        var children = walk.children(ast, parent);
        while (children.next()) |child| {
            if (child.isNone()) continue;
            if (@backingInt(child) >= parents.len) return null;
            parents[@backingInt(child)] += 1;
        }
        switch (parent.tag) {
            .assignment_expression, .update_expression, .new_expression, .import_expression => return null,
            else => {},
        }
        if (parent.tag == .binary_expression and parent.data.binary.flags == @backingInt(Token.eq3)) {
            const left = parent.data.binary.left;
            const right = parent.data.binary.right;
            if (left.isNone() or right.isNone() or @backingInt(left) >= sem.symbol_ids.len or @backingInt(right) >= sem.symbol_ids.len)
                return null;
            const left_node = ast.getNode(left);
            const right_node = ast.getNode(right);
            const left_id = sem.symbol_ids[@backingInt(left)] orelse continue;
            const right_id = sem.symbol_ids[@backingInt(right)] orelse continue;
            var left_index: ?usize = null;
            var right_index: ?usize = null;
            for (0..namespace_count) |index| {
                if (left_id == holders[index]) left_index = index;
                if (right_id == holders[index]) right_index = index;
            }
            if (left_index != null or right_index != null) {
                if (left_node.tag != .identifier_reference or right_node.tag != .identifier_reference or
                    left_index == null or right_index == null or left_index.? == right_index.?) return null;
                try arguments.put(scratch_allocator, @backingInt(left), {});
                try arguments.put(scratch_allocator, @backingInt(right), {});
            }
            continue;
        }
        const read = reflectGet(ast, sem, parent) orelse continue;
        if (read.receiver >= sem.symbol_ids.len) continue;
        const receiver_id = sem.symbol_ids[read.receiver] orelse continue;
        var is_namespace_receiver = false;
        for (0..namespace_count) |index| is_namespace_receiver = is_namespace_receiver or receiver_id == holders[index];
        if (!is_namespace_receiver) continue;
        if (!asciiIdentifier(read.exported_name)) return null;
        if (requested_export) |previous| {
            if (!std.mem.eql(u8, previous, read.exported_name)) return null;
        } else {
            requested_export = read.exported_name;
        }
        try arguments.put(scratch_allocator, read.receiver, {});
    }
    const provider_witness = @import("../../symbol/namespace_export_witness.zig").resolveName(provider, requested_export orelse return null) orelse return null;
    const holder_reads = try scratch_allocator.alloc(usize, namespace_count);
    @memset(holder_reads, 0);
    for (sem.references, 0..) |reference, index| {
        const reference_index = for (0..namespace_count) |candidate| {
            if (@backingInt(reference.symbol_id) == holders[candidate]) break candidate;
        } else continue;
        if (reference.flags.declare) {
            if (declaration_rows[reference_index] != null or reference.declaration_node_index != specifiers[reference_index]) return null;
            declaration_rows[reference_index] = index;
        } else {
            if (!std.meta.eql(reference.flags, sem_mod.ReferenceFlags{ .read = true }) or reference.scope_id != root_scope) return null;
            const raw = @backingInt(reference.node_index);
            if (raw >= parents.len or parents[raw] != 1 or !arguments.contains(raw)) {
                return null;
            }
            const context = source_contexts[raw] orelse return null;
            if (reference.stmt_idx != context.stmt_idx or reference.scope_stmt_idx != context.scope_stmt_idx or
                context.stmt_idx <= import_stmt[reference_index]) return null;
            holder_reads[reference_index] += 1;
        }
    }
    for (0..namespace_count) |index| {
        if (declaration_rows[index] == null or holder_reads[index] == 0) return null;
        const holder_span = sem.symbols.items[holders[index]].name;
        if (holder_span.start & Ast.STRING_TABLE_BIT != 0 or holder_span.start > holder_span.end or holder_span.end > ast.source.len or
            !asciiIdentifier(ast.getText(holder_span))) return null;
    }
    const statements = walk.topLevelStatementIndices(ast) orelse return null;
    var import_count: usize = 0;
    for (statements) |raw| {
        const node = ast.getNode(@fromBackingInt(raw));
        switch (node.tag) {
            .directive, .expression_statement => {},
            .import_declaration => {
                var matches = false;
                for (declarations[0..namespace_count]) |declaration| matches = matches or raw == @backingInt(declaration);
                if (!matches) return null;
                import_count += 1;
            },
            else => return null,
        }
    }
    if (import_count != namespace_count) return null;
    const aliases = try consumer.parse_arena.?.allocator().alloc(SourceAlias, namespace_count - 1);
    for (1..namespace_count) |index| {
        aliases[index - 1] = .{
            .specifier = specifiers[index],
            .declaration = declarations[index],
            .holder = holders[index],
            .row = declaration_rows[index] orelse return null,
        };
    }
    const foreign = ForeignInput{
        .consumer = .{
            .root = root,
            .scope = root_scope,
            .specifier = specifiers[0],
            .declaration = declarations[0],
            .holder = holders[0],
            .row = declaration_rows[0] orelse return null,
            .exports = .{ .{ .exported = @backingInt(provider_witness.symbol.inner), .name = provider_witness.exported_name, .binding = provider_witness.local_symbol_node }, undefined },
            .export_count = 1,
        },
        .aliases = aliases,
        .provider = provider,
        .provider_semantic = provider_sem.*,
        .target = provider_witness.symbol,
        .exported_name = provider_witness.exported_name,
    };
    return foreign;
}

fn captureSourceExternals(a: std.mem.Allocator, ast: *const Ast, sem: *const Semantic) !std.AutoHashMapUnmanaged(u32, void) {
    var result: std.AutoHashMapUnmanaged(u32, void) = .empty;
    // Same source-only capture as graph prepass: never attach an ID or mark a
    // generated node external. Coverage still classifies property-key roles.
    for (ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .identifier_reference and node.tag != .assignment_target_identifier) continue;
        if (raw >= sem.symbol_ids.len or sem.symbol_ids[raw] != null) continue;
        const raw_name = ast.getText(node.span);
        if (sem.unresolved_references.contains(raw_name)) {
            try result.put(a, @intCast(raw), {});
        } else if (std.mem.indexOfScalar(u8, raw_name, '\\') != null) {
            const decoded = try @import("../../../../lexer/scanner.zig").Scanner.decodeIdentifierEscapesAlloc(a, raw_name);
            if (sem.unresolved_references.contains(decoded)) try result.put(a, @intCast(raw), {});
        }
    }
    return result;
}

pub fn lower(graph: *Graph, options: Options) !void {
    const module = graph.moduleAtMut(@import("../../types.zig").ModuleIndex.fromUsize(0)) orelse return;
    const eligible = options.format == .esm and options.scope_hoist and !options.minify_syntax and !graph.dev_mode and !graph.code_splitting and !graph.preserve_modules and
        (graph.moduleCount() == 1 or graph.moduleCount() == 2) and graph.plugins.len == 0 and !graph.worklet_transform and !graph.react_refresh and !graph.styled_components and !graph.emotion and
        graph.defines.len == 0 and !graph.minify_identifiers and !graph.transform_options_base.unsupported.hasAny() and
        graph.interop_ast_provider == null and graph.dynamic_import_ast_provider == null and graph.entry_guard_ast_provider == null;
    var completed_const = false;
    for (module.import_bindings) |binding| if (binding.kind == .namespace and binding.local_role == .materialized_const) {
        completed_const = true;
        break;
    };
    if (graph.self_namespace_holders.contains(module.index.toU32()) or completed_const) {
        if (!eligible or graph.shouldRunTransformerPrePass(module, false)) return error.InvalidSelfNamespaceProfile;
        const plan = graph.self_namespace_holders.get(module.index.toU32()) orelse return error.MissingSelfNamespaceHolder;
        if ((plan.foreign_target == null and graph.moduleCount() != 1) or
            (plan.foreign_target != null and graph.moduleCount() != 2)) return error.InvalidSelfNamespaceProfile;
        try validate(graph, module);
        return;
    }
    if (!eligible) return;
    for (graph.diagnostics.items) |diagnostic| if (diagnostic.severity == .@"error") return;
    if (graph.moduleCount() == 2) {
        const provider = graph.moduleAtMut(@import("../../types.zig").ModuleIndex.fromUsize(1)) orelse return;
        const input = (try foreignSource(graph, module, provider)) orelse return;
        try assemble(graph, module, input.consumer, input);
        return;
    }
    const input = (try source(graph, module)) orelse return;
    try assemble(graph, module, input, null);
}

fn assemble(graph: *Graph, module: *Module, input: Source, foreign: ?ForeignInput) !void {
    if ((input.export_count != 1 and input.export_count != 2) or (foreign != null and input.export_count != 1)) return error.InvalidSelfNamespaceHolder;
    const a = module.parse_arena.?.allocator();
    // Value snapshots retain old backing; never deinit the source arena here.
    const old_ast = module.ast.?;
    const old_sem = module.semantic.?;
    const parser_count: u32 = @intCast(old_ast.nodes.items.len);
    const externals = try captureSourceExternals(a, &old_ast, &old_sem);
    const ast = try a.create(Ast);
    ast.* = try Ast.cloneForTransformer(&old_ast, a);
    ast.transform_boundary = parser_count;
    var editor = try old_sem.beginEdit(a, ast);
    var candidate_module = module.*;
    var generated_declarations: []const NodeIndex = &.{};
    var completed_bindings: []@import("../../symbol/binding_scanner.zig").ImportBinding = undefined;
    var imported_id: ?@import("../../../../semantic/symbol.zig").SymbolId = null;
    var provider_candidate: ?Semantic = null;
    if (foreign) |value| {
        candidate_module.import_records = try a.dupe(@import("../../types.zig").ImportRecord, module.import_records);
        candidate_module.import_bindings = try a.dupe(@import("../../symbol/binding_scanner.zig").ImportBinding, module.import_bindings);
        var candidate_provider_sem = value.provider_semantic;
        const candidate_owner = candidate_provider_sem.captureOwnerToken();
        if (candidate_owner == .unassigned) return error.InvalidNamespaceProviderOwner;
        provider_candidate = candidate_provider_sem;
        var builder = @import("runtime_callsite_builder.zig").Builder{
            .allocator = a,
            .ast = ast,
            .editor = &editor,
            .module = &candidate_module,
            .graph = graph,
        };
        imported_id = try builder.importedWithOwner(
            value.target,
            .namespace_export_value,
            candidate_owner,
            value.exported_name,
            false,
        );
        generated_declarations = builder.declarations.items;
        completed_bindings = candidate_module.import_bindings;
    } else {
        completed_bindings = try a.dupe(@import("../../symbol/binding_scanner.zig").ImportBinding, module.import_bindings);
    }
    const getter_outputs = try a.alloc(CompletedGetter, input.export_count);
    var getter_nodes: [2]NodeIndex = undefined;
    for (input.exports[0..input.export_count], 0..) |known, i| {
        const read_id = imported_id orelse @as(@import("../../../../semantic/symbol.zig").SymbolId, @fromBackingInt(known.exported));
        const key_span = try ast.addString(known.name);
        const key = try ast.addNode(.{ .tag = .identifier_reference, .span = .EMPTY, .data = .{ .string_ref = key_span } });
        const read_name = editor.symbols.items[@backingInt(read_id)].name;
        const read = try ast.addNode(.{ .tag = .identifier_reference, .span = read_name, .data = .{ .string_ref = read_name } });
        const returned = try ast.addNode(.{ .tag = .return_statement, .span = .EMPTY, .data = .{ .unary = .{ .operand = read, .flags = 0 } } });
        const body = try ast.addNode(.{ .tag = .block_statement, .span = .EMPTY, .data = .{ .list = try ast.addNodeList(&.{returned}) } });
        const params = try ast.addNode(.{ .tag = .formal_parameters, .span = .EMPTY, .data = .{ .list = .{ .start = 0, .len = 0 } } });
        const getter = try ast.addNode(.{ .tag = .method_definition, .span = .EMPTY, .data = .{ .extra = try ast.addExtras(&.{ @backingInt(key), @backingInt(params), @backingInt(body), 2, 0, 0 }) } });
        const getter_scope = try editor.addScope(input.scope, getter, .function, false);
        try editor.addReference(read, read_id, getter_scope, .{ .read = true }, sem_mod.Reference.NO_STMT, sem_mod.Reference.NO_STMT);
        var captured = known;
        captured.name = try a.dupe(u8, known.name);
        getter_outputs[i] = .{ .source_export = captured, .key = key, .params = params, .body = body, .getter = getter, .scope = getter_scope, .read = read, .exported = @backingInt(read_id), .map = .empty };
        getter_nodes[i] = getter;
    }
    const object = try ast.addNode(.{ .tag = .object_expression, .span = .EMPTY, .data = .{ .list = try ast.addNodeList(getter_nodes[0..input.export_count]) } });
    ast.has_object_getter = true;
    const holder_name = old_sem.symbols.items[input.holder].name;
    const binding = try ast.addNode(.{ .tag = .binding_identifier, .span = holder_name, .data = .{ .string_ref = holder_name } });
    const declarator = try ast.addNode(.{ .tag = .variable_declarator, .span = .EMPTY, .data = .{ .extra = try ast.addExtras(&.{ @backingInt(binding), @backingInt(NodeIndex.none), @backingInt(object) }) } });
    const declarations = try ast.addNodeList(&.{declarator});
    const statement = try ast.addNode(.{ .tag = .variable_declaration, .span = .EMPTY, .data = .{ .extra = try ast.addExtras(&.{ @backingInt(ast_mod.VariableDeclarationKind.@"const"), declarations.start, declarations.len }) } });
    try editor.moveKnownNamespaceImportToConst(.{
        .ast = ast,
        .root = input.root,
        .root_scope = input.scope,
        .symbol = @fromBackingInt(input.holder),
        .source_specifier = input.specifier,
        .source_declaration = input.declaration,
        .declaration_row = input.row,
        .expected_source_flags = old_sem.symbols.items[input.holder].decl_flags,
        .output_binding = binding,
        .output_declarator = declarator,
        .output_statement = statement,
    });
    try ast.preserve_lexical_declaration_indices.append(a, @backingInt(statement));
    const alias_outputs: []CompletedAlias = if (foreign) |value|
        try a.alloc(CompletedAlias, value.aliases.len)
    else
        try a.alloc(CompletedAlias, 0);
    if (foreign) |value| {
        for (value.aliases, 0..) |alias, alias_index| {
            const alias_name = old_sem.symbols.items[alias.holder].name;
            const alias_binding = try ast.addNode(.{ .tag = .binding_identifier, .span = alias_name, .data = .{ .string_ref = alias_name } });
            const alias_initializer = try ast.addNode(.{ .tag = .identifier_reference, .span = holder_name, .data = .{ .string_ref = holder_name } });
            const alias_declarator = try ast.addNode(.{ .tag = .variable_declarator, .span = .EMPTY, .data = .{ .extra = try ast.addExtras(&.{ @backingInt(alias_binding), @backingInt(NodeIndex.none), @backingInt(alias_initializer) }) } });
            const alias_declarations = try ast.addNodeList(&.{alias_declarator});
            const alias_statement = try ast.addNode(.{ .tag = .variable_declaration, .span = .EMPTY, .data = .{ .extra = try ast.addExtras(&.{ @backingInt(ast_mod.VariableDeclarationKind.@"const"), alias_declarations.start, alias_declarations.len }) } });
            try editor.addReference(alias_initializer, @fromBackingInt(input.holder), input.scope, .{ .read = true }, sem_mod.Reference.NO_STMT, sem_mod.Reference.NO_STMT);
            try editor.moveKnownNamespaceImportToConst(.{
                .ast = ast,
                .root = input.root,
                .root_scope = input.scope,
                .symbol = @fromBackingInt(alias.holder),
                .source_specifier = alias.specifier,
                .source_declaration = alias.declaration,
                .declaration_row = alias.row,
                .expected_source_flags = old_sem.symbols.items[alias.holder].decl_flags,
                .output_binding = alias_binding,
                .output_declarator = alias_declarator,
                .output_statement = alias_statement,
            });
            try ast.preserve_lexical_declaration_indices.append(a, @backingInt(alias_statement));
            alias_outputs[alias_index] = .{
                .holder = alias.holder,
                .binding = alias_binding,
                .declarator = alias_declarator,
                .statement = alias_statement,
                .initializer = alias_initializer,
            };
        }
    }
    var statements: std.ArrayList(NodeIndex) = .empty;
    var inserted = false;
    const old_list = old_ast.getNode(input.root).data.list;
    for (old_ast.extra_data.items[old_list.start..][0..old_list.len]) |raw| {
        const node: NodeIndex = @fromBackingInt(raw);
        if (!inserted and old_ast.getNode(node).tag != .directive) {
            for (generated_declarations) |generated| try statements.append(a, generated);
            try statements.append(a, statement);
            for (alias_outputs) |alias| try statements.append(a, alias.statement);
            inserted = true;
        }
        var is_alias_source = false;
        if (foreign) |value| for (value.aliases) |alias| {
            if (node == alias.declaration) is_alias_source = true;
        };
        if (node != input.declaration and !is_alias_source) try statements.append(a, node);
    }
    if (!inserted) {
        for (generated_declarations) |generated| try statements.append(a, generated);
        try statements.append(a, statement);
        for (alias_outputs) |alias| try statements.append(a, alias.statement);
    }
    // StmtInfo's source-compatible builder requires this to be the last node.
    const root = try ast.addNode(.{ .tag = .program, .span = old_ast.getNode(input.root).span, .data = .{ .list = try ast.addNodeList(statements.items) } });
    try editor.remapScopeOwner(input.root, root);
    ast.transformed_root = root;
    var candidate = old_sem;
    try @import("../../linking/strict_function_context.zig").remapProgram(&candidate.strict_output_context, input.root, root);
    candidate.applyEdit(try editor.finish());
    const contexts = try @import("../../../../semantic/statement_coordinates.zig").collect(a, ast, root);
    const references = try a.dupe(sem_mod.Reference, candidate.references);
    for (references) |*reference| {
        const node = if (reference.flags.declare) reference.declaration_node_index else reference.node_index;
        if (node.isNone() or @backingInt(node) >= contexts.len) return error.InvalidSelfNamespaceCoordinates;
        const context = contexts[@backingInt(node)] orelse return error.InvalidSelfNamespaceCoordinates;
        reference.stmt_idx = context.stmt_idx;
        reference.scope_stmt_idx = context.scope_stmt_idx;
    }
    candidate.references = references;
    const infos = (try @import("../../analysis/stmt_info.zig").buildFromSemantic(a, ast, candidate.symbols.items, candidate.scopes, candidate.symbol_ids, references, &candidate.unresolved_references, false, false)) orelse return error.InvalidSelfNamespaceStatements;
    const empty: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const origins: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const exact = try @import("../../../../transformer/symbol_coverage.zig").checkExactWithCompleteSourceScopeOwners(a, ast, root, parser_count, candidate.symbol_ids, candidate.symbols.items, candidate.scopes, candidate.scope_maps, &candidate.scope_owner_map, references, &.{}, &candidate.helper_scope_map, &externals, &empty, &origins);
    if (!exact.isClean()) return error.InvalidSelfNamespaceExactGraph;
    completed_bindings[0].local_role = .materialized_const;
    completed_bindings[0].local_symbol_node = binding;
    completed_bindings[0].local_declaration_node = statement;
    for (alias_outputs, 1..) |alias, index| {
        completed_bindings[index].local_role = .materialized_const;
        completed_bindings[index].local_symbol_node = alias.binding;
        completed_bindings[index].local_declaration_node = alias.statement;
    }
    const binding_context = contexts[@backingInt(binding)] orelse return error.InvalidSelfNamespaceCoordinates;
    if (binding_context.stmt_idx >= infos.stmts.len or input.holder >= infos.symbol_to_stmt.len or
        infos.symbol_to_stmt[input.holder] != binding_context.stmt_idx or infos.stmts[binding_context.stmt_idx].node_idx != @backingInt(statement)) return error.InvalidSelfNamespaceStatements;
    for (getter_outputs) |*output| {
        const read_context = contexts[@backingInt(output.read)] orelse return error.InvalidSelfNamespaceCoordinates;
        if (read_context.stmt_idx != binding_context.stmt_idx or read_context.scope_stmt_idx != 0 or
            candidate.scope_owner_map.get(@backingInt(output.getter)) != @backingInt(output.scope)) return error.InvalidSelfNamespaceStatements;
        output.map = candidate.scope_maps[output.scope.toIndex()];
    }
    for (alias_outputs) |alias| {
        const alias_context = contexts[@backingInt(alias.initializer)] orelse return error.InvalidSelfNamespaceCoordinates;
        const alias_binding_context = contexts[@backingInt(alias.binding)] orelse return error.InvalidSelfNamespaceCoordinates;
        if (alias.holder >= infos.symbol_to_stmt.len or alias_binding_context.stmt_idx >= infos.stmts.len or
            infos.symbol_to_stmt[alias.holder] != alias_binding_context.stmt_idx or
            infos.stmts[alias_binding_context.stmt_idx].node_idx != @backingInt(alias.statement) or
            alias_context.stmt_idx != alias_binding_context.stmt_idx or
            alias_context.scope_stmt_idx != alias_binding_context.scope_stmt_idx) return error.InvalidSelfNamespaceStatements;
    }
    const reference_snapshot = try a.dupe(sem_mod.Reference, references);
    const node_snapshot = try a.dupe(ast_mod.Node, ast.nodes.items);
    const extras_snapshot = try a.dupe(u32, ast.extra_data.items);
    const ids_snapshot = try a.dupe(?u32, candidate.symbol_ids);
    const source_snapshot = try a.dupe(u8, ast.source);
    const scopes_snapshot = try a.dupe(@import("../../../../semantic/scope.zig").Scope, candidate.scopes);
    const symbols_snapshot = try a.dupe(sem_mod.Symbol, candidate.symbols.items);
    const strings_snapshot = try a.dupe(u8, ast.string_table.items);
    const lexical_snapshot = try a.dupe(u32, ast.preserve_lexical_declaration_indices.items);
    var completed_aliases: []const CompletedAlias = &.{};
    if (alias_outputs.len != 0) completed_aliases = try a.dupe(CompletedAlias, alias_outputs);
    var projected_module = module.*;
    projected_module.ast = ast.*;
    projected_module.semantic = candidate;
    // The actual native getter is now present; no emitter-only transform may
    // be skipped merely because the original source required no prepass.
    if (graph.shouldRunTransformerPrePass(&projected_module, false)) return error.PendingSelfNamespaceTransform;
    try graph.self_namespace_holders.ensureUnusedCapacity(graph.allocator, 1);
    if (foreign != null) try graph.namespace_source_consumed_providers.ensureUnusedCapacity(graph.allocator, 1);
    if (graph.self_namespace_holders.contains(module.index.toU32())) return error.DuplicateSelfNamespaceHolder;
    const cache: @import("../../graph/module.zig").TransformCache = .{ .runtime_helpers = .{}, .symbol_ids = candidate.symbol_ids };
    const owner = candidate.captureOwnerToken(); // candidate only; source stays unchanged on failure
    var recorded_foreign_target: ?@import("../../symbol/binding_scanner.zig").CallsiteTarget = null;
    var provider_snapshot: ?ProviderSnapshot = null;
    if (foreign != null) {
        const namespace_count = foreign.?.aliases.len + 1;
        if (completed_bindings.len != namespace_count + 1 or candidate_module.import_records.len != namespace_count + 1 or
            completed_bindings[namespace_count].callsite_target == null) return error.InvalidNamespaceProviderCallsite;
        const target = completed_bindings[namespace_count].callsite_target.?;
        if (target.role != .namespace_export_value or target.symbol.module != foreign.?.target.module or
            target.symbol.inner != foreign.?.target.inner or target.owner != provider_candidate.?.owner_token or
            !std.mem.eql(u8, completed_bindings[namespace_count].imported_name, foreign.?.exported_name) or
            completed_bindings[namespace_count].import_record_index != namespace_count or
            candidate_module.import_records[namespace_count].resolved != foreign.?.provider.index or
            !candidate_module.import_records[namespace_count].callsite_lowered)
            return error.InvalidNamespaceProviderCallsite;
        try @import("runtime_callsite_targets.zig").validateTargetRole(graph, target);
        const local = @import("../../symbol/binding_scanner.zig").resolveImportLocalSymbol(completed_bindings[namespace_count], .{
            .module_index = module.index,
            .ast = ast,
            .symbol_ids = candidate.symbol_ids,
            .symbols = candidate.symbols.items,
        });
        if (!local.isValid() or local.semanticIndex().? != getter_outputs[0].exported or
            !completed_bindings[namespace_count].symbol.eql(target.symbol.toRef())) return error.InvalidNamespaceProviderCallsite;
        recorded_foreign_target = target;
        provider_snapshot = try ProviderSnapshot.capture(a, foreign.?.provider, &provider_candidate.?, foreign.?.exported_name);
    }
    const plan: Completed = .{
        .module = module,
        .owner = owner,
        .root = root,
        .root_scope = input.scope,
        .holder = input.holder,
        .binding = binding,
        .declarator = declarator,
        .statement = statement,
        .getters = getter_outputs,
        .aliases = completed_aliases,
        .nodes = ast.nodes.items,
        .ids = candidate.symbol_ids,
        .references = reference_snapshot,
        .expected_nodes = node_snapshot,
        .expected_extras = extras_snapshot,
        .expected_ids = ids_snapshot,
        .source_bytes = source_snapshot,
        .scopes = candidate.scopes,
        .expected_scopes = scopes_snapshot,
        .expected_symbols = symbols_snapshot,
        .strings = ast.string_table.items,
        .expected_strings = strings_snapshot,
        .expected_lexical = lexical_snapshot,
        .boundary = parser_count,
        .maps = candidate.scope_maps,
        .root_map = candidate.scope_maps[input.scope.toIndex()],
        .cache = cache,
        .foreign_target = recorded_foreign_target,
        .foreign_provider = provider_snapshot,
    };
    // A real postgraph producer completed the AST and its semantic graph. This
    // view prevents the emitter from cloning an unknown output domain again.
    try validatePayload(plan, ast, &candidate, completed_bindings);
    // Nothing below allocates or validates. Publish both sides together.
    if (foreign) |value| {
        value.provider.self_namespace_source_receipt = null;
        value.provider.semantic = provider_candidate.?;
        graph.namespace_source_consumed_providers.putAssumeCapacity(value.provider.index.toU32(), {});
    }
    module.self_namespace_source_receipt = null;
    module.ast = ast.*;
    module.semantic = candidate;
    module.import_bindings = completed_bindings;
    if (foreign != null) module.import_records = candidate_module.import_records;
    module.prebuilt_stmt_info = infos;
    module.namespace_access_index = null;
    module.transform_cache = cache;
    graph.self_namespace_holders.putAssumeCapacity(module.index.toU32(), plan);
}

/// A const role without its exact graph-local creator plan must not return to
/// the old raw-holder path. No identity or coordinate is repaired here.
pub fn validate(graph: *const Graph, module: *const Module) !void {
    const plan = graph.self_namespace_holders.get(module.index.toU32()) orelse return error.MissingSelfNamespaceHolder;
    const ast = if (module.ast) |*value| value else return error.InvalidSelfNamespaceHolder;
    const sem = if (module.semantic) |*value| value else return error.InvalidSelfNamespaceHolder;
    if (plan.module != module or module.wrap_kind != .none) return error.InvalidSelfNamespaceHolder;
    if (module.import_records.len == 0 or module.import_bindings.len == 0 or module.import_bindings[0].kind != .namespace or
        module.import_bindings[0].import_record_index != 0) return error.InvalidSelfNamespaceHolder;
    const record = module.import_records[0];
    if (record.kind != .static_import or record.ts_elided or record.is_lazy_resolved) return error.InvalidSelfNamespaceHolder;
    if (plan.foreign_target) |target| {
        const namespace_count = plan.aliases.len + 1;
        if (module.import_records.len != namespace_count + 1 or module.import_bindings.len != namespace_count + 1 or
            record.resolved != target.symbol.module or graph.getModule(record.resolved) == null)
            return error.InvalidSelfNamespaceHolder;
        for (0..namespace_count) |index| {
            const namespace_record = module.import_records[index];
            const namespace_binding = module.import_bindings[index];
            if (namespace_record.kind != .static_import or namespace_record.resolved != target.symbol.module or
                namespace_record.ts_elided or namespace_record.is_lazy_resolved or namespace_record.callsite_lowered or
                namespace_binding.kind != .namespace or namespace_binding.local_role != .materialized_const or
                namespace_binding.import_record_index != index) return error.InvalidSelfNamespaceHolder;
        }
        const callsite_record = module.import_records[namespace_count];
        const callsite_binding = module.import_bindings[namespace_count];
        if (callsite_record.kind != .static_import or callsite_record.resolved != target.symbol.module or
            callsite_record.ts_elided or callsite_record.is_lazy_resolved or !callsite_record.callsite_lowered or callsite_binding.callsite_target == null or
            !std.meta.eql(callsite_binding.callsite_target.?, target) or callsite_binding.import_record_index != namespace_count)
            return error.InvalidSelfNamespaceHolder;
        if (target.declaration.isNone() or @backingInt(target.declaration) >= ast.nodes.items.len or
            ast.getNode(target.declaration).tag != .import_declaration) return error.InvalidSelfNamespaceHolder;
        const provider = graph.getModule(target.symbol.module) orelse return error.InvalidSelfNamespaceHolder;
        const provider_sem = provider.semantic orelse return error.InvalidSelfNamespaceHolder;
        if (target.owner == .unassigned or target.owner != provider_sem.owner_token) return error.InvalidSelfNamespaceHolder;
        const provider_snapshot = plan.foreign_provider orelse return error.InvalidSelfNamespaceHolder;
        provider_snapshot.validate(graph, target) catch return error.InvalidSelfNamespaceHolder;
        const witness = @import("../../symbol/namespace_export_witness.zig").resolveName(provider, callsite_binding.imported_name) orelse return error.InvalidSelfNamespaceHolder;
        if (callsite_binding.kind != .named or !std.mem.eql(u8, callsite_binding.imported_name, witness.exported_name) or
            !callsite_binding.symbol.eql(target.symbol.toRef()))
            return error.InvalidSelfNamespaceHolder;
        const declaration = ast.getNode(target.declaration);
        if (!ast.hasExtra(declaration.data.extra, 5)) return error.InvalidSelfNamespaceHolder;
        const extras = ast.extra_data.items;
        const specifiers_start = extras[declaration.data.extra];
        if (extras[declaration.data.extra + 1] != 1 or extras[declaration.data.extra + 3] != 0 or
            extras[declaration.data.extra + 5] != 0 or specifiers_start >= extras.len) return error.InvalidSelfNamespaceHolder;
        const specifier_raw = extras[specifiers_start];
        if (specifier_raw >= ast.nodes.items.len) return error.InvalidSelfNamespaceHolder;
        const specifier = ast.nodes.items[specifier_raw];
        const local_anchor = callsite_binding.local_symbol_node orelse return error.InvalidSelfNamespaceHolder;
        if (specifier.tag != .import_specifier or specifier.data.binary.flags != 0 or
            specifier.data.binary.right != local_anchor or specifier.data.binary.left.isNone() or
            @backingInt(specifier.data.binary.left) >= ast.nodes.items.len) return error.InvalidSelfNamespaceHolder;
        const imported_node = ast.getNode(specifier.data.binary.left);
        const source_node: NodeIndex = @fromBackingInt(extras[declaration.data.extra + 2]);
        if (imported_node.tag != .identifier_reference or
            !std.mem.eql(u8, ast.getText(imported_node.span), witness.exported_name) or
            source_node != callsite_record.source_node or source_node.isNone() or
            @backingInt(source_node) >= ast.nodes.items.len or ast.getNode(source_node).tag != .string_literal)
            return error.InvalidSelfNamespaceHolder;
        @import("runtime_callsite_targets.zig").validateTargetRole(graph, target) catch return error.InvalidSelfNamespaceHolder;
    } else {
        if (plan.aliases.len != 0 or module.import_records.len != 1 or module.import_bindings.len != 1 or record.resolved != module.index or
            graph.getModule(record.resolved) != module or module.export_bindings.len != plan.getters.len) return error.InvalidSelfNamespaceHolder;
        for (plan.getters) |output| {
            var matches: usize = 0;
            for (module.export_bindings) |exported| if (exported.local_symbol_node == output.source_export.binding) {
                if (!std.mem.eql(u8, exported.exported_name, output.source_export.name) or
                    !std.mem.eql(u8, exported.local_name, output.source_export.name)) return error.InvalidSelfNamespaceHolder;
                matches += 1;
            };
            if (matches != 1) return error.InvalidSelfNamespaceHolder;
        }
    }
    const cache = module.transform_cache orelse return error.InvalidSelfNamespaceHolder;
    if (!std.meta.eql(cache, plan.cache)) return error.InvalidSelfNamespaceHolder;
    try validatePayload(plan, ast, sem, module.import_bindings);
}

fn topStatementPosition(ast: *const Ast, root: NodeIndex, statement: NodeIndex) !u32 {
    if (root.isNone() or @backingInt(root) >= ast.nodes.items.len or ast.getNode(root).tag != .program) return error.InvalidSelfNamespaceHolder;
    const list = ast.getNode(root).data.list;
    if (list.start > ast.extra_data.items.len or list.len > ast.extra_data.items.len - list.start) return error.InvalidSelfNamespaceHolder;
    var found: ?u32 = null;
    for (ast.extra_data.items[list.start..][0..list.len], 0..) |raw, i| if (raw == @backingInt(statement)) {
        if (found != null) return error.InvalidSelfNamespaceHolder;
        found = @intCast(i);
    };
    return found orelse error.InvalidSelfNamespaceHolder;
}

fn validateGetter(plan: Completed, output: CompletedGetter, ast: *const Ast, sem: *const Semantic, top_statement: u32) !void {
    if (output.exported >= sem.symbols.items.len or @backingInt(output.read) >= sem.symbol_ids.len or
        sem.symbol_ids[@backingInt(output.read)] != output.exported or output.scope.toIndex() >= sem.scopes.len or
        sem.scopes[output.scope.toIndex()].parent != plan.root_scope or sem.scopes[output.scope.toIndex()].kind != .function or
        !sem.scopes[output.scope.toIndex()].is_strict or sem.scope_owner_map.get(@backingInt(output.getter)) != @backingInt(output.scope) or
        sem.symbols.items[output.exported].kind != @as(sem_mod.SymbolKind, if (plan.foreign_target == null) .variable_const else .import_binding) or
        sem.symbols.items[output.exported].scope_id != plan.root_scope or
        @backingInt(output.key) >= ast.nodes.items.len or @backingInt(output.params) >= ast.nodes.items.len or
        @backingInt(output.body) >= ast.nodes.items.len or @backingInt(output.getter) >= ast.nodes.items.len or
        @backingInt(output.read) >= ast.nodes.items.len) return error.InvalidSelfNamespaceHolder;
    const map = sem.scope_maps[output.scope.toIndex()];
    if (map.metadata != output.map.metadata or map.count() != 0) return error.InvalidSelfNamespaceHolder;
    const key = ast.getNode(output.key);
    const getter = ast.getNode(output.getter);
    const params = ast.getNode(output.params);
    const body = ast.getNode(output.body);
    const read = ast.getNode(output.read);
    if (key.tag != .identifier_reference or !std.mem.eql(u8, ast.getText(key.data.string_ref), output.source_export.name) or
        getter.tag != .method_definition or !ast.hasExtra(getter.data.extra, 5) or
        params.tag != .formal_parameters or params.data.list.len != 0 or body.tag != .block_statement or body.data.list.len != 1 or
        body.data.list.start >= ast.extra_data.items.len or read.tag != .identifier_reference) return error.InvalidSelfNamespaceHolder;
    const extras = ast.extra_data.items;
    const extra = getter.data.extra;
    if (extras[extra] != @backingInt(output.key) or extras[extra + 1] != @backingInt(output.params) or
        extras[extra + 2] != @backingInt(output.body) or extras[extra + 3] != 2 or extras[extra + 4] != 0 or extras[extra + 5] != 0)
        return error.InvalidSelfNamespaceHolder;
    const returned_raw = extras[body.data.list.start];
    if (returned_raw >= ast.nodes.items.len or ast.nodes.items[returned_raw].tag != .return_statement or
        ast.nodes.items[returned_raw].data.unary.operand != output.read) return error.InvalidSelfNamespaceHolder;
    if (plan.foreign_target) |target| {
        const provider = plan.foreign_provider orelse return error.InvalidSelfNamespaceHolder;
        if (plan.getters.len != 1 or output.source_export.exported != @backingInt(target.symbol.inner) or
            output.source_export.binding != provider.export_anchor or !std.mem.eql(u8, output.source_export.name, provider.exported_name) or
            output.source_export.declaration_row != null or !output.source_export.statement.isNone()) return error.InvalidSelfNamespaceHolder;
    } else {
        const known = output.source_export;
        if (output.exported != known.exported or @backingInt(known.binding) >= plan.boundary or
            @backingInt(known.binding) >= sem.symbol_ids.len or sem.symbol_ids[@backingInt(known.binding)] != known.exported or
            ast.getNode(known.binding).tag != .binding_identifier or
            !std.mem.eql(u8, ast.getText(ast.getNode(known.binding).data.string_ref), known.name)) return error.InvalidSelfNamespaceHolder;
        const row = known.declaration_row orelse return error.InvalidSelfNamespaceHolder;
        if (row >= sem.references.len) return error.InvalidSelfNamespaceHolder;
        const source_row = sem.references[row];
        const source_statement = try topStatementPosition(ast, plan.root, known.statement);
        if (@backingInt(source_row.symbol_id) != known.exported or source_row.declaration_node_index != known.binding or
            !source_row.node_index.isNone() or !std.meta.eql(source_row.flags, sem_mod.ReferenceFlags{ .declare = true }) or
            source_row.scope_id != plan.root_scope or source_row.stmt_idx != source_statement or source_row.scope_stmt_idx != source_statement)
            return error.InvalidSelfNamespaceHolder;
    }
    var rows: usize = 0;
    for (sem.references) |reference| if (reference.node_index == output.read) {
        if (@backingInt(reference.symbol_id) != output.exported or reference.scope_id != output.scope or
            !std.meta.eql(reference.flags, sem_mod.ReferenceFlags{ .read = true }) or
            reference.stmt_idx != top_statement or reference.scope_stmt_idx != 0) return error.InvalidSelfNamespaceHolder;
        rows += 1;
    };
    if (rows != 1) return error.InvalidSelfNamespaceHolder;
}

fn validatePayload(plan: Completed, ast: *const Ast, sem: *const Semantic, bindings: []const @import("../../symbol/binding_scanner.zig").ImportBinding) !void {
    if ((plan.getters.len != 1 and plan.getters.len != 2) or (plan.foreign_target != null and plan.getters.len != 1) or
        (plan.foreign_target == null and plan.aliases.len != 0) or
        sem.owner_token != plan.owner or ast.transformed_root != plan.root or
        ast.nodes.items.ptr != plan.nodes.ptr or ast.nodes.items.len != plan.nodes.len or
        sem.symbol_ids.ptr != plan.ids.ptr or sem.symbol_ids.len != plan.ids.len or
        sem.scopes.ptr != plan.scopes.ptr or sem.scopes.len != plan.expected_scopes.len or
        sem.scope_maps.ptr != plan.maps.ptr or sem.scope_maps.len != plan.maps.len or
        sem.symbols.items.len != plan.expected_symbols.len or sem.references.len != plan.references.len or !ast.has_object_getter or ast.transform_boundary != plan.boundary or
        ast.string_table.items.ptr != plan.strings.ptr or ast.string_table.items.len != plan.strings.len or
        plan.holder >= sem.symbols.items.len or
        @backingInt(plan.binding) >= sem.symbol_ids.len or sem.symbol_ids[@backingInt(plan.binding)] != plan.holder or
        sem.symbols.items[plan.holder].kind != .variable_const or sem.symbols.items[plan.holder].scope_id != plan.root_scope or
        plan.root_scope.toIndex() >= sem.scopes.len or
        sem.scope_owner_map.count() != 1 + plan.getters.len or
        sem.scope_owner_map.get(@backingInt(plan.root)) != @backingInt(plan.root_scope)) return error.InvalidSelfNamespaceHolder;
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(ast.nodes.items), std.mem.sliceAsBytes(plan.expected_nodes)) or
        !std.mem.eql(u32, ast.extra_data.items, plan.expected_extras) or
        !std.mem.eql(u8, ast.source, plan.source_bytes) or
        !std.mem.eql(u8, ast.string_table.items, plan.expected_strings) or
        !std.mem.eql(u32, ast.preserve_lexical_declaration_indices.items, plan.expected_lexical)) return error.InvalidSelfNamespaceHolder;
    const root_map = sem.scope_maps[plan.root_scope.toIndex()];
    if (root_map.metadata != plan.root_map.metadata or root_map.count() != 1 + plan.getters.len + plan.aliases.len or
        root_map.get(ast.getText(sem.symbols.items[plan.holder].name)) != @as(?usize, plan.holder)) return error.InvalidSelfNamespaceHolder;
    const top_statement = try topStatementPosition(ast, plan.root, plan.statement);
    if (@backingInt(plan.declarator) >= ast.nodes.items.len) return error.InvalidSelfNamespaceHolder;
    const declarator = ast.getNode(plan.declarator);
    if (declarator.tag != .variable_declarator or !ast.hasExtra(declarator.data.extra, 2)) return error.InvalidSelfNamespaceHolder;
    const object_raw = ast.extra_data.items[declarator.data.extra + 2];
    if (object_raw >= ast.nodes.items.len or ast.nodes.items[object_raw].tag != .object_expression) return error.InvalidSelfNamespaceHolder;
    const properties = ast.nodes.items[object_raw].data.list;
    if (properties.len != plan.getters.len or properties.start > ast.extra_data.items.len or properties.len > ast.extra_data.items.len - properties.start)
        return error.InvalidSelfNamespaceHolder;
    var previous_source_statement: ?u32 = null;
    for (plan.getters, 0..) |output, i| {
        if (ast.extra_data.items[properties.start + i] != @backingInt(output.getter) or
            output.exported >= sem.symbols.items.len or root_map.get(ast.getText(sem.symbols.items[output.exported].name)) != @as(?usize, output.exported)) return error.InvalidSelfNamespaceHolder;
        for (plan.getters[0..i]) |previous| if (previous.exported == output.exported or previous.getter == output.getter or
            previous.scope == output.scope or previous.read == output.read or previous.key == output.key or
            std.mem.eql(u8, previous.source_export.name, output.source_export.name)) return error.InvalidSelfNamespaceHolder;
        try validateGetter(plan, output, ast, sem, top_statement);
        if (plan.foreign_target == null) {
            const source_statement = try topStatementPosition(ast, plan.root, output.source_export.statement);
            if (previous_source_statement) |previous| if (source_statement <= previous) return error.InvalidSelfNamespaceHolder;
            previous_source_statement = source_statement;
        }
    }
    for (plan.aliases) |alias| {
        if (alias.holder >= sem.symbols.items.len or alias.holder == plan.holder or
            @backingInt(alias.binding) >= sem.symbol_ids.len or @backingInt(alias.initializer) >= sem.symbol_ids.len or
            @backingInt(alias.declarator) >= ast.nodes.items.len or @backingInt(alias.statement) >= ast.nodes.items.len or
            sem.symbol_ids[@backingInt(alias.binding)] != alias.holder or
            sem.symbol_ids[@backingInt(alias.initializer)] != plan.holder or
            sem.symbols.items[alias.holder].kind != .variable_const or sem.symbols.items[alias.holder].scope_id != plan.root_scope or
            root_map.get(ast.getText(sem.symbols.items[alias.holder].name)) != @as(?usize, alias.holder))
            return error.InvalidSelfNamespaceHolder;
        const binding_node = ast.getNode(alias.binding);
        const initializer_node = ast.getNode(alias.initializer);
        const declarator_node = ast.getNode(alias.declarator);
        const statement_node = ast.getNode(alias.statement);
        if (binding_node.tag != .binding_identifier or initializer_node.tag != .identifier_reference or
            declarator_node.tag != .variable_declarator or !ast.hasExtra(declarator_node.data.extra, 2) or
            statement_node.tag != .variable_declaration or !ast.hasExtra(statement_node.data.extra, 2) or
            !std.meta.eql(binding_node.data.string_ref, sem.symbols.items[alias.holder].name) or
            !std.meta.eql(initializer_node.data.string_ref, sem.symbols.items[plan.holder].name)) return error.InvalidSelfNamespaceHolder;
        const declarator_extra = declarator_node.data.extra;
        const statement_extra = statement_node.data.extra;
        const extras = ast.extra_data.items;
        if (extras[declarator_extra] != @backingInt(alias.binding) or
            extras[declarator_extra + 1] != @backingInt(NodeIndex.none) or
            extras[declarator_extra + 2] != @backingInt(alias.initializer) or
            extras[statement_extra] != @backingInt(ast_mod.VariableDeclarationKind.@"const") or
            extras[statement_extra + 2] != 1 or extras[statement_extra + 1] >= extras.len or
            extras[extras[statement_extra + 1]] != @backingInt(alias.declarator)) return error.InvalidSelfNamespaceHolder;
        var declaration_refs: usize = 0;
        var initializer_refs: usize = 0;
        for (sem.references) |reference| {
            if (reference.flags.declare and @backingInt(reference.symbol_id) == alias.holder and
                reference.declaration_node_index == alias.binding and reference.node_index.isNone() and
                reference.scope_id == plan.root_scope) declaration_refs += 1;
            if (!reference.flags.declare and reference.node_index == alias.initializer) {
                if (@backingInt(reference.symbol_id) != plan.holder or reference.scope_id != plan.root_scope or
                    !std.meta.eql(reference.flags, sem_mod.ReferenceFlags{ .read = true })) return error.InvalidSelfNamespaceHolder;
                initializer_refs += 1;
            }
        }
        if (declaration_refs != 1 or initializer_refs != 1) return error.InvalidSelfNamespaceHolder;
    }
    for (sem.scopes, plan.expected_scopes) |current, expected| if (!std.meta.eql(current, expected)) return error.InvalidSelfNamespaceHolder;
    for (sem.symbols.items, plan.expected_symbols) |current, expected| {
        // Liveness/ref counts can be updated legitimately by the linker.
        if (!std.meta.eql(current.name, expected.name) or current.kind != expected.kind or current.scope_id != expected.scope_id or
            current.origin_scope != expected.origin_scope or !std.meta.eql(current.decl_flags, expected.decl_flags) or
            current.synthetic_kind != expected.synthetic_kind or current.synthetic_owner_id != expected.synthetic_owner_id or
            !std.mem.eql(u8, current.synthetic_name, expected.synthetic_name)) return error.InvalidSelfNamespaceHolder;
    }
    for (sem.symbol_ids, plan.expected_ids) |current, expected| if (current != expected) return error.InvalidSelfNamespaceHolder;
    for (sem.references, plan.references) |current, expected| if (!std.meta.eql(current, expected)) return error.InvalidSelfNamespaceHolder;
    if (bindings.len == 0 or bindings[0].local_role != .materialized_const or
        bindings[0].local_symbol_node != plan.binding or bindings[0].local_declaration_node != plan.statement)
        return error.InvalidSelfNamespaceHolder;
    const local_context: @import("../../symbol/binding_scanner.zig").ImportLocalSymbolContext = .{
        .module_index = plan.module.index,
        .ast = ast,
        .symbol_ids = sem.symbol_ids,
        .symbols = sem.symbols.items,
    };
    if (!@import("../../symbol/binding_scanner.zig").resolveImportLocalSymbol(bindings[0], local_context).eql(
        @import("../../symbol/symbol.zig").SymbolRef.makeSemantic(plan.module.index, plan.holder),
    )) return error.InvalidSelfNamespaceHolder;
    if (plan.foreign_target) |target| {
        const namespace_count = plan.aliases.len + 1;
        if (bindings.len != namespace_count + 1) return error.InvalidSelfNamespaceHolder;
        for (plan.aliases, 1..) |alias, index| {
            if (bindings[index].kind != .namespace or bindings[index].local_role != .materialized_const or
                bindings[index].import_record_index != index or bindings[index].local_symbol_node != alias.binding or
                bindings[index].local_declaration_node != alias.statement) return error.InvalidSelfNamespaceHolder;
            if (!@import("../../symbol/binding_scanner.zig").resolveImportLocalSymbol(bindings[index], local_context).eql(
                @import("../../symbol/symbol.zig").SymbolRef.makeSemantic(plan.module.index, alias.holder),
            )) return error.InvalidSelfNamespaceHolder;
        }
        const callsite = bindings[namespace_count];
        const callsite_local = @import("../../symbol/binding_scanner.zig").resolveImportLocalSymbol(callsite, local_context);
        if (callsite.callsite_target == null or !std.meta.eql(callsite.callsite_target.?, target) or
            callsite.kind != .named or callsite.import_record_index != namespace_count or
            !callsite_local.isValid() or
            (callsite.local_symbol.isValid() and !callsite.local_symbol.eql(callsite_local)) or
            callsite_local.moduleIndex() != plan.module.index or
            callsite_local.semanticIndex() != @as(?u32, plan.getters[0].exported)) return error.InvalidSelfNamespaceHolder;
    } else if (bindings.len != 1) return error.InvalidSelfNamespaceHolder;
}
