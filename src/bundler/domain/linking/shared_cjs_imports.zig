//! One variable per output file for each member of a CommonJS module.
//!
//! `import { jsx } from "react/jsx-runtime"` made `var _jsx = require_jsx_runtime().jsx` in
//! every file that says so. Node gives all importers the value that the member has when the
//! CommonJS module is done. So the first file of the output that needs it declares the
//! variable, and the others read it. What runs when does not change: that file came first
//! before, too.

const std = @import("std");
const Linker = @import("linker.zig").Linker;
const Module = @import("../graph/module.zig").Module;
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const SymbolID = @import("../symbol/symbol.zig").SymbolID;
const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;

pub const SharedCjsImports = struct {
    /// From an import to the import whose variable it reads.
    readers: std.AutoHashMapUnmanaged(SymbolID, SymbolID) = .empty,
    /// The imports that declare a variable, with the number of reads in other files.
    declared: std.AutoHashMapUnmanaged(SymbolID, u32) = .empty,

    /// Whether a file before `module` declares the variable for this import.
    pub fn isReader(self: *const SharedCjsImports, module: *const Module, binding: ImportBinding) bool {
        const symbol = binding.local_symbol.semanticIndex() orelse return false;
        return self.readers.contains(.make(module.index, symbol));
    }

    pub fn deinit(self: *SharedCjsImports, allocator: std.mem.Allocator) void {
        self.readers.deinit(allocator);
        self.declared.deinit(allocator);
    }
};

const Key = struct {
    target: u32,
    how: enum(u8) { member, default, exports, namespace },
    interop: types.Interop,
    name: []const u8,

    const Context = struct {
        pub fn hash(_: Context, key: Key) u64 {
            var hasher = std.hash.Wyhash.init(key.target);
            hasher.update(&.{ @backingInt(key.how), @backingInt(key.interop) });
            hasher.update(key.name);
            return hasher.final();
        }
        pub fn eql(_: Context, a: Key, b: Key) bool {
            return a.target == b.target and a.how == b.how and a.interop == b.interop and std.mem.eql(u8, a.name, b.name);
        }
    };
};

/// `modules` are those of one output file.
pub fn collect(l: *Linker, modules: []const ModuleIndex) !void {
    const shared = &l.shared_cjs_imports;
    shared.readers.clearRetainingCapacity();
    shared.declared.clearRetainingCapacity();
    // A dev build replaces modules one by one, and React Native asks for some where they are used.
    if (l.graph.dev_mode or l.graph.preserve_modules or l.inline_requires) return;

    var files: std.ArrayList(*const Module) = .empty;
    defer files.deinit(l.allocator);
    for (modules) |index| {
        const module = l.graph.getModule(index) orelse continue;
        if (module.wrap_kind != .none or (l.tree_shaker_active and !module.is_included)) continue;
        // A side-effect-free barrel without a reachable statement can
        // disappear entirely (emitter.writesNothing). Its imports cannot
        // supply a variable for a reader in another module.
        if (!module.side_effects and !module.has_own_code and module.export_bindings.len != 0) continue;
        const semantic = module.semantic orelse continue;
        // `eval` could read the name of the file.
        if (semantic.scopes.len == 0 or semantic.scopes[0].blocksMangling()) continue;
        try files.append(l.allocator, module);
    }
    std.mem.sort(*const Module, files.items, {}, Module.bundleOrderLessThan);

    // Which member an import reads does not depend on the other files. The threads of the build find out.
    const Keys = struct {
        linker: *const Linker,
        files: []const *const Module,
        /// By file, its first row.
        starts: []usize,
        rows: []?Key,

        fn step(self: *const @This(), index: usize) void {
            const module = self.files[index];
            for (module.import_bindings, self.rows[self.starts[index]..][0..module.import_bindings.len]) |binding, *row|
                row.* = keyOf(self.linker, module, binding);
        }
    };
    const starts = try l.allocator.alloc(usize, files.items.len);
    defer l.allocator.free(starts);
    var count: usize = 0;
    for (starts, files.items) |*start, module| {
        start.* = count;
        count += module.import_bindings.len;
    }
    const keys: Keys = .{ .linker = l, .files = files.items, .starts = starts, .rows = try l.allocator.alloc(?Key, count) };
    defer l.allocator.free(keys.rows);
    @import("../graph/module_workers.zig").forEach(if (files.items.len < 64) null else l.moduleWorkerIo(), l.graph.runtime.parallelism(l.graph.max_threads), files.items.len, &keys, Keys.step);

    var first: std.HashMapUnmanaged(Key, SymbolID, Key.Context, std.hash_map.default_max_load_percentage) = .empty;
    defer first.deinit(l.allocator);
    for (files.items, starts) |module, start| for (module.import_bindings, keys.rows[start..][0..module.import_bindings.len]) |*binding, found| {
        const key = found orelse continue;
        const symbol = binding.local_symbol.semanticIndex() orelse continue;
        const id = SymbolID.make(module.index, symbol);
        const reads = module.semantic.?.symbols.items[symbol].reference_count;
        const known = try first.getOrPut(l.allocator, key);
        if (!known.found_existing) {
            known.value_ptr.* = id;
            try shared.declared.put(l.allocator, id, 0);
        } else if (!isPassedOn(module, symbol)) {
            try shared.readers.put(l.allocator, id, known.value_ptr.*);
            shared.declared.getPtr(known.value_ptr.*).?.* += reads;
        }
    };
}

