//! An import that a bundled file only passes on from an external module. The importing file reads the
//! external module itself, because the file in between has no variable that holds the value.

const std = @import("std");
const types = @import("../types.zig");
const ImportRecord = types.ImportRecord;
const ModuleIndex = types.ModuleIndex;
const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;
const Linker = @import("linker.zig").Linker;
const isDefaultExportName = @import("preamble_writer.zig").isDefaultExportName;

/// Where a re-export of an external module is written, and what it reads there.
pub const Origin = struct {
    module: ModuleIndex,
    record: u32,
    kind: ImportBinding.Kind,
    name: []const u8,
    /// Behind `export *` of an external module, whose names nobody knows during the build.
    assumed: bool = false,
    /// Set when more than one `export *` can have the name: the file to collect them from. Which
    /// module it is turns out when the output runs.
    several: ?ModuleIndex = null,
};

/// The same import, written as if the file imported the external module directly.
pub const Direct = struct { binding: ImportBinding, record: ImportRecord, several: ?ModuleIndex = null };

/// `export * as ns from "pkg"` ends in a bundled file for the resolver of exports, but has no variable.
pub fn isNamespace(linker: *const Linker, module: ModuleIndex, name: []const u8) bool {
    const entry = linker.export_map.get(.{ .module_index = module.toU32(), .name = name }) orelse return false;
    return entry.binding.kind == .re_export_namespace and originOf(linker, module, entry.binding) != null;
}

pub fn find(linker: *const Linker, module: ModuleIndex, name: []const u8) !?Origin {
    var search: Search = .{ .linker = linker };
    defer search.seen.deinit(linker.allocator);
    return search.visit(module, name);
}

/// The external modules a file loads: first its own import records, then those behind its imports
/// from other files.
pub fn loaded(a: std.mem.Allocator, linker: ?*const Linker, module: *const @import("../graph/module.zig").Module) ![]const ImportRecord {
    var records: std.ArrayList(ImportRecord) = .empty;
    errdefer records.deinit(a);
    for (module.import_records) |record| {
        // The address of a worker or an asset is only text.
        if (record.is_external and record.kind != .worker and !record.kind.isAssetUrl()) try records.append(a, record);
    }
    if (linker) |l| for (module.import_bindings) |binding| {
        const direct = l.externalImport(module, binding) orelse continue;
        const hub = if (direct.several) |index| l.graph.getModule(index) else null;
        if (hub) |file| {
            const sources = try @import("star_sources.zig").collect(a, l, file);
            defer a.free(sources);
            for (sources) |source| if (source == .external) try records.append(a, source.external.*);
        } else try records.append(a, direct.record);
    };
    return records.toOwnedSlice(a);
}

/// What a bundled file passes on from external modules in ES module output. These statements need no
/// variable, so no name can be missing or taken.
pub const Forward = struct { specifier: []const u8, name: []const u8, exported: []const u8, namespace: bool };

pub fn forwards(a: std.mem.Allocator, linker: *const Linker, module: ModuleIndex) ![]const Forward {
    if (linker.external_namespaces.count() == 0) return &.{};
    var pairs = try Pairs.collect(linker, module);
    defer pairs.deinit(linker);
    var found: std.ArrayList(Forward) = .empty;
    errdefer found.deinit(a);
    for (pairs.items.items) |pair| if (pair.external) |external| {
        if (external.several != null) continue;
        if (linker.isAmbiguousStarExport(module, pair.exported)) continue;
        try found.append(a, .{
            .specifier = external.record.externalName(),
            .name = external.name,
            .exported = pair.exported,
            .namespace = external.namespace,
        });
    };
    return found.toOwnedSlice(a);
}

const Pairs = struct {
    items: std.ArrayList(Linker.NsExportPair) = .empty,

    fn collect(linker: *const Linker, module: ModuleIndex) !Pairs {
        var self: Pairs = .{};
        errdefer self.deinit(linker);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(linker.allocator);
        var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer visited.deinit(linker.allocator);
        try linker.collectExportsRecursive(&self.items, &seen, &visited, module, 0);
        return self;
    }

    fn deinit(self: *Pairs, linker: *const Linker) void {
        for (self.items.items) |pair| if (pair.owned) linker.allocator.free(pair.local);
        self.items.deinit(linker.allocator);
    }
};

