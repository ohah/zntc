//! Statements behind a `return`, `throw`, `break` or `continue` of the same list never run.
//!
//! What they declare can still be used: functions stay, `var` leaves a bare declaration, and
//! `let`, `const` and `class` only go when nothing that stays names them.

const std = @import("std");
const ast_mod = @import("../../parser/ast.zig");
const ast_walk = @import("../../parser/ast_walk.zig");
const minify = @import("../minify.zig");
const hoisted_vars = @import("hoisted_vars.zig");
const Ast = ast_mod.Ast;
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const MinifyCtx = minify.MinifyCtx;
const HoistedVars = hoisted_vars.HoistedVars;

/// Deeper nesting is taken to go on.
const max_depth = 32;

pub fn drop(ast: *Ast, ctx: MinifyCtx, owner: u32, hoisted: *HoistedVars, changed: *bool) void {
    dropFallible(ast, ctx, owner, hoisted, changed) catch {};
}

/// Both the read-only prepass and the edit must agree on where a
/// statement list first stops falling through. A final exit has no tail.
fn firstUnreachable(ast: *const Ast, list: ast_mod.NodeList) ?usize {
    if (list.len < 2) return null;
    for (ast.extra_data.items[list.start..][0 .. list.len - 1], 1..) |raw, count| {
        if (leaves(ast, @fromBackingInt(raw), 0)) return count;
    }
    return null;
}

pub fn hasUnreachableTail(ast: *const Ast, node: Node) bool {
    const list = statementsOf(ast, node) orelse return true;
    return firstUnreachable(ast, list) != null;
}

fn dropFallible(ast: *Ast, ctx: MinifyCtx, owner: u32, hoisted: *HoistedVars, changed: *bool) std.mem.Allocator.Error!void {
    const list = statementsOf(ast, ast.nodes.items[owner]) orelse return;
    const reached = firstUnreachable(ast, list) orelse return;
    const scratch = hoisted.scratch;

    const behind = try scratch.dupe(u32, ast.extra_data.items[list.start + reached ..][0 .. list.len - reached]);
    defer scratch.free(behind);
    var names: std.ArrayList(NodeIndex) = .empty;
    defer names.deinit(scratch);
    var droppable: usize = 0;
    for (behind) |raw| {
        const statement: NodeIndex = @fromBackingInt(raw);
        if (!isDroppable(ast, ctx, statement)) continue;
        droppable += 1;
        try lexicalNames(scratch, ast, statement, &names);
    }
    if (droppable == 0) return;
    // Without symbols nobody knows who else names them.
    if (names.items.len != 0 and !try hoisted.countUses(ast, ctx)) return;

    const outcomes = try scratch.alloc(hoisted_vars.Dropped, behind.len);
    defer scratch.free(outcomes);
    var some_gone = false;
    var some_kept = false;
    for (behind, outcomes) |raw, *outcome| {
        const statement: NodeIndex = @fromBackingInt(raw);
        outcome.* = if (isDroppable(ast, ctx, statement)) hoisted.drop(ast, ctx, statement) else .keep;
        if (outcome.* != .keep) some_gone = true;
        // A bare `var a;` that stays names nothing else.
        if (outcome.* == .keep and ast.getNode(statement).tag != .variable_declaration) some_kept = true;
    }
    const still_named = for (names.items) |name| {
        if (some_kept or hoisted.isUsed(ctx, name)) break true;
    } else false;
    if (!some_gone or still_named) {
        for (behind, outcomes) |raw, outcome| if (outcome != .keep) hoisted.restore(ast, ctx, @fromBackingInt(raw));
        return;
    }

    var kept: std.ArrayList(NodeIndex) = .empty;
    defer kept.deinit(scratch);
    for (ast.extra_data.items[list.start..][0..reached]) |raw| try kept.append(scratch, @fromBackingInt(raw));
    for (behind, outcomes) |raw, outcome| switch (outcome) {
        .unused => {},
        .declaration => |declaration| try kept.append(scratch, declaration),
        .keep => try kept.append(scratch, @fromBackingInt(raw)),
    };
    const shorter = try ast.addNodeList(kept.items);
    if (ctx.hasSemantic()) for (behind, outcomes) |raw, outcome| {
        if (outcome != .keep) minify.decrementRefsShallow(ast, ctx, @fromBackingInt(raw));
    };
    const node = &ast.nodes.items[owner];
    if (node.tag == .switch_case) {
        ast.extra_data.items[node.data.extra + 1] = shorter.start;
        ast.extra_data.items[node.data.extra + 2] = shorter.len;
    } else node.data = .{ .list = shorter };
    changed.* = true;
}

/// Whether folding may find something that never runs and names something. Cheap, and only wrong in
/// saying yes.
pub fn mayExist(ast: *const Ast) bool {
    for (ast.nodes.items) |node| switch (node.tag) {
        .if_statement, .conditional_expression => {
            if (!isConstant(ast, node.data.ternary.a, 0)) continue;
            const holds = truth(ast, node.data.ternary.a, 0) orelse return true;
            if (matters(ast, if (holds) node.data.ternary.c else node.data.ternary.b)) return true;
        },
        .logical_expression => if (isConstant(ast, node.data.binary.left, 0)) return true,
        // `while (true)` is common, and its body runs.
        .while_statement => if (isConstant(ast, node.data.binary.left, 0) and truth(ast, node.data.binary.left, 0) != true) return true,
        .block_statement, .function_body, .switch_case => {
            const list = statementsOf(ast, node) orelse continue;
            const reached = firstUnreachable(ast, list) orelse continue;
            for (ast.extra_data.items[list.start..][reached..list.len]) |behind| {
                if (matters(ast, @fromBackingInt(behind))) return true;
            }
        },
        else => {},
    };
    return false;
}

