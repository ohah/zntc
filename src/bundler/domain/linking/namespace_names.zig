//! The variables that stand in the output where the source reads a member of a namespace:
//! `core.parse(x)` becomes `parse(x)`. A name inside of a function must not hide one of them.

const std = @import("std");
const ModuleIndex = @import("../types.zig").ModuleIndex;
const SymbolRef = @import("../symbol/symbol.zig").SymbolRef;
const Module = @import("../graph/module.zig").Module;
const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;
const Linker = @import("linker.zig").Linker;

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
        self.seen.clearRetainingCapacity();
    }

    /// What `import { name } from module` can stand for: one variable, or the members of a
    /// namespace that `module` exports under this name.
    pub fn export_(self: *Collector, module: ModuleIndex, name: []const u8) std.mem.Allocator.Error!void {
        const chain = self.linker.resolveExportChain(module, name, 0) orelse return;
        const owner = self.linker.graph.getModule(chain.module_index) orelse return;
        if (owner.wrap_kind == .cjs) try self.objects.append(self.linker.allocator, owner.index);
        const binding = owner.findExportBinding(chain.export_name) orelse return;
        if (binding.symbol == .semantic)
            try self.found.append(self.linker.allocator, .{ .symbol = binding.symbol, .owner = owner.index, .exported = binding.exported_name });
        const record = if (binding.kind == .re_export_namespace) binding.import_record_index else namespaceImport(owner, binding.symbol);
        if (record) |index| if (index < owner.import_records.len) try self.object(owner.import_records[index].resolved);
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
        for (file.export_bindings) |binding| {
            if (binding.kind.isReExportAll() and std.mem.eql(u8, binding.exported_name, "*")) {
                const index = binding.import_record_index orelse continue;
                if (index < file.import_records.len) try self.all(file.import_records[index].resolved);
            } else try self.export_(module, binding.exported_name);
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