/// The expression that reads `name` of an external module, or all of it without a name. Null if
/// the output has no way to reach the module. The caller owns the text.
/// `file` is the one that passes the name on.
pub fn read(linker: *const Linker, record: *const ImportRecord, name: ?[]const u8, file: ModuleIndex) !?[]const u8 {
    const a = linker.allocator;
    const package = switch (linker.format) {
        .cjs => try std.fmt.allocPrint(a, "require({f})", .{std.json.fmt(record.externalName(), .{})}),
        .esm => try a.dupe(u8, linker.external_namespaces.get(record.externalName()) orelse return null),
        else => try @import("metadata.zig").mappedExternalParam(linker, linker.format, record.*, a) orelse return null,
    };
    const member = name orelse return package;
    if (linker.format != .esm and isDefaultExportName(member)) {
        // The global variable of a package is its default.
        if (!@import("external_default.zig").needsInterop(linker, record)) return package;
        defer a.free(package);
        const module = try interop(a, linker, package, file) orelse return null;
        defer a.free(module);
        return try std.mem.concat(a, u8, &.{ module, ".default" });
    }
    defer a.free(package);
    const access = try @import("preamble_writer.zig").allocMemberAccess(a, member);
    defer a.free(access);
    return try std.mem.concat(a, u8, &.{ package, access });
}

/// The same for all of the module, as an object that has a default as in Node.
pub fn readNamespace(linker: *const Linker, record: *const ImportRecord, file: ModuleIndex) !?[]const u8 {
    const package = try read(linker, record, null, file) orelse return null;
    if (linker.format != .cjs) return package;
    defer linker.allocator.free(package);
    return interop(linker.allocator, linker, package, file);
}

fn interop(a: std.mem.Allocator, linker: *const Linker, package: []const u8, file: ModuleIndex) !?[]const u8 {
    const module = linker.graph.getModule(file) orelse return null;
    const node = @import("metadata.zig").cjsInteropMode(linker, module) == .node;
    return try std.fmt.allocPrint(a, "{s}({s}{s})", .{ (try linker.currentEsmInteropRuntimeNames()).get(.to_esm), package, if (node) ",1" else "" });
}

/// The value of `name` from the first module that has it, for a name that several `export *` of
/// `hub` can have. The caller owns the text.
pub fn readSeveral(linker: *const Linker, hub: ModuleIndex, name: []const u8) ![]const u8 {
    const a = linker.allocator;
    const module = linker.graph.getModule(hub) orelse return a.dupe(u8, "void 0");
    const sources = try @import("star_sources.zig").collect(a, linker, module);
    defer a.free(sources);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (sources, 0..) |source, i| {
        try out.appendSlice(a, if (i == 0) "([" else ",");
        switch (source) {
            .external => |record| if (try read(linker, record, null, hub)) |package| {
                defer a.free(package);
                try out.appendSlice(a, package);
            } else try out.appendSlice(a, "void 0"),
            .commonjs => |provider| {
                const require = try provider.allocRequireName(a, &linker.rename_table);
                defer a.free(require);
                try out.print(a, "{s}()", .{require});
            },
        }
    }
    const key = @import("preamble_writer.zig").unquoteName(name);
    const access = try @import("preamble_writer.zig").allocMemberAccess(a, name);
    defer a.free(access);
    try out.print(a, "].filter(function(m){{return {f} in Object(m)}})[0]||{{}}){s}", .{ std.json.fmt(key, .{}), access });
    return out.toOwnedSlice(a);
}

/// The value of a member of a namespace that comes from `export *` of an external module, which the
/// list of its exports does not have. The caller owns the text.
pub fn readAssumed(linker: *const Linker, target: ModuleIndex, name: []const u8) !?[]const u8 {
    if (linker.external_namespaces.count() == 0 or linker.resolveExportChain(target, name, 0) != null) return null;
    const origin = try find(linker, target, name) orelse return null;
    if (!origin.assumed) return null;
    if (origin.several) |hub| return try readSeveral(linker, hub, name);
    const module = linker.graph.getModule(origin.module) orelse return null;
    return read(linker, &module.import_records[origin.record], name, origin.module);
}

