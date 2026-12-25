//! The rows of a list of references that declare each symbol.
//!
//! A row for each declaration stands among those for the reads and writes. Every declaration in a
//! file asks for its row, so a search through the list makes a large file quadratic: one of 20,000
//! functions and variables took 1.7 seconds instead of 0.1.
const std = @import("std");
const Reference = @import("symbol.zig").Reference;

const none = std.math.maxInt(u32);

pub const DeclarationRows = struct {
    symbols: std.ArrayList(Rows) = .empty,
    links: std.ArrayList(Link) = .empty,
    /// The rows up to here are known. The list may grow at any time.
    known: usize = 0,

    const Rows = struct { first: u32 = none, last: u32 = none };
    const Link = struct { row: u32, next: u32 = none };

    pub fn deinit(self: *DeclarationRows, allocator: std.mem.Allocator) void {
        self.symbols.deinit(allocator);
        self.links.deinit(allocator);
    }

    /// Call this after rows have been removed or have changed places.
    pub fn clear(self: *DeclarationRows) void {
        self.symbols.clearRetainingCapacity();
        self.links.clearRetainingCapacity();
        self.known = 0;
    }

    /// The rows in `references` that declare `symbol`, in their order.
    pub fn of(self: *DeclarationRows, allocator: std.mem.Allocator, references: []const Reference, symbol: usize) std.mem.Allocator.Error!Iterator {
        if (references.len < self.known) self.clear();
        while (self.known < references.len) : (self.known += 1) {
            const reference = references[self.known];
            if (reference.flags.declare and !reference.symbol_id.isNone()) try self.add(allocator, @backingInt(reference.symbol_id));
        }
        return .{ .links = self.links.items, .link = if (symbol < self.symbols.items.len) self.symbols.items[symbol].first else none };
    }

    fn add(self: *DeclarationRows, allocator: std.mem.Allocator, symbol: u32) std.mem.Allocator.Error!void {
        if (symbol >= self.symbols.items.len)
            try self.symbols.appendNTimes(allocator, .{}, symbol + 1 - self.symbols.items.len);
        const link: u32 = @intCast(self.links.items.len);
        try self.links.append(allocator, .{ .row = @intCast(self.known) });
        const rows = &self.symbols.items[symbol];
        if (rows.last == none) rows.first = link else self.links.items[rows.last].next = link;
        rows.last = link;
    }

    /// Valid until the next call of `of`.
    pub const Iterator = struct {
        links: []const Link,
        link: u32,

        pub fn next(self: *Iterator) ?u32 {
            if (self.link == none) return null;
            const link = self.links[self.link];
            self.link = link.next;
            return link.row;
        }
    };
};

test "the declaration rows of a symbol are those that a search through all rows finds" {
    const source =
        \\var a = 1; var a = 2; var b; function a() {} { var b = 3; function c() {} }
        \\function f(p) { var p = 1; var q; { var q = p; } for (var q of []) q; } function f() {}
        \\class C {} var [d, { e }] = [], d;
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(arena.allocator(), source);
    var parser = @import("../parser/parser.zig").Parser.init(arena.allocator(), &scanner);
    _ = try parser.parse();
    var analyzer = @import("analyzer.zig").SemanticAnalyzer.init(arena.allocator(), &parser.ast);
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    const references = analyzer.references.items;
    var rows: DeclarationRows = .{};
    defer rows.deinit(std.testing.allocator);
    // The list grows between two questions, and later it loses rows.
    for ([_][]const Reference{ references[0 .. references.len / 2], references, references[references.len / 3 ..] }, 0..) |list, round| {
        if (round == 2) rows.clear();
        var total: usize = 0;
        for (0..analyzer.symbols.items.len + 1) |symbol| {
            var found = try rows.of(std.testing.allocator, list, symbol);
            for (list, 0..) |reference, row| {
                if (!reference.flags.declare or @backingInt(reference.symbol_id) != symbol) continue;
                try std.testing.expectEqual(@as(?u32, @intCast(row)), found.next());
                total += 1;
            }
            try std.testing.expectEqual(@as(?u32, null), found.next());
        }
        if (round == 1) try std.testing.expect(total > analyzer.symbols.items.len);
    }
}
