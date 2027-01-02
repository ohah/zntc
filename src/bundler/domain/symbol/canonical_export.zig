//! Output-name authority captured from the actual export-map producer.
//! Public keys select records; they never recover a lexical SymbolId.
const std = @import("std");
const Module = @import("../graph/module.zig").Module;
const Binding = @import("binding_scanner.zig").ExportBinding;
const Linker = @import("../linking/linker.zig").Linker;
const symbols = @import("symbol.zig");
const source = @import("../chunk/cross_chunk_export.zig");
const ast_mod = @import("../../../parser/ast.zig");
const parser_module = @import("../../../parser/module.zig");
const SemanticOwnerToken = @import("../graph/module.zig").SemanticOwnerToken;
pub const Error = source.Error;

pub const Receipt = struct {
    owner: *const Module,
    binding: *const Binding,
    before: Binding,
    owner_token: SemanticOwnerToken,
    role: union(enum) {
        local: source.Provider,
        alias: struct { table: *const symbols.AliasTable, backing: []const symbols.Alias, id: symbols.AliasId, name: []const u8, external: bool },
        namespace: void,
        cjs_member: symbols.SymbolID,
        graphless: void,
    },

    pub fn capture(l: *const Linker, owner: *const Module, binding: *const Binding) Error!Receipt {
        return captureChecked(l, owner, binding, null);
    }

    pub fn required(owner: *const Module, binding: *const Binding) bool {
        return !std.mem.eql(u8, binding.exported_name, "*") and
            !owner.ts_type_export_names.contains(binding.exported_name);
    }

    /// The linker visits every binding of one immutable module here. Count
    /// owners once for large barrels, including stars and type-only entries
    /// that don't themselves receive a receipt. Never reuse counts across
    /// modules or graph publications. `keys` and `values` have one row for each
    /// required binding.
    pub fn captureModule(l: *const Linker, owner: *const Module, keys: []usize, values: []Receipt) Error!void {
        var local: [256]u8 = undefined;
        const size = if (owner.alias_table) |*table| table.aliases.items.len else 0;
        const counts = if (size > local.len) try l.allocator.alloc(u8, size) else local[0..size];
        defer if (size > local.len) l.allocator.free(counts);
        if (size != 0) countAliasOwners(owner.index, owner.export_bindings, counts);
        var row: usize = 0;
        for (owner.export_bindings) |*binding| {
            if (!required(owner, binding)) continue;
            keys[row] = @intFromPtr(binding);
            values[row] = try captureChecked(l, owner, binding, counts);
            row += 1;
        }
        std.debug.assert(row == keys.len);
    }

    fn countAliasOwners(index: symbols.ModuleIndex, bindings: []const Binding, counts: []u8) void {
        @memset(counts, 0);
        for (bindings) |binding| {
            const alias = switch (binding.symbol) {
                .alias => |value| value,
                .semantic => continue,
            };
            const raw = @backingInt(alias.symbol);
            if (alias.module == index and raw < counts.len) counts[raw] +|= 1;
        }
    }

    fn captureChecked(l: *const Linker, owner: *const Module, binding: *const Binding, counts: ?[]const u8) Error!Receipt {
        if (l.getModule(owner.index.toU32()) != owner or !source.registered(owner, binding)) return error.InvalidCrossChunkExport;
        const token = if (owner.semantic) |sem| sem.owner_token else .unassigned;
        const role: @FieldType(Receipt, "role") = role: {
            if (owner.ast == null and owner.semantic == null) break :role .graphless;
            if (token == .unassigned) return error.InvalidCrossChunkExport;
            if (owner.wrap_kind == .cjs) {
                const sid = owner.require_symbol orelse return error.InvalidCrossChunkExport;
                if (owner.getRequireName(null) == null) return error.InvalidCrossChunkExport;
                break :role .{ .cjs_member = symbols.SymbolID.make(owner.index, @backingInt(sid)) };
            }
            if (binding.kind == .local or binding.hasSyntheticDefault(owner.semanticSymbols()))
                break :role .{ .local = try source.Provider.captureLocal(l, owner, binding) };
            if (binding.kind == .re_export_namespace) {
                try validateNamespace(l.allocator, owner, binding.*);
                break :role .namespace;
            }
            if (binding.kind != .re_export) return error.InvalidCrossChunkExport;
            try validateAlias(l.allocator, owner, binding.*);
            const id = switch (binding.symbol) {
                .alias => |known| if (known.module == owner.index and !known.symbol.isNone()) known.symbol else return error.InvalidCrossChunkExport,
                else => return error.InvalidCrossChunkExport,
            };
            const table = if (owner.alias_table) |*value| value else return error.InvalidCrossChunkExport;
            if (@backingInt(id) >= table.aliases.items.len or !std.mem.eql(u8, table.getName(id), binding.exported_name)) return error.InvalidCrossChunkExport;
            if (counts) |known| {
                if (known[@backingInt(id)] != 1) return error.InvalidCrossChunkExport;
            } else {
                var owners: usize = 0;
                for (owner.export_bindings) |candidate| if (candidate.symbol.eql(binding.symbol)) {
                    owners += 1;
                };
                if (owners != 1) return error.InvalidCrossChunkExport;
            }
            const record = owner.import_records[binding.import_record_index.?];
            break :role .{ .alias = .{ .table = table, .backing = table.aliases.items, .id = id, .name = table.getName(id), .external = record.is_external } };
        };
        return .{ .owner = owner, .binding = binding, .before = binding.*, .owner_token = token, .role = role };
    }

    /// Transfer an already authenticated source receipt through a graph COW
    /// publication. The candidate is a target, never a source of identity.
    pub fn preparePublication(self: Receipt, l: *const Linker, candidate: *const Module, binding: *const Binding, allocator: std.mem.Allocator) Error!Receipt {
        _ = try self.localName(l);
        if (candidate.index != self.owner.index or candidate.semantic == null or self.owner.semantic == null or
            candidate.semantic.?.owner_token != self.owner_token or candidate.codegen_output_owner != self.owner.codegen_output_owner or
            !source.registered(candidate, binding) or !samePublicationBinding(self.owner, candidate, self.before, binding.*)) return error.InvalidCrossChunkExport;
        var result = self;
        result.binding = binding;
        result.before = binding.*;
        if (result.before.public_key_origin) |*origin| origin.ast = &self.owner.ast.?;
        switch (self.role) {
            .local => |known| result.role = .{ .local = try known.prepareModulePublication(l, candidate, binding, result.before, allocator) },
            .alias => |known| {
                const table = if (candidate.alias_table) |*value| value else return error.InvalidCrossChunkExport;
                if (binding.symbol != .alias or binding.symbol.alias.symbol != known.id or
                    @backingInt(known.id) >= table.aliases.items.len or !std.mem.eql(u8, table.getName(known.id), known.name)) return error.InvalidCrossChunkExport;
                try validateAlias(allocator, candidate, binding.*);
                result.role = .{ .alias = .{ .table = &self.owner.alias_table.?, .backing = table.aliases.items, .id = known.id, .name = table.getName(known.id), .external = known.external } };
            },
            .namespace => try validateNamespace(allocator, candidate, binding.*),
            .cjs_member => |known| {
                const sid = candidate.require_symbol orelse return error.InvalidCrossChunkExport;
                if (known.module != candidate.index or @backingInt(known.inner) != @backingInt(sid) or
                    @backingInt(sid) >= candidate.semantic.?.symbols.items.len or candidate.semantic.?.symbols.items[@backingInt(sid)].synthetic_kind != .cjs_require or
                    candidate.getRequireName(null) == null) return error.InvalidCrossChunkExport;
            },
            .graphless => return error.InvalidCrossChunkExport,
        }
        return result;
    }

    pub fn localName(self: Receipt, l: *const Linker) Error!?[]const u8 {
        if (l.getModule(self.owner.index.toU32()) != self.owner or !source.registered(self.owner, self.binding) or
            !std.meta.eql(self.before, self.binding.*)) return error.InvalidCrossChunkExport;
        if (self.owner.semantic) |sem| {
            if (sem.owner_token != self.owner_token or self.owner_token == .unassigned) return error.InvalidCrossChunkExport;
        } else if (self.owner_token != .unassigned) return error.InvalidCrossChunkExport;
        return switch (self.role) {
            .local => |known| try known.bindingName(l),
            .alias => |known| alias: {
                const table = if (self.owner.alias_table) |*value| value else return error.InvalidCrossChunkExport;
                if (table != known.table or table.aliases.items.ptr != known.backing.ptr or table.aliases.items.len != known.backing.len or
                    @backingInt(known.id) >= table.aliases.items.len or !std.mem.eql(u8, table.getName(known.id), known.name)) return error.InvalidCrossChunkExport;
                // canonical_name/ref_count are the alias model's live fields.
                if (table.hasCanonicalName(known.id)) break :alias table.getCanonicalName(known.id);
                // An external forwarding key has no source lexical SID.
                break :alias if (known.external) self.before.local_name else null;
            },
            .namespace => self.before.local_name,
            .cjs_member => |known| cjs: {
                const sid = self.owner.require_symbol orelse return error.InvalidCrossChunkExport;
                if (known.module != self.owner.index or @backingInt(known.inner) != @backingInt(sid) or self.owner.getRequireName(null) == null) return error.InvalidCrossChunkExport;
                break :cjs if (std.mem.eql(u8, self.before.exported_name, "default")) "_default" else self.before.exported_name;
            },
            .graphless => if (self.owner.ast == null and self.owner.semantic == null) self.before.local_name else return error.InvalidCrossChunkExport,
        };
    }
};