/// Whether `import * as ns` reads names that only the running program knows, because they come from
/// `export *` of an external module. The object has to be complete then.
pub fn namespaceNeedsCopies(linker: *const Linker, binding: ImportBinding, target: ModuleIndex) !bool {
    const module = linker.graph.getModule(target) orelse return false;
    // The object that a wrapped file has for its exports gets the names when the file starts.
    if (module.wrap_kind == .esm and linker.usesCjsLiveWrapperNamespaces()) return false;
    const sources = try @import("star_sources.zig").collect(linker.allocator, linker, module);
    defer linker.allocator.free(sources);
    const outside = for (sources) |source| {
        if (source == .external) break true;
    } else false;
    const inherited = try @import("star_sources.zig").inherited(linker.allocator, linker, module);
    defer linker.allocator.free(inherited);
    // The names of a CommonJS file that `target` itself passes on are copied elsewhere (`namespaceHasCjsStar`).
    const behind_commonjs = for (inherited) |source| {
        if (source == .commonjs) break true;
    } else false;
    if (!outside and !behind_commonjs) return false;
    // Another preserved ES module is read as it is. It can pass on the names of an external module.
    if (!behind_commonjs and linker.graph.preserve_modules and linker.format != .cjs) return false;
    // A member can be read from the external module itself (`readAssumed`).
    if (linker.format == .esm and binding.namespace_used_properties != null and !behind_commonjs) return false;
    for (binding.namespace_used_properties orelse return true) |name| {
        if (linker.resolveExportChain(target, name, 0)) |symbol| {
            const provider = linker.graph.getModule(symbol.module_index) orelse continue;
            if (behind_commonjs and provider.wrap_kind == .cjs) return true;
            continue;
        }
        if (try find(linker, target, name)) |origin| if (origin.assumed) return true;
    }
    return false;
}

/// Whether `target` passes on the default or all of an external package under one of `names`, or
/// under any name without a list.
pub fn passesDefault(linker: *const Linker, target: ModuleIndex, names: ?[]const []const u8) !bool {
    if (linker.external_namespaces.count() == 0) return false;
    const needsInterop = @import("external_default.zig").needsInterop;
    if (names) |used| {
        for (used) |name| {
            const origin = try find(linker, target, name) orelse continue;
            const module = linker.graph.getModule(origin.module) orelse continue;
            if (origin.kind == .namespace or (isDefaultExportName(origin.name) and needsInterop(linker, &module.import_records[origin.record]))) return true;
        }
        return false;
    }
    var pairs = try Pairs.collect(linker, target);
    defer pairs.deinit(linker);
    for (pairs.items.items) |pair| if (pair.external) |external| {
        if (external.namespace or (isDefaultExportName(external.name) and needsInterop(linker, external.record))) return true;
    };
    return false;
}

/// The external modules whose values the namespace objects of a file read by `import_pkg.name`.
pub fn namespaceReads(a: std.mem.Allocator, linker: *const Linker, module: *const @import("../graph/module.zig").Module, specifiers: *std.StringArrayHashMapUnmanaged(void)) !void {
    if (linker.external_namespaces.count() == 0) return;
    if (module.wrap_kind == .esm) {
        const inherited = try @import("star_sources.zig").inherited(a, linker, module);
        defer a.free(inherited);
        for (inherited) |source| if (source == .external) try specifiers.put(a, source.external.externalName(), {});
    }
    // The object of a namespace that several files share is written next to its module.
    if (linker.use_shared_ns_preamble and isNamespaceTarget(linker, module.index))
        try addAll(a, linker, module.index, specifiers);
    for (module.import_bindings) |binding| if (linker.externalImport(module, binding)) |direct| if (direct.several) |hub| {
        try addStars(a, linker, linker.graph.getModule(hub) orelse continue, specifiers);
    };
    for (module.import_bindings) |binding| {
        if (binding.kind != .namespace or binding.callsite_target != null or binding.import_record_index >= module.import_records.len) continue;
        const target = module.import_records[binding.import_record_index].resolved;
        const names = if (try namespaceNeedsCopies(linker, binding, target)) null else binding.namespace_used_properties;
        const used = names orelse {
            try addAll(a, linker, target, specifiers);
            continue;
        };
        for (used) |name| {
            const origin = try find(linker, target, name) orelse continue;
            if (origin.several) |hub| {
                try addStars(a, linker, linker.graph.getModule(hub) orelse continue, specifiers);
                continue;
            }
            const provider = linker.graph.getModule(origin.module) orelse continue;
            try specifiers.put(a, provider.import_records[origin.record].externalName(), {});
        }
    }
}

