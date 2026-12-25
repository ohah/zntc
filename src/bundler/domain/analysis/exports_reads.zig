//! Which of its own exports a CommonJS file reads.
//!
//! `exports.b = 2; exports.c = exports.b + 1` needs `b` for `c`, and no variable connects
//! the two statements. Whoever imports only `c` still needs the first one.

const std = @import("std");
const ast_mod = @import("../../../parser/ast.zig");
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const TokenKind = @import("../../../lexer/token.zig").Kind;
const ast_walk = @import("../../../parser/ast_walk.zig");
const stmt_info = @import("stmt_info.zig");

pub const Reads = struct {
    arena: std.heap.ArenaAllocator,
    names: std.StringHashMapUnmanaged(void) = .empty,
    /// The object itself goes somewhere, so any of its properties may be read.
    all: bool = false,

    pub fn deinit(self: *Reads) void {
        self.arena.deinit();
    }

    pub fn any(self: *const Reads) bool {
        return self.all or self.names.count() > 0;
    }

    pub fn contains(self: *const Reads, name: []const u8) bool {
        return self.all or self.names.contains(name);
    }
};

/// The names under which the file reaches its exports object.
pub const Objects = struct { exports: bool, module: bool };

pub fn collect(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    stmts: []const stmt_info.StmtInfo,
    facts: []const stmt_info.CjsExportFact,
    objects: Objects,
) !Reads {
    var reads: Reads = .{ .arena = .init(allocator) };
    errdefer reads.deinit();
    var walk: Walk = .{ .ast = ast, .reads = &reads, .a = reads.arena.allocator(), .objects = objects };
    if (try walk.onlyDefinesExports(stmts, facts)) return reads;
    for (stmts) |stmt| try walk.run(@fromBackingInt(stmt.node_idx), .aliases);
    var fact: usize = 0;
    for (stmts, 0..) |stmt, index| {
        // Facts follow the order of the statements.
        while (fact < facts.len and facts[fact].statement_index < index) fact += 1;
        walk.defines_exports = fact < facts.len and facts[fact].statement_index == index and facts[fact].kind != .assignment;
        try walk.run(@fromBackingInt(stmt.node_idx), .reads);
        if (reads.all) break;
    }
    return reads;
}

const Frame = struct { node: NodeIndex, children: ast_walk.ChildIterator };

