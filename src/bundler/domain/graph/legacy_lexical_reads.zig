//! Checked GetValue for legacy imported lexical cells before final naming.
//! Source import declarations and PutValue targets keep their original roles.
const std = @import("std");
const Ast = @import("../../../parser/ast.zig");
const NodeIndex = Ast.NodeIndex;
const SymbolID = @import("../symbol/symbol.zig").SymbolID;
const SymbolId = @import("../../../semantic/symbol.zig").SymbolId;
const ScopeId = @import("../../../semantic/scope.zig").ScopeId;
const Reference = @import("../../../semantic/symbol.zig").Reference;
const Builder = @import("../emission/runtime/runtime_callsite_builder.zig").Builder;
const ReadPlan = @import("../linking/lexical_initialization_plan.zig").ReadPlan;

pub const GuardedInitializer = struct { call: NodeIndex, target: SymbolID, local: SymbolId };
pub const GuardedProjection = struct {
    expression: NodeIndex,
    source_value: NodeIndex,
    guard_local: ?SymbolId,
    initializers: []const GuardedInitializer,
};

pub const Receipt = struct {
    plan: ReadPlan,
    export_index: u32,
    guard: NodeIndex,
    value: NodeIndex,
    flag: NodeIndex,
    helper: NodeIndex,
    failure: NodeIndex,
    source_local: SymbolId,
    flag_local: SymbolId,
    helper_local: SymbolId,
    scope: ScopeId,
    registry_key: ?@import("legacy_initialization_registry.zig").Key = null,
    registry_helper: NodeIndex = .none,
    guarded_projection: ?GuardedProjection = null,
};

/// React Native libraries read exports of modules that are still loading, and expect
/// `undefined`: its own `fetch` module does so through the lazy global `fetch`.
pub fn earlyReadIsUndefined(graph: *const @import("graph.zig").ModuleGraph) bool {
    return graph.transform_options_base.early_export_reads_undefined;
}