fn node(tree: *const ast_mod.Ast, index: ast_mod.NodeIndex) ?ast_mod.Node {
    if (index.isNone() or @backingInt(index) >= tree.nodes.items.len) return null;
    return tree.getNode(index);
}

fn validateNamespace(a: std.mem.Allocator, owner: *const Module, binding: Binding) Error!void {
    const tree = if (owner.ast) |*value| value else return error.InvalidCrossChunkExport;
    const statement = node(tree, binding.source_export_node orelse return error.InvalidCrossChunkExport) orelse return error.InvalidCrossChunkExport;
    if (statement.tag != .export_all_declaration or !tree.hasExtra(statement.data.extra, 4)) return error.InvalidCrossChunkExport;
    const extra = parser_module.readExportAllExtras(tree, statement.data.extra);
    const record = binding.import_record_index orelse return error.InvalidCrossChunkExport;
    if (record >= owner.import_records.len or owner.import_records[record].source_node != extra.source or
        !try source.keyMatches(a, tree, extra.exported_name, binding.exported_name)) return error.InvalidCrossChunkExport;
}

fn validateAlias(a: std.mem.Allocator, owner: *const Module, binding: Binding) Error!void {
    const tree = if (owner.ast) |*value| value else return error.InvalidCrossChunkExport;
    const statement = node(tree, binding.source_export_node orelse return error.InvalidCrossChunkExport) orelse return error.InvalidCrossChunkExport;
    if (statement.tag != .export_named_declaration or !tree.hasExtra(statement.data.extra, 4)) return error.InvalidCrossChunkExport;
    const specifier_index = binding.source_specifier_node orelse return error.InvalidCrossChunkExport;
    const specifier = node(tree, specifier_index) orelse return error.InvalidCrossChunkExport;
    const extra = statement.data.extra;
    const start = tree.extra_data.items[extra + 1];
    const len = tree.extra_data.items[extra + 2];
    if (!tree.readExtraNode(extra, 0).isNone() or start > tree.extra_data.items.len or len > tree.extra_data.items.len - start or
        specifier.tag != .export_specifier or specifier.data.binary.flags & parser_module.SPEC_FLAG_TYPE_ONLY != 0) return error.InvalidCrossChunkExport;
    var matches: usize = 0;
    for (tree.extra_data.items[start..][0..len]) |raw| if (raw == @backingInt(specifier_index)) {
        matches += 1;
    };
    const key = if (specifier.data.binary.right.isNone()) specifier.data.binary.left else specifier.data.binary.right;
    if (matches != 1 or !try source.keyMatches(a, tree, key, binding.exported_name)) return error.InvalidCrossChunkExport;
    const record = binding.import_record_index orelse return error.InvalidCrossChunkExport;
    if (record >= owner.import_records.len) return error.InvalidCrossChunkExport;
    const from = tree.readExtraNode(extra, 3);
    if (!from.isNone()) {
        if (owner.import_records[record].source_node != from) return error.InvalidCrossChunkExport;
        return;
    }
    // Import-then-export aliases consume the real source reference SID and
    // original import carrier; the public exported spelling is not a selector.
    const semantic = owner.semantic orelse return error.InvalidCrossChunkExport;
    const raw = @backingInt(specifier.data.binary.left);
    if (raw >= semantic.symbol_ids.len) return error.InvalidCrossChunkExport;
    const sid = semantic.symbol_ids[raw] orelse return error.InvalidCrossChunkExport;
    var imports: usize = 0;
    for (owner.import_bindings) |binding_import| {
        if (binding_import.import_record_index != record) continue;
        const actual = @import("binding_scanner.zig").resolveImportLocalSymbol(binding_import, .{ .module_index = owner.index, .ast = tree, .symbol_ids = semantic.symbol_ids, .symbols = semantic.symbols.items });
        if (actual.semanticIndex() != @as(?u32, sid)) continue;
        _ = owner.checkedImportBindingSourceSymbol(binding_import) catch return error.InvalidCrossChunkExport;
        imports += 1;
    }
    if (imports != 1) return error.InvalidCrossChunkExport;
}

