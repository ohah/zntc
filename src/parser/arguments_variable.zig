//! Gives a `var arguments` a name of its own.
//!
//! `arguments` means the innermost function that is not an arrow. A target that
//! turns arrows, async functions or parameter lists into other functions moves
//! code away from the function whose `arguments` it names. A variable with an
//! ordinary name moves with the code. Only sloppy code can declare one.
const std = @import("std");
const ast_mod = @import("ast.zig");
const ast_walk = @import("ast_walk.zig");
const Parser = @import("parser.zig").Parser;
const NodeIndex = ast_mod.NodeIndex;
const Node = ast_mod.Node;
const Span = @import("../lexer/token.zig").Span;
const Kind = @import("../lexer/token.zig").Kind;

const Error = error{OutOfMemory};
const arguments_name = "arguments";

/// Call it before the program node exists: the program must stay the last node.
pub fn rename(parser: *Parser, statements: *std.ArrayList(NodeIndex)) Error!void {
    if (!parser.binds_arguments or !parser.moves_function_code) return;
    const name = try unusedName(parser);
    // A function node follows the nodes inside it, so inner functions go first.
    const count = parser.ast.nodes.items.len;
    for (0..count) |raw| {
        const node = parser.ast.nodes.items[raw];
        switch (node.tag) {
            .function_declaration, .function_expression, .function, .arrow_function_expression, .method_definition => {},
            else => continue,
        }
        const body = parser.ast.functionBodyBlock(node) orelse continue;
        const block = parser.ast.getNode(body);
        if (block.tag != .block_statement and block.tag != .function_body) continue;
        if (try bindsArguments(parser, parser.ast.functionParamsList(node))) continue;
        var list: std.ArrayList(NodeIndex) = .empty;
        defer list.deinit(parser.allocator);
        for (parser.ast.extra_data.items[block.data.list.start..][0..block.data.list.len]) |statement|
            try list.append(parser.allocator, @fromBackingInt(statement));
        const owner: Owner = if (node.tag == .arrow_function_expression) .arrow else .function;
        if (!try renameIn(parser, owner, &list, name)) continue;
        parser.ast.nodes.items[@backingInt(body)].data.list = try parser.ast.addNodeList(list.items);
    }
    _ = try renameIn(parser, .program, statements, name);
}

const Owner = enum { function, arrow, program };

/// Renames the variable declared by `statements`. True if the list itself changed.
fn renameIn(parser: *Parser, owner: Owner, statements: *std.ArrayList(NodeIndex), name: Span) Error!bool {
    var uses: Uses = .{ .parser = parser };
    defer uses.deinit();
    if (!try uses.collect(owner, statements.items)) return false;
    const starts_assigned = startsAssigned(parser, statements.items, uses.names.items);
    for (uses.names.items) |index| {
        const node = &parser.ast.nodes.items[@backingInt(index)];
        node.data.string_ref = name;
        node.span = name;
    }
    for (uses.shorthands.items) |index| {
        const property = parser.ast.getNode(index);
        const target = property.data.binary.left;
        const default = property.data.binary.right;
        const key = try argumentsReference(parser);
        const value = switch (property.tag) {
            .binding_property => if (default.isNone()) target else default,
            .assignment_target_property_identifier => value: {
                parser.ast.setTag(target, .assignment_target_identifier);
                parser.ast.setTag(index, .assignment_target_property_property);
                if (default.isNone()) break :value target;
                break :value try parser.ast.addNode(.{ .tag = .assignment_target_with_default, .span = property.span, .data = .{ .binary = .{ .left = target, .right = default, .flags = 0 } } });
            },
            else => try parser.ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } }),
        };
        parser.ast.nodes.items[@backingInt(index)].data.binary = .{ .left = key, .right = value, .flags = 0 };
    }
    // The variable starts as the function's own arguments object.
    if (owner == .arrow or uses.declares_function or starts_assigned) return false;
    var at: usize = 0;
    while (at < statements.items.len) : (at += 1) switch (parser.ast.getNode(statements.items[at]).tag) {
        .directive, .hashbang => {},
        else => break,
    };
    try statements.insert(parser.allocator, at, try copyArguments(parser, owner, name));
    return true;
}

