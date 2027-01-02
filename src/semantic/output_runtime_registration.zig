//! Installed graph domains for output-runtime birth witnesses. Registration is
//! one graph handoff; transactional edits prepare their next domain before
//! publication. Queries never scan the other modules or reconstruct ownership.
const std = @import("std");
const mod = @import("../bundler/domain/graph/module.zig");
const Ast = @import("../parser/ast.zig").Ast;
const Graph = @import("../bundler/domain/graph/graph.zig").ModuleGraph;
const Owner = mod.SemanticOwnerToken;
const Module = mod.Module;
const module_workers = @import("../bundler/domain/graph/module_workers.zig");

pub const Backing = struct {
    kind: enum { nodes, extras, strings, symbols, ids, scopes, scope_maps, references },
    address: usize,
    len: usize,
};
const Kind = @TypeOf(@as(Backing, undefined).kind);
const kind_count = @typeInfo(Kind).@"enum".field_names.len;

/// The module of each address, with one table for each kind, so that a build can fill them at once.
pub const Backings = struct {
    const AddressContext = struct {
        pub fn hash(_: AddressContext, address: usize) u64 {
            return std.hash.int(@as(u64, address));
        }
        pub fn eql(_: AddressContext, a: usize, b: usize) bool {
            return a == b;
        }
    };
    const Table = std.HashMapUnmanaged(usize, *const Module, AddressContext, 80);

    tables: [kind_count]Table = @splat(.empty),

    fn deinit(self: *Backings, a: std.mem.Allocator) void {
        for (&self.tables) |*table| table.deinit(a);
    }

    fn clearRetainingCapacity(self: *Backings) void {
        for (&self.tables) |*table| table.clearRetainingCapacity();
    }

    pub fn count(self: *const Backings) usize {
        var total: usize = 0;
        for (&self.tables) |*table| total += table.count();
        return total;
    }

    /// How many modules can still get a new backing of every kind without an allocation.
    pub fn spare(self: *const Backings) usize {
        var least: usize = std.math.maxInt(usize);
        for (&self.tables) |*table| least = @min(least, table.available);
        return least;
    }

    fn get(self: *const Backings, item: Backing) ?*const Module {
        return self.tables[@backingInt(item.kind)].get(item.address);
    }

    fn ensureUnusedCapacity(self: *Backings, a: std.mem.Allocator, modules: u32) !void {
        for (&self.tables) |*table| try table.ensureUnusedCapacity(a, modules);
    }

    fn putAssumeCapacity(self: *Backings, item: Backing, module: *const Module) void {
        self.tables[@backingInt(item.kind)].putAssumeCapacity(item.address, module);
    }
};

const OwnerContext = struct {
    pub fn hash(_: OwnerContext, owner: Owner) u64 {
        return std.hash.int(@as(u64, @backingInt(owner)));
    }
    pub fn eql(_: OwnerContext, a: Owner, b: Owner) bool {
        return a == b;
    }
};

pub const Domain = struct {
    module: *const Module,
    owner: Owner,
    ast: ?*const Ast,
    semantic: ?*const mod.ModuleSemanticData,
    /// One of each kind, in order.
    backings: [kind_count]Backing,

    fn read(module: *const Module, installed: *const Module) Domain {
        const ast = if (module.ast) |*value| value else null;
        const sem = if (module.semantic) |*value| value else null;
        return .{ .module = installed, .owner = if (sem) |value| value.owner_token else .unassigned, .ast = if (installed.ast) |*value| value else null, .semantic = if (installed.semantic) |*value| value else null, .backings = .{
            backing(.nodes, if (ast) |value| @intFromPtr(value.nodes.items.ptr) else 0, if (ast) |value| value.nodes.items.len else 0),
            backing(.extras, if (ast) |value| @intFromPtr(value.extra_data.items.ptr) else 0, if (ast) |value| value.extra_data.items.len else 0),
            backing(.strings, if (ast) |value| @intFromPtr(value.string_table.items.ptr) else 0, if (ast) |value| value.string_table.items.len else 0),
            backing(.symbols, if (sem) |value| @intFromPtr(value.symbols.items.ptr) else 0, if (sem) |value| value.symbols.items.len else 0),
            backing(.ids, if (sem) |value| @intFromPtr(value.symbol_ids.ptr) else 0, if (sem) |value| value.symbol_ids.len else 0),
            backing(.scopes, if (sem) |value| @intFromPtr(value.scopes.ptr) else 0, if (sem) |value| value.scopes.len else 0),
            backing(.scope_maps, if (sem) |value| @intFromPtr(value.scope_maps.ptr) else 0, if (sem) |value| value.scope_maps.len else 0),
            backing(.references, if (sem) |value| @intFromPtr(value.references.ptr) else 0, if (sem) |value| value.references.len else 0),
        } };
    }

    pub fn matches(self: Domain, module: *const Module) bool {
        return self.module == module and std.meta.eql(self, read(module, module));
    }
};