const Walk = struct {
    ast: *const Ast,
    reads: *Reads,
    a: std.mem.Allocator,
    objects: Objects,
    /// Variables and functions that are the exports object: `module.exports = api`.
    aliases: std.StringHashMapUnmanaged(void) = .empty,
    /// From the statement to the current node.
    path: std.ArrayList(Frame) = .empty,
    /// The statement is a call that only defines exports, such as `Object.defineProperty`.
    defines_exports: bool = false,

    fn run(self: *Walk, root: NodeIndex, comptime pass: enum { aliases, reads }) !void {
        self.path.clearRetainingCapacity();
        if (!self.valid(root)) return;
        try self.path.append(self.a, .{ .node = root, .children = ast_walk.children(self.ast, self.ast.getNode(root)) });
        while (self.path.items.len > 0) {
            const child = self.path.items[self.path.items.len - 1].children.next() orelse {
                _ = self.path.pop();
                continue;
            };
            if (!self.valid(child)) continue;
            const node = self.ast.getNode(child);
            try self.path.append(self.a, .{ .node = child, .children = ast_walk.children(self.ast, node) });
            const last = self.path.items.len - 1;
            switch (pass) {
                .aliases => if (node.tag == .assignment_expression and isPlain(node) and self.isExportsObject(node.data.binary.left))
                    try self.addAlias(node.data.binary.right),
                .reads => switch (node.tag) {
                    .identifier_reference => {
                        const name = self.ast.getText(node.span);
                        if (self.objects.exports and std.mem.eql(u8, name, "exports"))
                            try self.use(last)
                        else if (self.objects.module and std.mem.eql(u8, name, "module"))
                            try self.useOfModule(last)
                        else if (self.aliases.contains(name))
                            try self.use(last);
                    },
                    .this_expression => if (self.isFileThis()) try self.use(last),
                    else => {},
                },
            }
        }
    }

    /// Whether the file mentions its exports object only to define exports. Then nothing reads it.
    /// Large libraries are built like this, and the answer takes no look into their functions.
    fn onlyDefinesExports(self: *Walk, stmts: []const stmt_info.StmtInfo, facts: []const stmt_info.CjsExportFact) !bool {
        var defining: usize = 0;
        for (facts, 0..) |fact, i| {
            // This gives the object a second name.
            if (fact.kind == .assignment and self.isExportsObject(self.ast.nodes.items[fact.export_assignment_node].data.binary.left)) return false;
            if (i == 0 or facts[i - 1].statement_index != fact.statement_index) defining += 1;
        }
        var mentions: usize = 0;
        for (self.ast.nodes.items) |node| switch (node.tag) {
            .identifier_reference, .assignment_target_identifier => {
                const name = self.ast.getText(node.span);
                if ((self.objects.exports and std.mem.eql(u8, name, "exports")) or
                    (self.objects.module and std.mem.eql(u8, name, "module"))) mentions += 1;
            },
            else => {},
        };
        // A statement that defines an export mentions the object at least once.
        if (mentions > defining) return false;
        var pending: std.ArrayList(NodeIndex) = .empty;
        for (stmts) |stmt| try pending.append(self.a, @fromBackingInt(stmt.node_idx));
        while (pending.pop()) |index| {
            if (!self.valid(index)) continue;
            const node = self.ast.getNode(index);
            if (node.tag == .this_expression) return false;
            if (hasOwnThis(node.tag)) continue;
            var children = ast_walk.children(self.ast, node);
            while (children.next()) |child| try pending.append(self.a, child);
        }
        return true;
    }

    fn hasOwnThis(tag: ast_mod.Node.Tag) bool {
        return switch (tag) {
            .function_declaration, .function_expression, .function, .method_definition, .property_definition, .accessor_property, .static_block => true,
            else => false,
        };
    }

    fn valid(self: *const Walk, index: NodeIndex) bool {
        return !index.isNone() and @backingInt(index) < self.ast.nodes.items.len;
    }

    fn tagAt(self: *const Walk, at: usize) ast_mod.Node.Tag {
        return self.ast.getNode(self.path.items[at].node).tag;
    }

    /// The nearest ancestor of `at` that is not a pair of parentheses, null for the statement.
    fn parentOf(self: *const Walk, at: usize) ?usize {
        var index = at;
        while (index > 0) {
            index -= 1;
            if (self.tagAt(index) != .parenthesized_expression) return index;
        }
        return null;
    }

    /// The child of `parent` on the way to the current node.
    fn below(self: *const Walk, parent: usize) NodeIndex {
        return self.path.items[parent + 1].node;
    }

    /// What happens to the exports object that the node at `at` stands for.
    fn use(self: *Walk, at: usize) !void {
        const parent = self.parentOf(at) orelse return;
        const child = self.below(parent);
        const node = self.ast.getNode(self.path.items[parent].node);
        switch (node.tag) {
            .static_member_expression, .computed_member_expression => {
                if (self.ast.readExtraNode(node.data.extra, 0) != child) {
                    // The name of a property, or `table[exports]`.
                    if (node.tag == .computed_member_expression) self.reads.all = true;
                    return;
                }
                if (self.parentOf(parent)) |outer| {
                    const written = self.ast.getNode(self.path.items[outer].node);
                    if (written.tag == .assignment_expression and isPlain(written) and written.data.binary.left == self.below(outer)) return;
                }
                const key = self.ast.readExtraNode(node.data.extra, 1);
                const name = (try self.ast.staticKeyName(self.a, key)) orelse {
                    self.reads.all = true;
                    return;
                };
                try self.reads.names.put(self.a, name, {});
            },
            .assignment_expression => {
                if (node.data.binary.left == child) {
                    if (isPlain(node)) return self.assigned(parent);
                } else if (isPlain(node)) {
                    // `exports = module.exports` or, with a name of it, `module.exports.default = api`.
                    if (self.isExportsObject(node.data.binary.left)) return self.assigned(parent);
                    if (self.tagAt(at) == .identifier_reference and self.aliases.contains(self.ast.getText(self.ast.getNode(child).span)) and
                        self.isExportsMember(node.data.binary.left)) return;
                }
                self.reads.all = true;
            },
            .logical_expression => {
                const op: TokenKind = @fromBackingInt(@intCast(node.data.binary.flags));
                if (op == .amp2 and node.data.binary.left == child) return;
                return self.use(parent);
            },
            .conditional_expression => {
                if (node.data.ternary.a == child) return;
                return self.use(parent);
            },
            .sequence_expression => return self.use(parent),
            .binary_expression => {
                const op: TokenKind = @fromBackingInt(@intCast(node.data.binary.flags));
                switch (op) {
                    .eq2, .eq3, .neq, .neq2, .kw_instanceof => {},
                    else => self.reads.all = true,
                }
            },
            .call_expression => {
                if (self.ast.readExtraNode(node.data.extra, 0) == child) return;
                if (self.defines_exports and parent > 0 and self.tagAt(parent - 1) == .expression_statement) return;
                self.reads.all = true;
            },
            .new_expression => if (self.ast.readExtraNode(node.data.extra, 0) != child) {
                self.reads.all = true;
            },
            .object_property => if (node.data.binary.left != child or node.data.binary.right.isNone() or node.data.binary.right == child) {
                self.reads.all = true;
            },
            // `typeof exports`, `!exports`, `class A extends api`, `if (exports)` and a key.
            .unary_expression, .class_declaration, .class_expression, .expression_statement, .if_statement => {},
            .method_definition, .property_definition => {},
            else => self.reads.all = true,
        }
    }

    /// `module` alone says little: only its exports count.
    fn useOfModule(self: *Walk, at: usize) !void {
        const parent = self.parentOf(at) orelse return;
        const node = self.ast.getNode(self.path.items[parent].node);
        if (node.tag != .static_member_expression) return self.use(at);
        if (self.ast.readExtraNode(node.data.extra, 0) != self.below(parent)) return;
        const property = self.ast.getNode(self.ast.readExtraNode(node.data.extra, 1));
        if (std.mem.eql(u8, self.ast.getText(property.span), "exports")) try self.use(parent);
    }

    /// The value of `module.exports = api` at `at` is the exports object as well.
    fn assigned(self: *Walk, at: usize) void {
        const parent = self.parentOf(at) orelse return;
        const node = self.ast.getNode(self.path.items[parent].node);
        switch (node.tag) {
            .expression_statement => {},
            .logical_expression, .conditional_expression, .sequence_expression => self.assigned(parent),
            .assignment_expression => if (isPlain(node) and self.isExportsObject(node.data.binary.left)) self.assigned(parent) else {
                self.reads.all = true;
            },
            else => self.reads.all = true,
        }
    }

    fn addAlias(self: *Walk, value: NodeIndex) !void {
        var index = value;
        while (self.valid(index)) {
            const node = self.ast.getNode(index);
            switch (node.tag) {
                .parenthesized_expression => index = node.data.unary.operand,
                .assignment_expression => index = node.data.binary.right,
                .identifier_reference => {
                    const name = self.ast.getText(node.span);
                    if (!std.mem.eql(u8, name, "exports")) try self.aliases.put(self.a, name, {});
                    return;
                },
                .function_expression, .class_expression => {
                    const name = self.ast.readExtraNode(node.data.extra, 0);
                    if (self.valid(name)) try self.aliases.put(self.a, self.ast.getText(self.ast.getNode(name).span), {});
                    return;
                },
                else => return,
            }
        }
    }

    /// Outside of functions and classes `this` is the exports object.
    fn isFileThis(self: *const Walk) bool {
        for (self.path.items) |frame| if (hasOwnThis(self.ast.getNode(frame.node).tag)) return false;
        return true;
    }

    fn isExportsObject(self: *const Walk, index: NodeIndex) bool {
        if (!self.valid(index)) return false;
        const node = self.ast.getNode(index);
        switch (node.tag) {
            .identifier_reference, .assignment_target_identifier => return std.mem.eql(u8, self.ast.getText(node.span), "exports"),
            .static_member_expression => {
                const object = self.ast.getNode(self.ast.readExtraNode(node.data.extra, 0));
                const property = self.ast.getNode(self.ast.readExtraNode(node.data.extra, 1));
                return object.tag == .identifier_reference and std.mem.eql(u8, self.ast.getText(object.span), "module") and
                    std.mem.eql(u8, self.ast.getText(property.span), "exports");
            },
            else => return false,
        }
    }

    fn isExportsMember(self: *const Walk, index: NodeIndex) bool {
        const node = self.ast.getNode(index);
        return (node.tag == .static_member_expression or node.tag == .computed_member_expression) and
            self.isExportsObject(self.ast.readExtraNode(node.data.extra, 0));
    }
};

