//! A chunk imports a wrapper declaration, never the result of calling it.
//! Source identities and transport policy are independent of JS rendering.
const std = @import("std");
const types = @import("../types.zig");
const Module = @import("../graph/module.zig").Module;
const SemanticOwnerToken = @import("../graph/module.zig").SemanticOwnerToken;
const SymbolID = @import("../symbol/symbol.zig").SymbolID;
const RenameTable = @import("../symbol/symbol.zig").RenameTable;

pub const Role = enum { cjs_require, esm_init, esm_namespace };
pub const Error = error{InvalidWrapperEdge};

pub fn requireSymbol(owner: *const Module) Error!SymbolID {
    const sid = owner.require_symbol orelse return error.InvalidWrapperEdge;
    const semantic = owner.semantic orelse return error.InvalidWrapperEdge;
    if (owner.wrap_kind != .cjs or @backingInt(sid) >= semantic.symbols.items.len or
        semantic.symbols.items[@backingInt(sid)].synthetic_kind != .cjs_require or
        owner.getRequireName(null) == null) return error.InvalidWrapperEdge;
    return .{ .module = owner.index, .inner = sid };
}

pub const Binding = struct {
    owner: *const Module,
    token: SemanticOwnerToken,
    symbol: SymbolID,
    role: Role,

    pub fn capture(owner: *const Module, role: Role) Error!Binding {
        const sem = owner.semantic orelse return error.InvalidWrapperEdge;
        if (sem.owner_token == .unassigned or owner.index.isNone()) return error.InvalidWrapperEdge;
        const symbol = switch (role) {
            .cjs_require => try requireSymbol(owner),
            .esm_init => owner.esmInitSymbol() catch return error.InvalidWrapperEdge,
            .esm_namespace => owner.esmNamespaceSymbol() catch return error.InvalidWrapperEdge,
        };
        return .{ .owner = owner, .token = sem.owner_token, .symbol = symbol, .role = role };
    }

    pub fn validate(self: Binding, owner: *const Module, id: SymbolID) Error!void {
        if (self.owner != owner or !self.symbol.eql(id)) return error.InvalidWrapperEdge;
        const actual = try capture(owner, self.role);
        if (self.token != actual.token or !id.eql(actual.symbol)) return error.InvalidWrapperEdge;
    }

    /// The public alias is graph-owned. Only the defining chunk can project a
    /// local through its current rename table, which expires at the next chunk.
    pub fn name(self: Binding, renames: ?*const RenameTable) Error![]const u8 {
        return switch (self.role) {
            .cjs_require => self.owner.getRequireName(renames) orelse error.InvalidWrapperEdge,
            .esm_init => self.owner.getInitName(renames) orelse error.InvalidWrapperEdge,
            .esm_namespace => self.owner.getExportsName(renames) orelse error.InvalidWrapperEdge,
        };
    }
};

pub const Publication = struct {
    binding: Binding,
    run_before_main: bool,
    /// Immutable snapshot. The graph can replace a synthetic name, and a
    /// borrowed slice would also miss an in-place mutation of its bytes.
    public_name: []const u8,

    pub fn validate(self: Publication, owner: *const Module, id: SymbolID) Error!void {
        try self.binding.validate(owner, id);
        if ((self.run_before_main and self.binding.role == .esm_namespace) or
            !std.mem.eql(u8, self.public_name, try self.binding.name(null))) return error.InvalidWrapperEdge;
    }

    pub fn before(_: void, left: Publication, right: Publication) bool {
        return lessThan({}, left.binding.symbol, right.binding.symbol);
    }
};

