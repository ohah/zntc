//! Static renames for parameter initializers that are moved into an ES5 body.
//!
//! Parameter expressions run before the body's var/function environment exists.
//! Keep distinct source SymbolIds distinct after lowering: a body binding must not
//! intercept an outer read/write, and a body function must not be overwritten by
//! the initialization of a same-named destructuring/default/rest parameter.
//!
//! Shared parameter/body-var identities are split before block renaming when a
//! parameter initializer actually references the parameter. Dynamic eval/with
//! still require an explicit parameter/body scope model.

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast_mod = @import("../parser/ast.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const Scope = @import("../semantic/scope.zig").Scope;
const Symbol = @import("../semantic/symbol.zig").Symbol;
const Table = @import("block_rename_table.zig").Table;
const es_helpers = @import("es_helpers.zig");
const Scanner = @import("../lexer/scanner.zig").Scanner;

fn symbolsOf(self: anytype) []const Symbol {
    if (self.semantic_editor) |*editor| return editor.symbols.items;
    return self.symbols;
}

fn scopesOf(self: anytype) []const Scope {
    if (self.semantic_editor) |*editor| return editor.scopes.items;
    return self.scopes;
}

fn scopeMapsOf(self: anytype) []const std.StringHashMapUnmanaged(usize) {
    if (self.semantic_editor) |*editor| return editor.scope_maps.items;
    return self.scope_maps;
}

fn scopeOwnersOf(self: anytype) *const std.AutoHashMapUnmanaged(u32, u32) {
    if (self.semantic_editor) |*editor| return &editor.scope_owner_map;
    return &self.scope_owner_map;
}

/// Resolve a source declaration from its AST binding anchor and current
/// SymbolId. A scope map is a useful index, but its row is not an independent
/// witness that the selected symbol owns this exact lexical spelling.
fn sourceBindingIdAt(self: anytype, symbols: []const Symbol, binding: ast_mod.NodeIndex, scope: ScopeId, name: []const u8) ?u32 {
    if (binding.isNone() or @backingInt(binding) >= self.ast.nodes.items.len) return null;
    const node = self.ast.getNode(binding);
    if (node.tag != .binding_identifier) return null;
    const id = self.getSymbolIdAt(binding) orelse return null;
    if (id >= symbols.len or symbols[id].scope_id != scope) return null;
    const symbol = symbols[id];
    const symbol_name = if (symbol.synthetic_name.len > 0) symbol.synthetic_name else self.ast.getText(symbol.name);
    if (!Scanner.identifierNamesEqual(symbol_name, name) or
        !Scanner.identifierNamesEqual(self.ast.identifierNameText(node), name)) return null;
    return id;
}

fn scopeMapOwnerId(self: anytype, symbols: []const Symbol, scope: ScopeId, name: []const u8, raw_id: usize) ?u32 {
    if (raw_id >= symbols.len or symbols[raw_id].scope_id != scope) return null;
    const symbol = symbols[raw_id];
    const symbol_name = if (symbol.synthetic_name.len > 0) symbol.synthetic_name else self.ast.getText(symbol.name);
    if (!Scanner.identifierNamesEqual(symbol_name, name)) return null;
    return @intCast(raw_id);
}

fn containsIdentifierName(names: *const std.StringHashMapUnmanaged(void), name: []const u8) bool {
    var iter = names.keyIterator();
    while (iter.next()) |candidate| if (Scanner.identifierNamesEqual(candidate.*, name)) return true;
    return false;
}

fn hasFunctionBinding(
    self: anytype,
    symbols: []const Symbol,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    scope_raw: usize,
    scope: ScopeId,
    name: []const u8,
) bool {
    if (scope_raw >= scope_maps.len) return false;
    if (scope_maps[scope_raw].get(name)) |raw_id| {
        if (scopeMapOwnerId(self, symbols, scope, name, raw_id)) |id| return symbols[id].kind.isFunctionLike();
        // Only an invalid present row needs the slower source-anchor fallback.
    } else return false;
    for (self.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .binding_identifier) continue;
        const binding: ast_mod.NodeIndex = @fromBackingInt(@intCast(raw));
        const id = sourceBindingIdAt(self, symbols, binding, scope, name) orelse continue;
        if (symbols[id].kind.isFunctionLike()) return true;
    }
    return false;
}

fn addSourceBindingRenames(self: anytype, result: *Table, symbols: []const Symbol, scope: ScopeId, name: []const u8) @import("failure.zig").Error!void {
    for (self.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .binding_identifier) continue;
        const binding: ast_mod.NodeIndex = @fromBackingInt(@intCast(raw));
        const id = sourceBindingIdAt(self, symbols, binding, scope, name) orelse continue;
        const kind = symbols[id].kind;
        if (kind == .variable_var or kind == .variable_let or kind == .variable_const or kind == .class_decl)
            try result.put(self.allocator, id, {});
    }
    // Function declaration instantiation can retain several declaration
    // anchors for one owner. Only attached declarations participate in output.
    for (self.ast.nodes.items) |declaration| {
        if (declaration.tag != .function_declaration) continue;
        const binding = self.ast.readExtraNode(declaration.data.extra, ast_mod.FunctionExtra.name);
        const id = sourceBindingIdAt(self, symbols, binding, scope, name) orelse continue;
        if (symbols[id].kind.isFunctionLike()) try result.put(self.allocator, id, {});
    }
}

/// Dynamic lookup in a parameter expression is distinct from a body `eval`:
/// the analyzer propagates body flags to the parameter scope's ancestors.
pub fn parameterListHasDynamicLookup(self: anytype, params: ast_mod.NodeList) @import("failure.zig").Error!bool {
    for (self.ast.extra_data.items[params.start .. params.start + params.len]) |raw_param| {
        if (try nodeHasDynamicLookup(self, @fromBackingInt(@intCast(raw_param)))) return true;
    }
    return false;
}

/// Find dynamic lookup without relying on the optional semantic graph. This is
/// also used to fail closed in semantic-less transformer entry points, where a
/// moved parameter initializer cannot be isolated from body `var` bindings.
pub fn nodeHasDynamicLookup(self: anytype, root: ast_mod.NodeIndex) @import("failure.zig").Error!bool {
    if (root.isNone() or @backingInt(root) >= self.ast.nodes.items.len) return false;
    const reachable = try ast_walk.collectReachableNodeIndicesFrom(self.allocator, self.ast, root);
    defer self.allocator.free(reachable);
    for (reachable) |raw| {
        if (raw >= self.ast.nodes.items.len) continue;
        const node = self.ast.nodes.items[raw];
        if (node.tag == .with_statement) return true;
        if (node.tag != .call_expression) continue;
        var callee_idx = self.ast.readExtraNode(node.data.extra, 0);
        while (!callee_idx.isNone() and @backingInt(callee_idx) < self.ast.nodes.items.len) {
            const callee = self.ast.getNode(callee_idx);
            if (callee.tag == .parenthesized_expression) {
                callee_idx = callee.data.unary.operand;
                continue;
            }
            if (callee.tag != .identifier_reference) break;
            const raw_name = self.ast.identifierNameText(callee);
            if (std.mem.eql(u8, raw_name, "eval")) return true;
            if (std.mem.indexOfScalar(u8, raw_name, '\\') != null) {
                var decode_buffer: [64]u8 = undefined;
                const decoded_name = Scanner.decodeIdentifierEscapesInto(raw_name, &decode_buffer) orelse break;
                if (std.mem.eql(u8, decoded_name, "eval")) return true;
            }
            break;
        }
    }
    return false;
}

pub fn functionBodyHasDynamicLookup(self: anytype, function_scope: ScopeId, body: ast_mod.NodeIndex) @import("failure.zig").Error!bool {
    const scopes = scopesOf(self);
    if (!function_scope.isNone() and function_scope.toIndex() < scopes.len) {
        const scope = scopes[function_scope.toIndex()];
        if (scope.subtree_has_direct_eval or scope.subtree_has_with) return true;
    }
    return nodeHasDynamicLookup(self, body);
}

/// Whether this function's default parameters stay native because `eval` or
/// `with` could observe the difference. Arrows in such defaults cannot use the
/// aliases declared in the function body.
pub fn retainsNativeParameters(self: anytype, params: ast_mod.NodeList, function_scope: ScopeId, body: ast_mod.NodeIndex) @import("failure.zig").Error!bool {
    if (!self.options.unsupported.arrow or !self.options.unsupported.default_params or params.len == 0) return false;
    const Params = @import("es2015_params.zig").ES2015Params(@TypeOf(self.*));
    if (!Params.hasDefaultOrRest(self, params)) return false;
    return try parameterListHasDynamicLookup(self, params) or try functionBodyHasDynamicLookup(self, function_scope, body);
}

fn functionParamsNode(self: anytype, function_raw: u32) ?u32 {
    if (function_raw >= self.ast.nodes.items.len) return null;
    const function = self.ast.nodes.items[function_raw];
    const slot: u32 = switch (function.tag) {
        .arrow_function_expression => 0,
        .function_declaration, .function_expression, .function, .method_definition => 1,
        else => return null,
    };
    if (!self.ast.hasExtra(function.data.extra, slot)) return null;
    const raw = self.ast.extra_data.items[function.data.extra + slot];
    if (raw == @backingInt(ast_mod.NodeIndex.none) or raw >= self.ast.nodes.items.len) return null;
    return raw;
}

/// Function body scope → its separate parameter scope, for functions whose
/// parameter list owns a scope of its own (a non-simple parameter list).
/// ES5 lowering moves those parameter expressions into the body, so a block
/// binding hoisted to the body sees what the parameter expressions read (#5648).
pub fn parameterScopesByBody(self: anytype) @import("failure.zig").Error!std.AutoHashMapUnmanaged(u32, u32) {
    var result: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    errdefer result.deinit(self.allocator);
    const scope_owners = scopeOwnersOf(self);
    for (0..self.ast.nodes.items.len) |raw| {
        const params_raw = functionParamsNode(self, @intCast(raw)) orelse continue;
        const body_scope = scope_owners.get(@intCast(raw)) orelse continue;
        const parameter_scope = scope_owners.get(params_raw) orelse continue;
        if (body_scope == parameter_scope) continue;
        try result.put(self.allocator, body_scope, parameter_scope);
    }
    return result;
}

/// The analyzer intentionally unifies a simple parameter with a body `var`.
/// For a non-simple parameter list that is lowered to ES5, however, parameter
/// initializers and the body have separate environments. Split only identities
/// that are actually referenced from the parameter list, then keep the body
/// `var` on the source identity and give the parameter side a fresh SID.
/// Native expression-free object-rest parameters and body vars share one
/// actual environment. Do not invent a split parameter identity or body wrapper.
pub fn sharedNativeParameterEnvironment(self: anytype, owner: ast_mod.NodeIndex, params_node: ast_mod.NodeIndex, body_scope: ScopeId) @import("failure.zig").Error!bool {
    if (!self.semantic_edit_enabled or self.options.unsupported.default_params) return false;
    const node = self.ast.getNode(owner);
    switch (node.tag) {
        .function, .function_declaration, .function_expression => {},
        else => return false,
    }
    if (self.ast.readExtra(node.data.extra, ast_mod.FunctionExtra.flags) & (ast_mod.FunctionFlags.is_async | ast_mod.FunctionFlags.is_generator) != 0) return false;
    const scopes = scopesOf(self);
    if (body_scope.isNone() or body_scope.toIndex() >= scopes.len or scopes[body_scope.toIndex()].kind != .function or scopes[body_scope.toIndex()].is_strict) return false;
    const params = self.ast.getNode(params_node);
    if (params.tag != .formal_parameters or self.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.params) != params_node or self.outputOwnedScope(owner) != body_scope) return false;
    if (self.outputOwnedScope(params_node)) |scope| if (scope != body_scope) return false;
    if (try ast_walk.parameterListHasExpressions(self.allocator, self.ast, params.data.list)) return false;
    return @import("es2015_params.zig").ES2015Params(@TypeOf(self.*)).hasObjectRestParam(self, params.data.list);
}

