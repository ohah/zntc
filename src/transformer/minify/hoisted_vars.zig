//! Declarations of statements that never run.
//!
//! `if (false) { var x = 1 }` never assigns `x`, yet it declares `x` for the whole function.
//! When such a statement is dropped, the names that remaining code still uses keep a bare `var x;`.

const std = @import("std");
const ast_mod = @import("../../parser/ast.zig");
const ast_walk = @import("../../parser/ast_walk.zig");
const Ast = ast_mod.Ast;
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Span = @import("../../lexer/token.zig").Span;
const es_helpers = @import("../es_helpers.zig");
const MinifyCtx = @import("../minify.zig").MinifyCtx;

pub const Dropped = union(enum) {
    /// Nothing outside the statement needs its declarations.
    unused,
    /// `var a, b;` that has to take the statement's place.
    declaration: NodeIndex,
    /// The statement must stay as it is.
    keep,
};

/// Counts, per symbol, the live identifiers of one minify pass. The first dropped `var` triggers
/// the only walk over the whole program; later drops subtract just their own statement.
pub const HoistedVars = struct {
    scratch: std.mem.Allocator,
    root: NodeIndex,
    uses: []Uses = &.{},
    counted: std.DynamicBitSetUnmanaged = .{},

    const Uses = struct { declarations: u32 = 0, others: u32 = 0 };

    pub fn deinit(self: *HoistedVars) void {
        self.scratch.free(self.uses);
        self.counted.deinit(self.scratch);
    }

    /// Decide what dropping `statement` leaves behind and, unless it is kept, stop counting it.
    pub fn drop(self: *HoistedVars, ast: *Ast, ctx: MinifyCtx, statement: NodeIndex) Dropped {
        return self.dropFallible(ast, ctx, statement) catch .keep;
    }

    /// Undo `drop` for a statement that stays after all.
    pub fn restore(self: *HoistedVars, ast: *const Ast, ctx: MinifyCtx, statement: NodeIndex) void {
        self.count(ast, ctx, statement, .add) catch {
            // A missing count could hide a use. Forget them all; the next drop counts again.
            self.scratch.free(self.uses);
            self.uses = &.{};
        };
    }

    fn dropFallible(self: *HoistedVars, ast: *Ast, ctx: MinifyCtx, statement: NodeIndex) std.mem.Allocator.Error!Dropped {
        if (statement.isNone()) return .unused;
        var hoisted = try ast_walk.hoistedNames(self.scratch, ast, statement);
        defer hoisted.deinit();
        const hoists = hoisted.variables.items.len + hoisted.functions.items.len != 0;

        // Callers without a transformed root minify the parsed program, which ends the node list.
        const root: NodeIndex = if (self.root.isNone()) @fromBackingInt(@as(u32, @intCast(ast.nodes.items.len - 1))) else self.root;
        const semantic = ctx.hasSemantic() and (!self.root.isNone() or ast.getNode(root).tag == .program or self.uses.len != 0);
        if (semantic and hoists) try self.countFrom(ast, ctx, root);
        try self.count(ast, ctx, statement, .remove);
        if (!hoists) return .unused;
        errdefer self.restore(ast, ctx, statement);

        var needed: std.ArrayList(NodeIndex) = .empty;
        defer needed.deinit(self.scratch);
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer seen.deinit(self.scratch);
        for (hoisted.variables.items) |binding| {
            const raw = @backingInt(binding);
            const sid = if (semantic and raw < ctx.symbol_ids.len) ctx.symbol_ids[raw] else null;
            if (sid) |id| {
                if ((try seen.getOrPut(self.scratch, id)).found_existing or !self.needsDeclaration(ctx, id)) continue;
            }
            try needed.append(self.scratch, binding);
        }
        for (hoisted.functions.items) |binding| {
            // Outside strict code a function in a block also declares a `var` of its name, which
            // has no declarator of its own to keep.
            const raw = @backingInt(binding);
            const sid = if (semantic and raw < ctx.symbol_ids.len) ctx.symbol_ids[raw] else null;
            const alias = if (sid) |id| ctx.symbols[id].annex_b_alias else continue;
            if (alias.variable.isNone() or alias.state != .native) continue;
            if (self.needsDeclaration(ctx, @backingInt(alias.variable))) {
                self.restore(ast, ctx, statement);
                return .keep;
            }
        }
        if (needed.items.len == 0) return .unused;
        if (isBareDeclaration(ast, statement, needed.items.len)) {
            self.restore(ast, ctx, statement);
            return .keep;
        }
        const declaration = try makeDeclaration(self.scratch, ast, needed.items, ast.getNode(statement).span);
        for (needed.items) |binding| try self.count(ast, ctx, binding, .add);
        return .{ .declaration = declaration };
    }

    /// Count now, before the first of several drops. False when symbols are unknown.
    pub fn countUses(self: *HoistedVars, ast: *const Ast, ctx: MinifyCtx) std.mem.Allocator.Error!bool {
        if (!ctx.hasSemantic()) return false;
        if (self.uses.len != 0) return true;
        if (self.root.isNone()) return false;
        try self.countFrom(ast, ctx, self.root);
        return true;
    }

    fn countFrom(self: *HoistedVars, ast: *const Ast, ctx: MinifyCtx, root: NodeIndex) std.mem.Allocator.Error!void {
        if (self.uses.len != 0) return;
        self.uses = try self.scratch.alloc(Uses, ctx.symbols.len);
        @memset(self.uses, .{});
        errdefer {
            self.scratch.free(self.uses);
            self.uses = &.{};
        }
        self.counted.deinit(self.scratch);
        self.counted = .{};
        self.counted = try std.DynamicBitSetUnmanaged.initEmpty(self.scratch, ast.nodes.items.len);
        try self.count(ast, ctx, root, .add);
    }

    /// Whether anything that was not dropped may still name `binding`.
    pub fn isUsed(self: *const HoistedVars, ctx: MinifyCtx, binding: NodeIndex) bool {
        const raw = @backingInt(binding);
        const sid = (if (raw < ctx.symbol_ids.len) ctx.symbol_ids[raw] else null) orelse return true;
        return sid >= self.uses.len or self.needsDeclaration(ctx, sid);
    }

    fn needsDeclaration(self: *const HoistedVars, ctx: MinifyCtx, sid: u32) bool {
        const uses = self.uses[sid];
        if (uses.declarations != 0) return false;
        if (uses.others != 0) return true;
        const scope = ctx.symbols[sid].scope_id;
        if (scope.isNone() or scope.toIndex() >= ctx.scopes.len) return true;
        // Direct eval and `with` name bindings that no identifier shows.
        if (ctx.scopes[scope.toIndex()].blocksMangling()) return true;
        return ctx.keep_script_globals and ctx.scopes[scope.toIndex()].kind == .global;
    }

    const Change = enum { add, remove };

    fn count(self: *HoistedVars, ast: *const Ast, ctx: MinifyCtx, root: NodeIndex, change: Change) std.mem.Allocator.Error!void {
        if (self.uses.len == 0) return;
        var walk: Walk = .{ .vars = self, .ctx = ctx, .change = change };
        try ast_walk.walkPreorderIterative(self.scratch, ast, root, &walk, Walk.visit);
    }

    const Walk = struct {
        vars: *HoistedVars,
        ctx: MinifyCtx,
        change: Change,

        fn visit(self: *Walk, idx: NodeIndex, node: Node) ast_walk.WalkAction {
            const raw = @backingInt(idx);
            // A node made after the count has no identifiers of its own, but may hold counted ones.
            if (raw >= self.vars.counted.capacity()) return .descend;
            const adding = self.change == .add;
            if (self.vars.counted.isSet(raw) == adding) return .skip_children;
            self.vars.counted.setValue(raw, adding);
            const sid = (if (raw < self.ctx.symbol_ids.len) self.ctx.symbol_ids[raw] else null) orelse return .descend;
            if (sid >= self.vars.uses.len) return .descend;
            const uses = &self.vars.uses[sid];
            const counter = if (node.tag == .binding_identifier) &uses.declarations else &uses.others;
            if (adding) counter.* += 1 else counter.* -|= 1;
            return .descend;
        }
    };
};

