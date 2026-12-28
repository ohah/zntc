//! The names that the output of a file has where its source has an import, a `require()`, an `import()` or
//! an export: `parse` becomes the variable of the other file, `require('./a')` becomes `require_a()`, and a
//! namespace behind a wrapped file becomes `(init_a(), exports_a)`.
//!
//! The references of the file show none of them. So whoever chooses names for the variables inside of its
//! functions asks here. `check` compares the answer with the finished texts in builds with safety.

const std = @import("std");
const symbols = @import("../symbol/symbol.zig");
const SymbolID = symbols.SymbolID;
const SymbolRef = symbols.SymbolRef;
const Module = @import("../graph/module.zig").Module;
const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;
const LinkingMetadata = @import("metadata_types.zig").LinkingMetadata;
const Linker = @import("linker.zig").Linker;
const ImportRef = @import("../../../codegen/unified_mangler.zig").ImportRef;
const native_modules = @import("../emission/runtime/native_async_module_plan.zig");

const Collector = @import("namespace_names.zig").Collector;

/// Append in source order. The linker publishes slices only after the last
/// module has been collected, so growing the list cannot invalidate them.
pub fn append(linker: *const Linker, module: *const Module, imports: *Collector, list: *std.ArrayList(ImportRef)) !void {
    var names: Names = .{ .linker = linker, .module = module, .imports = imports, .list = list };
    for (module.import_bindings) |binding| try names.import(binding);
    for (module.import_records) |record| {
        if (record.resolved.isNone()) continue;
        const owner = linker.graph.getModule(record.resolved) orelse continue;
        if (linker.tree_shaker_active and !owner.is_included) continue;
        // Any function can contain the call.
        if (owner.wrap_kind == .cjs) try names.wrapper(owner, null, .run);
        switch (record.kind) {
            .side_effect => try names.wrapper(owner, null, .run),
            .require => try names.wrapper(owner, null, .run_and_read),
            .dynamic_import => if (!linker.isCrossChunkConsumer(module.index.toU32(), owner.index.toU32())) try names.wrapper(owner, null, .run_and_read),
            else => {},
        }
    }
    for (module.export_bindings) |binding| {
        const owner = linker.graph.getModule(module.esmReExportWrapperSource(binding) orelse continue) orelse continue;
        if (linker.tree_shaker_active and !owner.is_included) continue;
        if (owner.wrap_kind == .esm) try names.wrapper(owner, null, .run_and_read);
    }
}

const Names = struct {
    linker: *const Linker,
    module: *const Module,
    imports: *Collector,
    list: *std.ArrayList(ImportRef),

    /// `local` is the import that stands for the name wherever the file uses it. null: the bundler
    /// writes the name in any function of the file.
    fn add(self: *Names, id: SymbolID, local: ?u32) !void {
        try self.list.append(self.linker.allocator, .{
            .source_module_index = @backingInt(id.module),
            .source_symbol_id = @backingInt(id.inner),
            .local_symbol = local,
        });
    }

    const Use = enum { run, run_and_read };

    /// The functions around the code of a file, and the object with its exports.
    fn wrapper(self: *Names, owner: *const Module, local: ?u32, use: Use) !void {
        switch (owner.wrap_kind) {
            .none => {},
            .cjs => if (owner.require_symbol) |id| try self.add(SymbolID.make(owner.index, @backingInt(id)), local),
            .esm => {
                try self.add(try owner.esmInitSymbol(), local);
                if (use == .run_and_read) try self.add(try owner.esmNamespaceSymbol(), local);
            },
        }
    }

    fn variable(self: *Names, symbol: SymbolRef, local: ?u32) !void {
        if (symbol != .semantic) return;
        const id = symbol.semantic;
        if (id.module.isNone() or id.symbol.isNone()) return;
        const variable_id = SymbolID.make(id.module, @backingInt(id.symbol));
        try self.add(variable_id, local);
        const owner = self.linker.graph.getModule(id.module) orelse return;
        // `(init_a(), parse)`
        if (owner.wrap_kind == .esm) try self.wrapper(owner, null, .run);
    }

    fn import(self: *Names, binding: ImportBinding) !void {
        const linker = self.linker;
        const local: ?u32 = if (binding.local_symbol.semanticIndex()) |id| id else null;
        if (local) |id| if (linker.shared_cjs_imports.readers.get(SymbolID.make(self.module.index, id))) |shared|
            try self.variable(shared.toRef(), local);
        if (linker.getResolvedBinding(self.module.index.toU32(), binding.local_span)) |resolved| {
            if (linker.graph.getModule(resolved.canonical.module_index)) |owner| {
                // The exports are read from the object of the file: `(0, exports_a["parse"])`.
                const by_chunk = linker.isCrossChunkConsumer(self.module.index.toU32(), owner.index.toU32()) and
                    linker.readsWrappedExportThroughNamespace(owner, resolved.canonical.export_name);
                if (by_chunk or linker.readsThroughDevExports(owner)) try self.wrapper(owner, null, .run_and_read);
            }
        }
        if (binding.import_record_index >= self.module.import_records.len) {
            if (binding.kind == .namespace) return;
            return self.unresolved(binding, local);
        }
        const target = self.module.import_records[binding.import_record_index].resolved;
        if (linker.graph.getModule(target)) |provider| if (provider.wrap_kind == .esm) {
            const reads_object = binding.kind == .namespace or (binding.callsite_target == null and
                native_modules.contains(linker.graph, self.module) and native_modules.contains(linker.graph, provider));
            try self.wrapper(provider, null, if (reads_object) .run_and_read else .run);
        };
        // For a namespace that is used as a value nobody knows which members the file reads. Then all count.
        self.imports.clear();
        if (binding.kind == .namespace)
            try self.imports.members(self.module, binding)
        else
            try self.imports.export_(target, binding.imported_name);
        for (self.imports.found.items) |found| try self.variable(found.symbol, local);
        for (self.imports.objects.items) |index| if (linker.graph.getModule(index)) |owner| try self.wrapper(owner, local, .run_and_read);
        if (binding.kind != .namespace and self.imports.found.items.len == 0) try self.unresolved(binding, local);
    }

    /// What the graph knows about an import that leads to no export, such as one of a file outside.
    fn unresolved(self: *Names, binding: ImportBinding, local: ?u32) !void {
        try self.variable(switch (binding.symbol) {
            .semantic => binding.symbol,
            .alias => |alias| if (alias.module.isNone()) return else self.linker.resolveSemanticExportSource(alias.module, binding.imported_name) orelse return,
        }, local);
    }
};

