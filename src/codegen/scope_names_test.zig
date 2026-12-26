const std = @import("std");
const scope_names = @import("scope_names.zig");
const mangler = @import("mangler.zig");
const Scope = @import("../semantic/scope.zig").Scope;
const ScopeKind = @import("../semantic/scope.zig").ScopeKind;
const Symbol = @import("../semantic/symbol.zig").Symbol;
const SymbolKind = @import("../semantic/symbol.zig").SymbolKind;
const Reference = @import("../semantic/symbol.zig").Reference;

/// A file made of scopes and variables. Scope 0 is the file.
const File = struct {
    arena: std.heap.ArenaAllocator,
    scopes: std.ArrayListUnmanaged(Scope) = .empty,
    symbols: std.ArrayListUnmanaged(Symbol) = .empty,
    maps: std.ArrayListUnmanaged(std.StringHashMapUnmanaged(usize)) = .empty,
    references: std.ArrayListUnmanaged(Reference) = .empty,
    outer: std.ArrayListUnmanaged(scope_names.Outer) = .empty,
    block_scopes: bool = true,

    fn init() !File {
        var file: File = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
        _ = try file.scope(null, .module);
        return file;
    }

    fn scope(self: *File, parent: ?u32, kind: ScopeKind) !u32 {
        const a = self.arena.allocator();
        try self.scopes.append(a, .{ .parent = if (parent) |p| @fromBackingInt(p) else .none, .kind = kind, .is_strict = true });
        try self.maps.append(a, .empty);
        return @intCast(self.scopes.items.len - 1);
    }

    fn variable(self: *File, name: []const u8, at: u32, kind: SymbolKind, uses: []const u32) !u32 {
        const a = self.arena.allocator();
        const id: u32 = @intCast(self.symbols.items.len);
        try self.symbols.append(a, .{
            .name = .{ .start = 0, .end = 0 },
            .synthetic_name = name,
            .scope_id = @fromBackingInt(at),
            .origin_scope = @fromBackingInt(at),
            .kind = kind,
            .decl_flags = kind.declFlags(),
            .declaration_span = .{ .start = 0, .end = 0 },
            .reference_count = @intCast(uses.len),
        });
        try self.maps.items[at].put(a, name, id);
        for (uses) |use| try self.references.append(a, .{ .node_index = .none, .scope_id = @fromBackingInt(use), .symbol_id = @fromBackingInt(id), .flags = .{ .read = true } });
        return id;
    }

    /// A variable of the file, which has `name` in the output.
    fn outside(self: *File, name: []const u8, uses: []const u32) !u32 {
        const id = try self.variable(name, 0, .variable_const, uses);
        try self.outer.append(self.arena.allocator(), .{ .symbol = id, .name = name });
        return id;
    }

    fn expect(self: *File, expected: []const ?[]const u8) !void {
        defer self.arena.deinit();
        const a = self.arena.allocator();
        var skip = try std.DynamicBitSet.initEmpty(a, self.symbols.items.len);
        for (self.symbols.items, 0..) |symbol, i| if (symbol.scope_id.toIndex() == 0) skip.set(i);
        var table: scope_names.Table = .{ .allocator = std.testing.allocator, .reserved = null };
        defer table.deinit();
        var stats: mangler.ManglerStats = .{};
        const numbers = try scope_names.assign(a, &table, .{
            .scopes = self.scopes.items,
            .symbols = self.symbols.items,
            .scope_maps = self.maps.items,
            .references = self.references.items,
            .skip = skip,
            .outer = self.outer.items,
            .block_scopes = self.block_scopes,
        }, &stats);
        try std.testing.expectEqual(expected.len, numbers.len);
        for (expected, numbers) |name, number| {
            if (name) |text| try std.testing.expectEqualStrings(text, table.texts.items[number]) else try std.testing.expectEqual(scope_names.NONE, number);
        }
    }
};

test "a function takes the name of a variable that it does not use" {
    var file = try File.init();
    const reader = try file.scope(0, .function);
    const other = try file.scope(0, .function);
    _ = try file.outside("e", &.{reader});
    _ = try file.outside("t", &.{other});
    _ = try file.variable("first", reader, .parameter, &.{reader});
    _ = try file.variable("second", reader, .parameter, &.{ reader, reader, reader });
    _ = try file.variable("only", other, .parameter, &.{other});
    try file.expect(&.{ null, null, "t", "n", "e" });
}

test "a use counts in every function around it" {
    var file = try File.init();
    const around = try file.scope(0, .function);
    const inside = try file.scope(around, .function);
    _ = try file.outside("e", &.{inside});
    const own = try file.variable("own", around, .variable_let, &.{});
    _ = own;
    _ = try file.variable("inner", inside, .variable_let, &.{inside});
    try file.expect(&.{ null, "t", "t" });
}

test "all names behind a namespace are kept free" {
    var file = try File.init();
    const reader = try file.scope(0, .function);
    const namespace = try file.outside("e", &.{reader});
    try file.outer.append(file.arena.allocator(), .{ .symbol = namespace, .name = "t" });
    try file.outer.append(file.arena.allocator(), .{ .symbol = namespace, .name = "r" });
    _ = try file.variable("one", reader, .parameter, &.{reader});
    _ = try file.variable("two", reader, .parameter, &.{reader});
    try file.expect(&.{ null, "n", "i" });
}

test "the whole file avoids a variable whose uses are not all known" {
    var file = try File.init();
    const other = try file.scope(0, .function);
    const read = try file.outside("e", &.{});
    file.symbols.items[read].reference_count = 1;
    _ = try file.variable("own", other, .parameter, &.{});
    try file.expect(&.{ null, "t" });
}

