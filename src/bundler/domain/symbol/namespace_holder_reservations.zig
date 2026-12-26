//! Emission-owned namespace holder allocation. Keys never borrow canonical names.
const std = @import("std");
const SpinLock = @import("../../../util/spin_lock.zig").SpinLock;
const Module = @import("../graph/module.zig").Module;

pub const worker_base_name = "__zntcWorkerBase";

pub const NamespaceHolderReservations = struct {
    /// `selected` is an output name chosen by the linker, `input` any other name present
    /// in the program, `derived` a holder allocated from them.
    const NameRole = enum { selected, input, derived };

    allocator: std.mem.Allocator,
    names: std.StringHashMapUnmanaged(NameRole) = .empty,
    /// The folder that holds all entries. Holders are named after paths from here.
    root: []const u8 = "",
    mutex: SpinLock = .{},
    /// Set by `seedCollisions` and `seedChunk`: a name that nothing here can take is not kept.
    holders_only: bool = false,
    is_seeded: bool = false,

    pub fn init(allocator: std.mem.Allocator) NamespaceHolderReservations {
        return .{ .allocator = allocator };
    }

    /// Caller joins all module-emission workers before destroying this owner.
    pub fn deinit(self: *NamespaceHolderReservations) void {
        var keys = self.names.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.names.deinit(self.allocator);
    }

    pub fn reserve(self: *NamespaceHolderReservations, name: []const u8) std.mem.Allocator.Error!void {
        try self.reserveAs(name, .input);
    }

    fn reserveSelected(self: *NamespaceHolderReservations, name: []const u8) !void {
        try self.reserveAs(name, .selected);
    }

    pub fn reserveDerived(self: *NamespaceHolderReservations, name: []const u8) !void {
        try self.reserveAs(name, .derived);
    }

    fn reserveAs(self: *NamespaceHolderReservations, name: []const u8, role: NameRole) std.mem.Allocator.Error!void {
        if (self.holders_only and !canCollide(name)) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.names.getPtr(name)) |existing| {
            if (@backingInt(role) < @backingInt(existing.*)) existing.* = role;
            return;
        }
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.names.put(self.allocator, owned, role);
    }

    /// Snapshot actual selected names, including unified nested Phase B output.
    /// Source names reserve allocation only; no identity is recovered by text.
    pub fn seed(self: *NamespaceHolderReservations, linker: anytype) !void {
        try self.seedInputs(linker, .every_name);
    }

    /// `seed` for output that only allocates namespace holders. A source name of another
    /// shape cannot collide with one, so a rebuild need not collect it again.
    pub fn seedHolderNames(self: *NamespaceHolderReservations, linker: anytype) !void {
        try self.seedInputs(linker, .holder_names);
    }

    /// The names that a namespace holder can collide with, and no others. This is all that
    /// output without a cache needs: only a cache key depends on the rest.
    pub fn seedCollisions(self: *NamespaceHolderReservations, linker: anytype) !void {
        self.holders_only = true;
        try self.seedInputs(linker, .holder_names);
    }

    /// `seedCollisions` for one of many outputs. `program` is the part that is the same for all.
    pub fn seedChunk(self: *NamespaceHolderReservations, linker: anytype, program: *const ProgramNames) !void {
        self.holders_only = true;
        try self.seedSelected(linker);
        for (program.names) |name| try self.reserve(name);
    }

    /// What a name in some output can collide with in the source of the whole program. Emission
    /// does not change it, and a program has many files, so all outputs share one collection.
    pub const ProgramNames = struct {
        arena: std.heap.ArenaAllocator,
        names: []const []const u8,

        pub fn init(allocator: std.mem.Allocator, io: ?std.Io, linker: anytype) !ProgramNames {
            var arena = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();
            const graph = linker.graph;
            var modules: std.ArrayList(*Module) = .empty;
            defer modules.deinit(allocator);
            var it = graph.modulesIterator();
            while (it.next()) |module| {
                const mutable: *Module = @constCast(module);
                // In the order of the modules, and not on the threads.
                if (mutable.semantic) |*semantic| _ = semantic.captureOwnerToken();
                try modules.append(allocator, mutable);
            }
            const work: Work = .{ .allocator = allocator, .modules = modules.items };
            @import("../graph/module_workers.zig").forEach(io, graph.runtime.parallelism(graph.max_threads), modules.items.len, &work, Work.step);

            var unique: std.StringHashMapUnmanaged(void) = .empty;
            const a = arena.allocator();
            var globals = linker.reserved_globals.keyIterator();
            while (globals.next()) |name| if (canCollide(name.*)) try unique.put(a, try a.dupe(u8, name.*), {});
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            for (modules.items) |module| {
                for (try holderNames(module, scratch.allocator())) |name| try unique.put(a, try a.dupe(u8, name), {});
                for ([_]?[]const u8{ module.getInitName(null), module.getExportsName(null), module.getRequireName(null) }) |name| {
                    if (name) |value| if (canCollide(value)) try unique.put(a, try a.dupe(u8, value), {});
                }
            }
            const names = try a.alloc([]const u8, unique.count());
            var keys = unique.keyIterator();
            for (names) |*name| name.* = keys.next().?.*;
            return .{ .arena = arena, .names = names };
        }

        pub fn deinit(self: *ProgramNames) void {
            self.arena.deinit();
        }

        /// Lets each module remember its names. What fails here is asked for again afterwards.
        const Work = struct {
            allocator: std.mem.Allocator,
            modules: []const *Module,

            fn step(self: *const Work, index: usize) void {
                if (self.modules[index].parse_arena == null) return;
                var scratch = std.heap.ArenaAllocator.init(self.allocator);
                defer scratch.deinit();
                _ = holderNames(self.modules[index], scratch.allocator()) catch return;
            }
        };
    };

    fn seedInputs(self: *NamespaceHolderReservations, linker: anytype, inputs: enum { every_name, holder_names }) !void {
        try self.seedSelected(linker);
        var globals = linker.reserved_globals.keyIterator();
        while (globals.next()) |name| try self.reserve(name.*);
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        var modules = linker.graph.modulesIterator();
        while (modules.next()) |module| {
            switch (inputs) {
                .every_name => try visitSourceNames(module, scratch.allocator(), self, reserve),
                .holder_names => for (try holderNames(@constCast(module), scratch.allocator())) |name| try self.reserve(name),
            }
            for ([_]?[]const u8{ module.getInitName(null), module.getExportsName(null), module.getRequireName(null) }) |name| {
                if (name) |value| try self.reserveSelected(value);
            }
        }
    }

    /// The names that the linker has chosen for the output that is written now.
    fn seedSelected(self: *NamespaceHolderReservations, linker: anytype) !void {
        self.is_seeded = true;
        self.root = linker.graph.entry_dir;
        var selected = linker.rename_table.map.valueIterator();
        while (selected.next()) |name| try self.reserveSelected(name.*);
        if (linker.unified_result) |*result| {
            var nested = result.renames.valueIterator();
            while (nested.next()) |name| try self.reserveSelected(name.*);
            for (result.table.texts.items) |name| try self.reserveSelected(name);
        }
        var imports = linker.consumer_import_local.valueIterator();
        while (imports.next()) |targets| {
            var values = targets.valueIterator();
            while (values.next()) |target| {
                if (target.role == .binding) try self.reserveSelected(target.text);
            }
        }
        try self.reserveSharedNamespaces(linker);
    }

    /// Every name a module declares, reads or mentions in code it passes to `eval`.
    fn visitSourceNames(module: anytype, scratch: std.mem.Allocator, context: anytype, comptime visit: fn (@TypeOf(context), []const u8) std.mem.Allocator.Error!void) !void {
        const sem = module.semantic orelse return;
        for (sem.scope_maps) |scope| {
            var names = scope.keyIterator();
            while (names.next()) |name| try visit(context, name.*);
        }
        var unresolved = sem.unresolved_references.keyIterator();
        while (unresolved.next()) |name| try visit(context, name.*);
        const ast = if (module.ast) |*value| value else return;
        const EvalSource = struct {
            allocator: std.mem.Allocator,
            ast: *const @import("../../../parser/ast.zig").Ast,
            scopes: []const @import("../../../semantic/scope.zig").Scope,
            semantic_editor: ?@import("../../../semantic/editor.zig").SemanticEditor = null,
        };
        var source: EvalSource = .{ .allocator = scratch, .ast = ast, .scopes = sem.scopes };
        var eval_names: std.StringHashMapUnmanaged(void) = .empty;
        try @import("../../../transformer/es_helpers.zig").collectDynamicEvalReservedNames(&source, &eval_names, scratch);
        var names = eval_names.keyIterator();
        while (names.next()) |name| try visit(context, name.*);
    }

    const HolderNameList = struct {
        allocator: std.mem.Allocator,
        names: std.ArrayList([]const u8) = .empty,

        fn add(self: *HolderNameList, name: []const u8) std.mem.Allocator.Error!void {
            if (canCollide(name)) try self.names.append(self.allocator, try self.allocator.dupe(u8, name));
        }
    };

    /// The source names of `module` that a name in the output can collide with. The module
    /// remembers them.
    fn holderNames(module: *@import("../graph/module.zig").Module, scratch: std.mem.Allocator) ![]const []const u8 {
        const HolderNames = @import("../graph/module.zig").HolderNames;
        const state = HolderNames.State.capture(module) orelse return &.{};
        if (module.holder_names) |known| if (std.meta.eql(known.state, state)) return known.names;
        const arena = module.parse_arena orelse {
            var temporary: HolderNameList = .{ .allocator = scratch };
            try visitSourceNames(module, scratch, &temporary, HolderNameList.add);
            return temporary.names.items;
        };
        var list: HolderNameList = .{ .allocator = arena.allocator() };
        try visitSourceNames(module, scratch, &list, HolderNameList.add);
        module.holder_names = .{ .state = state, .names = list.names.items };
        return list.names.items;
    }

    /// Restoring cached modules adds shared namespace objects after `seed`. Everything
    /// else `seed` reads is fixed during emission.
    pub fn reserveSharedNamespaces(self: *NamespaceHolderReservations, linker: anytype) !void {
        const mutable = @constCast(linker);
        mutable.ns_cache_mutex.lock();
        defer mutable.ns_cache_mutex.unlock();
        var shared = linker.ns_shared_var_names.keyIterator();
        while (shared.next()) |name| try self.reserveDerived(name.*);
    }

    pub fn contains(self: *NamespaceHolderReservations, name: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.names.contains(name);
    }

    /// Cache invalidation only. Capture before workers allocate any holder.
    /// Commutative key folding makes hash-map insertion order irrelevant.
    pub fn initialFingerprint(self: *NamespaceHolderReservations) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var digest: u64 = 0;
        var input_count: u64 = 0;
        var entries = self.names.iterator();
        while (entries.next()) |entry| {
            if (entry.value_ptr.* == .derived) continue;
            input_count += 1;
            digest ^= std.hash.Wyhash.hash(0x4e53484f4c444552, entry.key_ptr.*);
        }
        return std.hash.Wyhash.hash(input_count, std.mem.asBytes(&digest));
    }

    /// `initialFingerprint` of the names that can change what a module's own emission
    /// writes: the output names chosen by the linker, and those a holder could collide
    /// with. Declaring an ordinary local in one file must not re-emit every other file.
    pub fn emissionFingerprint(self: *NamespaceHolderReservations) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        var digest: u64 = 0;
        var count: u64 = 0;
        var entries = self.names.iterator();
        while (entries.next()) |entry| {
            const relevant = switch (entry.value_ptr.*) {
                .selected => true,
                .input => isHolderSpelling(entry.key_ptr.*),
                .derived => false,
            };
            if (!relevant) continue;
            count += 1;
            digest ^= std.hash.Wyhash.hash(0x4e53484f4c444552, entry.key_ptr.*);
        }
        return std.hash.Wyhash.hash(count, std.mem.asBytes(&digest));
    }

    /// Every holder is spelled `{base}_ns`, `{base}_ns_{rank}`, or by `ownerBase` and
    /// `sharedOwnerBase` below.
    fn isHolderSpelling(name: []const u8) bool {
        return std.mem.indexOf(u8, name, "_ns") != null or std.mem.startsWith(u8, name, "_zntc_");
    }

    /// Whether a name can be in the way of one that is taken from here: a holder, or the variable
    /// for the folder of the workers. That one is compared without escapes, so a name with an
    /// escape counts, too.
    fn canCollide(name: []const u8) bool {
        return isHolderSpelling(name) or std.mem.startsWith(u8, name, worker_base_name) or
            std.mem.indexOfScalar(u8, name, '\\') != null;
    }

    /// Atomically reserves a fresh holder, returning a separate caller-owned name.
    /// A same-target cache hit must reuse its prior allocation instead of calling this.
    pub fn allocate(self: *NamespaceHolderReservations, caller_allocator: std.mem.Allocator, importer: []const u8, target: []const u8) ![]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const owner = try ownerBase(caller_allocator, self.root, importer, target);
        defer caller_allocator.free(owner);
        var suffix: u32 = 1;
        while (true) : (suffix += 1) {
            const candidate = if (suffix == 1)
                try caller_allocator.dupe(u8, owner)
            else
                try std.fmt.allocPrint(caller_allocator, "{s}_{d}", .{ owner, suffix });
            errdefer caller_allocator.free(candidate);
            if (self.names.contains(candidate)) {
                caller_allocator.free(candidate);
                continue;
            }
            const reserved = try self.allocator.dupe(u8, candidate);
            errdefer self.allocator.free(reserved);
            try self.names.put(self.allocator, reserved, .derived);
            return candidate;
        }
    }
};

