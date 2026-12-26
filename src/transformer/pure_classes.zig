//! A lowered class is a call, and a call counts as an effect: a class that nobody uses stayed in
//! the output for ES5 and React Native. Whether a class has effects is asked for the source, before
//! anything changes it, and the call says so.
const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const purity = @import("../bundler/domain/analysis/purity.zig");
const NodeIndex = ast_mod.NodeIndex;

pub const Set = std.AutoHashMapUnmanaged(u32, void);

pub fn collect(self: anytype) @import("failure.zig").Error!void {
    if (!self.options.unsupported.class) return;
    for (self.ast.nodes.items[0..self.parser_node_count], 0..) |node, raw| {
        if (node.tag != .class_declaration and node.tag != .class_expression) continue;
        if (purity.classHasSideEffects(self.ast, node, self.unresolved_references)) continue;
        if (!isTopLevel(self, @intCast(raw)) and !startsQuietly(self.ast, node)) continue;
        try self.pure_classes.put(self.allocator, @intCast(raw), {});
    }
}

/// A class that nobody uses at the top level of a file goes with its errors, like everything unused
/// there. In a function, a block or a `try` it is code that runs.
fn isTopLevel(self: anytype, raw: u32) bool {
    var scope: usize = self.scope_owner_map.get(raw) orelse return false;
    while (scope < self.scopes.len) {
        const frame = self.scopes[scope];
        if (frame.kind != .class_body) return frame.kind == .module or frame.kind == .global;
        if (frame.parent.isNone()) return false;
        scope = frame.parent.toIndex();
    }
    return false;
}

/// Creating the class runs no code and cannot throw. A base may be no class, a key may read the
/// name of the class itself.
fn startsQuietly(ast: *const ast_mod.Ast, class: ast_mod.Node) bool {
    if (!ast.readExtraNode(class.data.extra, ast_mod.ClassExtra.super).isNone()) return false;
    const body = ast.readExtraNode(class.data.extra, ast_mod.ClassExtra.body);
    if (body.isNone()) return true;
    var members = ast.iterateExtraList(ast.getNode(body).data.list);
    while (members.next()) |index| {
        const member = ast.getNode(index);
        switch (member.tag) {
            .method_definition => {},
            .property_definition, .accessor_property => if (ast.readExtra(member.data.extra, ast_mod.PropertyExtra.flags) & ast_mod.PropertyFlags.is_static != 0) {
                const value = ast.readExtraNode(member.data.extra, ast_mod.PropertyExtra.init);
                if (!value.isNone()) switch (ast.getNode(value).tag) {
                    .numeric_literal, .string_literal, .boolean_literal, .null_literal, .function_expression, .arrow_function_expression => {},
                    else => return false,
                };
            },
            else => continue,
        }
        const key = ast.readExtraNode(member.data.extra, 0);
        if (!key.isNone() and ast.getNode(key).tag == .computed_property_key) return false;
    }
    return true;
}

/// `call` evaluates the class `source`.
pub fn mark(self: anytype, source: NodeIndex, call: NodeIndex) NodeIndex {
    if (self.pure_classes.contains(@backingInt(source)))
        self.ast.extra_data.items[self.ast.getNode(call).data.extra + 3] |= ast_mod.CallFlags.is_pure;
    return call;
}