test "the shortest names go to the variables that are used most" {
    var file = try File.init();
    const many = try file.scope(0, .function);
    const a = file.arena.allocator();
    for (0..60) |i| _ = try file.variable(try std.fmt.allocPrint(a, "name{d}", .{i}), many, .variable_let, if (i == 58) &.{ many, many } else if (i < 10) &.{} else &.{many});
    defer file.arena.deinit();
    var skip = try std.DynamicBitSet.initEmpty(a, 60);
    _ = &skip;
    var table: scope_names.Table = .{ .allocator = std.testing.allocator, .reserved = null };
    defer table.deinit();
    var stats: mangler.ManglerStats = .{};
    const numbers = try scope_names.assign(a, &table, .{ .scopes = file.scopes.items, .symbols = file.symbols.items, .scope_maps = file.maps.items, .references = file.references.items, .skip = skip }, &stats);
    // Four of the unused ones and 50 others have one letter, in the order of the declarations.
    for (numbers, 0..) |number, i| try std.testing.expectEqual(i < 4 or i >= 10, number < 54);
    try std.testing.expectEqualStrings("e", table.texts.items[numbers[0]]);
    try std.testing.expectEqualStrings("a", table.texts.items[numbers[10 + 1]]);
    try std.testing.expectEqualStrings("ee", table.texts.items[numbers[4]]);
}

test "a var and a variable of a block differ" {
    var file = try File.init();
    const function = try file.scope(0, .function);
    const clause = try file.scope(function, .catch_clause);
    const body = try file.scope(clause, .block);
    _ = try file.variable("anywhere", function, .variable_var, &.{});
    _ = try file.variable("lexical", function, .variable_let, &.{});
    _ = try file.variable("error", clause, .catch_binding, &.{});
    _ = try file.variable("inBody", body, .variable_let, &.{});
    // `catch (e) { var e }` sets the parameter, and `catch (e) { let e }` is an error.
    try file.expect(&.{ "e", "t", "t", "n" });
}

test "functions in a switch leave the names of the compared value alone" {
    var file = try File.init();
    const function = try file.scope(0, .function);
    const cases = try file.scope(function, .switch_block);
    _ = try file.outside("t", &.{function});
    _ = try file.variable("value", function, .parameter, &.{function});
    const inner = try file.variable("inCase", cases, .function_decl, &.{cases});
    file.symbols.items[inner].decl_flags.is_function = true;
    // Written as `{ let inCase = ...; switch (value) { ... } }`.
    try file.expect(&.{ null, "e", "n" });
}

test "a caught value and the var that sets it have one name" {
    var file = try File.init();
    const function = try file.scope(0, .function);
    const clause = try file.scope(function, .catch_clause);
    const other = try file.scope(function, .catch_clause);
    _ = try file.variable("first", function, .variable_let, &.{});
    _ = try file.variable("error", function, .variable_var, &.{});
    // `catch (error) { var error = 1 }`
    _ = try file.variable("error", clause, .catch_binding, &.{clause});
    _ = try file.variable("reason", other, .catch_binding, &.{other});
    try file.expect(&.{ "e", "t", "t", "e" });
}

test "a caught value and a var of the file have one name" {
    var file = try File.init();
    const clause = try file.scope(0, .catch_clause);
    const id = try file.outside("r", &.{});
    file.symbols.items[id].kind = .variable_var;
    file.symbols.items[id].synthetic_name = "error";
    _ = file.maps.items[0].remove("r");
    try file.maps.items[0].put(file.arena.allocator(), "error", id);
    _ = try file.variable("error", clause, .catch_binding, &.{clause});
    try file.expect(&.{ null, "r" });
}

test "without block scopes a block differs from everything in its function" {
    var file = try File.init();
    file.block_scopes = false;
    const function = try file.scope(0, .function);
    const one = try file.scope(function, .block);
    const closure = try file.scope(one, .function);
    const two = try file.scope(function, .block);
    const three = try file.scope(function, .block);
    _ = try file.outside("r", &.{function});
    _ = try file.variable("own", function, .variable_let, &.{});
    _ = try file.variable("kept", one, .variable_let, &.{closure});
    _ = try file.variable("local", closure, .variable_let, &.{});
    _ = try file.variable("next", two, .variable_let, &.{two});
    // Nothing keeps the one before, so the variable is used again.
    _ = try file.variable("last", three, .variable_let, &.{three});
    try file.expect(&.{ null, "e", "t", "e", "n", "n" });
}

test "a class has one name inside and outside of its body" {
    var file = try File.init();
    const body = try file.scope(0, .class_body);
    const method = try file.scope(body, .function);
    const outer = try file.outside("e", &.{});
    const inner = try file.variable("Named", body, .class_decl, &.{method});
    file.symbols.items[inner].decl_flags.preserve_class_name = true;
    _ = try file.variable("parameter", method, .parameter, &.{method});
    defer file.arena.deinit();
    const a = file.arena.allocator();
    var skip = try std.DynamicBitSet.initEmpty(a, 3);
    skip.set(outer);
    var table: scope_names.Table = .{ .allocator = std.testing.allocator, .reserved = null };
    defer table.deinit();
    var stats: mangler.ManglerStats = .{};
    const numbers = try scope_names.assign(a, &table, .{
        .scopes = file.scopes.items,
        .symbols = file.symbols.items,
        .scope_maps = file.maps.items,
        .references = file.references.items,
        .skip = skip,
        .outer = file.outer.items,
        .class_names = &.{.{ .inner = inner, .outer = outer }},
    }, &stats);
    try std.testing.expectEqualStrings("t", table.texts.items[numbers[2]]);
}