pub fn splitMergedParameterBodyVars(self: anytype) @import("failure.zig").Error!Table {
    var split_parameters: Table = .empty;
    errdefer split_parameters.deinit(self.allocator);
    if ((!self.options.unsupported.default_params and !self.options.unsupported.object_spread and
        !self.options.unsupported.async_await and !self.options.unsupported.async_generator and !self.options.unsupported.class and
        !@import("native_parameter_cells.zig").hasPotentialClassWork(self)) or
        !self.semantic_edit_enabled or self.scopes.len == 0) return split_parameters;

    const source_symbols = symbolsOf(self);
    const scopes = scopesOf(self);
    const ParameterBodyKey = struct { scope: ScopeId, parameter: u32 };
    var copies_by_parameter: std.AutoHashMapUnmanaged(ParameterBodyKey, u32) = .empty;
    defer copies_by_parameter.deinit(self.allocator);
    for (source_symbols, 0..) |_, index| {
        const role = (@import("../semantic/parameter_body_var.zig").forSymbol(source_symbols, @fromBackingInt(@as(u32, @intCast(index)))) catch
            return giveUp(self, "invalid initial parameter/body-var copy role", .{})) orelse continue;
        const entry = try copies_by_parameter.getOrPut(self.allocator, .{ .scope = source_symbols[index].scope_id, .parameter = @backingInt(role.parameter) });
        if (entry.found_existing and entry.value_ptr.* != @backingInt(role.variable))
            return giveUp(self, "one parameter has conflicting body variable identities", .{});
        entry.value_ptr.* = @backingInt(role.variable);
    }
    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    defer reserved.deinit(self.allocator);
    for (source_symbols) |symbol| try reserveIdentifier(self, &reserved, self.ast.getText(symbol.name));
    if (self.unresolved_references) |unresolved| {
        var names = unresolved.keyIterator();
        while (names.next()) |name| try reserveIdentifier(self, &reserved, name.*);
    }
    for (self.ast.nodes.items) |node| switch (node.tag) {
        .binding_identifier, .identifier_reference, .assignment_target_identifier, .jsx_identifier => try reserveIdentifier(self, &reserved, self.ast.identifierNameText(node)),
        else => {},
    };

    const semantic_edit = @import("transformer/semantic_edit.zig");
    // Splitting appends synthetic binding nodes to the AST. Iterate stable
    // indices and reload each node so a nodes.items reallocation cannot leave
    // this traversal holding a stale slice pointer.
    const original_node_count = self.ast.nodes.items.len;
    for (0..original_node_count) |function_raw| {
        const function = self.ast.nodes.items[function_raw];
        const params = self.ast.functionParamsList(function);
        if (params.len == 0) continue;
        const function_flags = functionFlags(self, function);
        const native_cells_apply = try movesParametersIntoBody(self, @fromBackingInt(@intCast(function_raw)));
        const lowering = try loweringOf(self, function, params, native_cells_apply);
        const separates_body = lowering.separates_body;
        const non_simple = lowering.non_simple;
        const lowers_parameters = lowering.parameters;
        if (!lowers_parameters and !separates_body) continue;
        const scope_raw = self.scope_owner_map.get(@intCast(function_raw)) orelse continue;
        if (scope_raw >= scopes.len) continue;
        const function_scope: ScopeId = @fromBackingInt(@intCast(scope_raw));
        const scope = scopes[scope_raw];
        if (scope.kind != .function) continue;

        const actual_params = functionParamsNode(self, @intCast(function_raw)) orelse continue;
        if (!native_cells_apply and !separates_body and try sharedNativeParameterEnvironment(self, @fromBackingInt(@intCast(function_raw)), @fromBackingInt(actual_params), function_scope)) continue;

        const body_dynamic_lookup = scope.subtree_has_direct_eval or scope.subtree_has_with;
        const parameter_dynamic_lookup = try parameterListHasDynamicLookup(self, params);
        const can_wrap_dynamic_body = !self.options.unsupported.arrow and
            ((function_flags & ast_mod.FunctionFlags.is_async) == 0 or !self.options.unsupported.async_await) and
            (function_flags & ast_mod.FunctionFlags.is_generator) == 0;
        // The body wrapper gives body vars their own dynamic-eval environment.
        // Only split shared parameter/body identities when parameter expressions
        // themselves are statically nameable and that wrapper will be emitted.
        const split_dynamic_body_vars = body_dynamic_lookup and !parameter_dynamic_lookup and can_wrap_dynamic_body;
        const split_vars = lowers_parameters and (!scope.blocksMangling() or split_dynamic_body_vars);
        if (!split_vars and !separates_body) continue;
        const body = self.ast.functionBodyBlock(function) orelse continue;

        var body_vars: std.AutoHashMapUnmanaged(u32, ast_mod.NodeIndex) = .empty;
        defer body_vars.deinit(self.allocator);
        const body_nodes = try @import("../parser/ast_walk.zig").collectReachableNodeIndicesFrom(self.allocator, self.ast, body);
        defer self.allocator.free(body_nodes);
        if (split_vars) for (body_nodes) |raw| {
            if (raw >= self.ast.nodes.items.len) continue;
            const declaration = self.ast.nodes.items[raw];
            if (declaration.tag != .variable_declaration or self.ast.variableDeclarationKind(declaration) != .@"var") continue;
            const extra = declaration.data.extra;
            if (extra + 2 >= self.ast.extra_data.items.len) continue;
            const start = self.ast.extra_data.items[extra + 1];
            const len = self.ast.extra_data.items[extra + 2];
            if (start > self.ast.extra_data.items.len or len > self.ast.extra_data.items.len - start) continue;
            for (self.ast.extra_data.items[start .. start + len]) |raw_declarator| {
                const declarator: @import("../parser/ast.zig").NodeIndex = @fromBackingInt(@intCast(raw_declarator));
                if (declarator.isNone() or @backingInt(declarator) >= self.ast.nodes.items.len) continue;
                const declarator_node = self.ast.getNode(declarator);
                if (declarator_node.tag != .variable_declarator or declarator_node.data.extra >= self.ast.extra_data.items.len) continue;
                const pattern: @import("../parser/ast.zig").NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[declarator_node.data.extra]));
                if (pattern.isNone()) continue;
                var bindings = try @import("../parser/ast_walk.zig").bindingIdentifiers(self.allocator, self.ast, pattern, .{});
                defer bindings.deinit();
                while (try bindings.next()) |binding| {
                    const id = self.getSymbolIdAt(binding) orelse continue;
                    const symbols = symbolsOf(self);
                    if (id >= symbols.len or symbols[id].scope_id != function_scope) continue;
                    if (symbols[id].kind != .parameter and symbols[id].kind != .variable_var) continue;
                    const entry = try body_vars.getOrPut(self.allocator, id);
                    if (!entry.found_existing) entry.value_ptr.* = binding;
                }
            }
        };
        // A body function of the same name owns that shared cell: its value
        // replaces the parameter's before the first statement runs. Lowering
        // turns the parameter into an assignment inside the body, after the
        // engine already created the function, so it needs its own storage.
        var body_functions: std.AutoHashMapUnmanaged(u32, ast_mod.NodeIndex) = .empty;
        defer body_functions.deinit(self.allocator);
        try collectParameterFunctions(self, body, function_scope, &body_functions);
        if (separates_body and !scope.is_strict and !scope.blocksMangling())
            try collectParametersHiddenByBlockFunctions(self, params, body_nodes, function_scope, &split_parameters);
        if (body_vars.count() == 0 and body_functions.count() == 0) continue;

        var parameter_refs: std.ArrayList(@import("../parser/ast.zig").NodeIndex) = .empty;
        defer parameter_refs.deinit(self.allocator);
        var referenced_shared_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer referenced_shared_ids.deinit(self.allocator);
        for (self.ast.extra_data.items[params.start .. params.start + params.len]) |raw_param| {
            const param: @import("../parser/ast.zig").NodeIndex = @fromBackingInt(@intCast(raw_param));
            const refs = try @import("../semantic/reference_walk.zig").collectIdentifierReferences(self.allocator, self.ast, param);
            defer self.allocator.free(refs);
            for (refs) |reference| {
                try parameter_refs.append(self.allocator, reference);
                const id = self.getSymbolIdAt(reference) orelse continue;
                if (body_vars.contains(id)) try referenced_shared_ids.put(self.allocator, id, {});
            }
        }
        if (split_dynamic_body_vars or native_cells_apply) {
            var body_var_ids = body_vars.keyIterator();
            while (body_var_ids.next()) |id| try referenced_shared_ids.put(self.allocator, id.*, {});
        }

        var body_function_ids = body_functions.keyIterator();
        while (body_function_ids.next()) |id| try referenced_shared_ids.put(self.allocator, id.*, {});

        var split_by_source: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer split_by_source.deinit(self.allocator);
        for (self.ast.extra_data.items[params.start .. params.start + params.len]) |raw_param| {
            const param: @import("../parser/ast.zig").NodeIndex = @fromBackingInt(@intCast(raw_param));
            var bindings = try @import("../parser/ast_walk.zig").bindingIdentifiers(self.allocator, self.ast, param, .{ .cover_grammar_assignment = true });
            defer bindings.deinit();
            while (try bindings.next()) |binding| {
                const source_id = self.getSymbolIdAt(binding) orelse continue;
                if (!referenced_shared_ids.contains(source_id) or split_by_source.contains(source_id)) continue;
                const body_function = body_functions.get(source_id);
                const body_declaration = if (body_function) |declaration|
                    self.ast.readExtraNode(self.ast.getNode(declaration).data.extra, ast_mod.FunctionExtra.name)
                else
                    body_vars.get(source_id) orelse continue;
                const alias_name = try freshParameterAlias(self, &reserved);
                const alias_span = try self.ast.addString(alias_name);
                const maybe_parameter_id = try semantic_edit.splitParameterBodyVarBinding(
                    self,
                    binding,
                    source_id,
                    alias_span,
                    body_declaration,
                    if (body_function) |declaration| self.ast.readExtra(self.ast.getNode(declaration).data.extra, ast_mod.FunctionExtra.flags) else null,
                );
                const parameter_id = maybe_parameter_id orelse continue;
                try split_by_source.put(self.allocator, source_id, @backingInt(parameter_id));
                try split_parameters.put(self.allocator, @backingInt(parameter_id), {});
                if (body_function) |declaration| {
                    // The function value is already in place. Only a mapped
                    // `arguments` object can still see the parameter's cell.
                    if (!non_simple and function.tag != .arrow_function_expression and
                        try @import("transformer/driver.zig").sloppyBodyReadsArguments(self, function_scope, body))
                        try prependMappedParameterWrite(self, body, function_scope, parameter_id, declaration);
                    continue;
                }
                try self.parameter_body_var_copies.append(self.allocator, .{
                    .function_scope = function_scope,
                    .body_var_symbol_id = source_id,
                    .parameter_symbol_id = @backingInt(parameter_id),
                    .source_span = self.ast.getNode(body_declaration).span,
                });
            }
        }

        var split_iter = split_by_source.iterator();
        while (split_iter.next()) |entry| {
            const source_id = entry.key_ptr.*;
            const parameter_id: @import("../semantic/symbol.zig").SymbolId = @fromBackingInt(@intCast(entry.value_ptr.*));
            for (parameter_refs.items) |reference| {
                if (self.getSymbolIdAt(reference) != source_id) continue;
                try semantic_edit.rebindParameterBodyVarReference(self, reference, parameter_id);
            }
        }

        // A parameter expression gives the parameters their own environment, so a
        // same-named body `var` is a separate binding that starts with the
        // parameter's value (FunctionDeclarationInstantiation). Lowering moves
        // both into one ES5 function scope, so copy that value explicitly (#5452).
        {
            const current_symbols = symbolsOf(self);
            for (self.ast.extra_data.items[params.start .. params.start + params.len]) |raw_param| {
                const param: @import("../parser/ast.zig").NodeIndex = @fromBackingInt(@intCast(raw_param));
                var bindings = try @import("../parser/ast_walk.zig").bindingIdentifiers(self.allocator, self.ast, param, .{ .cover_grammar_assignment = true });
                defer bindings.deinit();
                while (try bindings.next()) |binding| {
                    const parameter_raw = self.getSymbolIdAt(binding) orelse continue;
                    if (parameter_raw >= current_symbols.len) continue;
                    const parameter = current_symbols[parameter_raw];
                    if (parameter.kind != .parameter) continue;
                    const body_raw = copies_by_parameter.get(.{ .scope = function_scope, .parameter = parameter_raw }) orelse continue;
                    if (body_raw >= current_symbols.len) continue;
                    const body_id: u32 = @intCast(body_raw);
                    const body_var_span = self.ast.getNode(body_vars.get(body_id) orelse continue).span;
                    if (body_id == parameter_raw or
                        current_symbols[body_raw].scope_id != function_scope) continue;

                    try split_parameters.put(self.allocator, parameter_raw, {});
                    const already_copied = for (self.parameter_body_var_copies.items) |copy| {
                        if (copy.function_scope == function_scope and copy.body_var_symbol_id == body_id and copy.parameter_symbol_id == parameter_raw) break true;
                    } else false;
                    if (!already_copied) {
                        try self.parameter_body_var_copies.append(self.allocator, .{
                            .function_scope = function_scope,
                            .body_var_symbol_id = body_id,
                            .parameter_symbol_id = parameter_raw,
                            .source_span = body_var_span,
                            .native_fdi_role = true,
                        });
                    }
                }
            }
        }
    }
    return split_parameters;
}

/// How a target rewrites the parameter list and body of one function.
const Lowering = struct {
    /// Parameter initialization moves into the body.
    parameters: bool,
    /// The body becomes a function of its own inside the original function.
    separates_body: bool,
    non_simple: bool,
};

