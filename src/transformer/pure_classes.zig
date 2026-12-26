//! A lowered class is a call, and a call counts as an effect: a class that nobody uses stayed in
//! the output for ES5 and React Native. Whether a class has effects is asked for the source, before
//! anything changes it, and the call says so.
const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const purity = @import("../bundler/domain/analysis/purity.zig");
const NodeIndex = ast_mod.NodeIndex;

pub const Set = std.AutoHashMapUnmanaged(u32, void);

pub fn collect(self: anytype) std.mem.Allocator.Error!void {
    if (!self.options.unsupported.class) return;
    for (self.ast.nodes.items[0..self.parser_node_count], 0..) |node, raw| {
        if (node.tag != .class_declaration and node.tag != .class_expression) continue;
        if (!purity.classHasSideEffects(self.ast, node, self.unresolved_references))
            try self.pure_classes.put(self.allocator, @intCast(raw), {});
    }
}

/// `call` evaluates the class `source`.
pub fn mark(self: anytype, source: NodeIndex, call: NodeIndex) NodeIndex {
    if (self.pure_classes.contains(@backingInt(source)))
        self.ast.extra_data.items[self.ast.getNode(call).data.extra + 3] |= ast_mod.CallFlags.is_pure;
    return call;
}