/// The name of the holder for `target` in `importer`: a hash of both paths from `root`. It is
/// short, stays the same in another folder, and does not depend on the order of the modules.
/// `allocate` separates owners with the same hash.
pub fn ownerBase(a: std.mem.Allocator, root: []const u8, importer: []const u8, target: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "_zntc_ns_{x:0>12}", .{try hashPaths(a, root, &.{ importer, target })});
}

/// Shared collision fallback occupies a family disjoint from every pretty
/// `{base}_ns[_rank]` name.
pub fn sharedOwnerBase(a: std.mem.Allocator, root: []const u8, target: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "_zntc_shared_{x:0>12}", .{try hashPaths(a, root, &.{target})});
}

fn hashPaths(a: std.mem.Allocator, root: []const u8, paths: []const []const u8) !u48 {
    var hash = std.hash.Wyhash.init(0);
    for (paths) |path| {
        const local = try @import("build_path.zig").fromRoot(a, root, path);
        defer a.free(local);
        hash.update(local);
        hash.update(&.{0});
    }
    return @truncate(hash.final());
}

test "namespace holder hygiene reservation owns source and selected names independently" {
    const a = std.testing.allocator;
    var reservations = NamespaceHolderReservations.init(a);
    defer reservations.deinit();
    const base = try ownerBase(a, "", "m", "t");
    defer a.free(base);
    const source = try a.dupe(u8, base);
    try reservations.reserve(source);
    @memset(source, 0xaa);
    a.free(source);
    const next = try std.fmt.allocPrint(a, "{s}_2", .{base});
    defer a.free(next);
    try reservations.reserve(next); // independently selected nested output binding
    const first = try reservations.allocate(a, "m", "t");
    defer a.free(first);
    try std.testing.expect(std.mem.startsWith(u8, first, base) and std.mem.endsWith(u8, first, "_3"));
    const second = try reservations.allocate(a, "m", "t");
    defer a.free(second);
    try std.testing.expect(std.mem.startsWith(u8, second, base) and std.mem.endsWith(u8, second, "_4"));
    try std.testing.expect(first.ptr != second.ptr);
}

