//! `catch (e) { var e = 1; }` declares a variable of the function, but 1 becomes the caught value:
//! the name belongs to the parameter there. An assignment that replaces the declaration has to
//! write the same.
const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const Scanner = @import("../lexer/scanner.zig").Scanner;
const NodeIndex = ast_mod.NodeIndex;

/// Notes the parameter for every such declaration. The tree is still the one of the parser.
pub fn collect(self: anytype) !void {
    if (!self.semantic_edit_enabled or !(self.options.unsupported.block_scoping or self.options.unsupported.generator)) return;
    var patterns: std.ArrayList(NodeIndex) = .empty;
    defer patterns.deinit(self.allocator);
    // An inner clause comes before the ones around it, and its parameter hides theirs.
    for (self.ast.nodes.items[0..self.parser_node_count]) |clause| {
        if (clause.tag != .catch_clause) continue;
        const parameter = clause.data.binary.left;
        if (parameter.isNone() or self.ast.getNode(parameter).tag != .binding_identifier) continue;
        const name = self.ast.getText(self.ast.getNode(parameter).data.string_ref);
        patterns.clearRetainingCapacity();
        var search: Search = .{ .ast = self.ast, .allocator = self.allocator, .patterns = &patterns };
        try ast_walk.walkPreorderIterative(self.allocator, self.ast, clause.data.binary.right, &search, Search.visit);
        if (search.out_of_memory) return error.OutOfMemory;
        for (patterns.items) |pattern| {
            var bindings = try ast_walk.bindingIdentifiers(self.allocator, self.ast, pattern, .{});
            defer bindings.deinit();
            while (try bindings.next()) |binding| {
                if (!Scanner.identifierNamesEqual(name, self.ast.getText(self.ast.getNode(binding).data.string_ref))) continue;
                const entry = try self.caught_variables.getOrPut(self.allocator, @backingInt(binding));
                if (!entry.found_existing) entry.value_ptr.* = parameter;
            }
        }
    }
}

const Search = struct {
    ast: *const ast_mod.Ast,
    allocator: std.mem.Allocator,
    patterns: *std.ArrayList(NodeIndex),
    out_of_memory: bool = false,

    fn visit(self: *Search, _: NodeIndex, node: ast_mod.Node) ast_walk.WalkAction {
        switch (node.tag) {
            .function_declaration, .function_expression, .function, .arrow_function_expression, .method_definition, .static_block => return .skip_children,
            .variable_declaration => if (self.ast.variableDeclarationKind(node) == .@"var") {
                const start = self.ast.readExtra(node.data.extra, 1);
                for (0..self.ast.readExtra(node.data.extra, 2)) |offset| {
                    const declarator = self.ast.getNode(self.ast.readExtraNode(start, @intCast(offset)));
                    self.patterns.append(self.allocator, self.ast.readExtraNode(declarator.data.extra, 0)) catch {
                        self.out_of_memory = true;
                        return .stop;
                    };
                }
            },
            else => {},
        }
        return .descend;
    }
};

/// The binding whose variable an assignment instead of the declaration of `binding` writes.
pub fn written(self: anytype, binding: NodeIndex) NodeIndex {
    return self.caught_variables.get(@backingInt(binding)) orelse binding;
}