pub fn lower(graph: *@import("graph.zig").ModuleGraph, linker: *@import("../linking/linker.zig").Linker, early: @import("early_reads.zig").EarlyFiles) !bool {
    if (graph.lexical_tdz_builtin == null) return false;
    const helper = try @import("../linking/lexical_initialization_builtin.zig").exact(graph);
    var changed_any = try @import("legacy_initialization_registry.zig").lower(graph);
    const has_checked_exports = anyCheckedExport(graph);
    for (0..graph.moduleCount()) |index| {
        const module = graph.moduleAtMut(@import("../types.zig").ModuleIndex.fromUsize(index)) orelse continue;
        if (module.legacy_lexical_reads.len != 0) {
            // An earlier build wrote these reads. Their provider may be another file by now.
            try validate(graph, module);
            continue;
        }
        if (!has_checked_exports) continue;
        const tree = if (module.ast) |*value| value else continue;
        const semantic = if (module.semantic) |*value| value else continue;
        const a = module.parse_arena.?.allocator();
        const ImportPlan = struct { local: u32, plan: ReadPlan, export_index: u32 };
        var imports: std.ArrayList(ImportPlan) = .empty;
        var wanted: std.AutoHashMapUnmanaged(u32, void) = .empty;
        // Ordinary modules with no checked provider edge do no AST walk or
        // editor copy. Selection remains exact import-local and export IDs.
        for (module.import_bindings) |binding| {
            if ((binding.kind != .named and !binding.importsDefault()) or binding.is_helper or binding.callsite_target != null or binding.source_type_only == true) continue;
            const resolved = linker.getResolvedBinding(module.index.toU32(), binding.local_span) orelse continue;
            if (resolved.canonical.synthetic_member != null) continue;
            const provider = graph.getModule(resolved.canonical.module_index) orelse return error.InvalidLexicalInitializationRead;
            // The getter of the exports object checks it.
            if (linker.readsThroughDevExports(provider)) continue;
            const exported = provider.findExportBinding(resolved.canonical.export_name) orelse continue;
            const plan = (try ReadPlan.fromExport(provider, exported.*)) orelse continue;
            if (!early.contains(module.index) or !early.contains(provider.index)) continue;
            const local = try module.checkedSourceImportLocalSymbol(binding);
            const sid = local.semanticIndex() orelse return error.InvalidLexicalInitializationRead;
            const export_index = (@intFromPtr(exported) - @intFromPtr(provider.export_bindings.ptr)) / @sizeOf(@import("module.zig").ExportBinding);
            try imports.append(a, .{ .local = sid, .plan = plan, .export_index = @intCast(export_index) });
            try wanted.put(a, sid, {});
        }
        if (imports.items.len == 0) continue;
        const root = tree.transformed_root orelse @as(NodeIndex, @fromBackingInt(@as(u32, @intCast(tree.nodes.items.len - 1))));
        var positions = try ReadPositions.collect(graph.allocator, tree, root);
        defer positions.deinit(graph.allocator);
        var by_symbol: std.AutoHashMapUnmanaged(u32, std.ArrayList(Reference)) = .empty;
        for (semantic.references) |reference| {
            if (!reference.isValueUse() or !reference.flags.read or reference.flags.write or
                reference.symbol_id.isNone() or reference.node_index.isNone() or !wanted.contains(@backingInt(reference.symbol_id)) or
                !positions.readable.isSet(@backingInt(reference.node_index)) or tree.getNode(reference.node_index).tag != .identifier_reference) continue;
            const entry = try by_symbol.getOrPut(a, @backingInt(reference.symbol_id));
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(a, reference);
        }
        var editor = try semantic.beginEdit(a, tree);
        defer editor.deinit();
        var builder: Builder = .{ .allocator = a, .ast = tree, .editor = &editor, .module = module, .graph = graph };
        var receipts: std.ArrayList(Receipt) = .empty;
        var flag_locals: std.AutoHashMapUnmanaged(SymbolID, SymbolId) = .empty;
        var helper_local: ?SymbolId = null;
        for (imports.items) |selected| {
            const sid = selected.local;
            const plan = selected.plan;
            const export_index = selected.export_index;
            const reads = by_symbol.get(sid) orelse continue;
            const flag_target = SymbolID.fromRef(plan.initialized) orelse return error.InvalidLexicalInitializationRead;
            const registry = @import("legacy_initialization_registry.zig");
            const private_registry = registry.usesRegistry(graph, plan.module);
            const throws = !earlyReadIsUndefined(graph);
            const helper_id: SymbolId = helper_local orelse if (!throws and !private_registry) .none else created: {
                const known = graph.lexical_tdz_builtin orelse return error.InvalidLexicalInitializationBuiltin;
                const owner = graph.getModule(known.module_index) orelse return error.InvalidLexicalInitializationBuiltin;
                if (known.export_index >= owner.export_bindings.len or
                    owner.exportBindingLocalNodeSemanticIndex(owner.export_bindings[known.export_index]) != @backingInt(helper.inner))
                    return error.InvalidLexicalInitializationBuiltin;
                const next = try builder.importedWithOwner(helper, .tdz_helper, known.owner_token, owner.export_bindings[known.export_index].exported_name, true);
                helper_local = next;
                break :created next;
            };
            const flag_local = if (private_registry) helper_id else if (flag_locals.get(flag_target)) |existing| existing else created: {
                const next = try builder.imported(flag_target, .lexical_initialization_flag);
                try flag_locals.put(a, flag_target, next);
                break :created next;
            };
            // The throwing read belongs to this actual source import binding.
            // Preserve its diagnostic name without recovering any SID by text.
            const raw_name = semantic.symbols.items[sid].nameText(tree.source);
            const name = try @import("../../../lexer/scanner.zig").Scanner.decodeIdentifierEscapesAlloc(a, raw_name);
            for (reads.items) |reference| {
                const original = tree.getNode(reference.node_index);
                const value = try tree.addNode(original);
                try editor.cloneReferenceAtSameLocation(reference.node_index, value);
                if (editor.node_scope_provenance.contains(reference.node_index)) try editor.copyNodeScopeProvenance(reference.node_index, value);
                try editor.removeReference(reference.node_index);
                const registry_key: ?registry.Key = if (private_registry) try registry.makeKey(&builder, selected.plan.module, flag_target, reference.scope_id, root) else null;
                const flag_read = try builder.reference(flag_local, reference.scope_id);
                const flag = if (private_registry) registry_read: {
                    const span = try tree.addString("0");
                    const zero = try tree.addNode(.{ .tag = .numeric_literal, .span = span, .data = .{ .none = 0 } });
                    break :registry_read try registry.operation(&builder, flag_read, registry_key.?.node, zero, false);
                } else flag_read;
                const helper_read = if (throws) try builder.reference(helper_id, reference.scope_id) else .none;
                const failure = if (throws)
                    try builder.call(helper_read, &.{try stringLiteral(a, tree, name)})
                else
                    try voidZero(tree);
                const true_span = try tree.addString("true");
                const ready = try tree.addNode(.{ .tag = .boolean_literal, .span = true_span, .data = .{ .none = 1 } });
                const check = try tree.addNode(.{ .tag = .binary_expression, .span = original.span, .data = .{ .binary = .{ .left = flag, .right = ready, .flags = @backingInt(@import("../../../lexer/token.zig").Kind.eq3) } } });
                if (positions.shorthand.get(reference.node_index)) |property_node| {
                    const key = if (@import("../../../lexer/scanner.zig").Scanner.identifierValueEquals(tree.identifierNameText(original), "__proto__")) computed: {
                        const text = try stringLiteral(a, tree, "__proto__");
                        break :computed try tree.addNode(.{ .tag = .computed_property_key, .span = original.span, .data = .{ .unary = .{ .operand = text, .flags = 0 } } });
                    } else try tree.addNode(original);
                    var property = tree.getNode(property_node);
                    property.data.binary.left = key;
                    property.data.binary.right = reference.node_index;
                    tree.nodes.items[@backingInt(property_node)] = property;
                }
                tree.nodes.items[@backingInt(reference.node_index)] = .{ .tag = .conditional_expression, .span = original.span, .data = .{ .ternary = .{ .a = check, .b = value, .c = failure } } };
                try receipts.append(a, .{ .plan = plan, .export_index = @intCast(export_index), .guard = reference.node_index, .value = value, .flag = flag, .helper = helper_read, .failure = failure, .source_local = @fromBackingInt(sid), .flag_local = flag_local, .helper_local = helper_id, .scope = reference.scope_id, .registry_key = registry_key, .registry_helper = if (private_registry) flag_read else .none });
            }
        }
        if (receipts.items.len == 0) continue;
        var statements: std.ArrayList(NodeIndex) = .empty;
        try @import("legacy_module_identity.zig").appendPrefix(&builder, root, &statements);
        try statements.appendSlice(a, builder.declarations.items);
        const next_root = try tree.addNode(.{ .tag = .program, .span = tree.getNode(root).span, .data = .{ .list = try tree.addNodeList(statements.items) } });
        try editor.remapScopeOwner(root, next_root);
        try @import("../linking/strict_function_context.zig").remapProgram(&semantic.strict_output_context, root, next_root);
        tree.transformed_root = next_root;
        try builder.validate();
        semantic.applyEdit(try editor.finishTrusted());
        if (module.transform_cache) |*cache| cache.symbol_ids = semantic.symbol_ids;
        module.legacy_lexical_reads = receipts.items;
        if (std.debug.runtime_safety) try validate(graph, module);
        changed_any = true;
    }
    return changed_any;
}