/// All parameters of `owner` become variables of its body for a target with native defaults.
fn movesParametersIntoBody(self: anytype, owner: ast_mod.NodeIndex) @import("failure.zig").Error!bool {
    const cells = @import("native_parameter_cells.zig");
    return try cells.applies(self, owner) or try cells.movesConstructorDefaults(self, owner);
}

fn loweringOf(self: anytype, function: ast_mod.Node, params: ast_mod.NodeList, native_cells_apply: bool) @import("failure.zig").Error!Lowering {
    const Params = @import("es2015_params.zig").ES2015Params(@TypeOf(self.*));
    const unsupported = self.options.unsupported;
    const flags = functionFlags(self, function);
    const is_async = flags & ast_mod.FunctionFlags.is_async != 0;
    const non_simple = Params.hasDefaultOrRest(self, params);
    return .{
        .non_simple = non_simple,
        // Native defaults keep the parameter environment native unless the
        // exact cell plan moves object rest or lowered instance initialization
        // into the body. Splitting anything else renamed the parameter and
        // left a same-named body `var` undefined (#5668:
        // `function g(a = 1) { var a; return a }` at es2015).
        .parameters = non_simple and (unsupported.default_params or native_cells_apply or
            (unsupported.object_spread and (try Params.firstObjectRestParamIndex(self, params)) != null)),
        .separates_body = if (flags & ast_mod.FunctionFlags.is_generator != 0)
            (if (is_async) unsupported.async_generator or unsupported.generator else unsupported.generator)
        else
            is_async and unsupported.async_await,
    };
}

/// Body-level functions that share a parameter's binding, by SymbolId.
fn collectParameterFunctions(self: anytype, body: ast_mod.NodeIndex, function_scope: ScopeId, out: *std.AutoHashMapUnmanaged(u32, ast_mod.NodeIndex)) @import("failure.zig").Error!void {
    const symbols = symbolsOf(self);
    const block = self.ast.getNode(body);
    // An arrow's expression body declares nothing.
    if (block.tag != .function_body and block.tag != .block_statement) return;
    const list = block.data.list;
    for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw_statement| {
        const statement: ast_mod.NodeIndex = @fromBackingInt(raw_statement);
        if (statement.isNone()) continue;
        const declaration = self.ast.getNode(statement);
        if (declaration.tag != .function_declaration or self.ast.readExtraNode(declaration.data.extra, ast_mod.FunctionExtra.body).isNone()) continue;
        const id = self.getSymbolIdAt(self.ast.readExtraNode(declaration.data.extra, ast_mod.FunctionExtra.name)) orelse continue;
        if (id >= symbols.len or symbols[id].scope_id != function_scope or symbols[id].kind != .parameter) continue;
        try out.put(self.allocator, id, statement);
    }
}

/// A sloppy block function never becomes a `var` of its function when a
/// parameter already has that name. The function that takes over a lowered body
/// has no parameters, so there it would: give the parameter another name.
fn collectParametersHiddenByBlockFunctions(self: anytype, params: ast_mod.NodeList, body_nodes: []const u32, function_scope: ScopeId, out: *Table) @import("failure.zig").Error!void {
    const symbols = symbolsOf(self);
    const scopes = scopesOf(self);
    for (0..params.len) |offset| {
        var bindings = try ast_walk.bindingIdentifiers(self.allocator, self.ast, self.ast.readExtraNode(params.start, @intCast(offset)), .{ .cover_grammar_assignment = true });
        defer bindings.deinit();
        while (try bindings.next()) |binding| {
            const parameter = self.getSymbolIdAt(binding) orelse continue;
            if (parameter >= symbols.len or symbols[parameter].kind != .parameter) continue;
            const name = self.ast.getText(symbols[parameter].name);
            const hidden = for (body_nodes) |raw| {
                const declaration = self.ast.nodes.items[raw];
                if (declaration.tag != .function_declaration) continue;
                const id = self.getSymbolIdAt(self.ast.readExtraNode(declaration.data.extra, ast_mod.FunctionExtra.name)) orelse continue;
                if (id >= symbols.len or !@import("../lexer/scanner.zig").Scanner.identifierNamesEqual(self.ast.getText(symbols[id].name), name)) continue;
                var owner = symbols[id].scope_id;
                while (owner != function_scope and !owner.isNone() and !scopes[owner.toIndex()].kind.isVarScope()) owner = scopes[owner.toIndex()].parent;
                if (owner == function_scope and symbols[id].scope_id != function_scope) break true;
            } else false;
            if (hidden) try out.put(self.allocator, parameter, {});
        }
    }
}

/// Without a retained semantic graph the output is analyzed again from its
/// names, so the parameter only needs another spelling. Every use in the body
/// belongs to the function; no parameter expression can read the parameter,
/// or it would have an environment of its own.
pub fn renameParametersHiddenByFunctions(self: anytype) @import("failure.zig").Error!void {
    if (self.semantic_edit_enabled or self.scopes.len == 0) return;
    const helpers = @import("es_helpers.zig");
    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    defer reserved.deinit(self.allocator);
    const count = self.ast.nodes.items.len;
    for (0..count) |raw| {
        const function = self.ast.nodes.items[raw];
        const params = self.ast.functionParamsList(function);
        if (params.len == 0) continue;
        const lowering = try loweringOf(self, function, params, false);
        if (!lowering.parameters and !lowering.separates_body) continue;
        const scope_raw = self.scope_owner_map.get(@intCast(raw)) orelse continue;
        if (scope_raw >= self.scopes.len or self.scopes[scope_raw].kind != .function) continue;
        const body = self.ast.functionBodyBlock(function) orelse continue;
        var functions: std.AutoHashMapUnmanaged(u32, ast_mod.NodeIndex) = .empty;
        defer functions.deinit(self.allocator);
        try collectParameterFunctions(self, body, @fromBackingInt(scope_raw), &functions);
        if (functions.count() == 0) continue;
        if (reserved.count() == 0) {
            for (self.symbols) |symbol| try reserveIdentifier(self, &reserved, self.ast.getText(symbol.name));
            if (self.unresolved_references) |unresolved| {
                var names = unresolved.keyIterator();
                while (names.next()) |name| try reserveIdentifier(self, &reserved, name.*);
            }
        }
        const mapped = !lowering.non_simple and function.tag != .arrow_function_expression and
            try @import("transformer/driver.zig").sloppyBodyReadsArguments(self, @fromBackingInt(scope_raw), body);
        for (0..params.len) |offset| {
            const parameter = self.ast.readExtraNode(params.start, @intCast(offset));
            var bindings = try ast_walk.bindingIdentifiers(self.allocator, self.ast, parameter, .{ .cover_grammar_assignment = true });
            defer bindings.deinit();
            while (try bindings.next()) |leaf| {
                const id = self.getSymbolIdAt(leaf) orelse continue;
                const declaration = functions.get(id) orelse continue;
                const source_name = self.ast.getNode(leaf).data.string_ref;
                const base = try canonicalIdentifier(self.allocator, self.ast.getText(source_name));
                const alias = while (true) {
                    self.block_rename_counter += 1;
                    const candidate = try std.fmt.allocPrint(self.allocator, "{s}${d}", .{ base, self.block_rename_counter });
                    if (!reserved.contains(candidate)) break candidate;
                };
                try reserved.put(self.allocator, alias, {});
                // A shorthand property keeps its key; only the binding moves.
                const pattern_nodes = try ast_walk.collectReachableNodeIndicesFrom(self.allocator, self.ast, parameter);
                defer self.allocator.free(pattern_nodes);
                for (pattern_nodes) |raw_node| {
                    const property = self.ast.nodes.items[raw_node];
                    if (property.tag != .binding_property or property.data.binary.left != leaf) continue;
                    const key = try helpers.makePropertyNameFromSpan(self, source_name);
                    self.ast.nodes.items[raw_node].data.binary.left = key;
                    if (property.data.binary.right.isNone()) self.ast.nodes.items[raw_node].data.binary.right = leaf;
                }
                const alias_span = try self.ast.addString(alias);
                self.ast.nodes.items[@backingInt(leaf)].data.string_ref = alias_span;
                self.ast.nodes.items[@backingInt(leaf)].span = alias_span;
                self.symbol_ids.items[@backingInt(leaf)] = null;
                if (mapped) try prependParameterWrite(
                    self,
                    body,
                    try helpers.makeIdentifierRefFromSpan(self, alias_span),
                    try functionReference(self, declaration),
                );
            }
        }
    }
}

fn functionReference(self: anytype, declaration: ast_mod.NodeIndex) @import("failure.zig").Error!ast_mod.NodeIndex {
    const name = self.ast.readExtraNode(self.ast.getNode(declaration).data.extra, ast_mod.FunctionExtra.name);
    return self.makeIdentifierRefWithSymbol(self.ast.getNode(name).data.string_ref, name);
}

/// `parameter = bodyFunction;` as the first statement after the directives:
/// a mapped `arguments` object can still see the parameter's own cell.
fn prependMappedParameterWrite(self: anytype, body: ast_mod.NodeIndex, scope: ScopeId, parameter: @import("../semantic/symbol.zig").SymbolId, declaration: ast_mod.NodeIndex) @import("failure.zig").Error!void {
    const alias = symbolsOf(self)[@backingInt(parameter)].synthetic_name;
    const target = try @import("es_helpers.zig").makeIdentifierRefFromSpan(self, try self.ast.addString(alias));
    const name = self.ast.readExtraNode(self.ast.getNode(declaration).data.extra, ast_mod.FunctionExtra.name);
    const value = try @import("es_helpers.zig").makeIdentifierRefFromSpan(self, self.ast.getNode(name).data.string_ref);
    try self.addSyntheticRefInScope(target, parameter, scope, .{ .write = true });
    try self.addSyntheticRefInScope(value, @fromBackingInt(self.getSymbolIdAt(name).?), scope, .{ .read = true });
    try prependParameterWrite(self, body, target, value);
}

fn prependParameterWrite(self: anytype, body: ast_mod.NodeIndex, target: ast_mod.NodeIndex, value: ast_mod.NodeIndex) @import("failure.zig").Error!void {
    self.ast.nodes.items[@backingInt(target)].tag = .assignment_target_identifier;
    const statement = try @import("es_helpers.zig").makeAssignStmt(self, target, value, self.ast.getNode(body).span, 0);
    const list = self.ast.getNode(body).data.list;
    var statements: std.ArrayList(ast_mod.NodeIndex) = .empty;
    defer statements.deinit(self.allocator);
    var inserted = false;
    for (0..list.len) |offset| {
        const current = self.ast.readExtraNode(list.start, @intCast(offset));
        if (!inserted and self.ast.getNode(current).tag != .directive) {
            try statements.append(self.allocator, statement);
            inserted = true;
        }
        try statements.append(self.allocator, current);
    }
    self.ast.nodes.items[@backingInt(body)].data.list = try self.ast.addNodeList(statements.items);
}

/// Function flags of any function-like node; an arrow has its own layout.
fn functionFlags(self: anytype, function: ast_mod.Node) u32 {
    return switch (function.tag) {
        .arrow_function_expression => if (self.ast.readExtra(function.data.extra, ast_mod.ArrowExtra.flags) & ast_mod.ArrowFlags.is_async != 0) ast_mod.FunctionFlags.is_async else 0,
        .method_definition => ast_mod.methodFlagsToFunctionFlags(self.ast.readExtra(function.data.extra, ast_mod.MethodExtra.flags)),
        .function, .function_declaration, .function_expression => self.ast.readExtra(function.data.extra, ast_mod.FunctionExtra.flags),
        else => 0,
    };
}

fn reserveIdentifier(self: anytype, reserved: *std.StringHashMapUnmanaged(void), name: []const u8) @import("failure.zig").Error!void {
    const canonical = try canonicalIdentifier(self.allocator, name);
    try reserved.put(self.allocator, canonical, {});
}

fn freshParameterAlias(self: anytype, reserved: *std.StringHashMapUnmanaged(void)) @import("failure.zig").Error![]const u8 {
    var suffix: usize = 0;
    while (true) : (suffix += 1) {
        const candidate = try std.fmt.allocPrint(self.allocator, "__zntc_param_env_{d}", .{suffix});
        const canonical = try canonicalIdentifier(self.allocator, candidate);
        if (reserved.contains(canonical)) continue;
        try reserved.put(self.allocator, canonical, {});
        return candidate;
    }
}

fn canonicalIdentifier(allocator: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, name, '\\') == null) return name;
    var decoded: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < name.len) {
        const cp = @import("cooked_name.zig").nextCookedCp(name, &i) orelse return name;
        var bytes: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &bytes) catch return name;
        try decoded.appendSlice(allocator, bytes[0..len]);
    }
    return decoded.toOwnedSlice(allocator);
}

