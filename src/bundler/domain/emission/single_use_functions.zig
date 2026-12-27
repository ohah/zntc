//! Inline a closed, single-argument expression at its only call. This runs after
//! linking, with source symbols for both the declaration and each emitted read.
//! Keep the original nodes for mappings and leave the shared AST untouched.
const std = @import("std");
const ast_mod = @import("../../../parser/ast.zig");
const walk = @import("../../../parser/ast_walk.zig");
const Ast = ast_mod.Ast;
const Node = ast_mod.Node;
const Index = ast_mod.NodeIndex;
const Codegen = @import("../../../codegen/codegen.zig").Codegen;
const Module = @import("../graph/module.zig").Module;
const SymbolKind = @import("../../../semantic/symbol.zig").SymbolKind;

const Candidate = struct {
    declaration: Index,
    expression: Index,
    parameter_read: Index,
    call: Index = .none,
    argument: Index = .none,
    uses: u32 = 0,
};

const Search = struct {
    cg: *Codegen,
    candidates: std.AutoHashMapUnmanaged(u32, Candidate) = .empty,

    fn visit(self: *Search, idx: Index, node: Node) walk.WalkAction {
        const ast = self.cg.ast;
        switch (node.tag) {
            .identifier_reference, .assignment_target_identifier => {
                const id = self.cg.sourceSymbolId(idx) orelse return .descend;
                if (self.candidates.getPtr(id)) |candidate| candidate.uses += 1;
            },
            .call_expression => {
                const e = node.data.extra;
                if (ast.readExtra(e, 2) != 1 or ast.readExtra(e, 3) != 0) return .descend;
                const callee = ast.readExtraNode(e, 0);
                if (ast.getNode(callee).tag != .identifier_reference) return .descend;
                const id = self.cg.sourceSymbolId(callee) orelse return .descend;
                const candidate = self.candidates.getPtr(id) orelse return .descend;
                const argument = ast.readExtraNode(ast.readExtra(e, 1), 0);
                if (ast.getNode(argument).tag == .spread_element) return .descend;
                candidate.call = idx;
                candidate.argument = argument;
            },
            else => {},
        }
        return .descend;
    }
};

pub fn prepare(cg: *Codegen, module: *const Module, root: Index) !void {
    const sem = module.semantic orelse return;
    if (sem.scopes.len == 0 or sem.scopes[0].kind != .module or sem.scopes[0].blocksMangling()) return;
    const ast = cg.ast;
    if (ast.getNode(root).tag != .program) return;
    var search: Search = .{ .cg = cg };
    defer search.candidates.deinit(cg.allocator);
    // A const arrow has a TDZ. Accept it only in the initial prefix of an
    // acyclic module, before any statement that could invoke another function.
    // An external dependency can re-enter through an untracked cycle.
    var prefix = true;
    for (module.import_records) |record| {
        if (record.is_external) {
            prefix = false;
            break;
        }
    }
    var statements = ast.iterateExtraList(ast.getNode(root).data.list);
    while (statements.next()) |idx| {
        if (idx.isNone()) continue;
        const node = ast.getNode(idx);
        var function = node;
        var binding: Index = undefined;
        switch (node.tag) {
            .directive, .hashbang, .empty_statement, .import_declaration => continue,
            .function_declaration => {
                if (ast.readExtra(node.data.extra, ast_mod.FunctionExtra.flags) != 0) continue;
                binding = ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name);
            },
            .variable_declaration => {
                if (!prefix) continue;
                prefix = false;
                const e = node.data.extra;
                if (ast.variableDeclarationKind(node).isUsing() or ast.readExtra(e, 2) != 1) continue;
                const declarator = ast.getNode(ast.readExtraNode(ast.readExtra(e, 1), 0));
                if (declarator.tag != .variable_declarator) continue;
                binding = ast.readExtraNode(declarator.data.extra, 0);
                if (ast.getNode(binding).tag != .binding_identifier) continue;
                const init = ast.readExtraNode(declarator.data.extra, 2);
                if (init.isNone()) continue;
                function = ast.getNode(init);
                if (function.tag != .arrow_function_expression) continue;
                prefix = true;
                if (ast.readExtra(function.data.extra, ast_mod.ArrowExtra.flags) != 0) continue;
            },
            else => {
                prefix = false;
                continue;
            },
        }
        const id = cg.sourceSymbolId(binding) orelse continue;
        if (id >= sem.symbols.items.len) continue;
        const symbol = sem.symbols.items[id];
        // The bundler may have lowered the declaration to var already.
        const expected: SymbolKind = if (node.tag == .variable_declaration) .variable_const else .function_decl;
        if (symbol.kind != expected) continue;
        if (symbol.scope_id.toIndex() != 0 or symbol.isSynthetic() or symbol.isExported() or
            symbol.reference_count != 1 or symbol.write_count != 0) continue;
        const params = ast.functionParams(function);
        if (params.len != 1) continue;
        const param = parameterId(cg, params[0]) orelse continue;
        const expression = returnExpression(ast, function) orelse continue;
        const read = initialRead(cg, expression, param) orelse continue;
        try search.candidates.put(cg.allocator, id, .{ .declaration = idx, .expression = expression, .parameter_read = read });
    }
    if (search.candidates.count() == 0) return;
    for (module.export_bindings) |binding| {
        if (binding.kind != .local) continue;
        const id = binding.symbol.semanticIndex() orelse return;
        _ = search.candidates.remove(id);
    }
    if (search.candidates.count() == 0) return;
    // Check the actual transformed tree too. A read may have moved or been
    // duplicated, and a reference need not be a direct call.
    try walk.walkPreorderIterative(cg.allocator, ast, root, &search, Search.visit);
    var candidates = search.candidates.valueIterator();
    while (candidates.next()) |candidate| {
        if (candidate.uses != 1 or candidate.call.isNone()) continue;
        try cg.single_use.put(cg.allocator, candidate.declaration, .none);
        try cg.single_use.put(cg.allocator, candidate.call, candidate.expression);
        try cg.single_use.put(cg.allocator, candidate.parameter_read, candidate.argument);
    }
}