fn backing(kind: @TypeOf(@as(Backing, undefined).kind), address: usize, len: usize) Backing {
    return .{ .kind = kind, .address = if (len == 0) 0 else address, .len = len };
}

pub const Registry = struct {
    domains: std.ArrayList(Domain) = .empty,
    owners: std.HashMapUnmanaged(Owner, *const Module, OwnerContext, 80) = .empty,
    backings: Backings = .{},
    epoch: u64 = 0,

    pub fn deinit(self: *Registry, a: std.mem.Allocator) void {
        self.domains.deinit(a);
        self.owners.deinit(a);
        self.backings.deinit(a);
        self.* = .{};
    }

    pub fn clear(self: *Registry) void {
        self.domains.clearRetainingCapacity();
        self.owners.clearRetainingCapacity();
        self.backings.clearRetainingCapacity();
        self.epoch +%= 1;
    }

    pub fn lookup(self: *const Registry, module: *const Module) ?Domain {
        const index = module.index.toUsize();
        if (self.epoch == 0 or index >= self.domains.items.len) return null;
        const domain = self.domains.items[index];
        if (domain.owner == .unassigned or self.owners.get(domain.owner) != module or !domain.matches(module)) return null;
        return domain;
    }
};

/// Enters all backings of one kind. The tables have enough room.
const Fill = struct {
    domains: []const Domain,
    backings: *Backings,
    is_foreign: std.atomic.Value(bool) = .init(false),

    fn step(self: *Fill, kind: usize) void {
        const table = &self.backings.tables[kind];
        for (self.domains) |*domain| {
            const item = domain.backings[kind];
            std.debug.assert(@backingInt(item.kind) == kind);
            if (item.len == 0) continue;
            const slot = table.getOrPutAssumeCapacity(item.address);
            if (slot.found_existing and slot.value_ptr.* != domain.module) self.is_foreign.store(true, .monotonic);
            slot.value_ptr.* = domain.module;
        }
    }
};