/// Whether an import of any module can need a check. On most targets no export does.
fn anyCheckedExport(graph: *const @import("graph.zig").ModuleGraph) bool {
    for (0..graph.moduleCount()) |index| {
        const module = graph.getModule(@import("../types.zig").ModuleIndex.fromUsize(index)) orelse continue;
        for (module.export_bindings) |exported| {
            // A broken export is reported where something imports it.
            if ((ReadPlan.fromExport(module, exported) catch return true) != null) return true;
        }
    }
    return false;
}

/// Where the program can hold a read that gets a check.
const ReadPositions = struct {
    /// Nodes of the program, without the names in export lists: those are no reads.
    readable: std.DynamicBitSetUnmanaged,
    /// The property of a value written as `{ value }`.
    shorthand: std.AutoHashMapUnmanaged(NodeIndex, NodeIndex) = .empty,

    fn collect(a: std.mem.Allocator, tree: *const Ast.Ast, root: NodeIndex) !ReadPositions {
        const nodes = tree.nodes.items;
        var self: ReadPositions = .{ .readable = try .initEmpty(a, nodes.len) };
        errdefer self.deinit(a);
        var names: std.ArrayList(NodeIndex) = .empty;
        defer names.deinit(a);
        var pending: std.ArrayList(NodeIndex) = .empty;
        defer pending.deinit(a);
        try pending.append(a, root);
        while (pending.pop()) |index| {
            if (index.isNone() or @backingInt(index) >= nodes.len or self.readable.isSet(@backingInt(index))) continue;
            self.readable.set(@backingInt(index));
            const node = nodes[@backingInt(index)];
            if (node.tag == .export_specifier) try names.appendSlice(a, &.{ node.data.binary.left, node.data.binary.right });
            if (node.tag == .object_property and node.data.binary.right.isNone() and !node.data.binary.left.isNone())
                try self.shorthand.put(a, node.data.binary.left, index);
            var children = @import("../../../parser/ast_walk.zig").children(tree, node);
            while (children.next()) |child| try pending.append(a, child);
        }
        for (names.items) |name| if (!name.isNone() and @backingInt(name) < nodes.len) self.readable.unset(@backingInt(name));
        return self;
    }

    fn deinit(self: *ReadPositions, a: std.mem.Allocator) void {
        self.readable.deinit(a);
        self.shorthand.deinit(a);
    }
};