/// Other files read an import that this one exports again by its own name.
fn isPassedOn(module: *const Module, symbol: u32) bool {
    if (module.semantic.?.symbols.items[symbol].decl_flags.is_exported) return true;
    for (module.export_bindings) |binding| if (binding.symbol.moduleIndex() == module.index and binding.symbol.semanticIndex() == symbol) return true;
    return false;
}

/// Null unless the file declares a variable for the import (`metadata.zig`).
fn keyOf(l: *const Linker, module: *const Module, binding: ImportBinding) ?Key {
    if (binding.callsite_target != null or binding.local_role != .import_binding or binding.import_record_index >= module.import_records.len) return null;
    const record = module.import_records[binding.import_record_index];
    if (record.callsite_lowered or record.resolved.isNone()) return null;
    if (!binding.local_symbol.isValid() or binding.local_symbol.moduleIndex() != module.index) return null;
    const metadata = @import("metadata.zig");
    if (!l.verbatim_module_syntax and metadata.isImportElided(module, &module.semantic.?, binding)) return null;

    var target = record.resolved;
    var name = binding.imported_name;
    var is_default = binding.importsDefault();
    var interop = metadata.cjsInteropMode(l, module);
    const imported = l.graph.getModule(target) orelse return null;
    if (imported.wrap_kind != .cjs) {
        // An ES module that passes the member on.
        if (imported.wrap_kind != .none or binding.kind == .namespace) return null;
        const member = (l.getResolvedBinding(module.index.toU32(), binding.local_span) orelse return null).canonical;
        target = member.module_index;
        name = member.export_name;
        is_default = std.mem.eql(u8, name, "default");
        const provider = l.graph.getModule(target) orelse return null;
        if (provider.wrap_kind != .cjs) return null;
        interop = if (l.reexportCjsInteropIsNode(provider, target.toU32(), module, record.resolved, binding.imported_name)) .node else .babel;
    }
    const provider = l.graph.getModule(target) orelse return null;
    if (provider.wrap_kind != .cjs or (l.tree_shaker_active and !provider.is_included)) return null;
    // Another chunk hands the member over under one name already, if one value is right for all.
    if (!binding.is_helper and l.isCrossChunkConsumer(module.index.toU32(), target.toU32()) and
        l.sharedCjsInterop(provider, if (binding.kind == .namespace) @import("linker.zig").CJS_NS_EXPORT_NAME else name) != null) return null;
    if (!l.isInteropImportLive(module, binding)) return null;
    const how: @FieldType(Key, "how") = if (binding.kind == .namespace) .namespace else if (!is_default) .member else if (module.canUseDirectCjsDefaultImport(provider)) .exports else .default;
    return .{
        .target = target.toU32(),
        .how = how,
        // Only `__toESM` asks who imports.
        .interop = if (how == .namespace or how == .default) interop else .babel,
        .name = if (how == .member) name else "",
    };
}

/// Gives the readers the final name of the variable.
pub fn assignNames(l: *Linker) !void {
    const shared = &l.shared_cjs_imports;
    var hidden: std.ArrayList(SymbolID) = .empty;
    defer hidden.deinit(l.allocator);
    var arena = std.heap.ArenaAllocator.init(l.allocator);
    defer arena.deinit();
    var inner: std.AutoHashMapUnmanaged(ModuleIndex, std.StringHashMapUnmanaged(void)) = .empty;
    var readers = shared.readers.iterator();
    while (readers.next()) |entry| {
        const reader = entry.key_ptr.*;
        const name = l.rename_table.get(entry.value_ptr.*) orelse nameOf(l, entry.value_ptr.*);
        // The mangler keeps the names inside of functions clear of it.
        if (!l.graph.minify_identifiers) {
            const names = try inner.getOrPut(arena.allocator(), reader.module);
            if (!names.found_existing) {
                names.value_ptr.* = .empty;
                try l.addNestedNames(reader.module.toU32(), arena.allocator(), names.value_ptr);
            }
            if (names.value_ptr.contains(name)) {
                try hidden.append(l.allocator, reader);
                continue;
            }
        }
        const owned = try l.allocator.dupe(u8, name);
        errdefer l.allocator.free(owned);
        try l.canonical_strings.append(l.allocator, owned);
        try l.rename_table.put(l.allocator, reader, owned);
    }
    for (hidden.items) |reader| _ = shared.readers.remove(reader);
}

fn nameOf(l: *const Linker, id: SymbolID) []const u8 {
    const module = l.graph.getModule(id.module).?;
    return module.semantic.?.symbols.items[@backingInt(id.inner)].preferredOutputName(module.source);
}
