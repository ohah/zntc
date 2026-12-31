//! Names for the variables inside of the functions of one file.
//!
//! A scope takes the shortest names that nothing it refers to has: a parameter may be called `e`
//! although a variable of the file is, too, as long as the function does not read that one. In
//! each scope the names go out in the order of the declarations, so that most functions of a file
//! start with the same text, which compresses well.

const std = @import("std");
const mangler = @import("mangler.zig");
const Scope = @import("../semantic/scope.zig").Scope;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const Symbol = @import("../semantic/symbol.zig").Symbol;

/// The names in the order in which they are given out, each with its number. Shared by all files
/// of an output.
pub const Table = struct {
    allocator: std.mem.Allocator,
    /// Names that no file may give to a variable of its own.
    reserved: ?*const std.StringHashMapUnmanaged(void),
    /// As many as were looked at.
    texts: std.ArrayListUnmanaged([]const u8) = .empty,
    free: std.ArrayListUnmanaged(bool) = .empty,
    /// Per number the last file and the last scope that must not use it.
    file_marks: std.ArrayListUnmanaged(u32) = .empty,
    scope_marks: std.ArrayListUnmanaged(u32) = .empty,
    file: u32 = 0,
    scope: u32 = 0,

    pub fn deinit(self: *Table) void {
        for (self.texts.items) |text| self.allocator.free(text);
        self.texts.deinit(self.allocator);
        self.free.deinit(self.allocator);
        self.file_marks.deinit(self.allocator);
        self.scope_marks.deinit(self.allocator);
    }

    fn ensureMarks(self: *Table, count: usize) !void {
        if (self.file_marks.items.len >= count) return;
        try self.file_marks.appendNTimes(self.allocator, 0, count - self.file_marks.items.len);
        try self.scope_marks.appendNTimes(self.allocator, 0, count - self.scope_marks.items.len);
    }

    /// No scope of the current file gets `name`. A name of another form is never given out.
    fn keepFromFile(self: *Table, name: []const u8) !void {
        const number = mangler.base54Number(name) orelse return;
        if (number >= SMALL) return;
        try self.ensureMarks(number + 1);
        self.file_marks.items[number] = self.file;
    }

    fn keepFromScope(self: *Table, number: u32) !void {
        if (number >= SMALL) return;
        try self.ensureMarks(number + 1);
        self.scope_marks.items[number] = self.scope;
    }

    fn available(self: *Table, number: u32) !bool {
        try self.ensureMarks(number + 1);
        while (self.texts.items.len <= number) {
            var buf: [8]u8 = undefined;
            const text = try self.allocator.dupe(u8, mangler.base54(@intCast(self.texts.items.len), &buf));
            errdefer self.allocator.free(text);
            try self.free.append(self.allocator, !mangler.isReservedOrGlobal(text) and
                (self.reserved == null or !self.reserved.?.contains(text)));
            try self.texts.append(self.allocator, text);
        }
        return self.free.items[number] and self.file_marks.items[number] != self.file and self.scope_marks.items[number] != self.scope;
    }

    /// Names of up to three characters. No scope has more variables.
    const SMALL = 54 + 54 * 64 + 54 * 64 * 64;
};

/// A variable of the file, or an imported one, and a name that stands for it in the output. A
/// namespace has one for each member that is read.
pub const Outer = struct { symbol: u32, name: []const u8 };
/// A class declaration has one name for two symbols: the one around it and the one in its body.
pub const ClassName = struct { inner: u32, outer: u32 };

pub const Input = struct {
    scopes: []const Scope,
    symbols: []const Symbol,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    references: []const @import("../semantic/symbol.zig").Reference,
    /// Symbols that this pass does not name.
    skip: std.DynamicBitSet,
    /// Symbols that share a name in the source because the language connects them. They keep it.
    native: ?std.DynamicBitSet = null,
    /// Names of some of them. The other names are in `reserved`.
    outer: []const Outer = &.{},
    class_names: []const ClassName = &.{},
    /// Names that no variable of this file may get.
    reserved: ?*const std.StringHashMapUnmanaged(void) = null,
    preserve_jsx_components: bool = false,
    /// False when `let` and `const` are written as `var`.
    block_scopes: bool = true,
    /// False when code can still move into other scopes: then no variable gets the name of a
    /// variable around it.
    references_are_final: bool = true,
};