/// Bindings of a class constructor that hide a name its instance field
/// initializers read (#5668). Lowered fields run at the top of the
/// constructor body, so `class K { f = x; constructor() { var x } }` read the
/// constructor's `x`. Renaming those constructor bindings keeps the
/// initializers on the outer binding.
///
/// The variables of a block, which move to the top of the constructor when blocks are lowered,
/// go to `block_bindings`.
pub fn collectFieldCaptureRenames(self: anytype, block_bindings: *Table) @import("failure.zig").Error!Table {
    var result: Table = .empty;
    errdefer result.deinit(self.allocator);
    const lowers_public_fields = self.options.unsupported.class_field or self.options.unsupported.class or
        !self.options.use_define_for_class_fields;
    if (!lowers_public_fields and !@import("native_parameter_cells.zig").hasPotentialClassWork(self)) return result;
    const symbols = symbolsOf(self);
    const scopes = scopesOf(self);
    const scope_maps = scopeMapsOf(self);
    const scope_owners = scopeOwnersOf(self);
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(self.allocator);
    for (self.ast.nodes.items) |body| {
        if (body.tag != .class_body) continue;
        names.clearRetainingCapacity();
        var constructor: ?u32 = null;
        var members = self.ast.iterateExtraList(body.data.list);
        while (members.next()) |member_idx| {
            const member = self.ast.getNode(member_idx);
            switch (member.tag) {
                .method_definition => {
                    const key = self.ast.readExtraNode(member.data.extra, ast_mod.MethodExtra.key);
                    if ((self.ast.readExtra(member.data.extra, ast_mod.MethodExtra.flags) & ast_mod.MethodFlags.is_static) == 0 and
                        @import("es_helpers.zig").isConstructorKey(self, key)) constructor = @backingInt(member_idx);
                },
                .property_definition, .accessor_property => {
                    const flags = self.ast.readExtra(member.data.extra, ast_mod.PropertyExtra.flags);
                    if ((flags & ast_mod.PropertyFlags.is_static) != 0) continue;
                    const init = self.ast.readExtraNode(member.data.extra, ast_mod.PropertyExtra.init);
                    if (!init.isNone()) try collectReferenceNames(self, init, &names);
                },
                else => {},
            }
        }
        const ctor = constructor orelse continue;
        // Additional private/backing-field captures are needed only when this
        // exact constructor will receive the native lexical-cell producer.
        if (!lowers_public_fields and
            !try @import("native_parameter_cells.zig").applies(self, @fromBackingInt(ctor))) continue;
        if (names.count() == 0) continue;
        if (self.options.unsupported.block_scoping) try collectBlockBindings(self, @fromBackingInt(ctor), &names, block_bindings);
        const scopes_to_check = [_]?u32{ scope_owners.get(ctor), if (functionParamsNode(self, ctor)) |p| scope_owners.get(p) else null };
        for (scopes_to_check) |maybe_scope| {
            const scope_raw = maybe_scope orelse continue;
            if (scope_raw >= scopes.len or scope_raw >= scope_maps.len) continue;
            const scope: ScopeId = @fromBackingInt(@intCast(scope_raw));
            var bindings = scope_maps[scope_raw].iterator();
            while (bindings.next()) |entry| {
                const name = entry.key_ptr.*;
                if (!containsIdentifierName(&names, name)) continue;
                if (scopeMapOwnerId(self, symbols, scope, name, entry.value_ptr.*)) |id| {
                    try result.put(self.allocator, id, {});
                } else {
                    // A poisoned map row must not redirect the field-capture
                    // rename to a foreign or same-scope wrong-name symbol.
                    for (self.ast.nodes.items, 0..) |node, raw| {
                        if (node.tag != .binding_identifier) continue;
                        const binding: ast_mod.NodeIndex = @fromBackingInt(@intCast(raw));
                        const id = sourceBindingIdAt(self, symbols, binding, scope, name) orelse continue;
                        try result.put(self.allocator, id, {});
                    }
                }
            }
        }
    }
    return result;
}

/// Variables with one of these names in the blocks of a function, but not in functions inside of it.
fn collectBlockBindings(self: anytype, function: ast_mod.NodeIndex, names: *const std.StringHashMapUnmanaged(void), out: *Table) @import("failure.zig").Error!void {
    const symbols = symbolsOf(self);
    const scopes = scopesOf(self);
    const scope_maps = scopeMapsOf(self);
    const scope_owners = scopeOwnersOf(self);
    var pending: std.ArrayList(ast_mod.NodeIndex) = .empty;
    defer pending.deinit(self.allocator);
    try pending.append(self.allocator, function);
    while (pending.pop()) |index| {
        if (index.isNone()) continue;
        const node = self.ast.getNode(index);
        if (index != function) switch (node.tag) {
            .function, .function_declaration, .function_expression, .arrow_function_expression, .method_definition, .class_body => continue,
            else => {},
        };
        // The scope of a class holds its own name for the class, which does not move.
        if (scope_owners.get(@backingInt(index))) |raw| if (raw < scopes.len and raw < scope_maps.len and
            (scopes[raw].kind == .block or scopes[raw].kind == .switch_block))
        {
            var bindings = scope_maps[raw].iterator();
            while (bindings.next()) |entry| {
                if (!containsIdentifierName(names, entry.key_ptr.*) or entry.value_ptr.* >= symbols.len) continue;
                const symbol = symbols[entry.value_ptr.*];
                if (symbol.scope_id.toIndex() != raw) continue;
                switch (symbol.kind) {
                    .variable_let, .variable_const, .class_decl, .function_decl => try out.put(self.allocator, @intCast(entry.value_ptr.*), {}),
                    else => {},
                }
            }
        };
        var children = ast_walk.children(self.ast, node);
        while (children.next()) |child| try pending.append(self.allocator, child);
    }
}

/// The names that `root` reads: not those of properties, but the tags of JSX, which become calls.
fn collectReferenceNames(self: anytype, root: ast_mod.NodeIndex, names: *std.StringHashMapUnmanaged(void)) @import("failure.zig").Error!void {
    const references = try @import("../semantic/reference_walk.zig").collectIdentifierReferences(self.allocator, self.ast, root);
    defer self.allocator.free(references);
    for (references) |reference| try names.put(self.allocator, self.ast.identifierNameText(self.ast.getNode(reference)), {});
    const Ctx = struct {
        ast: *const ast_mod.Ast,
        allocator: std.mem.Allocator,
        names: *std.StringHashMapUnmanaged(void),
        oom: bool = false,
        fn visit(ctx: *@This(), idx: ast_mod.NodeIndex, node: ast_mod.Node) ast_walk.WalkAction {
            _ = idx;
            if (node.tag == .jsx_identifier) {
                ctx.names.put(ctx.allocator, ctx.ast.identifierNameText(node), {}) catch {
                    ctx.oom = true;
                    return .stop;
                };
            }
            return .descend;
        }
    };
    var ctx = Ctx{ .ast = self.ast, .allocator = self.allocator, .names = names };
    try ast_walk.walkPreorderIterative(self.allocator, self.ast, root, &ctx, Ctx.visit);
    if (ctx.oom) return error.OutOfMemory;
}

pub fn collectRenames(self: anytype) @import("failure.zig").Error!Table {
    var result: Table = .empty;
    errdefer result.deinit(self.allocator);
    const lower_defaults = self.options.unsupported.default_params;
    const lower_object_rest_only = !lower_defaults and
        (self.options.unsupported.object_spread or self.options.unsupported.class or @import("native_parameter_cells.zig").hasPotentialClassWork(self));
    if (!lower_defaults and !lower_object_rest_only) return result;
    const params_mod = @import("es2015_params.zig").ES2015Params(@TypeOf(self.*));
    const symbols = symbolsOf(self);
    const scopes = scopesOf(self);
    const scope_maps = scopeMapsOf(self);
    const scope_owners = scopeOwnersOf(self);
    for (self.ast.nodes.items, 0..) |node, raw| {
        const params = self.ast.functionParamsList(node);
        if (params.len == 0 or !params_mod.hasDefaultOrRest(self, params)) continue;
        const native_cells_apply = try movesParametersIntoBody(self, @fromBackingInt(@intCast(raw)));
        if (!lower_defaults and !self.options.unsupported.object_spread and !native_cells_apply) continue;
        const scope_raw = scope_owners.get(@intCast(raw)) orelse continue;
        if (scope_raw >= scopes.len or scope_raw >= scope_maps.len) continue;
        const scope = scopes[scope_raw];
        if (scope.kind != .function or scope.blocksMangling()) continue;
        const scope_id: ScopeId = @fromBackingInt(@intCast(scope_raw));
        const parameter_scope_raw = if (functionParamsNode(self, @intCast(raw))) |params_raw|
            scope_owners.get(params_raw) orelse scope_raw
        else
            scope_raw;
        if (parameter_scope_raw >= scopes.len or parameter_scope_raw >= scope_maps.len) continue;
        const parameter_scope: ScopeId = @fromBackingInt(@intCast(parameter_scope_raw));
        const parameter_dynamic_lookup = lower_object_rest_only and
            (scopes[parameter_scope_raw].subtree_has_direct_eval or scopes[parameter_scope_raw].subtree_has_with);
        if (scopes[parameter_scope_raw].blocksMangling() and !parameter_dynamic_lookup) continue;
        const first_affected_param = if (lower_object_rest_only)
            if (native_cells_apply) @as(u32, 0) else (try params_mod.firstObjectRestParamIndex(self, params)) orelse continue
        else
            0;
        if (parameter_dynamic_lookup) {
            // Defaults moved after object-rest execute in the output body. A
            // direct eval or with nested in the original parameter environment
            // can dynamically look up any body binding; isolate that original
            // environment by aliasing every body-owned name before moving it.
            // If the body itself has dynamic lookup, the function-scope guard
            // above keeps us on the existing conservative path.
            var body_symbols = scope_maps[scope_raw].iterator();
            while (body_symbols.next()) |entry| {
                const name = entry.key_ptr.*;
                if (scopeMapOwnerId(self, symbols, scope_id, name, entry.value_ptr.*)) |raw_id| {
                    const kind = symbols[raw_id].kind;
                    if (kind == .parameter or kind == .variable_var or kind == .variable_let or
                        kind == .variable_const or kind == .class_decl or kind.isFunctionLike())
                    {
                        try result.put(self.allocator, raw_id, {});
                    }
                } else {
                    // Preserve every body binding visible to parameter eval
                    // even if a scope-map row was redirected or has an invalid ID.
                    for (self.ast.nodes.items, 0..) |body_node, body_raw| {
                        if (body_node.tag != .binding_identifier) continue;
                        const binding: ast_mod.NodeIndex = @fromBackingInt(@intCast(body_raw));
                        const raw_id = sourceBindingIdAt(self, symbols, binding, scope_id, name) orelse continue;
                        const kind = symbols[raw_id].kind;
                        if (kind == .parameter or kind == .variable_var or kind == .variable_let or
                            kind == .variable_const or kind == .class_decl or kind.isFunctionLike())
                        {
                            try result.put(self.allocator, raw_id, {});
                        }
                    }
                }
            }
        }
        const affected_params = self.ast.extra_data.items[params.start + first_affected_param .. params.start + params.len];
        for (affected_params) |param| {
            var bindings = try ast_walk.bindingIdentifiers(self.allocator, self.ast, @fromBackingInt(@intCast(param)), .{});
            defer bindings.deinit();
            while (try bindings.next()) |binding| {
                const parameter_id = self.getSymbolIdAt(binding) orelse continue;
                if (parameter_id >= symbols.len) continue;
                const parameter = symbols[parameter_id];
                if (parameter.kind != .parameter or parameter.scope_id != parameter_scope) continue;
                const name = self.ast.getText(parameter.name);
                if (hasFunctionBinding(self, symbols, scope_maps, scope_raw, scope_id, name))
                    try result.put(self.allocator, parameter_id, {});
            }
            // Use the existing edge-aware walker: static property names,
            // labels and binding keys also carry identifier tags but do not
            // read a binding. Debug-only unresolved-node sets are insufficient
            // for production standalone and bundler transforms.
            const refs = try @import("../semantic/reference_walk.zig").collectIdentifierReferences(self.allocator, self.ast, @fromBackingInt(@intCast(param)));
            defer self.allocator.free(refs);
            for (refs) |ref| {
                const sid = self.getSymbolIdAt(ref);
                const name = self.ast.getText(self.ast.getNode(ref).data.string_ref);
                const is_outer = if (sid) |id|
                    id < symbols.len and isAncestor(scopes, symbols[id].scope_id, scope.parent)
                else if (self.unresolved_references) |unresolved|
                    unresolved.contains(name)
                else
                    false;
                if (!is_outer) continue;
                if (scope_maps[scope_raw].get(name)) |raw_id| {
                    if (scopeMapOwnerId(self, symbols, scope_id, name, raw_id)) |body_id| {
                        const kind = symbols[body_id].kind;
                        if (kind == .variable_var or kind == .variable_let or kind == .variable_const or kind == .class_decl) {
                            try result.put(self.allocator, body_id, {});
                        } else if (kind.isFunctionLike()) {
                            try addSourceBindingRenames(self, &result, symbols, scope_id, name);
                        }
                    } else {
                        try addSourceBindingRenames(self, &result, symbols, scope_id, name);
                    }
                }
            }
        }
    }
    return result;
}