fn voidZero(tree: *Ast.Ast) !NodeIndex {
    const zero = try tree.addNode(.{ .tag = .numeric_literal, .span = try tree.addString("0"), .data = .{ .none = 0 } });
    const extra = try tree.addExtras(&.{ @backingInt(zero), @backingInt(@import("../../../lexer/token.zig").Kind.kw_void) });
    return tree.addNode(.{ .tag = .unary_expression, .span = .EMPTY, .data = .{ .extra = extra } });
}

fn stringLiteral(a: std.mem.Allocator, tree: *Ast.Ast, value: []const u8) !NodeIndex {
    var quoted: std.ArrayList(u8) = .empty;
    try @import("../linking/preamble_writer.zig").appendJsStringLiteral(a, &quoted, value);
    const span = try tree.addString(quoted.items);
    return tree.addNode(.{ .tag = .string_literal, .span = span, .data = .{ .string_ref = span } });
}

/// The imports linking added to one module, by the local symbol each binds.
/// A module has as many reads as imports, so each read looks its import up here.
const CallsiteImports = struct {
    const Import = struct { target: @import("../symbol/binding_scanner.zig").CallsiteTarget, own_module: bool, unique: bool = true };
    by_local: std.AutoHashMapUnmanaged(u32, Import) = .empty,

    fn collect(allocator: std.mem.Allocator, module: *const @import("module.zig").Module) !CallsiteImports {
        var result: CallsiteImports = .{};
        for (module.import_bindings) |binding| {
            const target = binding.callsite_target orelse continue;
            const identity = module.checkedImportBindingIdentity(binding) catch return error.InvalidLexicalInitializationRead;
            const local = identity.symbol.semanticIndex() orelse continue;
            const import = try result.by_local.getOrPut(allocator, local);
            if (import.found_existing) {
                import.value_ptr.unique = false;
            } else import.value_ptr.* = .{ .target = target, .own_module = identity.symbol.moduleIndex() == module.index };
        }
        return result;
    }

    fn validate(self: *const CallsiteImports, graph: anytype, local: SymbolId, expected: SymbolID, role: @import("../symbol/binding_scanner.zig").CallsiteRole) !void {
        const import = self.by_local.get(@backingInt(local)) orelse return error.InvalidLexicalInitializationRead;
        const owner = graph.getModule(expected.module) orelse return error.InvalidLexicalInitializationRead;
        if (!import.unique or !import.own_module or import.target.role != role or !import.target.symbol.eql(expected) or
            owner.semantic == null or import.target.owner == .unassigned or import.target.owner != owner.semantic.?.owner_token)
            return error.InvalidLexicalInitializationRead;
        try @import("../emission/runtime/runtime_callsite_targets.zig").validateTargetRole(graph, import.target);
    }
};