pub const NONE = std.math.maxInt(u32);

const Binding = struct {
    symbol: u32,
    refs: u32,
    fn byUse(_: void, a: Binding, b: Binding) bool {
        return if (a.refs != b.refs) a.refs > b.refs else a.symbol < b.symbol;
    }
    fn byDeclaration(_: void, a: Binding, b: Binding) bool {
        return a.symbol < b.symbol;
    }
};

const Hoisted = struct { number: u32, captured: bool };

const Namer = struct {
    arena: std.mem.Allocator,
    table: *Table,
    input: Input,
    /// Per symbol the number of its name.
    numbers: []u32,
    /// Per scope the symbols from around it that something in it refers to.
    used_offsets: []u32 = &.{},
    used: []u32 = &.{},
    /// Per symbol the first of its entries in `input.outer`, and per entry the next one.
    outer_first: []u32 = &.{},
    outer_next: []u32 = &.{},
    outer_numbers: []u32 = &.{},
    /// Symbols with a use that no reference describes. Nothing inside of their scope has their name.
    unsure: std.DynamicBitSetUnmanaged = .{},
    any_unsure: bool = false,
    /// Symbols that a function inside of theirs refers to.
    captured: std.DynamicBitSetUnmanaged = .{},
    /// Per function the names of the variables that stand in its blocks but belong to it.
    hoisted: std.AutoHashMapUnmanaged(u32, std.ArrayListUnmanaged(Hoisted)) = .empty,
    own: std.ArrayListUnmanaged(Binding) = .empty,
    pool: std.ArrayListUnmanaged(u32) = .empty,

    fn isNative(self: *const Namer, symbol: usize) bool {
        return if (self.input.native) |native| native.isSet(symbol) else false;
    }

    fn parentOf(self: *const Namer, scope: u32) ?u32 {
        const parent = self.input.scopes[scope].parent;
        return if (parent.isNone() or parent.toIndex() >= self.input.scopes.len) null else @intCast(parent.toIndex());
    }

    /// Collects for each scope what it refers to. A variable counts in every scope between its
    /// use, or a declaration of it, and the scope it belongs to.
    fn collectUses(self: *Namer) !void {
        const input = self.input;
        const symbol_count = input.symbols.len;
        const twin = try self.arena.alloc(u32, if (input.class_names.len == 0) 0 else symbol_count);
        @memset(twin, NONE);
        for (input.class_names) |pair| if (pair.inner < symbol_count and pair.outer < symbol_count) {
            twin[pair.inner] = pair.outer;
        };
        // The scopes of the references, grouped by symbol.
        const offsets = try self.arena.alloc(u32, symbol_count + 1);
        @memset(offsets, 0);
        const read_counts = try self.arena.alloc(u32, symbol_count);
        @memset(read_counts, 0);
        const count = struct {
            fn f(o: []u32, t: []const u32, symbol: usize) void {
                o[symbol + 1] += 1;
                if (t.len != 0 and t[symbol] != NONE) o[t[symbol] + 1] += 1;
            }
        }.f;
        for (input.references) |reference| {
            const symbol: usize = @backingInt(reference.symbol_id);
            if (symbol >= symbol_count or reference.scope_id.isNone()) continue;
            count(offsets, twin, symbol);
            if (!reference.flags.declare) read_counts[symbol] += 1;
        }
        for (input.symbols, 0..) |symbol, i| if (!symbol.origin_scope.isNone()) count(offsets, twin, i);
        for (1..offsets.len) |i| offsets[i] += offsets[i - 1];
        const rows = try self.arena.alloc(u32, offsets[symbol_count]);
        const next = try self.arena.dupe(u32, offsets[0..symbol_count]);
        const put = struct {
            fn f(r: []u32, n: []u32, t: []const u32, symbol: usize, scope: u32) void {
                r[n[symbol]] = scope;
                n[symbol] += 1;
                if (t.len != 0 and t[symbol] != NONE) {
                    r[n[t[symbol]]] = scope;
                    n[t[symbol]] += 1;
                }
            }
        }.f;
        for (input.references) |reference| {
            const symbol: usize = @backingInt(reference.symbol_id);
            if (symbol >= symbol_count or reference.scope_id.isNone()) continue;
            put(rows, next, twin, symbol, @backingInt(reference.scope_id));
        }
        for (input.symbols, 0..) |symbol, i| if (!symbol.origin_scope.isNone()) put(rows, next, twin, i, @backingInt(symbol.origin_scope));

        self.unsure = try std.DynamicBitSetUnmanaged.initEmpty(self.arena, symbol_count);
        for (input.symbols, 0..) |symbol, i| {
            if (input.references_are_final and read_counts[i] >= symbol.reference_count) continue;
            self.unsure.set(i);
            self.any_unsure = true;
        }

        self.captured = try std.DynamicBitSetUnmanaged.initEmpty(self.arena, symbol_count);
        const Use = struct { scope: u32, symbol: u32 };
        var uses: std.ArrayListUnmanaged(Use) = .empty;
        const seen = try self.arena.alloc(u32, input.scopes.len);
        @memset(seen, NONE);
        for (input.symbols, 0..) |symbol, i| {
            const home: u32 = if (symbol.scope_id.isNone()) 0 else @backingInt(symbol.scope_id);
            for (rows[offsets[i]..offsets[i + 1]]) |from| {
                var scope: ?u32 = if (from < input.scopes.len) from else null;
                while (scope) |at| : (scope = self.parentOf(at)) {
                    if (at == home or at == 0 or seen[at] == i) break;
                    seen[at] = @intCast(i);
                    if (input.scopes[at].kind.isVarScope()) self.captured.set(i);
                    try uses.append(self.arena, .{ .scope = at, .symbol = @intCast(i) });
                }
            }
        }
        self.used_offsets = try self.arena.alloc(u32, input.scopes.len + 1);
        @memset(self.used_offsets, 0);
        for (uses.items) |use| self.used_offsets[use.scope + 1] += 1;
        for (1..self.used_offsets.len) |i| self.used_offsets[i] += self.used_offsets[i - 1];
        self.used = try self.arena.alloc(u32, uses.items.len);
        // The deduplication marks are dead. Reuse the same per-scope rows
        // as cursors when placing symbols into their scope ranges.
        const fill = seen;
        @memcpy(fill, self.used_offsets[0..input.scopes.len]);
        for (uses.items) |use| {
            self.used[fill[use.scope]] = use.symbol;
            fill[use.scope] += 1;
        }
    }

    fn keepUsed(self: *Namer, scope: u32) !void {
        for (self.used[self.used_offsets[scope]..self.used_offsets[scope + 1]]) |symbol| {
            if (self.numbers[symbol] != NONE) try self.table.keepFromScope(self.numbers[symbol]);
            var entry = self.outer_first[symbol];
            while (entry != NONE) : (entry = self.outer_next[entry]) try self.table.keepFromScope(self.outer_numbers[entry]);
        }
    }

    const Kinds = enum { all, vars, parameters, unsure };

    fn keepBindings(self: *Namer, scope: u32, kinds: Kinds) !void {
        if (scope >= self.input.scope_maps.len) return;
        var it = self.input.scope_maps[scope].valueIterator();
        while (it.next()) |symbol| {
            if (symbol.* >= self.numbers.len or self.numbers[symbol.*] == NONE) continue;
            switch (kinds) {
                .all => {},
                .vars => if (self.input.symbols[symbol.*].kind != .variable_var) continue,
                .parameters => if (self.input.symbols[symbol.*].kind != .parameter) continue,
                .unsure => if (!self.unsure.isSet(symbol.*)) continue,
            }
            try self.table.keepFromScope(self.numbers[symbol.*]);
        }
    }

    /// Whether a variable of a block belongs to the function around it in the output.
    fn isHoisted(self: *const Namer, symbol: *const Symbol, scope: Scope) bool {
        if (scope.kind.isVarScope() or symbol.kind == .catch_binding) return false;
        // In sloppy code a function in a block also sets a variable of the function around it,
        // unless the name means something else on the way.
        return !self.input.block_scopes or symbol.kind == .variable_var or (symbol.decl_flags.is_function and !scope.is_strict);
    }

    /// The names between a block and the function around it that a variable of the block has to
    /// differ from.
    fn keepUpToFunction(self: *Namer, index: u32, any_hoisted: bool, any_captured: bool) !void {
        var around = self.parentOf(index);
        while (around) |at| : (around = self.parentOf(at)) {
            // A `var` can stand anywhere in its function, and the references do not always say
            // where. `let e; { var e }` is an error, and in `catch (e) { var e = 1 }` the `var`
            // sets the other one.
            const kinds: Kinds = if (any_hoisted or !self.input.block_scopes) .all else .vars;
            try self.keepBindings(at, kinds);
            if (at == 0) for (self.input.outer, self.outer_numbers) |outer, number| {
                if (kinds == .all or self.input.symbols[outer.symbol].kind == .variable_var) try self.table.keepFromScope(number);
            };
            // One that belongs to the function hides what the function refers to.
            if (any_hoisted) try self.keepUsed(at);
            if (!self.input.scopes[at].kind.isVarScope()) continue;
            if (!any_hoisted) return;
            // Blocks that follow each other can share a variable, unless a function keeps it.
            if (self.hoisted.get(at)) |names| for (names.items) |name| {
                if (any_captured or name.captured) try self.table.keepFromScope(name.number);
            };
            return;
        }
    }

    /// The variable whose `var e = 1` in `catch (e) { ... }` sets the caught value. Both need one name.
    fn variableOfCatch(self: *const Namer, clause: u32, name: []const u8) ?u32 {
        var function = self.parentOf(clause) orelse return null;
        while (!self.input.scopes[function].kind.isVarScope()) function = self.parentOf(function) orelse return null;
        if (function >= self.input.scope_maps.len) return null;
        const variable: u32 = @intCast(self.input.scope_maps[function].get(name) orelse return null);
        if (variable >= self.input.symbols.len or self.input.symbols[variable].kind != .variable_var) return null;
        // Code that was moved into the clause can read the variable itself.
        for (self.input.references) |reference| {
            if (@backingInt(reference.symbol_id) != variable or reference.flags.declare or reference.scope_id.isNone()) continue;
            var scope: ?u32 = @backingInt(reference.scope_id);
            while (scope) |at| : (scope = self.parentOf(at)) if (at == clause) return null;
        }
        return variable;
    }

    /// The number of a name that was given out already, also to a variable of the file. `NONE` when
    /// it is still `source_name`.
    fn numberOf(self: *const Namer, symbol: u32, source_name: []const u8) u32 {
        const entry = self.outer_first[symbol];
        if (self.numbers[symbol] != NONE or entry == NONE) return self.numbers[symbol];
        return if (std.mem.eql(u8, self.input.outer[entry].name, source_name)) NONE else self.outer_numbers[entry];
    }

    /// The functions of a `switch` can be written in front of it, in a block that then holds the
    /// value to compare, too: `{ let f = ...; switch (value) { ... } }`.
    fn keepFromHead(self: *Namer, index: u32) !void {
        const around = self.parentOf(index) orelse return;
        try self.keepUsed(around);
        try self.keepBindings(around, .all);
        if (around == 0) for (self.outer_numbers) |number| try self.table.keepFromScope(number);
    }

    fn rememberHoisted(self: *Namer, index: u32) !void {
        var function = index;
        while (!self.input.scopes[function].kind.isVarScope()) function = self.parentOf(function) orelse return;
        const entry = try self.hoisted.getOrPutValue(self.arena, function, .empty);
        for (self.own.items) |binding| try entry.value_ptr.append(self.arena, .{
            .number = self.numbers[binding.symbol],
            .captured = self.captured.isSet(binding.symbol) or self.unsure.isSet(binding.symbol),
        });
    }

    fn nameScope(self: *Namer, index: u32) !void {
        const input = self.input;
        const scope = input.scopes[index];
        self.own.items.len = 0;
        var has_parameter = false;
        var has_function = false;
        var any_hoisted = false;
        var any_captured = false;
        self.table.scope += 1;
        if (index < input.scope_maps.len) {
            var it = input.scope_maps[index].iterator();
            while (it.next()) |entry| {
                const symbol: u32 = @intCast(entry.value_ptr.*);
                if (symbol >= input.symbols.len) continue;
                const row = &input.symbols[symbol];
                if (row.kind == .parameter) has_parameter = true;
                if (row.decl_flags.is_function) has_function = true;
                if (input.skip.isSet(symbol) or self.isNative(symbol) or mangler.keepsName(row.*, entry.key_ptr.*, input.scopes)) continue;
                if (self.numbers[symbol] != NONE) {
                    try self.table.keepFromScope(self.numbers[symbol]);
                    continue;
                }
                if (row.kind == .catch_binding) if (self.variableOfCatch(index, entry.key_ptr.*)) |variable| {
                    const number = self.numberOf(variable, entry.key_ptr.*);
                    if (number != NONE) _ = try self.table.available(number);
                    self.numbers[symbol] = number;
                    continue;
                };
                try self.own.append(self.arena, .{ .symbol = symbol, .refs = row.reference_count });
                if (self.isHoisted(row, scope)) {
                    any_hoisted = true;
                    if (self.captured.isSet(symbol) or self.unsure.isSet(symbol)) any_captured = true;
                }
            }
        }
        if (self.own.items.len == 0) return;
        try self.keepUsed(index);
        if (self.any_unsure) {
            var around = self.parentOf(index);
            while (around) |at| : (around = self.parentOf(at)) try self.keepBindings(at, .unsure);
        }
        if (self.parentOf(index)) |parent| switch (input.scopes[parent].kind) {
            // `catch (e) { let e }` is an error.
            .catch_clause => try self.keepBindings(parent, .all),
            // The body of a function whose parameters have a scope of their own. A `var` there
            // starts with the value of the parameter of the same name.
            .function => if (scope.kind == .function and !has_parameter) try self.keepBindings(parent, .parameters),
            else => {},
        };
        if (!scope.kind.isVarScope()) try self.keepUpToFunction(index, any_hoisted, any_captured);
        if (scope.kind == .switch_block and scope.is_strict and has_function) try self.keepFromHead(index);
        try self.giveNames();
        if (any_hoisted) try self.rememberHoisted(index);
    }

    fn giveNames(self: *Namer) !void {
        const own = self.own.items;
        std.mem.sortUnstable(Binding, own, {}, Binding.byDeclaration);
        if (self.input.preserve_jsx_components) for (own) |binding| {
            if (!self.input.symbols[binding.symbol].requires_uppercase_first_char) continue;
            var number: u32 = 0;
            while (!try self.table.available(number) or !std.ascii.isUpper(self.table.texts.items[number][0])) number += 1;
            self.numbers[binding.symbol] = number;
            try self.table.keepFromScope(number);
        };
        const pool = &self.pool;
        pool.clearRetainingCapacity();
        var left: usize = 0;
        for (own) |binding| left += @intFromBool(self.numbers[binding.symbol] == NONE);
        if (left == 0) return;
        try pool.ensureTotalCapacity(self.arena, left);
        var number: u32 = 0;
        while (pool.items.len < left) : (number += 1) if (try self.table.available(number)) pool.appendAssumeCapacity(number);
        // Only when the names differ in length it matters who uses them more.
        if (lengthOf(pool.items[0]) != lengthOf(pool.items[left - 1])) {
            std.mem.sortUnstable(Binding, own, {}, Binding.byUse);
            var start: usize = 0;
            var at: usize = 0;
            var i: usize = 0;
            while (i < own.len) : (i += 1) {
                if (self.numbers[own[i].symbol] == NONE) {
                    if (lengthOf(pool.items[at]) != lengthOf(pool.items[at -| 1])) {
                        std.mem.sortUnstable(Binding, own[start..i], {}, Binding.byDeclaration);
                        start = i;
                    }
                    at += 1;
                }
            }
            std.mem.sortUnstable(Binding, own[start..], {}, Binding.byDeclaration);
        }
        var at: usize = 0;
        for (own) |binding| {
            if (self.numbers[binding.symbol] != NONE) continue;
            self.numbers[binding.symbol] = pool.items[at];
            at += 1;
        }
    }

    fn lengthOf(number: u32) u8 {
        return if (number < 54) 1 else if (number < 54 + 54 * 64) 2 else 3;
    }
};