fn isNamespaceTarget(linker: *const Linker, target: ModuleIndex) bool {
    var modules = linker.graph.modulesIterator();
    while (modules.next()) |module| for (module.import_bindings) |binding| {
        if (binding.kind == .namespace and binding.import_record_index < module.import_records.len and
            module.import_records[binding.import_record_index].resolved == target) return true;
    };
    return false;
}

fn addAll(a: std.mem.Allocator, linker: *const Linker, target: ModuleIndex, specifiers: *std.StringArrayHashMapUnmanaged(void)) !void {
    const module = linker.graph.getModule(target) orelse return;
    if (module.wrap_kind == .cjs) return;
    for (try forwards(a, linker, target)) |forward| try specifiers.put(a, forward.specifier, {});
    try addStars(a, linker, module, specifiers);
}

/// What the exports of an entry file read, as far as `export … from` cannot write them.
pub fn exportReads(a: std.mem.Allocator, linker: *const Linker, module: ModuleIndex, specifiers: *std.StringArrayHashMapUnmanaged(void)) !void {
    if (linker.external_namespaces.count() == 0) return;
    var pairs = try Pairs.collect(linker, module);
    defer pairs.deinit(linker);
    for (pairs.items.items) |pair| if (pair.external) |external| if (external.several) |hub|
        try addStars(a, linker, linker.graph.getModule(hub) orelse continue, specifiers);
}

fn addStars(a: std.mem.Allocator, linker: *const Linker, module: *const @import("../graph/module.zig").Module, specifiers: *std.StringArrayHashMapUnmanaged(void)) !void {
    const sources = try @import("star_sources.zig").collect(a, linker, module);
    defer a.free(sources);
    for (sources) |source| if (source == .external) try specifiers.put(a, source.external.externalName(), {});
}

const Search = struct {
    fn specifier(self: *const Search, origin: Origin) []const u8 {
        const module = self.linker.graph.getModule(origin.module) orelse return "";
        return module.import_records[origin.record].externalName();
    }

    linker: *const Linker,
    seen: std.ArrayList(struct { module: ModuleIndex, name: []const u8 }) = .empty,

    fn visit(self: *Search, index: ModuleIndex, name: []const u8) std.mem.Allocator.Error!?Origin {
        for (self.seen.items) |known| if (known.module == index and std.mem.eql(u8, known.name, name)) return null;
        try self.seen.append(self.linker.allocator, .{ .module = index, .name = name });
        const module = self.linker.graph.getModule(index) orelse return null;

        if (self.linker.export_map.get(.{ .module_index = index.toU32(), .name = name })) |entry| {
            if (entry.binding.kind != .re_export and entry.binding.kind != .re_export_namespace) return null;
            if (originOf(self.linker, index, entry.binding)) |origin| return origin;
            const record = entry.binding.import_record_index orelse return null;
            if (entry.binding.kind == .re_export_namespace or record >= module.import_records.len) return null;
            return self.visit(module.import_records[record].resolved, entry.binding.local_name);
        }

        // A bundled file that names the export is certain. Otherwise it comes from an external module.
        if (isDefaultExportName(name)) return null;
        var assumed: ?Origin = null;
        for (module.export_bindings) |binding| {
            if (binding.kind != .re_export_star) continue;
            const record = binding.import_record_index orelse continue;
            if (record >= module.import_records.len) continue;
            const found: Origin = if (module.import_records[record].is_external)
                .{ .module = index, .record = record, .kind = .named, .name = name, .assumed = true }
            else
                try self.visit(module.import_records[record].resolved, name) orelse continue;
            if (!found.assumed) return found;
            if (assumed) |*first| {
                if (found.several != null or !std.mem.eql(u8, self.specifier(first.*), self.specifier(found))) first.several = index;
            } else assumed = found;
        }
        return assumed;
    }
};

fn originOf(linker: *const Linker, index: ModuleIndex, binding: @import("../symbol/binding_scanner.zig").ExportBinding) ?Origin {
    const module = linker.graph.getModule(index) orelse return null;
    const record = binding.import_record_index orelse return null;
    if (record >= module.import_records.len or !module.import_records[record].is_external) return null;
    const namespace = binding.kind == .re_export_namespace or std.mem.eql(u8, binding.local_name, "*");
    return .{ .module = index, .record = record, .kind = if (namespace) .namespace else .named, .name = if (namespace) "*" else binding.local_name };
}