/// NamedEvaluation uses the source binding spelling, not its emitted alias.
/// Record the exact RHS roots before visiting; this also covers destructuring
/// defaults and logical assignments whose visitors lower the parent directly.
pub fn collectInferredNames(self: anytype, renames: *const Table) @import("failure.zig").Error!void {
    return collectInferredNamesOf(self, self.ast.nodes.items, renames);
}

/// The same for the nodes of `root` only.
pub fn collectInferredNamesIn(self: anytype, root: ast_mod.NodeIndex, renames: *const Table) @import("failure.zig").Error!void {
    const Found = struct {
        allocator: std.mem.Allocator,
        nodes: std.ArrayList(ast_mod.Node) = .empty,
        out_of_memory: bool = false,

        fn visit(found: *@This(), _: ast_mod.NodeIndex, node: ast_mod.Node) ast_walk.WalkAction {
            found.nodes.append(found.allocator, node) catch {
                found.out_of_memory = true;
                return .stop;
            };
            return .descend;
        }
    };
    var found: Found = .{ .allocator = self.allocator };
    defer found.nodes.deinit(self.allocator);
    try ast_walk.walkPreorderIterative(self.allocator, self.ast, root, &found, Found.visit);
    if (found.out_of_memory) return error.OutOfMemory;
    return collectInferredNamesOf(self, found.nodes.items, renames);
}

fn collectInferredNamesOf(self: anytype, nodes: []const ast_mod.Node, renames: *const Table) @import("failure.zig").Error!void {
    const symbols = symbolsOf(self);
    for (nodes) |node| {
        const pair: [2]ast_mod.NodeIndex = switch (node.tag) {
            .variable_declarator, .formal_parameter => .{
                @fromBackingInt(@intCast(self.ast.extra_data.items[node.data.extra])),
                @fromBackingInt(@intCast(self.ast.extra_data.items[node.data.extra + 2])),
            },
            .assignment_pattern, .assignment_target_with_default => .{ node.data.binary.left, node.data.binary.right },
            // `({ x = () => {} } = o)`: right is the default only in shorthand form.
            .assignment_target_property_identifier => if (node.data.binary.flags & 0x01 != 0)
                .{ node.data.binary.left, node.data.binary.right }
            else
                continue,
            .assignment_expression => blk: {
                const op: @import("../lexer/token.zig").Kind = @fromBackingInt(@intCast(node.data.binary.flags));
                if (op != .eq and op != .question2_eq and op != .amp2_eq and op != .pipe2_eq) continue;
                break :blk .{ node.data.binary.left, node.data.binary.right };
            },
            else => continue,
        };
        if (pair[0].isNone() or pair[1].isNone()) continue;
        const binding = self.ast.getNode(pair[0]);
        if (binding.tag != .binding_identifier and binding.tag != .assignment_target_identifier and binding.tag != .identifier_reference) continue;
        const id = self.getSymbolIdAt(pair[0]) orelse continue;
        var value_root = pair[1];
        var value = self.ast.getNode(value_root);
        while (value.tag == .parenthesized_expression or ast_mod.Node.Tag.isTransparentTypeWrapper(value.tag)) {
            value_root = value.data.unary.operand;
            value = self.ast.getNode(value.data.unary.operand);
        }
        const anonymous = switch (value.tag) {
            .arrow_function_expression => true,
            .function, .function_expression => self.ast.readExtraNode(value.data.extra, 0).isNone(),
            .class_expression => self.ast.readExtraNode(value.data.extra, ast_mod.ClassExtra.name).isNone(),
            else => false,
        };
        const renamed_anonymous = renames.contains(id) or
            (if (self.block_rename_map) |*map| map.contains(id) else false);
        // ES5 lowers a default to `x === void 0 ? value : x`, which is not a
        // NamedEvaluation position.
        const lowered_default = switch (node.tag) {
            .formal_parameter => self.options.unsupported.default_params,
            .assignment_pattern, .assignment_target_with_default, .assignment_target_property_identifier => self.options.unsupported.default_params or self.options.unsupported.destructuring,
            else => false,
        };
        // Unlike an inferred `const` class name, assigning a name to a
        // `var`/`let` class expression's inner class binding changes reads
        // after the outer variable is reassigned. Preserve only the public
        // Function.name value for these downleveled expressions; class
        // lowering consumes this hint before static elements run.
        const downleveled_anonymous_class = value.tag == .class_expression and
            self.options.unsupported.class and id < symbols.len and
            symbols[id].kind != @import("../semantic/symbol.zig").SymbolKind.variable_const;
        if (anonymous and (renamed_anonymous or lowered_default or downleveled_anonymous_class)) {
            // Class static initialization must see NamedEvaluation first.
            // Its lowering consumes this exact class node inside the IIFE.
            const root = if (value.tag == .class_expression and self.options.unsupported.class) value_root else pair[1];
            if (id < symbols.len) try self.parameter_inferred_names.put(self.allocator, @backingInt(root), symbols[id].name);
        }
    }
}

/// Class lowering may bind an anonymous class to a generated name; record the
/// name NamedEvaluation gives each anonymous class instead (#5519).
pub fn collectClassInferredNames(self: anytype) @import("failure.zig").Error!void {
    const u = self.options.unsupported;
    // Stage 3 decorators rewrite a class into an anonymous class expression
    // that needs its NamedEvaluation name too (#4811).
    const lowers_classes = u.class or u.class_field or u.class_static_block or u.class_private_method or
        u.class_private_field or !self.options.use_define_for_class_fields;
    const stage3_names_only = !lowers_classes and self.ast.has_decorator and !self.options.experimental_decorators;
    if (!lowers_classes and !stage3_names_only) return;
    const nodes_len = self.ast.nodes.items.len;
    var i: usize = 0;
    while (i < nodes_len) : (i += 1) {
        const node = self.ast.nodes.items[i];
        const name: ?@import("../lexer/token.zig").Span, const value: ast_mod.NodeIndex = switch (node.tag) {
            .variable_declarator, .formal_parameter => .{
                bindingName(self, self.ast.readExtraNode(node.data.extra, 0)),
                self.ast.readExtraNode(node.data.extra, 2),
            },
            .assignment_pattern, .assignment_target_with_default => .{ bindingName(self, node.data.binary.left), node.data.binary.right },
            .assignment_target_property_identifier => if (node.data.binary.flags & 0x01 != 0)
                .{ bindingName(self, node.data.binary.left), node.data.binary.right }
            else
                continue,
            .assignment_expression => blk: {
                const op: @import("../lexer/token.zig").Kind = @fromBackingInt(@intCast(node.data.binary.flags));
                if (node.data.binary.flags != 0 and op != .eq and op != .question2_eq and op != .amp2_eq and op != .pipe2_eq) continue;
                break :blk .{ bindingName(self, node.data.binary.left), node.data.binary.right };
            },
            // `{ k: class {} }` and `static k = class {}` take the key; `__proto__:` sets the prototype.
            .object_property => .{ try keyName(self, node.data.binary.left, true), node.data.binary.right },
            .property_definition => .{
                try keyName(self, self.ast.readExtraNode(node.data.extra, ast_mod.PropertyExtra.key), false),
                self.ast.readExtraNode(node.data.extra, ast_mod.PropertyExtra.init),
            },
            .export_default_declaration => .{ try self.ast.addString("default"), node.data.unary.operand },
            else => continue,
        };
        // A lowered field becomes `__publicField(C, "k", value)` / `this.k = value`
        // (or a descriptor `value:`), outside NamedEvaluation (#5519).
        if (node.tag == .property_definition and !stage3_names_only) if (name) |n| if (functionRoot(self, value)) |fn_raw| {
            const slot = try self.parameter_inferred_names.getOrPut(self.allocator, fn_raw);
            if (!slot.found_existing) slot.value_ptr.* = n;
        };
        const class_raw = anonymousClassRoot(self, value) orelse continue;
        if (name) |n| try self.class_inferred_names.put(self.allocator, class_raw, n);
    }
    // Every other anonymous class has no name.
    i = 0;
    while (i < nodes_len) : (i += 1) {
        if (self.ast.nodes.items[i].tag != .class_expression) continue;
        const class_raw = anonymousClassRoot(self, @fromBackingInt(@intCast(i))) orelse continue;
        const entry = try self.class_inferred_names.getOrPut(self.allocator, class_raw);
        if (!entry.found_existing) entry.value_ptr.* = .{ .start = 0, .end = 0 };
    }
    // ES5 lowering of a class without static elements yields a named
    // function expression; visitNode names that value (preserveInferredName).
    if (u.class) {
        var it = self.class_inferred_names.iterator();
        while (it.next()) |entry| {
            if (self.ast.nodes.items[entry.key_ptr.*].tag != .class_expression) continue;
            const slot = try self.parameter_inferred_names.getOrPut(self.allocator, entry.key_ptr.*);
            if (!slot.found_existing) slot.value_ptr.* = entry.value_ptr.*;
        }
    }
}

/// An anonymous function or arrow (through parentheses).
pub fn functionRoot(self: anytype, value: ast_mod.NodeIndex) ?u32 {
    var current = value;
    while (!current.isNone() and @backingInt(current) < self.ast.nodes.items.len) {
        const node = self.ast.getNode(current);
        switch (node.tag) {
            .parenthesized_expression => current = node.data.unary.operand,
            .arrow_function_expression => return @backingInt(current),
            .function_expression => return if (self.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name).isNone()) @backingInt(current) else null,
            else => return null,
        }
    }
    return null;
}

fn anonymousClassRoot(self: anytype, value: ast_mod.NodeIndex) ?u32 {
    var current = value;
    while (!current.isNone() and @backingInt(current) < self.ast.nodes.items.len) {
        const node = self.ast.getNode(current);
        if (node.tag == .parenthesized_expression or ast_mod.Node.Tag.isTransparentTypeWrapper(node.tag)) {
            current = node.data.unary.operand;
            continue;
        }
        if (node.tag != .class_expression and node.tag != .class_declaration) return null;
        if (!self.ast.readExtraNode(node.data.extra, ast_mod.ClassExtra.name).isNone()) return null;
        return @backingInt(current);
    }
    return null;
}

fn bindingName(self: anytype, binding: ast_mod.NodeIndex) ?@import("../lexer/token.zig").Span {
    if (binding.isNone()) return null;
    const node = self.ast.getNode(binding);
    return switch (node.tag) {
        .binding_identifier, .assignment_target_identifier, .identifier_reference => node.data.string_ref,
        else => null,
    };
}

pub fn keyName(self: anytype, key: ast_mod.NodeIndex, object_literal: bool) @import("failure.zig").Error!?@import("../lexer/token.zig").Span {
    if (key.isNone()) return null;
    // A numeric key names the class with its canonical ToString form.
    var literal = key;
    if (self.ast.getNode(literal).tag == .computed_property_key) literal = self.ast.getNode(literal).data.unary.operand;
    if (!literal.isNone()) {
        const node = self.ast.getNode(literal);
        var buf: [64]u8 = undefined;
        const canonical: ?[]const u8 = switch (node.tag) {
            .numeric_literal => if (ast_mod.parseNumericText(self.ast.getText(node.span))) |value| jsNumberString(&buf, value) else null,
            .bigint_literal => bigintString(&buf, self.ast.getText(node.span)),
            else => null,
        };
        if (canonical) |text| return try self.ast.addString(text);
        if (es_helpers.wellKnownSymbol(self, literal)) |symbol| {
            var text: [32]u8 = undefined;
            return try self.ast.addString(std.fmt.bufPrint(&text, "[Symbol.{s}]", .{symbol}) catch unreachable);
        }
        if (node.tag == .numeric_literal or node.tag == .bigint_literal) return null;
    }
    const text = try self.ast.staticKeyName(self.allocator, key) orelse return null;
    defer self.allocator.free(text);
    if (object_literal and self.ast.getNode(key).tag != .computed_property_key and std.mem.eql(u8, text, "__proto__")) return null;
    return try self.ast.addString(text);
}

/// Number::toString for a property key (finite values; NaN/Infinity keys
/// cannot come from a numeric literal).
fn jsNumberString(buf: []u8, value: f64) ?[]const u8 {
    if (!std.math.isFinite(value)) return null;
    if (value == 0) return "0";
    const magnitude = @abs(value);
    if (magnitude >= 1e21 or magnitude < 1e-6) {
        // `{e}` prints `1e21` / `1.5e-7`; JS writes `1e+21`.
        var tmp: [64]u8 = undefined;
        const raw = std.fmt.bufPrint(&tmp, "{e}", .{value}) catch return null;
        const e = std.mem.indexOfScalar(u8, raw, 'e') orelse return null;
        const sign: []const u8 = if (e + 1 < raw.len and raw[e + 1] == '-') "" else "+";
        return std.fmt.bufPrint(buf, "{s}e{s}{s}", .{ raw[0..e], sign, raw[e + 1 ..] }) catch null;
    }
    return std.fmt.bufPrint(buf, "{d}", .{value}) catch null;
}