test "namespace holder hygiene reservation separates allocators and deterministic owners" {
    const caller = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(caller);
    defer arena.deinit();
    var first = NamespaceHolderReservations.init(arena.allocator());
    defer first.deinit();
    var reverse = NamespaceHolderReservations.init(arena.allocator());
    defer reverse.deinit();
    const base = try ownerBase(caller, "", "m", "t");
    defer caller.free(base);
    const other = try ownerBase(caller, "", "n", "t");
    defer caller.free(other);
    try first.reserve(base);
    try reverse.reserve(base);
    const a = try first.allocate(caller, "m", "t");
    defer caller.free(a);
    const b = try first.allocate(caller, "n", "t");
    defer caller.free(b);
    const rb = try reverse.allocate(caller, "n", "t");
    defer caller.free(rb);
    const ra = try reverse.allocate(caller, "m", "t");
    defer caller.free(ra);
    try std.testing.expectEqualStrings(a, ra);
    try std.testing.expectEqualStrings(b, rb);
    try std.testing.expect(std.mem.startsWith(u8, a, base) and std.mem.endsWith(u8, a, "_2"));
    try std.testing.expectEqualStrings(other, b);
    try std.testing.expect(a.ptr != ra.ptr);
}

test "namespace holder hygiene reservation allocation failure retains owned keys" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            var reservations = NamespaceHolderReservations.init(a);
            defer reservations.deinit();
            const base = try ownerBase(a, "", "m", "t");
            defer a.free(base);
            try reservations.reserve(base);
            const name = try reservations.allocate(a, "m", "t");
            defer a.free(name);
            try std.testing.expect(std.mem.startsWith(u8, name, base) and std.mem.endsWith(u8, name, "_2"));
        }
    }.run, .{});
}