/// `statement` is already the `var a, b;` that dropping it would leave.
fn isBareDeclaration(ast: *const Ast, statement: NodeIndex, names: usize) bool {
    const node = ast.getNode(statement);
    if (node.tag != .variable_declaration) return false;
    const start = ast.readExtra(node.data.extra, 1);
    const len = ast.readExtra(node.data.extra, 2);
    if (len != names) return false;
    for (ast.extra_data.items[start..][0..len]) |raw| {
        const declarator = ast.nodes.items[raw];
        if (declarator.tag != .variable_declarator or !ast.readExtraNode(declarator.data.extra, 2).isNone()) return false;
    }
    return true;
}

/// Declares the bindings themselves, so each keeps its symbol and declaration record.
fn makeDeclaration(scratch: std.mem.Allocator, ast: *Ast, names: []const NodeIndex, span: Span) std.mem.Allocator.Error!NodeIndex {
    const maker = .{ .ast = ast };
    const declarators = try scratch.alloc(NodeIndex, names.len);
    defer scratch.free(declarators);
    for (names, declarators) |name, *declarator| declarator.* = try es_helpers.makeDeclarator(maker, name, .none, ast.getNode(name).span);
    return es_helpers.makeVarDeclaration(maker, declarators, .@"var", span);
}

/// Declare `declaration`'s names inside `kept`, the statement that replaces the dropped one's
/// parent. False when `kept` has no room for a declaration.
pub fn mergeInto(ast: *Ast, kept: NodeIndex, declaration: NodeIndex) bool {
    const added = ast.getNode(declaration).data.extra;
    const node = ast.getNode(kept);
    switch (node.tag) {
        .block_statement => {
            const list = node.data.list;
            const start = ast.addExtra(@backingInt(declaration)) catch return false;
            ast.extra_data.ensureUnusedCapacity(ast.allocator, list.len) catch return false;
            ast.extra_data.appendSliceAssumeCapacity(ast.extra_data.items[list.start..][0..list.len]);
            ast.nodes.items[@backingInt(kept)].data = .{ .list = .{ .start = start, .len = list.len + 1 } };
        },
        .variable_declaration => {
            if (ast.variableDeclarationKind(node) != .@"var") return false;
            const own = ast.extra_data.items[node.data.extra + 1 ..][0..2].*;
            const extra = ast.extra_data.items[added + 1 ..][0..2].*;
            ast.extra_data.ensureUnusedCapacity(ast.allocator, own[1] + extra[1]) catch return false;
            const start: u32 = @intCast(ast.extra_data.items.len);
            ast.extra_data.appendSliceAssumeCapacity(ast.extra_data.items[own[0]..][0..own[1]]);
            ast.extra_data.appendSliceAssumeCapacity(ast.extra_data.items[extra[0]..][0..extra[1]]);
            ast.extra_data.items[node.data.extra + 1] = start;
            ast.extra_data.items[node.data.extra + 2] = own[1] + extra[1];
        },
        else => return false,
    }
    return true;
}