/// BigInt::toString of a `123n` / `0x10n` literal.
fn bigintString(buf: []u8, text: []const u8) ?[]const u8 {
    if (text.len < 2 or text[text.len - 1] != 'n') return null;
    var digits = text[0 .. text.len - 1];
    var radix: u8 = 10;
    if (digits.len > 2 and digits[0] == '0') switch (digits[1] | 0x20) {
        'x' => radix = 16,
        'o' => radix = 8,
        'b' => radix = 2,
        else => {},
    };
    if (radix != 10) digits = digits[2..];
    var clean: [64]u8 = undefined;
    var len: usize = 0;
    for (digits) |c| {
        if (c == '_') continue;
        if (len == clean.len) return null;
        clean[len] = c;
        len += 1;
    }
    const value = std.fmt.parseInt(u128, clean[0..len], radix) catch return null;
    return std.fmt.bufPrint(buf, "{d}", .{value}) catch null;
}

/// The inferred name of an anonymous class lowered under a generated binding,
/// consumed so no outer wrapper names the class again.
pub fn takeAnonymousClassName(self: anytype, source: ast_mod.NodeIndex) ?@import("../lexer/token.zig").Span {
    const raw = @backingInt(source);
    const key = if (self.class_inferred_names.contains(raw)) raw else self.scope_owner_origins.get(raw) orelse return null;
    const name = self.class_inferred_names.get(key) orelse return null;
    _ = self.class_inferred_names.remove(key);
    _ = self.parameter_inferred_names.remove(key);
    return name;
}

/// An anonymous class bound to a generated name keeps static blocks in its
/// body: restore its name at the top of the first one, which runs before the
/// others. The name then is not restored again after the declaration.
pub fn nameInFirstStaticBlock(self: anytype, source: ast_mod.NodeIndex, members: []const ast_mod.NodeIndex) @import("failure.zig").Error!void {
    for (members) |member_idx| {
        const member = self.ast.getNode(member_idx);
        if (member.tag != .static_block) continue;
        const block_idx = member.data.unary.operand;
        if (block_idx.isNone()) return;
        const scope: ScopeId = if (!self.semantic_edit_enabled)
            self.current_scope
        else
            self.outputOwnedScope(member_idx) orelse self.outputOwnedScope(block_idx) orelse return;
        const name = takeAnonymousClassName(self, source) orelse return;
        const span = member.span;
        const this_ref = try es_helpers.makeThisExpr(self, span);
        const statement = try classNameStatement(self, this_ref, name, scope, span);
        const old = self.ast.getNode(block_idx).data.list;
        var statements: std.ArrayList(ast_mod.NodeIndex) = .empty;
        defer statements.deinit(self.allocator);
        try statements.append(self.allocator, statement);
        for (self.ast.extra_data.items[old.start .. old.start + old.len]) |raw| try statements.append(self.allocator, @fromBackingInt(@intCast(raw)));
        self.ast.nodes.items[@backingInt(block_idx)].data.list = try self.ast.addNodeList(statements.items);
        return;
    }
}

/// ES5 class lowering defines a method as `{ value: function () {} }` (or an
/// accessor as `{ get: function () {} }`), which names it "value"/"get".
/// Name it after the source member (`prefix` is "get "/"set " for accessors).
/// A runtime computed key names it through `lowered_key`, the emitted key
/// (a hoisted temp) (#5527).
pub fn nameLoweredMember(self: anytype, func: ast_mod.NodeIndex, member: ast_mod.NodeIndex, lowered_key: ast_mod.NodeIndex, prefix: []const u8, scope: ScopeId, span: @import("../lexer/token.zig").Span) @import("failure.zig").Error!ast_mod.NodeIndex {
    if (func.isNone() or member.isNone()) return func;
    const key = self.ast.readExtraNode(self.ast.getNode(member).data.extra, ast_mod.MethodExtra.key);
    const key_name = (try keyName(self, key, false)) orelse
        return nameByRuntimeKey(self, func, lowered_key, if (prefix.len == 0) null else prefix[0 .. prefix.len - 1], scope, span);
    const name = if (prefix.len == 0) key_name else blk: {
        const joined = try std.mem.concat(self.allocator, u8, &.{ prefix, self.ast.getText(key_name) });
        defer self.allocator.free(joined);
        break :blk try self.ast.addString(joined);
    };
    // `{ value: function m() {} }` (Babel's shape) costs a byte or two and
    // names stack frames; `__name` is the fallback when the name could
    // capture a read in the body or is not a binding identifier.
    if (prefix.len == 0 and try nameFunctionExpression(self, func, self.ast.getText(name))) return func;
    const saved_scope = self.current_scope;
    self.current_scope = scope;
    defer self.current_scope = saved_scope;
    return nameValue(self, func, name, span);
}

/// Give an anonymous function expression its own name binding when that
/// binding cannot shadow anything the body reads (no identifier of that
/// spelling outside property-name positions, no direct eval).
fn nameFunctionExpression(self: anytype, func: ast_mod.NodeIndex, name: []const u8) @import("failure.zig").Error!bool {
    const node = self.ast.getNode(func);
    if (node.tag != .function_expression) return false;
    if (!self.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name).isNone()) return false;
    if (!isPlainBindingName(name)) return false;
    if (self.semantic_edit_enabled and self.outputOwnedScope(func) == null) return false;
    const reachable = try ast_walk.collectReachableNodeIndicesFrom(self.allocator, self.ast, func);
    defer self.allocator.free(reachable);
    // Property names (`a.m`, `{ m: … }`, `m() {}`) do not read bindings.
    var property_names: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer property_names.deinit(self.allocator);
    for (reachable) |raw| {
        const n = self.ast.nodes.items[raw];
        const key: ast_mod.NodeIndex = switch (n.tag) {
            .static_member_expression => self.ast.readExtraNode(n.data.extra, 1),
            .object_property => if (n.data.binary.right.isNone()) continue else n.data.binary.left,
            .method_definition => self.ast.readExtraNode(n.data.extra, ast_mod.MethodExtra.key),
            .property_definition => self.ast.readExtraNode(n.data.extra, ast_mod.PropertyExtra.key),
            else => continue,
        };
        if (!key.isNone()) try property_names.put(self.allocator, @backingInt(key), {});
    }
    for (reachable) |raw| {
        const n = self.ast.nodes.items[raw];
        switch (n.tag) {
            .identifier_reference, .binding_identifier, .assignment_target_identifier => {
                if (property_names.contains(@intCast(raw))) continue;
                const text = self.ast.getText(n.data.string_ref);
                if (std.mem.eql(u8, text, name) or std.mem.eql(u8, text, "eval")) return false;
            },
            else => {},
        }
    }
    const binding = try es_helpers.makeExactSyntheticBinding(self, name);
    if (self.semantic_edit_enabled) {
        const name_scope = (try @import("transformer/semantic_edit.zig").addFunctionExpressionNameScope(self, func)) orelse return false;
        const id = (try self.declareSyntheticInScope(binding, node.span, .function_decl, name_scope)) orelse return false;
        // `.name` is observable even though nothing reads the binding: minify
        // must neither mangle nor drop it (a native method keeps its name).
        if (self.semantic_editor) |*editor| editor.symbols.items[@backingInt(id)].decl_flags.preserve_class_name = true;
    }
    // Reanalysis restores the flag from this list.
    try self.preserved_simple_class_names.append(self.allocator, @backingInt(binding));
    self.ast.extra_data.items[node.data.extra + ast_mod.FunctionExtra.name] = @backingInt(binding);
    return true;
}

/// An ASCII identifier that strict code accepts as a function name.
fn isPlainBindingName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |c, i| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$' or (i > 0 and c >= '0' and c <= '9');
        if (!ok) return false;
    }
    const reserved = [_][]const u8{
        "break", "case",      "catch",  "class",      "const",     "continue", "debugger", "default",   "delete",
        "do",    "else",      "enum",   "export",     "extends",   "false",    "finally",  "for",       "function",
        "if",    "import",    "in",     "instanceof", "new",       "null",     "return",   "super",     "switch",
        "this",  "throw",     "true",   "try",        "typeof",    "var",      "void",     "while",     "with",
        "yield", "let",       "static", "implements", "interface", "package",  "private",  "protected", "public",
        "await", "arguments", "eval",
    };
    for (reserved) |word| if (std.mem.eql(u8, word, name)) return false;
    return true;
}

/// Name an anonymous function or class value after a runtime computed key
/// held in a hoisted temp (`[k]() {}` → key temp `_a`): `__name(value, _a)`,
/// with "get"/"set" for accessors. The key is not evaluated again; a key that
/// is not a known temp leaves the value unnamed (#5527).
pub fn nameByRuntimeKey(self: anytype, value: ast_mod.NodeIndex, key: ast_mod.NodeIndex, prefix: ?[]const u8, scope: ScopeId, span: @import("../lexer/token.zig").Span) @import("failure.zig").Error!ast_mod.NodeIndex {
    return nameByRuntimeKeyWithProducerId(self, value, key, prefix, scope, span, null);
}

/// Name a value through a computed-key reference whose exact temp producer was
/// retained by a lowering handoff. The ref may be a fresh AST node that has no
/// SymbolId yet, so pass the producer handle directly instead of recovering it
/// from the generated name span.
pub fn nameByRuntimeKeyWithProducerId(
    self: anytype,
    value: ast_mod.NodeIndex,
    key: ast_mod.NodeIndex,
    prefix: ?[]const u8,
    scope: ScopeId,
    span: @import("../lexer/token.zig").Span,
    temp_producer_id: ?u64,
) @import("failure.zig").Error!ast_mod.NodeIndex {
    if (value.isNone() or key.isNone()) return value;
    const key_node = self.ast.getNode(key);
    const temp = if (key_node.tag == .computed_property_key) key_node.data.unary.operand else key;
    if (temp.isNone() or self.ast.getNode(temp).tag != .identifier_reference) return value;
    const saved_scope = self.current_scope;
    self.current_scope = scope;
    defer self.current_scope = saved_scope;
    // A temp hoisted by the transform is tracked by its span; a key binding
    // declared with the class (`var _a = k`) is an ordinary read.
    const ref = blk: {
        const hoisted = try es_helpers.makeIdentifierRefFromSpan(self, self.ast.getNode(temp).data.string_ref);
        const producer_symbol_id = es_helpers.producerTempSymbolIdAtRef(self, temp);
        if (producer_symbol_id) |symbol_id| {
            if (temp_producer_id) |producer_id| {
                const expected_raw_id = self.temp_symbols_by_producer_id.get(producer_id) orelse
                    return giveUp(self, "runtime computed-key producer has no SymbolId mapping", .{});
                if (expected_raw_id != @backingInt(symbol_id))
                    return giveUp(self, "runtime computed-key producer changed its exact SymbolId", .{});
            }
            if (try self.trackKnownSyntheticTempReferenceByIdInScope(symbol_id, hoisted, scope, .{ .read = true }))
                break :blk hoisted;
        }
        const tracked_by_producer_id = if (temp_producer_id) |producer_id|
            try es_helpers.trackKnownHoistedTempRefByProducerId(self, producer_id, hoisted, scope, .{ .read = true })
        else
            false;
        const tracked_from_reference = if (tracked_by_producer_id)
            false
        else
            try es_helpers.trackKnownHoistedTempRefFromProducerReference(self, temp, hoisted, scope, .{ .read = true });
        if (tracked_by_producer_id or tracked_from_reference) {
            if (self.semantic_edit_enabled and !self.syntheticTempOutputScopeIsDeferred(scope)) {
                // A temp whose declaration has no scope yet binds its reads when it gets one.
                const hoisted_symbol_id = self.getSymbolIdAt(hoisted) orelse if (try self.pendingTempProducerIdForReference(hoisted) != null)
                    break :blk hoisted
                else
                    return giveUp(self, "runtime computed-key name reference has no producer SymbolId", .{});
                if (temp_producer_id) |producer_id| {
                    if (self.temp_symbols_by_producer_id.get(producer_id)) |expected_raw_id| {
                        if (expected_raw_id != hoisted_symbol_id)
                            return giveUp(self, "runtime computed-key name reference changed its producer SymbolId", .{});
                    }
                } else if (self.getSymbolIdAt(temp)) |key_symbol_id| {
                    if (key_symbol_id != hoisted_symbol_id)
                        return giveUp(self, "runtime computed-key name reference changed its producer SymbolId", .{});
                }
            }
            break :blk hoisted;
        }
        // A direct producer ID that cannot be attached at this deferred owner
        // must not fall through to a same-spelled source-name lookup.
        if (self.semantic_edit_enabled and (producer_symbol_id != null or temp_producer_id != null)) return value;
        if (self.semantic_edit_enabled and self.getSymbolIdAt(temp) == null) return value;
        // The key position keeps the emitted node: read the binding afresh.
        break :blk try self.makeUserRefNamedAtScope(self.ast.getText(self.ast.getNode(temp).data.string_ref), temp, scope);
    };
    return runtimeNameCall(self, value, ref, prefix, span);
}

