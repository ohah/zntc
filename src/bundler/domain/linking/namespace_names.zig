//! The variables that stand in the output where the source reads a member of a namespace:
//! `core.parse(x)` becomes `parse(x)`. A name inside of a function must not hide one of them.

const std = @import("std");
const ModuleIndex = @import("../types.zig").ModuleIndex;
const SymbolRef = @import("../symbol/symbol.zig").SymbolRef;
const Module = @import("../graph/module.zig").Module;
const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;
const ExportBinding = @import("../symbol/binding_scanner.zig").ExportBinding;
const Linker = @import("linker.zig").Linker;

/// What a name of `import { name } from file` stands for. No chunk and no importer changes that, only
/// the names of the variables, which are not here.
const Meaning = struct {
    variable: ?Collector.Variable = null,
    /// The CommonJS file that has the export.
    commonjs: ModuleIndex = .none,
    /// The file whose exports are the object that the name stands for.
    object: ModuleIndex = .none,
    /// Not a name, but `export * from` this file.
    star: ModuleIndex = .none,
};

/// The meanings of all exports of a file, for the files that are imported as a namespace. Large
/// packages are, by many files.
pub const Members = struct {
    lists: std.AutoHashMapUnmanaged(ModuleIndex, []const Meaning) = .empty,

    pub fn deinit(self: *Members, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.lists.deinit(allocator);
    }

    /// Call this when exports or what they stand for can have changed.
    pub fn clear(self: *Members, allocator: std.mem.Allocator) void {
        var lists = self.lists.valueIterator();
        while (lists.next()) |list| allocator.free(list.*);
        self.lists.clearRetainingCapacity();
    }

    fn of(self: *Members, linker: *const Linker, file: *const Module) std.mem.Allocator.Error![]const Meaning {
        if (self.lists.get(file.index)) |known| {
            // Whoever changes an export has to call `clear`.
            if (std.debug.runtime_safety) for (known, file.export_bindings) |meaning, binding|
                std.debug.assert(std.meta.eql(meaning, meaningOfExport(linker, file, binding)));
            return known;
        }
        const list = try linker.allocator.alloc(Meaning, file.export_bindings.len);
        errdefer linker.allocator.free(list);
        for (list, file.export_bindings) |*meaning, binding| meaning.* = meaningOfExport(linker, file, binding);
        try self.lists.put(linker.allocator, file.index, list);
        return list;
    }
};

fn meaningOfExport(linker: *const Linker, file: *const Module, binding: ExportBinding) Meaning {
    if (!binding.kind.isReExportAll() or !std.mem.eql(u8, binding.exported_name, "*")) return meaningOf(linker, file.index, binding.exported_name);
    const index = binding.import_record_index orelse return .{};
    return if (index < file.import_records.len) .{ .star = file.import_records[index].resolved } else .{};
}

fn meaningOf(linker: *const Linker, module: ModuleIndex, name: []const u8) Meaning {
    var meaning: Meaning = .{};
    const chain = linker.resolveExportChain(module, name, 0) orelse return meaning;
    const owner = linker.graph.getModule(chain.module_index) orelse return meaning;
    if (owner.wrap_kind == .cjs) meaning.commonjs = owner.index;
    const binding = linker.findExport(owner, chain.export_name) orelse return meaning;
    if (binding.symbol == .semantic)
        meaning.variable = .{ .symbol = binding.symbol, .owner = owner.index, .exported = binding.exported_name };
    const record = if (binding.kind == .re_export_namespace) binding.import_record_index else Collector.namespaceImport(owner, binding.symbol);
    if (record) |index| if (index < owner.import_records.len) {
        meaning.object = owner.import_records[index].resolved;
    };
    return meaning;
}

