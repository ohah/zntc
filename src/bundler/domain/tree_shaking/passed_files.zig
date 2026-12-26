//! Statements of a file that run although only names of other files come through it.
//!
//! `"sideEffects": false` leaves such a file out. But a statement that only calls or assigns stands there
//! for its effect: `config(en());` of zod sets the texts of its errors. One with a condition asks where it
//! runs, as those of Vue and Angular for development do, and stays out (docs/DECISIONS.md, D114).

const std = @import("std");
const ast_mod = @import("../../../parser/ast.zig");
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const Module = @import("../graph/module.zig").Module;
const unwrap = @import("../../../transformer/es_helpers.zig").unwrapTransparentWrappersAst;

/// `statement` has an effect. Is it a call or an assignment that reaches more than the declarations of its file?
pub fn runs(module: *const Module, statement: NodeIndex) bool {
    const file: File = .{ .module = module, .ast = if (module.ast) |*tree| tree else return true };
    const node = file.ast.getNode(statement);
    return node.tag == .expression_statement and file.reachesOut(node.data.unary.operand);
}

const File = struct {
    module: *const Module,
    ast: *const Ast,

    /// Not `Foo.displayName = 'Foo'`, `(function (E) { … })(E || (E = {}))`, `Object.defineProperty(Foo, …)` or
    /// the calls of helpers: nobody sees them without the declaration, and with it they are kept.
    fn reachesOut(self: File, index: NodeIndex) bool {
        const node = self.ast.getNode(index);
        switch (node.tag) {
            .logical_expression, .conditional_expression => return false,
            .sequence_expression => {
                var parts = self.ast.iterateExtraList(node.data.list);
                while (parts.next()) |part| if (self.reachesOut(part)) return true;
                return false;
            },
            .assignment_expression => return !self.isOwn(node.data.binary.left),
            .call_expression => return self.callReachesOut(node),
            .await_expression => return self.reachesOut(node.data.unary.operand),
            .unary_expression => return self.reachesOut(self.ast.readExtraNode(node.data.extra, 0)),
            else => {
                const inner = unwrap(self.ast, index);
                return inner == index or self.reachesOut(inner);
            },
        }
    }

    fn callReachesOut(self: File, call: ast_mod.Node) bool {
        const callee = unwrap(self.ast, self.ast.readExtraNode(call.data.extra, 0));
        const function = self.ast.getNode(callee);
        switch (function.tag) {
            // Mostly a lowered enum or namespace, or a block with variables of its own.
            .function_expression, .arrow_function_expression => return false,
            .static_member_expression => {
                const object = self.ast.getNode(self.ast.readExtraNode(function.data.extra, 0));
                if (object.tag != .identifier_reference or !std.mem.eql(u8, self.ast.getText(object.span), "Object")) return true;
            },
            .identifier_reference => if (!self.isHelper(callee)) return true,
            else => return true,
        }
        return self.ast.readExtra(call.data.extra, 2) == 0 or
            !self.isOwn(self.ast.readExtraNode(self.ast.readExtra(call.data.extra, 1), 0));
    }

    /// Whether a name or the object of a member is declared in this file.
    fn isOwn(self: File, target: NodeIndex) bool {
        var index = unwrap(self.ast, target);
        while (true) {
            const node = self.ast.getNode(index);
            switch (node.tag) {
                .static_member_expression, .computed_member_expression => index = unwrap(self.ast, self.ast.readExtraNode(node.data.extra, 0)),
                .identifier_reference, .assignment_target_identifier, .binding_identifier => break,
                // A checked read: `__tdz("Foo", Foo)`.
                .call_expression => {
                    if (!self.isHelper(unwrap(self.ast, self.ast.readExtraNode(node.data.extra, 0))) or self.ast.readExtra(node.data.extra, 2) != 2) return false;
                    index = unwrap(self.ast, self.ast.readExtraNode(self.ast.readExtra(node.data.extra, 1), 1));
                },
                else => return false,
            }
        }
        const symbol = self.symbolOf(index) orelse return false;
        return symbol.kind != .import_binding;
    }

    fn isHelper(self: File, index: NodeIndex) bool {
        const semantic = if (self.module.semantic) |*value| value else return false;
        const raw = @backingInt(index);
        const sid = if (raw < semantic.symbol_ids.len) semantic.symbol_ids[raw] orelse return false else return false;
        for (self.module.import_bindings) |binding| if (binding.is_helper and binding.local_symbol.semanticIndex() == sid) return true;
        return false;
    }

    fn symbolOf(self: File, index: NodeIndex) ?@import("../../../semantic/symbol.zig").Symbol {
        const semantic = if (self.module.semantic) |*value| value else return null;
        const raw = @backingInt(index);
        const sid = if (raw < semantic.symbol_ids.len) semantic.symbol_ids[raw] orelse return null else return null;
        return if (sid < semantic.symbols.items.len) semantic.symbols.items[sid] else null;
    }
};