/// `__name(value, key_ref[, prefix])`.
fn runtimeNameCall(self: anytype, value: ast_mod.NodeIndex, key_ref: ast_mod.NodeIndex, prefix: ?[]const u8, span: @import("../lexer/token.zig").Span) @import("failure.zig").Error!ast_mod.NodeIndex {
    self.runtime_helpers.keep_names = true;
    const callee = try es_helpers.makeRuntimeHelperRef(self, "__name");
    const call = if (prefix) |text| blk: {
        const literal = try es_helpers.buildQuotedKeyLiteral(self, try self.ast.addString(text));
        break :blk try es_helpers.makeCallExpr(self, callee, &.{ value, key_ref, literal }, span);
    } else try es_helpers.makeCallExpr(self, callee, &.{ value, key_ref }, span);
    markNamedValue(self, value, call);
    return call;
}

/// Around a value, the call can go with it. As a statement it names a variable or the class
/// that a static block belongs to.
fn markNamedValue(self: anytype, value: ast_mod.NodeIndex, call: ast_mod.NodeIndex) void {
    const tag = self.ast.getNode(value).tag;
    if (tag == .identifier_reference or tag == .this_expression) return;
    self.ast.extra_data.items[self.ast.getNode(call).data.extra + 3] |= ast_mod.CallFlags.is_pure;
}

pub const CapturedKey = struct { key: ast_mod.NodeIndex, temp: es_helpers.TempIdentityCapture };

/// `_t = key`: evaluate a runtime computed key once into a temp so the value
/// can be named after it (#5527).
pub fn captureRuntimeKey(self: anytype, key_expr: ast_mod.NodeIndex, span: @import("../lexer/token.zig").Span) @import("failure.zig").Error!CapturedKey {
    const temp = try es_helpers.reserveTrackedTempIdentity(self, span);
    const target = try es_helpers.makeTempRefFromIdentity(self, temp, temp.span, .{ .write = true });
    // Object-literal key evaluation performs ToPropertyKey before evaluating
    // the value. Store that primitive in the temp so both the later property
    // write and inferred function name reuse the same conversion result.
    const converted_key = try es_helpers.makePropertyKeyValue(self, key_expr, span);
    const assign = try self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = span,
        .data = .{ .binary = .{ .left = target, .right = converted_key, .flags = 0 } },
    });
    return .{ .key = assign, .temp = temp };
}

/// `__name(value, _t[, prefix])` for a key captured by `captureRuntimeKey`.
pub fn nameByTemp(self: anytype, value: ast_mod.NodeIndex, temp: es_helpers.TempIdentityCapture, prefix: ?[]const u8, span: @import("../lexer/token.zig").Span) @import("failure.zig").Error!ast_mod.NodeIndex {
    return runtimeNameCall(self, value, try es_helpers.makeTempRefFromIdentity(self, temp, temp.span, .{ .read = true }), prefix, span);
}

/// Whether a field or property value takes its name from a runtime computed
/// key: an anonymous function or class under a computed key with no static
/// spelling (a literal computed key is named statically).
pub fn needsRuntimeKeyName(self: anytype, key: ast_mod.NodeIndex, source_value: ast_mod.NodeIndex) @import("failure.zig").Error!bool {
    if (key.isNone() or source_value.isNone()) return false;
    if (self.ast.getNode(key).tag != .computed_property_key) return false;
    // A literal key hoisted into a temp is already named statically.
    if (self.parameter_inferred_names.contains(@backingInt(source_value))) return false;
    if (functionRoot(self, source_value) == null) return false;
    return (try keyName(self, key, false)) == null;
}

/// An anonymous class value of a runtime computed key is named by class
/// lowering before its static elements run, like a static key: bind its
/// inferred name to the lowered key (`key_ref`, an identifier) (#5527).
/// Returns the class to pass to `finishRuntimeKeyClass`, or null.
pub fn bindRuntimeKeyClass(self: anytype, key: ast_mod.NodeIndex, source_value: ast_mod.NodeIndex, key_ref: ast_mod.NodeIndex) @import("failure.zig").Error!?u32 {
    return bindRuntimeKeyClassWithProducerId(self, key, source_value, key_ref, null);
}

/// Bind runtime-key class naming while retaining a producer handle supplied by
/// the key-capture producer. When omitted, recover only from identity already
/// attached to the exact reference node.
pub fn bindRuntimeKeyClassWithProducerId(
    self: anytype,
    key: ast_mod.NodeIndex,
    source_value: ast_mod.NodeIndex,
    key_ref: ast_mod.NodeIndex,
    temp_producer_id: ?u64,
) @import("failure.zig").Error!?u32 {
    if (!(try runtimeKeyClass(self, key, source_value))) return null;
    const class_raw = anonymousClassRoot(self, source_value).?;
    const producer_id = temp_producer_id orelse try runtimeKeyTempProducerId(self, key_ref);
    const sentinel = try self.ast.addUniqueString(" ");
    try self.runtime_key_class_names.put(self.allocator, sentinel.start, .{
        .key = key_ref,
        .class_raw = class_raw,
        .temp_producer_id = producer_id,
    });
    try self.class_inferred_names.put(self.allocator, class_raw, sentinel);
    if (self.parameter_inferred_names.getPtr(class_raw)) |slot| slot.* = sentinel;
    return sentinel.start;
}

fn runtimeKeyTempProducerId(self: anytype, key_ref: ast_mod.NodeIndex) @import("failure.zig").Error!?u64 {
    if (key_ref.isNone()) return null;
    const key_node = self.ast.getNode(key_ref);
    const temp_ref = if (key_node.tag == .computed_property_key) key_node.data.unary.operand else key_ref;
    if (temp_ref.isNone() or self.ast.getNode(temp_ref).tag != .identifier_reference) return null;
    if (es_helpers.producerTempSymbolIdAtRef(self, temp_ref)) |symbol_id| {
        if (self.tempProducerIdForSymbolId(symbol_id)) |producer_id| return producer_id;
    }
    return self.pendingTempProducerIdForReference(temp_ref);
}

/// Whether a class has its own static `name` member.
pub fn definesStaticName(self: anytype, class_idx: ast_mod.NodeIndex) @import("failure.zig").Error!bool {
    return definesStaticNameAtPhase(self, class_idx, false);
}

/// Methods/accessors already own `name` before static field initializers run.
/// A static field named `name` has not overwritten the inferred name yet.
pub fn definesStaticNameBeforeFields(self: anytype, class_idx: ast_mod.NodeIndex) @import("failure.zig").Error!bool {
    return definesStaticNameAtPhase(self, class_idx, true);
}

fn definesStaticNameAtPhase(self: anytype, class_idx: ast_mod.NodeIndex, before_fields: bool) @import("failure.zig").Error!bool {
    var source = @backingInt(class_idx);
    var depth: usize = 0;
    while (self.scope_owner_origins.get(source)) |origin| {
        if (origin == source or depth >= self.ast.nodes.items.len) break;
        source = origin;
        depth += 1;
    }
    const class = self.ast.getNode(@fromBackingInt(@intCast(source)));
    const body = self.ast.readExtraNode(class.data.extra, ast_mod.ClassExtra.body);
    if (body.isNone()) return false;
    const list = self.ast.getNode(body).data.list;
    for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw| {
        const member = self.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (before_fields and member.tag != .method_definition) continue;
        const key: ast_mod.NodeIndex, const is_static: bool = switch (member.tag) {
            .method_definition => .{
                self.ast.readExtraNode(member.data.extra, ast_mod.MethodExtra.key),
                self.ast.extra_data.items[member.data.extra + ast_mod.MethodExtra.flags] & ast_mod.MethodFlags.is_static != 0,
            },
            .property_definition, .accessor_property => .{
                self.ast.readExtraNode(member.data.extra, ast_mod.PropertyExtra.key),
                self.ast.extra_data.items[member.data.extra + ast_mod.PropertyExtra.flags] & ast_mod.PropertyFlags.is_static != 0,
            },
            else => continue,
        };
        if (!is_static) continue;
        const name = (try keyName(self, key, false)) orelse continue;
        if (std.mem.eql(u8, self.ast.getText(name), "name")) return true;
    }
    return false;
}

/// Whether `bindRuntimeKeyClass` applies: an anonymous class that class
/// lowering may rename, under a runtime computed key.
pub fn runtimeKeyClass(self: anytype, key: ast_mod.NodeIndex, source_value: ast_mod.NodeIndex) @import("failure.zig").Error!bool {
    if (key.isNone() or source_value.isNone()) return false;
    if (self.ast.getNode(key).tag != .computed_property_key) return false;
    // A parameter initializer cannot read a temp hoisted into the body.
    if (!self.native_parameter_default_root.isNone() and self.capture_frame == self.native_parameter_initializer_frame) return false;
    const class_raw = anonymousClassRoot(self, source_value) orelse return false;
    // A static key already gave the class its name.
    const current = self.class_inferred_names.get(class_raw) orelse return false;
    if (current.end != current.start) return false;
    return (try keyName(self, key, false)) == null;
}

/// After visiting a bound class value: a class left native in a NamedEvaluation
/// position (`native_named`, an object literal property) is named by its key;
/// otherwise a class that did not consume the name is named here.
/// Without a binding, a native class moved out of NamedEvaluation (a lowered
/// field's value) still takes its static key name.
pub fn finishRuntimeKeyClass(self: anytype, bound: ?u32, source_value: ast_mod.NodeIndex, output: ast_mod.NodeIndex, native_named: bool, scope: ScopeId, span: @import("../lexer/token.zig").Span) @import("failure.zig").Error!ast_mod.NodeIndex {
    const start = bound orelse {
        if (native_named or output.isNone()) return output;
        // A moved static initializer can already sit inside its strict wrapper.
        switch (self.ast.getNode(output).tag) {
            .class_expression => {},
            .call_expression => if (self.options.unsupported.class) return output,
            else => return output,
        }
        const class_raw = anonymousClassRoot(self, source_value) orelse return output;
        const name = self.class_inferred_names.get(class_raw) orelse return output;
        if (name.end == name.start or try definesStaticName(self, @fromBackingInt(@intCast(class_raw)))) return output;
        _ = self.class_inferred_names.remove(class_raw);
        return nameValue(self, output, name, span);
    };
    const entry = self.runtime_key_class_names.fetchRemove(start) orelse return output;
    if (self.class_inferred_names.get(entry.value.class_raw)) |name| if (name.start == start) {
        _ = self.class_inferred_names.remove(entry.value.class_raw);
    };
    if (self.parameter_inferred_names.get(entry.value.class_raw)) |name| if (name.start == start) {
        _ = self.parameter_inferred_names.remove(entry.value.class_raw);
    };
    if (entry.value.named or output.isNone()) return output;
    if (native_named and self.ast.getNode(output).tag == .class_expression) return output;
    // An own static `name` member is defined after NamedEvaluation and wins.
    if (try definesStaticName(self, @fromBackingInt(@intCast(entry.value.class_raw)))) return output;
    return nameByRuntimeKeyWithProducerId(self, output, entry.value.key, null, scope, span, entry.value.temp_producer_id);
}

/// An object literal lowered to `_a.k = function () {}` assignments loses the
/// property's NamedEvaluation; name an anonymous function or arrow value after
/// its static key. (Anonymous classes are named by class lowering.)
pub fn nameLoweredProperty(self: anytype, value: ast_mod.NodeIndex, key: ast_mod.NodeIndex, source_value: ast_mod.NodeIndex, span: @import("../lexer/token.zig").Span) @import("failure.zig").Error!ast_mod.NodeIndex {
    if (value.isNone() or functionRoot(self, source_value) == null) return value;
    const name = (try keyName(self, key, true)) orelse return value;
    if (try nameFunctionExpression(self, value, self.ast.getText(name))) return value;
    return nameValue(self, value, name, span);
}

/// `__name(<class ref>, "<name>");` evaluated in `scope`.
pub fn classNameStatement(self: anytype, ref: ast_mod.NodeIndex, name: @import("../lexer/token.zig").Span, scope: ScopeId, span: @import("../lexer/token.zig").Span) @import("failure.zig").Error!ast_mod.NodeIndex {
    const saved_scope = self.current_scope;
    self.current_scope = scope;
    defer self.current_scope = saved_scope;
    return es_helpers.makeExprStmt(self, try nameValue(self, ref, name, span), span);
}