/// `var <name> = arguments`. Only a CommonJS file has one outside a function.
fn copyArguments(parser: *Parser, owner: Owner, name: Span) Error!NodeIndex {
    const ast = &parser.ast;
    var value = try argumentsReference(parser);
    const span = ast.getNode(value).span;
    if (owner == .program) {
        const kind = try ast.addNode(.{ .tag = .unary_expression, .span = span, .data = .{ .extra = try ast.addExtras(&.{ @backingInt(try argumentsReference(parser)), @backingInt(Kind.kw_typeof) }) } });
        const text = try ast.addString("\"undefined\"");
        const missing = try ast.addNode(.{ .tag = .string_literal, .span = text, .data = .{ .string_ref = text } });
        const zero_text = try ast.addString("0");
        const zero = try ast.addNode(.{ .tag = .numeric_literal, .span = zero_text, .data = .{ .none = 0 } });
        const nothing = try ast.addNode(.{ .tag = .unary_expression, .span = span, .data = .{ .extra = try ast.addExtras(&.{ @backingInt(zero), @backingInt(Kind.kw_void) }) } });
        const condition = try ast.addNode(.{ .tag = .binary_expression, .span = span, .data = .{ .binary = .{ .left = kind, .right = missing, .flags = @backingInt(Kind.eq3) } } });
        value = try ast.addNode(.{ .tag = .conditional_expression, .span = span, .data = .{ .ternary = .{ .a = condition, .b = nothing, .c = value } } });
    }
    const binding = try ast.addNode(.{ .tag = .binding_identifier, .span = name, .data = .{ .string_ref = name } });
    const declarator = try ast.addNode(.{ .tag = .variable_declarator, .span = span, .data = .{ .extra = try ast.addExtras(&.{ @backingInt(binding), @backingInt(NodeIndex.none), @backingInt(value) }) } });
    const list = try ast.addNodeList(&.{declarator});
    return ast.addNode(.{ .tag = .variable_declaration, .span = span, .data = .{ .extra = try ast.addExtras(&.{ @backingInt(ast_mod.VariableDeclarationKind.@"var"), list.start, list.len }) } });
}

fn argumentsReference(parser: *Parser) Error!NodeIndex {
    const text = try parser.ast.addString(arguments_name);
    return parser.ast.addNode(.{ .tag = .identifier_reference, .span = text, .data = .{ .string_ref = text } });
}

/// The first use is `var arguments = …` in the statement list itself, and the
/// value does not read the old one.
fn startsAssigned(parser: *const Parser, statements: []const NodeIndex, names: []const NodeIndex) bool {
    const ast = &parser.ast;
    var first: NodeIndex = names[0];
    for (names) |index| if (ast.getNode(index).span.start < ast.getNode(first).span.start) {
        first = index;
    };
    for (statements) |statement| {
        const node = ast.getNode(statement);
        if (node.tag != .variable_declaration) continue;
        for (ast.extra_data.items[ast.readExtra(node.data.extra, 1)..][0..ast.readExtra(node.data.extra, 2)]) |raw| {
            const declarator = ast.getNode(@fromBackingInt(raw));
            if (ast.readExtraNode(declarator.data.extra, 0) != first or ast.readExtraNode(declarator.data.extra, 2).isNone()) continue;
            for (names) |index| {
                const start = ast.getNode(index).span.start;
                if (index != first and start >= declarator.span.start and start < declarator.span.end) return false;
            }
            return true;
        }
    }
    return false;
}

fn isArguments(ast: *const ast_mod.Ast, index: NodeIndex) bool {
    if (index.isNone()) return false;
    const node = ast.getNode(index);
    return switch (node.tag) {
        .identifier_reference, .assignment_target_identifier, .binding_identifier => std.mem.eql(u8, ast.getText(node.data.string_ref), arguments_name),
        else => false,
    };
}

fn bindsArguments(parser: *Parser, list: ast_mod.NodeList) Error!bool {
    for (0..list.len) |i| {
        var names = try ast_walk.bindingIdentifiers(parser.allocator, &parser.ast, @fromBackingInt(parser.ast.extra_data.items[list.start + i]), .{ .cover_grammar_assignment = true });
        defer names.deinit();
        while (try names.next()) |name| if (isArguments(&parser.ast, name)) return true;
    }
    return false;
}

fn unusedName(parser: *Parser) Error!Span {
    var buffer: [32]u8 = undefined;
    var number: usize = 1;
    while (true) : (number += 1) {
        const name = std.fmt.bufPrint(&buffer, "_arguments_{d}", .{number}) catch unreachable;
        if (std.mem.indexOf(u8, parser.scanner.source, name) == null) return parser.ast.addString(name);
    }
}