fn parameterId(cg: *Codegen, raw: u32) ?u32 {
    const ast = cg.ast;
    var idx: Index = @fromBackingInt(raw);
    const node = ast.getNode(idx);
    if (node.tag == .formal_parameter) {
        const fp = ast_mod.FormalParameterExtra;
        if (!ast.readExtraNode(node.data.extra, fp.default).isNone() or ast.readExtra(node.data.extra, fp.deco_len) != 0) return null;
        idx = ast.readExtraNode(node.data.extra, fp.pattern);
    }
    const tag = ast.getNode(idx).tag;
    if (tag != .binding_identifier and tag != .assignment_target_identifier) return null;
    const id = cg.sourceSymbolId(idx) orelse return null;
    if (id >= cg.options.semantic_symbols.len or cg.options.semantic_symbols[id].kind != .parameter) return null;
    return id;
}

fn returnExpression(ast: *const Ast, function: Node) ?Index {
    const body = ast.functionBodyBlock(function) orelse return null;
    const node = ast.getNode(body);
    if (node.tag != .block_statement and node.tag != .function_body) return body;
    if (node.data.list.len != 1) return null;
    const stmt = ast.getNode(ast.readExtraNode(node.data.list.start, 0));
    if (stmt.tag != .return_statement or stmt.data.unary.operand.isNone()) return null;
    return stmt.data.unary.operand;
}

fn literal(node: Node) bool {
    return switch (node.tag) {
        .numeric_literal, .string_literal, .boolean_literal, .null_literal => true,
        else => false,
    };
}

// A callback such as (total, item) => total + item.amount travels with
// the call only if all its reads resolve to its own plain parameters.
fn closedCallback(cg: *Codegen, node: Node) bool {
    const ast = cg.ast;
    if (node.tag != .arrow_function_expression or ast.readExtra(node.data.extra, ast_mod.ArrowExtra.flags) != 0) return false;
    const params = ast.functionParams(node);
    if (params.len == 0 or params.len > 2) return false;
    var ids: [2]u32 = undefined;
    for (params, 0..) |raw, i| ids[i] = parameterId(cg, raw) orelse return false;
    const body = ast.getNode(returnExpression(ast, node) orelse return false);
    if (body.tag != .binary_expression) return false;
    for ([_]Index{ body.data.binary.left, body.data.binary.right }) |operand| {
        var idx = operand;
        while (ast.getNode(idx).tag == .static_member_expression) idx = ast.readExtraNode(ast.getNode(idx).data.extra, 0);
        if (literal(ast.getNode(idx))) continue;
        if (ast.getNode(idx).tag != .identifier_reference) return false;
        const id = cg.sourceSymbolId(idx) orelse return false;
        if (std.mem.indexOfScalar(u32, ids[0..params.len], id) == null) return false;
    }
    return true;
}

// Walk back from the result to the first evaluation. Everything off that
// path is closed and cannot read the parameter. A direct call of the
// parameter would give a member argument a receiver, so only call methods.
fn initialRead(cg: *Codegen, expression: Index, parameter: u32) ?Index {
    const ast = cg.ast;
    var idx = expression;
    while (true) {
        const node = ast.getNode(idx);
        switch (node.tag) {
            .identifier_reference => return if (idx != expression and cg.sourceSymbolId(idx) == parameter) idx else null,
            .static_member_expression => idx = ast.readExtraNode(node.data.extra, 0),
            .binary_expression => {
                if (!literal(ast.getNode(node.data.binary.right))) return null;
                idx = node.data.binary.left;
            },
            .call_expression => {
                const e = node.data.extra;
                const callee = ast.readExtraNode(e, 0);
                if (ast.getNode(callee).tag != .static_member_expression) return null;
                var args = ast.iterateExtraList(.{ .start = ast.readExtra(e, 1), .len = ast.readExtra(e, 2) });
                while (args.next()) |arg| {
                    const value = ast.getNode(arg);
                    if (!literal(value) and !closedCallback(cg, value)) return null;
                }
                idx = callee;
            },
            else => return null,
        }
    }
}