fn isPlain(assignment: ast_mod.Node) bool {
    const op: TokenKind = @fromBackingInt(@intCast(assignment.data.binary.flags));
    return op == .eq;
}

test "a file that only defines exports is told apart without a look into its functions" {
    const Case = struct { source: []const u8, only_defines: bool, read: []const u8 = "" };
    for ([_]Case{
        .{ .source = "exports.a = 1; exports.b = function () { return this.a; };", .only_defines = true },
        .{ .source = "Object.defineProperty(exports, '__esModule', { value: true }); exports.a = 1;", .only_defines = true },
        .{ .source = "exports.a = 1; exports.b = exports.a + 1;", .only_defines = false, .read = "a" },
        .{ .source = "exports.a = 1; function f() { return exports.a; }", .only_defines = false, .read = "a" },
        .{ .source = "exports.a = 1; var f = () => this.a;", .only_defines = false, .read = "a" },
        .{ .source = "exports.a = 1; if (this.a) f();", .only_defines = false, .read = "a" },
        .{ .source = "module.exports = api; api.a = 1; f(api.a); function api() {}", .only_defines = false, .read = "a" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.source});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(a, case.source);
        var parser = @import("../../../parser/parser.zig").Parser.init(a, &scanner);
        parser.configureFromExtension(".cjs");
        _ = try parser.parse();
        var analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
        try analyzer.analyze();
        const infos = (try stmt_info.build(a, &parser.ast, analyzer.symbols.items, analyzer.scopes.items, analyzer.symbol_ids.items, &analyzer.unresolved_references, true, false)).?;
        const objects: Objects = .{ .exports = true, .module = true };
        var reads = try collect(a, &parser.ast, infos.stmts, infos.cjs_export_facts, objects);
        var walk: Walk = .{ .ast = &parser.ast, .reads = &reads, .a = a, .objects = objects };
        try std.testing.expectEqual(case.only_defines, try walk.onlyDefinesExports(infos.stmts, infos.cjs_export_facts));
        try std.testing.expectEqual(!case.only_defines, reads.any());
        if (case.read.len != 0) try std.testing.expect(reads.contains(case.read));
    }
}