pub fn validate(graph: anytype, module: *const @import("module.zig").Module) !void {
    const tree = if (module.ast) |*value| value else return error.InvalidLexicalInitializationRead;
    const semantic = module.semantic orelse return error.InvalidLexicalInitializationRead;
    // Every rebuild checks again, so nothing here may stay in the module's arena.
    var scratch = std.heap.ArenaAllocator.init(module.parse_arena.?.child_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var callsite_imports: ?CallsiteImports = null;
    var rows: std.AutoHashMapUnmanaged(NodeIndex, Reference) = .empty;
    for (semantic.references) |reference| {
        if (reference.node_index.isNone() or reference.flags.declare) continue;
        const row = try rows.getOrPut(a, reference.node_index);
        if (row.found_existing) return error.InvalidLexicalInitializationRead;
        row.value_ptr.* = reference;
    }
    for (module.legacy_lexical_reads) |receipt| {
        const provider = graph.getModule(receipt.plan.index) orelse return error.InvalidLexicalInitializationRead;
        if (receipt.export_index >= provider.export_bindings.len) return error.InvalidLexicalInitializationRead;
        try receipt.plan.validate(provider, provider.export_bindings[receipt.export_index]);
        if (receipt.guarded_projection) |projection| {
            if (callsite_imports == null) callsite_imports = try CallsiteImports.collect(a, module);
            const imports = &callsite_imports.?;
            if (projection.expression.isNone() or @backingInt(projection.expression) >= tree.nodes.items.len)
                return error.InvalidLexicalInitializationRead;
            if (projection.guard_local) |local| {
                const target = try @import("../emission/runtime/runtime_entry_guard_ast.zig").exactBinding(graph);
                try imports.validate(graph, local, target, .entry_guard);
            }
            if (projection.source_value.isNone() or @backingInt(projection.source_value) >= tree.nodes.items.len or
                @backingInt(projection.source_value) >= semantic.symbol_ids.len or projection.source_value == receipt.value or
                semantic.symbol_ids[@backingInt(projection.source_value)] != null or rows.contains(projection.source_value))
                return error.InvalidLexicalInitializationRead;
            const source_value = tree.getNode(projection.source_value);
            const leaf = tree.getNode(receipt.value);
            if (source_value.tag != .identifier_reference or leaf.tag != .identifier_reference or
                source_value.data.string_ref.start != leaf.data.string_ref.start or source_value.data.string_ref.end != leaf.data.string_ref.end)
                return error.InvalidLexicalInitializationRead;
            const sequence = tree.getNode(projection.expression);
            if (sequence.tag != .sequence_expression or projection.expression == receipt.guard or
                projection.initializers.len == 0 or projection.initializers.len > 2 or
                sequence.data.list.len != projection.initializers.len + 1 or
                tree.readExtraNode(sequence.data.list.start, sequence.data.list.len - 1) != receipt.guard)
                return error.InvalidLexicalInitializationRead;
            for (projection.initializers, 0..) |initialization, index| {
                if (tree.readExtraNode(sequence.data.list.start, @intCast(index)) != initialization.call)
                    return error.InvalidLexicalInitializationRead;
                if (initialization.call.isNone() or @backingInt(initialization.call) >= tree.nodes.items.len)
                    return error.InvalidLexicalInitializationRead;
                const call_node = tree.getNode(initialization.call);
                if (call_node.tag != .call_expression or call_node.data.extra + 3 >= tree.extra_data.items.len) return error.InvalidLexicalInitializationRead;
                const callee = tree.readExtraNode(call_node.data.extra, 0);
                const args_start = tree.readExtra(call_node.data.extra, 1);
                const args_len = tree.readExtra(call_node.data.extra, 2);
                const local = projection.guard_local orelse initialization.local;
                const callee_ref = rows.get(callee) orelse return error.InvalidLexicalInitializationRead;
                if (callee_ref.symbol_id != local or callee_ref.scope_id != receipt.scope or
                    !callee_ref.flags.read or callee_ref.flags.write or callee_ref.flags.declare)
                    return error.InvalidLexicalInitializationRead;
                if (projection.guard_local != null) {
                    if (args_len != 1) return error.InvalidLexicalInitializationRead;
                    const argument = tree.readExtraNode(args_start, 0);
                    const argument_ref = rows.get(argument) orelse return error.InvalidLexicalInitializationRead;
                    if (argument_ref.symbol_id != initialization.local or argument_ref.scope_id != receipt.scope or
                        !argument_ref.flags.read or argument_ref.flags.write or argument_ref.flags.declare)
                        return error.InvalidLexicalInitializationRead;
                } else if (args_len != 0) return error.InvalidLexicalInitializationRead;
                try imports.validate(graph, initialization.local, initialization.target, .esm_init);
            }
        }
        const guard = tree.getNode(receipt.guard);
        if (guard.tag != .conditional_expression or guard.data.ternary.b != receipt.value or guard.data.ternary.c != receipt.failure)
            return error.InvalidLexicalInitializationRead;
        const check = tree.getNode(guard.data.ternary.a);
        if (check.tag != .binary_expression or check.data.binary.left != receipt.flag or
            check.data.binary.flags != @backingInt(@import("../../../lexer/token.zig").Kind.eq3)) return error.InvalidLexicalInitializationRead;
        const ready = tree.getNode(check.data.binary.right);
        if (ready.tag != .boolean_literal or ready.data.none != 1) return error.InvalidLexicalInitializationRead;
        const failure = tree.getNode(receipt.failure);
        if (receipt.helper.isNone()) {
            if (!earlyReadIsUndefined(graph) or failure.tag != .unary_expression) return error.InvalidLexicalInitializationRead;
        } else if (failure.tag != .call_expression or tree.readExtraNode(failure.data.extra, 0) != receipt.helper) return error.InvalidLexicalInitializationRead;
        const registry_read = receipt.registry_key != null;
        if (registry_read) {
            if (!@import("legacy_initialization_registry.zig").usesRegistry(graph, provider) or receipt.registry_helper.isNone() or receipt.flag_local != receipt.helper_local) return error.InvalidLexicalInitializationRead;
            const registry = @import("legacy_initialization_registry.zig");
            try registry.validateKey(a, graph.entry_dir, tree, receipt.registry_key.?, module, provider, SymbolID.fromRef(receipt.plan.initialized) orelse return error.InvalidLexicalInitializationRead);
            try registry.validateOperation(tree, receipt.flag, receipt.registry_helper, receipt.registry_key.?.node, null, false);
        } else if (!receipt.registry_helper.isNone()) return error.InvalidLexicalInitializationRead;
        const nodes = [_]NodeIndex{ receipt.value, if (registry_read) receipt.registry_helper else receipt.flag, receipt.helper };
        const symbols = [_]SymbolId{ receipt.source_local, receipt.flag_local, receipt.helper_local };
        const checked: usize = if (receipt.helper.isNone()) 2 else 3;
        for (nodes[0..checked], symbols[0..checked]) |node, symbol| {
            if (node.isNone() or @backingInt(node) >= tree.nodes.items.len or @backingInt(node) >= semantic.symbol_ids.len or
                tree.getNode(node).tag != .identifier_reference or semantic.symbol_ids[@backingInt(node)] != @backingInt(symbol))
                return error.InvalidLexicalInitializationRead;
            const reference = rows.get(node) orelse return error.InvalidLexicalInitializationRead;
            if (!reference.flags.read or reference.flags.write or reference.flags.declare or reference.scope_id != receipt.scope or reference.symbol_id != symbol)
                return error.InvalidLexicalInitializationRead;
        }
    }
}