/// Finds the variables behind imports. A module is read once, so cycles of `export *` end.
pub const Collector = struct {
    linker: *const Linker,
    found: std.ArrayListUnmanaged(Variable) = .empty,
    /// The files behind the imports whose wrapper is called, or whose exports are used as an object.
    objects: std.ArrayListUnmanaged(ModuleIndex) = .empty,
    seen: std.AutoHashMapUnmanaged(ModuleIndex, void) = .empty,

    pub const Variable = struct { symbol: SymbolRef, owner: ModuleIndex, exported: []const u8 };

    pub fn deinit(self: *Collector) void {
        self.found.deinit(self.linker.allocator);
        self.objects.deinit(self.linker.allocator);
        self.seen.deinit(self.linker.allocator);
    }

    pub fn clear(self: *Collector) void {
        self.found.clearRetainingCapacity();
        self.objects.clearRetainingCapacity();
        if (self.seen.count() != 0) self.seen.clearRetainingCapacity();
    }

    /// What `import { name } from module` can stand for: one variable, or the members of a
    /// namespace that `module` exports under this name.
    pub fn export_(self: *Collector, module: ModuleIndex, name: []const u8) std.mem.Allocator.Error!void {
        try self.add(meaningOf(self.linker, module, name));
    }

    /// Name reservation only asks whether exactly one variable replaces an
    /// import. An ordinary export already has that answer. For a namespace
    /// the second variable settles it, even if both refer to the same symbol.
    pub fn singleVariable(self: *Collector, module: ModuleIndex, name: []const u8) std.mem.Allocator.Error!?Variable {
        const meaning = meaningOf(self.linker, module, name);
        if (meaning.object.isNone()) return meaning.variable;
        self.clear();
        var first = meaning.variable;
        if (try self.hasSecondVariable(meaning.object, &first)) return null;
        return first;
    }

    /// Follow the same edges as all() without storing variables or wrapper
    /// names. Only the current walk stops early. The shared lists stay complete.
    fn hasSecondVariable(self: *Collector, module: ModuleIndex, first: *?Variable) std.mem.Allocator.Error!bool {
        const file = self.linker.graph.getModule(module) orelse return false;
        if ((try self.seen.getOrPut(self.linker.allocator, module)).found_existing) return false;
        const known = &@constCast(self.linker).namespace_members;
        for (try known.of(self.linker, file)) |meaning| {
            if (meaning.variable) |variable| {
                if (first.* != null) return true;
                first.* = variable;
            }
            const next = if (!meaning.star.isNone()) meaning.star else meaning.object;
            if (!next.isNone() and try self.hasSecondVariable(next, first)) return true;
        }
        return false;
    }

    fn add(self: *Collector, meaning: Meaning) std.mem.Allocator.Error!void {
        if (!meaning.commonjs.isNone()) try self.objects.append(self.linker.allocator, meaning.commonjs);
        if (meaning.variable) |variable| try self.found.append(self.linker.allocator, variable);
        if (!meaning.object.isNone()) try self.object(meaning.object);
    }

    fn object(self: *Collector, module: ModuleIndex) std.mem.Allocator.Error!void {
        try self.objects.append(self.linker.allocator, module);
        try self.all(module);
    }

    /// The members that the file can read of the namespace that `binding` imports.
    pub fn members(self: *Collector, importer: *const Module, binding: ImportBinding) std.mem.Allocator.Error!void {
        if (binding.import_record_index >= importer.import_records.len) return;
        const module = importer.import_records[binding.import_record_index].resolved;
        const names = binding.usedNames() orelse return self.object(module);
        for (names) |name| try self.export_(module, name);
    }

    /// Every member of `import * as ns from module`, also those behind `export *`. For a
    /// namespace that is used as a value nobody knows which of them the file reads.
    pub fn all(self: *Collector, module: ModuleIndex) std.mem.Allocator.Error!void {
        const file = self.linker.graph.getModule(module) orelse return;
        if ((try self.seen.getOrPut(self.linker.allocator, module)).found_existing) return;
        if (file.wrap_kind == .cjs) try self.objects.append(self.linker.allocator, module);
        const known = &@constCast(self.linker).namespace_members;
        for (try known.of(self.linker, file)) |meaning| {
            if (!meaning.star.isNone()) try self.all(meaning.star) else try self.add(meaning);
        }
    }

    /// `import * as inner from './inner.js'; export { inner };`
    fn namespaceImport(owner: *const Module, symbol: SymbolRef) ?u32 {
        const id = symbol.semanticIndex() orelse return null;
        const semantic = if (owner.semantic) |*value| value else return null;
        if (id >= semantic.symbols.items.len or semantic.symbols.items[id].kind != .import_binding) return null;
        for (owner.import_bindings) |binding| {
            if (binding.kind == .namespace and @import("../analysis/import_usage.zig").sourceSemanticIndex(owner, semantic, binding) == id) return binding.import_record_index;
        }
        return null;
    }
};