/// Preserves the inferred name without introducing a named function-expression
/// binding (which would intercept recursive outer reads). A helper call does so
/// for `__proto__` and for functions/classes that lowered to a capture-factory
/// call or class IIFE.
pub fn preserveInferredName(self: anytype, source: ast_mod.NodeIndex, output: ast_mod.NodeIndex) @import("failure.zig").Error!ast_mod.NodeIndex {
    if (output.isNone()) return output;
    const name = self.parameter_inferred_names.get(@backingInt(source)) orelse return output;
    // A lowered class that became `function f() {}` already has the name.
    const out = self.ast.getNode(output);
    if (out.tag == .function_expression or out.tag == .class_expression) {
        const out_name = self.ast.readExtraNode(out.data.extra, 0);
        if (!out_name.isNone() and std.mem.eql(u8, self.ast.getText(self.ast.getNode(out_name).data.string_ref), self.ast.getText(name))) return output;
    }
    return nameValue(self, output, name, self.ast.getNode(source).span);
}

pub fn nameValue(self: anytype, value: ast_mod.NodeIndex, name: @import("../lexer/token.zig").Span, span: @import("../lexer/token.zig").Span) @import("failure.zig").Error!ast_mod.NodeIndex {
    if (self.runtime_key_class_names.getPtr(name.start)) |entry| {
        entry.named = true;
        return nameByRuntimeKeyWithProducerId(self, value, entry.key, null, self.current_scope, span, entry.temp_producer_id);
    }
    const string = try es_helpers.buildQuotedKeyLiteral(self, name);
    const out = self.ast.getNode(value);
    if (out.tag == .function_expression and self.ast.readExtraNode(out.data.extra, ast_mod.FunctionExtra.name).isNone() and
        !std.mem.eql(u8, self.ast.getText(name), "__proto__"))
    {
        // `{ "x": function() {} }["x"]`: the property names the function, without a helper.
        const property = try self.ast.addNode(.{ .tag = .object_property, .span = span, .data = .{ .binary = .{ .left = string, .right = value, .flags = 0 } } });
        const object = try self.ast.addNode(.{ .tag = .object_expression, .span = span, .data = .{ .list = try self.ast.addNodeList(&.{property}) } });
        return es_helpers.makeComputedMember(self, object, try es_helpers.buildQuotedKeyLiteral(self, name), span);
    }
    self.runtime_helpers.keep_names = true;
    const callee = try es_helpers.makeRuntimeHelperRef(self, "__name");
    const call = try es_helpers.makeCallExpr(self, callee, &.{ value, string }, span);
    markNamedValue(self, value, call);
    return call;
}

/// Restore the anonymous constructor's inferred name before its static
/// elements execute. Consuming the hint prevents an outer wrapper from
/// overwriting a user-defined static `name` field/getter/block afterwards.
pub fn takeClassNameStatement(self: anytype, source: ast_mod.NodeIndex, binding: ast_mod.NodeIndex, constructor: ast_mod.NodeIndex, scope: ScopeId) @import("failure.zig").Error!?ast_mod.NodeIndex {
    const raw = @backingInt(source);
    const key = if (self.parameter_inferred_names.contains(raw)) raw else self.scope_owner_origins.get(raw);
    const hinted = if (key) |k| self.parameter_inferred_names.get(k) else null;
    if (key) |k| _ = self.parameter_inferred_names.remove(k);
    const anonymous = takeAnonymousClassName(self, source);
    const name = hinted orelse anonymous orelse return null;
    // A static field replaces the name later, in its own turn: elements before
    // it still read the inferred one.
    if (try definesStaticNameBeforeFields(self, source)) return null;
    // A generated binding that already spells the name needs no call.
    if (std.mem.eql(u8, self.ast.getText(self.ast.getNode(binding).data.string_ref), self.ast.getText(name))) return null;
    const saved_scope = self.current_scope;
    self.current_scope = scope;
    defer self.current_scope = saved_scope;
    const ref = try self.makeUserRefNamed(self.ast.getText(self.ast.getNode(binding).data.string_ref), binding);
    const span = self.ast.getNode(source).span;
    const statement = try es_helpers.makeExprStmt(self, try nameValue(self, ref, name, span), span);
    self.ast.extra_data.items[self.ast.getNode(constructor).data.extra + ast_mod.FunctionExtra.flags] |= ast_mod.FunctionFlags.name_preserved;
    return statement;
}

/// A hoisted function can be read before its textual declaration, including
/// from an early return. Restore its source name at body entry. This runs
/// before Pass 2, so parameter initializers will still execute first.
pub fn prependBodyFunctionNames(self: anytype, root: ast_mod.NodeIndex) @import("failure.zig").Error!void {
    const renames = if (self.block_rename_map) |*map| map else return;
    if (renames.count() == 0) return;
    const reachable = try ast_walk.collectReachableNodeIndicesFrom(self.allocator, self.ast, root);
    defer self.allocator.free(reachable);
    var by_body: std.AutoHashMapUnmanaged(u32, std.ArrayList(ast_mod.NodeIndex)) = .empty;
    var named: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer named.deinit(self.allocator);
    defer {
        var lists = by_body.valueIterator();
        while (lists.next()) |list| list.deinit(self.allocator);
        by_body.deinit(self.allocator);
    }
    // Only function-body-level declarations are initialized on entry. A block
    // function exists once its block (or switch body) is entered, so its
    // `__name` call goes at the top of that block instead (#5454). A switch
    // body can be entered at any case, so every case gets the call.
    // Maps each body-level statement to the function body (or program) that
    // lists it. A generated function such as an extracted loop body does not
    // have to own the scope its declarations came from.
    var body_level: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer body_level.deinit(self.allocator);
    var container_of: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer container_of.deinit(self.allocator);
    var switch_of: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer switch_of.deinit(self.allocator);
    var by_container: std.AutoHashMapUnmanaged(u32, std.ArrayList(ast_mod.NodeIndex)) = .empty;
    defer {
        var lists = by_container.valueIterator();
        while (lists.next()) |list| list.deinit(self.allocator);
        by_container.deinit(self.allocator);
    }
    for (reachable) |raw| {
        const container = self.ast.getNode(@fromBackingInt(@intCast(raw)));
        const statements = switch (container.tag) {
            .block_statement => self.ast.extra_data.items[container.data.list.start .. container.data.list.start + container.data.list.len],
            .switch_case => blk: {
                const extras = self.ast.extra_data.items[container.data.extra .. container.data.extra + 3];
                break :blk self.ast.extra_data.items[extras[1] .. extras[1] + extras[2]];
            },
            .switch_statement => {
                const extras = self.ast.extra_data.items[container.data.extra .. container.data.extra + 3];
                for (self.ast.extra_data.items[extras[1] .. extras[1] + extras[2]]) |case| try switch_of.put(self.allocator, case, raw);
                continue;
            },
            else => continue,
        };
        for (statements) |stmt| try container_of.put(self.allocator, stmt, raw);
    }
    for (reachable) |raw| {
        const function = self.ast.getNode(@fromBackingInt(@intCast(raw)));
        switch (function.tag) {
            .function_declaration, .function_expression, .function, .arrow_function_expression, .method_definition => {},
            else => continue,
        }
        const body = self.ast.functionBodyBlock(function) orelse continue;
        const body_node = self.ast.getNode(body);
        if (body_node.tag != .block_statement and body_node.tag != .function_body) continue;
        const list = body_node.data.list;
        for (self.ast.extra_data.items[list.start .. list.start + list.len]) |stmt| try body_level.put(self.allocator, stmt, @backingInt(body));
    }
    if (self.ast.nodes.items.len > 0) {
        const program = self.ast.getNode(root);
        if (program.tag == .program) {
            const list = program.data.list;
            for (self.ast.extra_data.items[list.start .. list.start + list.len]) |stmt| {
                try body_level.put(self.allocator, stmt, @backingInt(root));
                const wrapper = self.ast.getNode(@fromBackingInt(@intCast(stmt)));
                const declaration: ast_mod.NodeIndex = switch (wrapper.tag) {
                    .export_named_declaration => self.ast.readExtraNode(wrapper.data.extra, 0),
                    .export_default_declaration => wrapper.data.unary.operand,
                    else => .none,
                };
                if (!declaration.isNone()) try body_level.put(self.allocator, @backingInt(declaration), @backingInt(root));
            }
        }
    }
    for (reachable) |raw| {
        const declaration = self.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (declaration.tag != .function_declaration) continue;
        const body_container = body_level.get(raw);
        const block_container: ?u32 = if (body_container != null) null else container_of.get(raw) orelse continue;
        const binding = self.ast.readExtraNode(declaration.data.extra, 0);
        const id = self.getSymbolIdAt(binding) orelse continue;
        const alias = renames.get(id) orelse continue;
        // Name-helper publication can grow the editor symbol storage. Copy
        // this selected record before creating any references or helpers.
        const symbols = symbolsOf(self);
        if (id >= symbols.len or !symbols[id].kind.isFunctionLike()) continue;
        const symbol = symbols[id];
        self.ast.extra_data.items[declaration.data.extra + ast_mod.FunctionExtra.flags] |= ast_mod.FunctionFlags.name_preserved;
        if (named.contains(id)) continue;
        try named.put(self.allocator, id, {});
        const scope = symbol.scope_id;
        const saved_scope = self.current_scope;
        self.current_scope = scope;
        defer self.current_scope = saved_scope;
        const anchor = if (scope == self.programScope()) self.ast.getNode(root).span.start else declaration.span.start;
        const span: @import("../lexer/token.zig").Span = .{ .start = anchor, .end = anchor };
        if (block_container) |container| {
            var targets: std.ArrayList(u32) = .empty;
            defer targets.deinit(self.allocator);
            if (switch_of.get(container)) |switch_raw| {
                const extra = self.ast.getNode(@fromBackingInt(@intCast(switch_raw))).data.extra;
                const start = self.ast.extra_data.items[extra + 1];
                try targets.appendSlice(self.allocator, self.ast.extra_data.items[start .. start + self.ast.extra_data.items[extra + 2]]);
            } else try targets.append(self.allocator, container);
            for (targets.items) |target| {
                const call = try nameValue(self, try self.makeUserRefNamed(alias, binding), symbol.name, span);
                const entry = try by_container.getOrPut(self.allocator, target);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(self.allocator, try es_helpers.makeExprStmt(self, call, span));
            }
            continue;
        }
        const call = try nameValue(self, try self.makeUserRefNamed(alias, binding), symbol.name, span);
        const entry = try by_body.getOrPut(self.allocator, body_container.?);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(self.allocator, try es_helpers.makeExprStmt(self, call, span));
    }
    var containers = by_container.iterator();
    while (containers.next()) |entry| {
        const container_raw = entry.key_ptr.*;
        const container = self.ast.getNode(@fromBackingInt(@intCast(container_raw)));
        const old_list: ast_mod.NodeList = switch (container.tag) {
            .block_statement => container.data.list,
            .switch_case => .{
                .start = self.ast.extra_data.items[container.data.extra + 1],
                .len = self.ast.extra_data.items[container.data.extra + 2],
            },
            else => continue,
        };
        var statements: std.ArrayList(ast_mod.NodeIndex) = .empty;
        defer statements.deinit(self.allocator);
        try statements.appendSlice(self.allocator, entry.value_ptr.items);
        for (self.ast.extra_data.items[old_list.start .. old_list.start + old_list.len]) |stmt| try statements.append(self.allocator, @fromBackingInt(@intCast(stmt)));
        const new_list = try self.ast.addNodeList(statements.items);
        switch (container.tag) {
            .block_statement => self.ast.nodes.items[container_raw].data.list = new_list,
            .switch_case => {
                self.ast.extra_data.items[container.data.extra + 1] = new_list.start;
                self.ast.extra_data.items[container.data.extra + 2] = new_list.len;
            },
            else => unreachable,
        }
    }
    var bodies = by_body.iterator();
    while (bodies.next()) |entry|
        try prependNameStatements(self, @fromBackingInt(@intCast(entry.key_ptr.*)), entry.value_ptr.items);
}

/// Hoisted declaration names exist on entry, including program declarations.
/// Keep the actual list owner and directive prologue when adding restoration
/// calls; a replacement function body must not lose strictness or its scope.
fn prependNameStatements(self: anytype, container: ast_mod.NodeIndex, statements: []const ast_mod.NodeIndex) !void {
    const node = self.ast.getNode(container);
    const old = node.data.list;
    var output: std.ArrayList(ast_mod.NodeIndex) = .empty;
    defer output.deinit(self.allocator);
    var prologue: u32 = 0;
    while (prologue < old.len) : (prologue += 1) {
        const statement = self.ast.readExtraNode(old.start, prologue);
        const tag = self.ast.getNode(statement).tag;
        if (tag != .directive and tag != .hashbang) break;
        try output.append(self.allocator, statement);
    }
    try output.appendSlice(self.allocator, statements);
    for (prologue..old.len) |offset|
        try output.append(self.allocator, self.ast.readExtraNode(old.start, @intCast(offset)));
    self.ast.nodes.items[@backingInt(container)].data.list = try self.ast.addNodeList(output.items);
}

fn isAncestor(scopes: []const @import("../semantic/scope.zig").Scope, target: ScopeId, start: ScopeId) bool {
    var current = start;
    while (!current.isNone()) {
        if (current == target) return true;
        current = scopes[current.toIndex()].parent;
    }
    return false;
}