/// A single publication can be demanded both by source code and by an
/// execution root. Both consumers must share the exact same physical binding.
pub const Ledger = struct {
    exports: std.AutoHashMapUnmanaged(SymbolID, Publication) = .empty,
    imports: std.AutoHashMapUnmanaged(types.ChunkIndex, std.ArrayList(SymbolID)) = .empty,

    pub fn deinit(self: *Ledger, allocator: std.mem.Allocator) void {
        var lists = self.imports.valueIterator();
        while (lists.next()) |list| list.deinit(allocator);
        self.imports.deinit(allocator);
        var values = self.exports.valueIterator();
        while (values.next()) |value| allocator.free(value.public_name);
        self.exports.deinit(allocator);
        self.* = .{};
    }

    pub fn link(self: *Ledger, allocator: std.mem.Allocator, provider: *Ledger, source: types.ChunkIndex, binding: Binding, startup: bool) !void {
        if (source.isNone() or self == provider or (startup and binding.role == .esm_namespace)) return error.InvalidWrapperEdge;
        try provider.publish(allocator, binding, startup);
        const slot = try self.imports.getOrPut(allocator, source);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(allocator, binding.symbol);
    }

    /// Exports a declaration of this chunk. On its own, without `link`, it is for code that reads
    /// the name when it runs, after `import()`, and must not import the chunk statically.
    pub fn publish(self: *Ledger, allocator: std.mem.Allocator, binding: Binding, startup: bool) !void {
        const id = binding.symbol;
        const public_name = try binding.name(null);
        const entry = try self.exports.getOrPut(allocator, id);
        if (!entry.found_existing) {
            // Roll back the uninitialized row if owning the key fails.
            errdefer _ = self.exports.remove(id);
            entry.value_ptr.* = .{ .binding = binding, .run_before_main = startup, .public_name = try allocator.dupe(u8, public_name) };
        } else {
            const previous = entry.value_ptr.binding;
            if (previous.owner != binding.owner or previous.token != binding.token or previous.role != binding.role or
                !previous.symbol.eql(id) or !std.mem.eql(u8, entry.value_ptr.public_name, public_name)) return error.InvalidWrapperEdge;
            entry.value_ptr.run_before_main = entry.value_ptr.run_before_main or startup;
        }
    }

    /// Sort once and collapse adjacent repeats. Checking the entire list for
    /// each insertion makes a shared chunk with N distinct wrappers quadratic.
    pub fn finalizeImports(self: *Ledger) void {
        var lists = self.imports.valueIterator();
        while (lists.next()) |list| {
            std.mem.sort(SymbolID, list.items, {}, lessThan);
            var len: usize = 0;
            for (list.items) |id| {
                if (len != 0 and list.items[len - 1].eql(id)) continue;
                list.items[len] = id;
                len += 1;
            }
            list.items.len = len;
        }
    }
};

/// Whether `import()` of this module in another chunk has to call its `init`: loading the chunk only
/// declares it, because `require()` may run the module later. With a top-level await anywhere below,
/// the chunk itself is ready only when the module has run.
pub fn runsOnImportCall(target: *const Module) bool {
    return target.wrap_kind == .esm and !target.in_async_cone;
}

pub const Route = enum { none, native, forward, namespace, readiness };

/// The producer and every consumer use the same mode and provider facts.
/// Preserve-modules has its own per-file protocol. Lazy development builds
/// install ordinary modules via the registry instead of a static wrapper edge.
pub const Mode = enum {
    preserve,
    esm,
    cjs,
    registry,
    dev_registry,

    pub fn select(format: types.Format, preserve_modules: bool, lazy_dev: bool) Mode {
        if (preserve_modules) return .preserve;
        return switch (format) {
            .esm => .esm,
            .cjs => .cjs,
            .iife, .umd, .amd => if (lazy_dev) .dev_registry else .registry,
        };
    }

    pub fn isRegistry(self: Mode) bool {
        return self == .registry or self == .dev_registry;
    }

    pub fn route(self: Mode, publication: Publication, asynchronous: bool) Route {
        return switch (self) {
            .preserve => .none,
            .esm => .native,
            .cjs, .registry, .dev_registry => if (asynchronous)
                .readiness
            else if (self == .dev_registry and !publication.run_before_main)
                .none
            else if (publication.binding.role == .esm_namespace)
                .namespace
            else
                .forward,
        };
    }
};

pub fn lessThan(_: void, a: SymbolID, b: SymbolID) bool {
    if (a.module != b.module) return @backingInt(a.module) < @backingInt(b.module);
    return @backingInt(a.inner) < @backingInt(b.inner);
}