/// Per symbol the number of its name in `table`, or `NONE`. Memory of `arena`.
pub fn assign(arena: std.mem.Allocator, table: *Table, input: Input, stats: *mangler.ManglerStats) ![]const u32 {
    const numbers = try arena.alloc(u32, input.symbols.len);
    try assignInto(arena, table, input, stats, numbers);
    return numbers;
}

/// Write directly into the caller's result, leaving only scratch data in the arena.
pub fn assignInto(arena: std.mem.Allocator, table: *Table, input: Input, stats: *mangler.ManglerStats, numbers: []u32) !void {
    std.debug.assert(numbers.len == input.symbols.len);
    var namer: Namer = .{ .arena = arena, .table = table, .input = input, .numbers = numbers };
    @memset(namer.numbers, NONE);
    table.file += 1;
    if (input.reserved) |names| {
        var it = names.keyIterator();
        while (it.next()) |name| try table.keepFromFile(name.*);
    }
    // The first outer entry also tells us whether a symbol already has a
    // name. Build the links once, before reserving the remaining spellings.
    namer.outer_first = try arena.alloc(u32, input.symbols.len);
    @memset(namer.outer_first, NONE);
    namer.outer_next = try arena.alloc(u32, input.outer.len);
    namer.outer_numbers = try arena.alloc(u32, input.outer.len);
    for (input.outer, 0..) |each, i| {
        namer.outer_numbers[i] = mangler.base54Number(each.name) orelse NONE;
        namer.outer_next[i] = namer.outer_first[each.symbol];
        namer.outer_first[each.symbol] = @intCast(i);
    }
    // Names that stay as they are, wherever they stand.
    for (input.scope_maps) |map| {
        var it = map.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* >= input.symbols.len) continue;
            const symbol = input.symbols[entry.value_ptr.*];
            if (namer.outer_first[entry.value_ptr.*] != NONE) continue;
            if (namer.isNative(entry.value_ptr.*) or mangler.keepsName(symbol, entry.key_ptr.*, input.scopes)) try table.keepFromFile(entry.key_ptr.*);
        }
    }
    try namer.collectUses();
    for (input.outer) |each| {
        // Nobody knows where it stands.
        if (namer.unsure.isSet(each.symbol)) try table.keepFromFile(each.name);
    }

    const children = try mangler.buildChildrenList(arena, input.scopes);
    var stack: std.ArrayListUnmanaged(u32) = .empty;
    try stack.append(arena, 0);
    while (stack.pop()) |scope| {
        try namer.nameScope(scope);
        var i = children.offsets[scope + 1];
        while (i > children.offsets[scope]) {
            i -= 1;
            try stack.append(arena, children.list[i]);
        }
    }
    table.scope += 1;
    stats.unsure = namer.unsure.count();
    stats.reserved_size = if (input.reserved) |names| names.count() else 0;
    for (namer.numbers) |number| {
        if (number == NONE or table.scope_marks.items[number] == table.scope) continue;
        table.scope_marks.items[number] = table.scope;
        stats.slot_count += 1;
        stats.slot_name_length_sum += table.texts.items[number].len;
        stats.name_counter_final = @max(stats.name_counter_final, number + 1);
    }
    for (0..@min(54, table.texts.items.len)) |number| {
        if (!table.free.items[number] or table.file_marks.items[number] == table.file) stats.reserved_skips_1char += 1;
    }
}