/// Match the actual exported source reference to the scanner-owned import
/// binding. Neither the local spelling nor the public export key selects a SID.
pub fn sameImportedSourceLocal(owner: *const Module, exported: Binding, imported: @import("binding_scanner.zig").ImportBinding) bool {
    const tree = if (owner.ast) |*value| value else return false;
    const semantic = owner.semantic orelse return false;
    const anchor = exported.local_symbol_node orelse return false;
    if (anchor.isNone() or @backingInt(anchor) >= semantic.symbol_ids.len) return false;
    const sid = semantic.symbol_ids[@backingInt(anchor)] orelse return false;
    const actual = @import("binding_scanner.zig").resolveImportLocalSymbol(imported, .{ .module_index = owner.index, .ast = tree, .symbol_ids = semantic.symbol_ids, .symbols = semantic.symbols.items });
    if (actual.semanticIndex() != @as(?u32, sid)) return false;
    _ = owner.checkedImportBindingSourceSymbol(imported) catch return false;
    return true;
}

fn sameOptionalText(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |value| return if (b) |other| std.mem.eql(u8, value, other) else false;
    return b == null;
}

fn samePublicationBinding(owner: *const Module, candidate: *const Module, before: Binding, after: Binding) bool {
    if (!std.mem.eql(u8, before.exported_name, after.exported_name) or !std.mem.eql(u8, before.local_name, after.local_name) or
        !sameOptionalText(before.public_key_literal, after.public_key_literal) or !sameOptionalText(before.public_key_binding_value, after.public_key_binding_value)) return false;
    var expected = before;
    expected.exported_name = after.exported_name;
    expected.local_name = after.local_name;
    expected.public_key_literal = after.public_key_literal;
    expected.public_key_binding_value = after.public_key_binding_value;
    if (before.public_key_origin) |origin| {
        const current = after.public_key_origin orelse return false;
        if (owner.ast == null or candidate.ast == null or origin.ast != &owner.ast.? or
            (current.ast != &owner.ast.? and current.ast != &candidate.ast.?) or origin.specifier != current.specifier or origin.literal != current.literal) return false;
        expected.public_key_origin = current;
    } else if (after.public_key_origin != null) return false;
    return std.meta.eql(expected, after);
}