/// Whether something could be named in it. `case 1: return a; break;` is common.
fn matters(ast: *const Ast, index: NodeIndex) bool {
    if (index.isNone() or @backingInt(index) >= ast.nodes.items.len) return false;
    const node = ast.getNode(index);
    return switch (node.tag) {
        .empty_statement, .break_statement, .continue_statement, .debugger_statement, .function_declaration => false,
        .return_statement => !node.data.unary.operand.isNone(),
        else => true,
    };
}

/// What a condition of literals is, if that is easy to say.
fn truth(ast: *const Ast, index: NodeIndex, depth: u32) ?bool {
    if (index.isNone() or @backingInt(index) >= ast.nodes.items.len or depth == max_depth) return null;
    const node = ast.getNode(index);
    return switch (node.tag) {
        .boolean_literal => std.mem.eql(u8, ast.getText(node.span), "true"),
        .numeric_literal => if (std.mem.eql(u8, ast.getText(node.span), "1")) true else if (std.mem.eql(u8, ast.getText(node.span), "0")) false else null,
        .parenthesized_expression => truth(ast, node.data.unary.operand, depth + 1),
        else => null,
    };
}

/// Made of literals only, as a condition is after `define`.
fn isConstant(ast: *const Ast, index: NodeIndex, depth: u32) bool {
    if (index.isNone() or @backingInt(index) >= ast.nodes.items.len or depth == max_depth) return false;
    const node = ast.getNode(index);
    return switch (node.tag) {
        .boolean_literal, .numeric_literal, .string_literal, .null_literal => true,
        .parenthesized_expression => isConstant(ast, node.data.unary.operand, depth + 1),
        .unary_expression => ast.hasExtra(node.data.extra, 0) and isConstant(ast, ast.readExtraNode(node.data.extra, 0), depth + 1),
        .binary_expression => isConstant(ast, node.data.binary.left, depth + 1) and isConstant(ast, node.data.binary.right, depth + 1),
        // `false && x` is known whatever `x` is.
        .logical_expression => isConstant(ast, node.data.binary.left, depth + 1),
        else => false,
    };
}

fn statementsOf(ast: *const Ast, node: Node) ?ast_mod.NodeList {
    const list: ast_mod.NodeList = switch (node.tag) {
        .block_statement, .function_body => node.data.list,
        .switch_case => if (ast.hasExtra(node.data.extra, 2)) .{ .start = ast.readExtra(node.data.extra, 1), .len = ast.readExtra(node.data.extra, 2) } else return null,
        else => return null,
    };
    return if (list.start <= ast.extra_data.items.len and list.len <= ast.extra_data.items.len - list.start) list else null;
}

/// Whether the statement after this one is never reached from it.
fn leaves(ast: *const Ast, index: NodeIndex, depth: u32) bool {
    if (index.isNone() or @backingInt(index) >= ast.nodes.items.len or depth == max_depth) return false;
    const node = ast.getNode(index);
    switch (node.tag) {
        .return_statement, .throw_statement, .break_statement, .continue_statement => return true,
        .if_statement => return leaves(ast, node.data.ternary.b, depth + 1) and leaves(ast, node.data.ternary.c, depth + 1),
        .block_statement => {
            const list = statementsOf(ast, node) orelse return false;
            const statements = ast.extra_data.items[list.start..][0..list.len];
            var left = statements.len;
            while (left > 0) {
                left -= 1;
                const last: NodeIndex = @fromBackingInt(statements[left]);
                if (@backingInt(last) >= ast.nodes.items.len) return false;
                switch (ast.getNode(last).tag) {
                    .function_declaration, .empty_statement => continue,
                    else => return leaves(ast, last, depth + 1),
                }
            }
            return false;
        },
        else => return false,
    }
}

fn isDroppable(ast: *const Ast, ctx: MinifyCtx, statement: NodeIndex) bool {
    var index = statement;
    const known = while (!index.isNone() and @backingInt(index) < ast.nodes.items.len) {
        const node = ast.getNode(index);
        switch (node.tag) {
            // `a: function f() {}` declares `f` like one without the label.
            .labeled_statement => index = node.data.binary.right,
            .expression_statement, .variable_declaration, .class_declaration, .block_statement, .if_statement, .for_statement, .for_in_statement, .for_of_statement, .for_await_of_statement, .while_statement, .do_while_statement, .switch_statement, .try_statement, .return_statement, .throw_statement, .break_statement, .continue_statement, .debugger_statement, .empty_statement => break true,
            else => break false,
        }
    } else false;
    if (!known) return false;
    return if (ctx.semantic_journal) |journal| !journal.ownsGeneratedScope(ast, statement) else true;
}

/// What the statement itself declares for the rest of its list.
fn lexicalNames(scratch: std.mem.Allocator, ast: *const Ast, statement: NodeIndex, names: *std.ArrayList(NodeIndex)) std.mem.Allocator.Error!void {
    const node = ast.getNode(statement);
    switch (node.tag) {
        .class_declaration => {
            const name = ast.readExtraNode(node.data.extra, ast_mod.ClassExtra.name);
            if (!name.isNone()) try names.append(scratch, name);
        },
        .variable_declaration => {
            if (ast.variableDeclarationKind(node) == .@"var") return;
            for (ast.extra_data.items[ast.readExtra(node.data.extra, 1)..][0..ast.readExtra(node.data.extra, 2)]) |raw| {
                var bindings = try ast_walk.bindingIdentifiers(scratch, ast, ast.readExtraNode(ast.nodes.items[raw].data.extra, 0), .{});
                defer bindings.deinit();
                while (try bindings.next()) |name| try names.append(scratch, name);
            }
        },
        else => {},
    }
}