test "namespace holder hygiene reservation fingerprint freezes cache authority before allocation" {
    const a = std.testing.allocator;
    var left = NamespaceHolderReservations.init(a);
    defer left.deinit();
    var right = NamespaceHolderReservations.init(a);
    defer right.deinit();
    try left.reserve("source");
    try left.reserve("selected");
    try right.reserve("selected");
    try right.reserve("source");
    const immutable = left.initialFingerprint();
    try std.testing.expectEqual(immutable, right.initialFingerprint());
    const generated = try left.allocate(a, "/source/a.mjs", "/source/dep.mjs");
    defer a.free(generated);
    try std.testing.expectEqual(immutable, left.initialFingerprint());
    try right.reserve("new_source_binding");
    try std.testing.expect(immutable != right.initialFingerprint());
}

test "namespace holder emission fingerprint ignores names no output depends on" {
    const a = std.testing.allocator;
    var names = NamespaceHolderReservations.init(a);
    defer names.deinit();
    try names.reserve("local");
    try names.reserveSelected("renamed$1");
    const before = names.emissionFingerprint();
    const all = names.initialFingerprint();
    try names.reserve("another_local");
    try std.testing.expectEqual(before, names.emissionFingerprint());
    try std.testing.expect(all != names.initialFingerprint());

    // Each of these can change the text of a module that did not change itself.
    try names.reserveSelected("local");
    const selected = names.emissionFingerprint();
    try std.testing.expect(before != selected);
    for ([_][]const u8{ "dep_ns", "dep_ns_2", "_zntc_ns_0123456789ab", "_zntc_shared_0123456789ab" }) |holder| {
        const previous = names.emissionFingerprint();
        try names.reserve(holder);
        try std.testing.expect(previous != names.emissionFingerprint());
    }
    const owner = try ownerBase(a, "", "m", "t");
    defer a.free(owner);
    const shared = try sharedOwnerBase(a, "", "t");
    defer a.free(shared);
    try std.testing.expect(NamespaceHolderReservations.isHolderSpelling(owner) and NamespaceHolderReservations.isHolderSpelling(shared));
}

