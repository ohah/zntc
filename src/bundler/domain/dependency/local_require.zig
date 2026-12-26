//! `require` can be a name of the file itself, like the parameter of each file in a bundle that
//! Browserify made. `require("./x")` is then a call of that function and imports nothing.
//! `const require = createRequire(import.meta.url)` is the `require` of Node all the same.

const std = @import("std");
const Ast = @import("../../../parser/ast.zig").Ast;
const Node = @import("../../../parser/ast.zig").Node;
const NodeIndex = @import("../../../parser/ast.zig").NodeIndex;
const Span = @import("../../../lexer/token.zig").Span;
const unwrap = @import("../../../transformer/es_helpers.zig").unwrapTransparentWrappersAst;

/// The symbols that get their value from `createRequire`.
pub fn collectCreated(allocator: std.mem.Allocator, ast: *const Ast, symbol_ids: []const ?u32) ![]const u32 {
    var created: std.ArrayList(u32) = .empty;
    errdefer created.deinit(allocator);
    for (ast.nodes.items) |node| {
        const target, const value = switch (node.tag) {
            .variable_declarator => .{ ast.readExtraNode(node.data.extra, 0), ast.readExtraNode(node.data.extra, 2) },
            .assignment_expression => .{ node.data.binary.left, node.data.binary.right },
            else => continue,
        };
        const raw = @backingInt(unwrap(ast, target));
        if (raw >= symbol_ids.len or !callsCreateRequire(ast, unwrap(ast, value))) continue;
        if (symbol_ids[raw]) |symbol| try created.append(allocator, symbol);
    }
    return created.toOwnedSlice(allocator);
}

fn callsCreateRequire(ast: *const Ast, index: NodeIndex) bool {
    if (index.isNone() or ast.getNode(index).tag != .call_expression) return false;
    var callee = ast.getNode(unwrap(ast, ast.readExtraNode(ast.getNode(index).data.extra, 0)));
    if (callee.tag == .static_member_expression) callee = ast.getNode(ast.readExtraNode(callee.data.extra, 1));
    return std.mem.eql(u8, ast.getText(callee.span), "createRequire");
}

/// The calls of such functions that look like imports.
pub const Calls = struct {
    arguments: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty,
    contexts: std.ArrayList(Span) = .empty,

    pub fn collect(allocator: std.mem.Allocator, ast: *const Ast, symbol_ids: []const ?u32) !Calls {
        var calls: Calls = .{};
        errdefer calls.deinit(allocator);
        var created: ?[]const u32 = null;
        defer if (created) |symbols| allocator.free(symbols);
        for (ast.nodes.items) |node| {
            if (node.tag != .call_expression or !ast.hasExtra(node.data.extra, 2)) continue;
            var callee = ast.readExtraNode(node.data.extra, 0);
            if (callee.isNone()) continue;
            const is_member = ast.getNode(callee).tag == .static_member_expression;
            if (is_member) callee = ast.readExtraNode(ast.getNode(callee).data.extra, 0);
            if (callee.isNone() or @backingInt(callee) >= symbol_ids.len) continue;
            const symbol = symbol_ids[@backingInt(callee)] orelse continue;
            const name = ast.getNode(callee);
            if (name.tag != .identifier_reference or !std.mem.eql(u8, ast.getText(name.span), "require")) continue;
            if (created == null) created = try collectCreated(allocator, ast, symbol_ids);
            if (std.mem.indexOfScalar(u32, created.?, symbol) != null) continue;
            if (is_member) {
                try calls.contexts.append(allocator, node.span);
            } else if (ast.readExtra(node.data.extra, 2) == 1) {
                try calls.arguments.put(allocator, ast.readExtraNode(ast.readExtra(node.data.extra, 1), 0), {});
            }
        }
        return calls;
    }

    pub fn deinit(self: *Calls, allocator: std.mem.Allocator) void {
        self.arguments.deinit(allocator);
        self.contexts.deinit(allocator);
    }

    /// `record` is one of the scanner or one of the graph.
    pub fn contains(self: *const Calls, record: anytype) bool {
        return switch (record.kind) {
            .require => self.arguments.contains(record.source_node),
            .require_context => for (self.contexts.items) |span| {
                if (std.meta.eql(span, record.span)) break true;
            } else false,
            else => false,
        };
    }
};

pub fn hasRequire(records: anytype) bool {
    return for (records) |record| {
        if (record.kind == .require or record.kind == .require_context) break true;
    } else false;
}