/// Panics when a variable inside of a function has a name that stands in a text of the file where the
/// function uses it. Then the output would read the variable instead.
pub fn check(linker: *const Linker, module: *const Module, texts: *const LinkingMetadata) !void {
    const chosen = &(linker.unified_result orelse return);
    const semantic = if (module.semantic) |*value| value else return;
    const place = chosen.placeOf(module.index.toU32()) orelse return;
    var arena = std.heap.ArenaAllocator.init(linker.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The variables of each scope that got a name.
    const Named = struct { symbol: u32, name: []const u8 };
    const scopes = try a.alloc(std.ArrayListUnmanaged(Named), semantic.scopes.len);
    @memset(scopes, .empty);
    for (semantic.symbols.items, 0..) |symbol, id| {
        if (symbol.scope_id.isNone() or symbol.scope_id.toIndex() == 0 or symbol.scope_id.toIndex() >= scopes.len) continue;
        const name = chosen.nestedName(place, id) orelse continue;
        try scopes[symbol.scope_id.toIndex()].append(a, .{ .symbol = @intCast(id), .name = name });
    }

    // From an import to the names in its texts.
    var written: std.AutoHashMapUnmanaged(u32, std.ArrayListUnmanaged([]const u8)) = .empty;
    for (module.import_bindings) |binding| {
        const id = binding.local_symbol.semanticIndex() orelse continue;
        const list = try written.getOrPut(a, id);
        if (list.found_existing) continue;
        list.value_ptr.* = .empty;
        const rewrites = texts.ns_member_rewrites.get(id);
        const inline_object = texts.ns_inline_objects.get(id);
        if (texts.renames.get(id)) |text| {
            // For a re-exported namespace, metadata keeps the import's local name as a fallback.
            // With only static reads of a closed namespace and no object, emitStaticMember writes
            // the member's replacement (or void 0 for a missing member), never that fallback.
            const members_only = rewrites != null and inline_object == null and binding.usedNames() != null and
                !linker.dev_mode and !texts.ns_member_rewrites.isOpen(id) and std.mem.eql(u8, text, binding.local_name);
            if (!members_only) try namesIn(a, text, list.value_ptr);
        }
        if (inline_object) |object| try namesIn(a, object.var_name, list.value_ptr);
        // This list has a text for every export of the other file, also for those that nobody reads here.
        if (rewrites) |members| if (binding.usedNames()) |names| {
            for (names) |name| if (members.get(name)) |text| try namesIn(a, text, list.value_ptr);
        } else {
            var values = members.valueIterator();
            while (values.next()) |text| try namesIn(a, text.*, list.value_ptr);
        };
    }
    for (semantic.references) |reference| {
        const list = written.get(@backingInt(reference.symbol_id)) orelse continue;
        var scope = reference.scope_id;
        while (!scope.isNone() and scope.toIndex() < scopes.len) : (scope = semantic.scopes[scope.toIndex()].parent) {
            for (scopes[scope.toIndex()].items) |local| for (list.items) |name| if (std.mem.eql(u8, name, local.name))
                std.debug.panic("{s}: the name \"{s}\" of symbol {d} hides what the output writes for import {d}", .{ module.path, name, local.symbol, @backingInt(reference.symbol_id) });
        }
    }
}

fn namesIn(a: std.mem.Allocator, text: []const u8, list: *std.ArrayListUnmanaged([]const u8)) !void {
    var i: usize = 0;
    while (i < text.len) {
        const start = i;
        switch (text[i]) {
            '"', '\'' => |quote| {
                i += 1;
                while (i < text.len and text[i] != quote) i += if (text[i] == '\\') 2 else 1;
                i += 1;
            },
            'a'...'z', 'A'...'Z', '0'...'9', '$', '_', 0x80...0xff => {
                while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '$' or text[i] == '_' or text[i] >= 0x80)) i += 1;
                // The name of a property, not of a variable.
                if (start == 0 or text[start - 1] != '.') try list.append(a, text[start..i]);
            },
            else => i += 1,
        }
    }
}