test "alias owner counts match exact SymbolRef equality including skipped exports" {
    const index: symbols.ModuleIndex = @fromBackingInt(7);
    const other: symbols.ModuleIndex = @fromBackingInt(8);
    const binding: Binding = .{
        .exported_name = "x",
        .local_name = "x",
        .local_span = .{ .start = 0, .end = 1 },
        .kind = .re_export,
        .symbol = .{ .alias = .{ .module = index, .symbol = @fromBackingInt(1) } },
    };
    var bindings: [265]Binding = @splat(binding);
    bindings[0].symbol.alias.symbol = @fromBackingInt(0);
    bindings[1].symbol = .makeSemantic(index, 0);
    bindings[2].symbol = .{ .alias = .{ .module = other, .symbol = @fromBackingInt(0) } };
    bindings[3].symbol = .invalid;
    bindings[4].symbol.alias.symbol = @fromBackingInt(4);
    bindings[5].symbol.alias.symbol = @fromBackingInt(2);
    bindings[6].symbol.alias.symbol = @fromBackingInt(2);
    bindings[6].exported_name = "*";
    var counts: [4]u8 = undefined;
    Receipt.countAliasOwners(index, &bindings, &counts);
    for (counts, 0..) |count, i| {
        const expected: symbols.SymbolRef = .{ .alias = .{ .module = index, .symbol = @fromBackingInt(@intCast(i)) } };
        var owners: usize = 0;
        for (bindings) |b| if (b.symbol.eql(expected)) {
            owners += 1;
        };
        try std.testing.expectEqual(owners == 1, count == 1);
    }
    try std.testing.expectEqualSlices(u8, &.{ 1, 255, 2, 0 }, &counts);
}