/// Every place that names the variable, found by name.
const Uses = struct {
    parser: *Parser,
    names: std.ArrayList(NodeIndex) = .empty,
    /// `{ arguments }`: the property keeps the name.
    shorthands: std.ArrayList(NodeIndex) = .empty,
    declares_variable: bool = false,
    declares_function: bool = false,
    assigns: bool = false,

    const Item = struct { index: NodeIndex, is_var: bool = false, in_arrow: bool = false };

    fn deinit(self: *Uses) void {
        self.names.deinit(self.parser.allocator);
        self.shorthands.deinit(self.parser.allocator);
    }

    /// Finds the inner bindings of the name too: renaming all of them alike keeps
    /// which one a use means. False if there is no such variable, or if code looks
    /// names up while the program runs.
    fn collect(self: *Uses, owner: Owner, statements: []const NodeIndex) Error!bool {
        const ast = &self.parser.ast;
        const allocator = self.parser.allocator;
        var pending: std.ArrayList(Item) = .empty;
        defer pending.deinit(allocator);
        for (statements) |statement| {
            const node = ast.getNode(statement);
            if (node.tag == .function_declaration) {
                const name = ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name);
                if (!isArguments(ast, name)) continue;
                self.declares_function = true;
                try self.names.append(allocator, name);
            } else try pending.append(allocator, .{ .index = statement });
        }
        while (pending.pop()) |item| {
            if (item.index.isNone()) continue;
            const node = ast.getNode(item.index);
            const extra = node.data.extra;
            var inside = item;
            switch (node.tag) {
                .identifier_reference, .assignment_target_identifier, .binding_identifier => if (isArguments(ast, item.index)) {
                    if (item.is_var) self.declares_variable = true;
                    if (node.tag == .assignment_target_identifier) self.assigns = true;
                    try self.names.append(allocator, item.index);
                },
                .function_declaration => if (isArguments(ast, ast.readExtraNode(extra, ast_mod.FunctionExtra.name))) return false,
                .function_expression, .function, .static_block, .break_statement, .continue_statement => {},
                .with_statement, .ts_enum_declaration, .ts_module_declaration => return false,
                .method_definition, .property_definition, .accessor_property => try pending.append(allocator, .{ .index = computedKey(ast, ast.readExtraNode(extra, 0)), .in_arrow = item.in_arrow }),
                .labeled_statement => {
                    inside.index = node.data.binary.right;
                    try pending.append(allocator, inside);
                },
                .static_member_expression, .private_field_expression => try pending.append(allocator, .{ .index = ast.readExtraNode(extra, 0), .in_arrow = item.in_arrow }),
                .variable_declaration => {
                    const is_var = ast.variableDeclarationKind(node) == .@"var" and !item.in_arrow;
                    for (ast.extra_data.items[ast.readExtra(extra, 1)..][0..ast.readExtra(extra, 2)]) |raw| {
                        const declarator = ast.getNode(@fromBackingInt(raw));
                        try pending.append(allocator, .{ .index = ast.readExtraNode(declarator.data.extra, 0), .is_var = is_var, .in_arrow = item.in_arrow });
                        try pending.append(allocator, .{ .index = ast.readExtraNode(declarator.data.extra, 2), .in_arrow = item.in_arrow });
                    }
                },
                .assignment_target_property_identifier => {
                    if (isArguments(ast, node.data.binary.left)) {
                        self.assigns = true;
                        try self.names.append(allocator, node.data.binary.left);
                        try self.shorthands.append(allocator, item.index);
                    }
                    try pending.append(allocator, .{ .index = node.data.binary.right, .in_arrow = item.in_arrow });
                },
                .object_property, .binding_property, .assignment_target_property_property => {
                    const key = node.data.binary.left;
                    const value = node.data.binary.right;
                    if (isArguments(ast, key) and (value.isNone() or value == key or bindsThroughKey(ast, key, value))) {
                        if (node.tag == .assignment_target_property_property) return false;
                        try self.shorthands.append(allocator, item.index);
                        inside.index = if (value.isNone()) key else value;
                        if (node.tag == .binding_property) try pending.append(allocator, inside);
                        continue;
                    }
                    try pending.append(allocator, .{ .index = computedKey(ast, key), .in_arrow = item.in_arrow });
                    inside.index = value;
                    try pending.append(allocator, inside);
                },
                else => {
                    if (node.tag == .call_expression) {
                        const callee = ast.readExtraNode(extra, 0);
                        if (!callee.isNone() and ast.getNode(callee).tag == .identifier_reference and
                            std.mem.eql(u8, ast.getText(ast.getNode(callee).data.string_ref), "eval")) return false;
                    }
                    if (node.tag == .arrow_function_expression) inside.in_arrow = true;
                    // A default inside a pattern is ordinary code.
                    const value = if (node.tag == .assignment_pattern) node.data.binary.right else NodeIndex.none;
                    var children = ast_walk.children(ast, node);
                    while (children.next()) |child| {
                        inside.index = child;
                        inside.is_var = item.is_var and child != value;
                        try pending.append(allocator, inside);
                    }
                },
            }
        }
        return self.declares_variable or self.declares_function or (self.assigns and owner == .function);
    }

    fn computedKey(ast: *const ast_mod.Ast, key: NodeIndex) NodeIndex {
        return if (!key.isNone() and ast.getNode(key).tag == .computed_property_key) key else .none;
    }

    fn bindsThroughKey(ast: *const ast_mod.Ast, key: NodeIndex, value: NodeIndex) bool {
        const node = ast.getNode(value);
        return node.tag == .assignment_pattern and node.data.binary.left == key;
    }
};