test "namespace holder names tell owners apart and do not tell where the project is" {
    const a = std.testing.allocator;
    const baseline = try ownerBase(a, "/a", "/a/entry.mjs", "/x/dep.mjs");
    defer a.free(baseline);
    const owners = [_][2][]const u8{
        .{ "/b/entry.mjs", "/x/dep.mjs" },
        .{ "/a/entry.mjs", "/y/dep.mjs" },
        .{ "/a/entry.mjs", "/x/dep.js" },
        .{ "/a/entry.mjs", "/x/dep.mts" },
        .{ "/π/entry.mjs", "/😀/dep.mjs" },
    };
    for (owners) |owner| {
        const other = try ownerBase(a, "/a", owner[0], owner[1]);
        defer a.free(other);
        try std.testing.expect(!std.mem.eql(u8, baseline, other));
    }
    const moved = try ownerBase(a, "/home/me/a", "/home/me/a/entry.mjs", "/home/me/x/dep.mjs");
    defer a.free(moved);
    try std.testing.expectEqualStrings(baseline, moved);
    const first = try sharedOwnerBase(a, "/", "/a/dep.mjs");
    defer a.free(first);
    const second = try sharedOwnerBase(a, "/", "/b/dep.mjs");
    defer a.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expect(std.mem.indexOf(u8, first, "_ns") == null);
}

test "namespace holder hygiene input provenance dominates a same-spelled derived name" {
    const a = std.testing.allocator;
    var derived_first = NamespaceHolderReservations.init(a);
    defer derived_first.deinit();
    var input_first = NamespaceHolderReservations.init(a);
    defer input_first.deinit();
    const empty = derived_first.initialFingerprint();
    try derived_first.reserveDerived("dep_ns");
    try std.testing.expectEqual(empty, derived_first.initialFingerprint());
    try derived_first.reserve("dep_ns");
    const promoted = derived_first.initialFingerprint();
    try std.testing.expect(promoted != empty);
    try input_first.reserve("dep_ns");
    try input_first.reserveDerived("dep_ns");
    try std.testing.expectEqual(promoted, input_first.initialFingerprint());
    try std.testing.expectEqual(@as(usize, 1), derived_first.names.count());
    try std.testing.expectEqual(@as(usize, 1), input_first.names.count());
}

test "a reservation for holders alone keeps the names that a holder could take" {
    var reservations = NamespaceHolderReservations.init(std.testing.allocator);
    defer reservations.deinit();
    reservations.holders_only = true;
    for ([_][]const u8{ "dep_ns", "dep_ns_2", "_zntc_shared_0123", "dep", "ns", "exports_dep" }) |name| try reservations.reserve(name);
    try reservations.reserveSelected("other_ns");
    for ([_][]const u8{ "dep_ns", "dep_ns_2", "_zntc_shared_0123", "other_ns" }) |name| try std.testing.expect(reservations.contains(name));
    try std.testing.expectEqual(@as(u32, 4), reservations.names.count());
}