/// Called by the actual graph/linked-graph handoff before value transactions.
/// All allocation and duplicate checks precede assigning any new owner token.
/// The modules are read on the threads of `io`.
pub fn refresh(graph: *Graph, io: ?std.Io) !void {
    if (!graph.wrapper_symbols_registered) return error.UnregisteredRuntimeGraph;
    const a = graph.allocator;
    var next: Registry = .{ .epoch = graph.output_runtime_registry.epoch +% 1 };
    if (next.epoch == 0) next.epoch = 1;
    errdefer next.deinit(a);
    const count = graph.moduleCount();
    try next.domains.ensureTotalCapacity(a, count);
    try next.owners.ensureUnusedCapacity(a, @intCast(count));
    try next.backings.ensureUnusedCapacity(a, @intCast(count));
    const Read = struct {
        graph: *const Graph,
        domains: []Domain,

        fn step(self: *const @This(), index: usize) void {
            const module = self.graph.getModule(.fromUsize(index)).?;
            self.domains[index] = .read(module, module);
        }
    };
    const read: Read = .{ .graph = graph, .domains = next.domains.addManyAsSliceAssumeCapacity(count) };
    const parallelism = graph.runtime.parallelism(graph.max_threads);
    module_workers.forEach(io, parallelism, count, &read, Read.step);
    for (read.domains, 0..) |domain, index| {
        const module = domain.module;
        if (module.index.toUsize() != index) return error.InvalidRuntimeModuleDomain;
        if (domain.owner != .unassigned) {
            const slot = next.owners.getOrPutAssumeCapacity(domain.owner);
            if (slot.found_existing) return error.DuplicateRuntimeOwner;
            slot.value_ptr.* = module;
        }
    }
    var fill: Fill = .{ .domains = read.domains, .backings = &next.backings };
    module_workers.forEach(io, parallelism, kind_count, &fill, Fill.step);
    if (fill.is_foreign.raw) return error.ForeignRuntimeBacking;
    // No fallible work remains. Only this actual registration producer may
    // assign an unassigned module's owner; source capture remains readonly.
    for (next.domains.items) |*domain| {
        if (domain.owner != .unassigned or domain.module.semantic == null) continue;
        const semantic = &@constCast(domain.module).semantic.?;
        while (true) {
            const owner = semantic.captureOwnerToken();
            if (owner == .unassigned) break;
            if (!next.owners.contains(owner)) {
                domain.owner = owner;
                next.owners.putAssumeCapacity(owner, domain.module);
                break;
            }
            semantic.owner_token = .unassigned;
        }
    }
    graph.output_runtime_registry.deinit(a);
    graph.output_runtime_registry = next;
}

pub fn canUseCandidateBackings(graph: *const Graph, source: *const Module, candidate: *const Module) bool {
    if (source.index != candidate.index) return false;
    const before = graph.output_runtime_registry.lookup(source) orelse return false;
    const after = Domain.read(candidate, source);
    if (after.owner != before.owner) return false;
    for (after.backings) |item| {
        if (item.len == 0) continue;
        if (graph.output_runtime_registry.backings.get(item)) |owner| {
            if (owner != source) return false;
        }
    }
    return true;
}

pub const Prepared = struct {
    graph: *Graph,
    before: Domain,
    after: Domain,
    epoch: u64,

    pub fn isCurrent(self: *const Prepared) bool {
        if (self.graph.output_runtime_registry.epoch != self.epoch) return false;
        const current = self.graph.output_runtime_registry.lookup(self.before.module) orelse return false;
        return std.meta.eql(current, self.before);
    }

    /// Caller has checked isCurrent before replacing the actual Module. The
    /// recorded domain uses its installed header, never the staging address.
    pub fn publishAssumePrepared(self: Prepared) void {
        const registry = &self.graph.output_runtime_registry;
        registry.domains.items[self.before.module.index.toUsize()] = self.after;
        for (self.after.backings) |item| {
            if (item.len == 0) continue;
            registry.backings.putAssumeCapacity(item, self.before.module);
        }
    }
};

/// The source domain must already be registered. A candidate does not create
/// authority. Previously registered foreign backings are rejected in O(1).
/// Reservation may grow capacity, but no map entry or source domain is changed.
pub fn preparePublication(a: std.mem.Allocator, graph: *Graph, source: *const Module, candidate: *const Module) !?Prepared {
    _ = a; // All registry storage has the graph allocator/lifetime.
    if (graph.getModule(source.index) != source or source.index != candidate.index) return null;
    const before = graph.output_runtime_registry.lookup(source) orelse return null;
    const after = Domain.read(candidate, source);
    if (after.owner != before.owner) return null;
    for (after.backings) |item| {
        if (item.len == 0) continue;
        if (graph.output_runtime_registry.backings.get(item)) |owner| {
            if (owner != source) return null;
        }
    }
    try graph.output_runtime_registry.backings.ensureUnusedCapacity(graph.allocator, 1);
    return .{ .graph = graph, .before = before, .after = after, .epoch = graph.output_runtime_registry.epoch };
}
