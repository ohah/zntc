//! A legacy class decorator can replace the class. In
//! `@d class A { m() { return A } }` the method returns the replacement, but the
//! output `let A = class A {}` binds `A` inside the body to the original class.
//! Reads of the name inside the body therefore use a binding of their own. It
//! holds the class while its static elements run and the replacement afterwards.

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast_mod = @import("../parser/ast.zig");
const NodeIndex = ast_mod.NodeIndex;
const Node = ast_mod.Node;
const ast_walk = @import("../parser/ast_walk.zig");
const Span = @import("../lexer/token.zig").Span;
const SymbolId = @import("../semantic/symbol.zig").SymbolId;
const ReferenceFlags = @import("../semantic/symbol.zig").ReferenceFlags;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const es_helpers = @import("es_helpers.zig");
const Transformer = @import("transformer.zig").Transformer;
const Error = Transformer.Error;

pub const Alias = struct {
    source: NodeIndex,
    /// The class's name as its own body sees it.
    inner: u32,
    name: Span,
    symbol: SymbolId,
};

/// Declare the alias in front of a class whose decorator can replace it.
/// Returns whether `end` must be called.
pub fn begin(self: *Transformer, source: NodeIndex, node: Node) Error!bool {
    if (!self.semantic_edit_enabled or !self.options.experimental_decorators or node.tag != .class_declaration) return false;
    const inner = self.class_self_symbol_map.get(@backingInt(source)) orelse return false;
    const body = self.ast.readExtraNode(node.data.extra, ast_mod.ClassExtra.body);
    if (!hasClassDecorator(self, node, body) or !try readsName(self, body, inner)) return false;

    const span = node.span;
    const class_scope = self.outputOwnedScope(source) orelse return giveUp(self, "decorated class has no source scope", .{});
    const kind: ast_mod.VariableDeclarationKind = if (self.options.unsupported.block_scoping) .@"var" else .let;
    var scope = self.outputScopeParent(class_scope);
    if (kind == .@"var") scope = self.nearestVarScope(scope);
    const name = try es_helpers.makeTempVarSpan(self);
    const binding = try es_helpers.makeSyntheticBinding(self, name);
    es_helpers.consumeTempVarSpan(self, name);
    const symbol = try self.declareSyntheticInScope(binding, span, if (kind == .@"var") .variable_var else .variable_let, scope) orelse
        return giveUp(self, "decorated class alias has no SymbolId", .{});
    es_helpers.markStandaloneLateSyntheticTemp(self, symbol, scope);
    try self.pending_nodes.append(self.allocator, try es_helpers.makeVarDeclaration(self, &.{try es_helpers.makeDeclarator(self, binding, .none, span)}, kind, span));
    try self.decorated_class_aliases.append(self.allocator, .{ .source = source, .inner = inner, .name = name, .symbol = symbol });
    return true;
}

pub fn end(self: *Transformer) void {
    _ = self.decorated_class_aliases.pop();
}

/// The alias to read in place of a use of the class's own name.
pub fn read(self: *Transformer, index: NodeIndex) Error!?NodeIndex {
    if (self.decorated_class_aliases.items.len == 0) return null;
    const symbol = self.getSymbolIdAt(index) orelse return null;
    var i = self.decorated_class_aliases.items.len;
    while (i > 0) {
        i -= 1;
        const alias = self.decorated_class_aliases.items[i];
        if (alias.inner != symbol) continue;
        const ref = try reference(self, alias, self.current_scope, .{ .read = true });
        try self.removeSemanticReference(index);
        return ref;
    }
    return null;
}

pub fn find(self: *const Transformer, source: NodeIndex) ?Alias {
    for (self.decorated_class_aliases.items) |alias| if (alias.source == source) return alias;
    return null;
}

/// `alias = value`
pub fn assign(self: *Transformer, alias: Alias, value: NodeIndex, scope: ScopeId) Error!NodeIndex {
    const target = try reference(self, alias, scope, .{ .write = true });
    self.ast.setTag(target, .assignment_target_identifier);
    return es_helpers.makeAssignExpr(self, target, value, self.ast.getNode(alias.source).span, 0);
}

fn reference(self: *Transformer, alias: Alias, scope: ScopeId, flags: ReferenceFlags) Error!NodeIndex {
    const ref = try es_helpers.makeExactSyntheticRefFromSpan(self, alias.name);
    try self.addSyntheticRefInScope(ref, alias.symbol, scope, flags);
    return ref;
}

fn hasClassDecorator(self: *const Transformer, node: Node, body: NodeIndex) bool {
    if (self.ast.readExtra(node.data.extra, ast_mod.ClassExtra.deco_len) > 0) return true;
    if (body.isNone()) return false;
    var members = self.ast.iterateExtraList(self.ast.getNode(body).data.list);
    while (members.next()) |index| {
        const member = self.ast.getNode(index);
        if (member.tag != .method_definition or self.ast.readExtra(member.data.extra, ast_mod.MethodExtra.flags) & ast_mod.MethodFlags.is_static != 0) continue;
        const key = self.ast.getNode(self.ast.readExtraNode(member.data.extra, ast_mod.MethodExtra.key));
        if (!std.mem.eql(u8, self.ast.getText(key.span), "constructor")) continue;
        var parameters = self.ast.iterateExtraList(self.ast.functionParamsList(member));
        while (parameters.next()) |parameter| {
            const value = self.ast.getNode(parameter);
            if (value.tag == .formal_parameter and self.ast.readExtra(value.data.extra, ast_mod.FormalParameterExtra.deco_len) > 0) return true;
        }
    }
    return false;
}

fn readsName(self: *Transformer, body: NodeIndex, inner: u32) Error!bool {
    if (body.isNone()) return false;
    const nodes = try ast_walk.collectReachableNodeIndicesFrom(self.allocator, self.ast, body);
    defer self.allocator.free(nodes);
    for (nodes) |raw| {
        if (self.ast.nodes.items[raw].tag == .identifier_reference and self.getSymbolIdAt(@fromBackingInt(raw)) == inner) return true;
    }
    return false;
}
