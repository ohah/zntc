//! Guarded lazy-import reads retain source identities and their actual scope.
const std = @import("std");
const ast_mod = @import("../../../../parser/ast.zig");
const NodeIndex = ast_mod.NodeIndex;
const ScopeId = @import("../../../../semantic/scope.zig").ScopeId;
const SymbolId = @import("../../../../semantic/symbol.zig").SymbolId;
const Reference = @import("../../../../semantic/symbol.zig").Reference;
const ModuleIndex = @import("../../types.zig").ModuleIndex;
const Module = @import("../../graph/module.zig").Module;
const SymbolID = @import("../../symbol/symbol.zig").SymbolID;
const Binding = @import("../../symbol/binding_scanner.zig").ImportBinding;
const Builder = @import("runtime_callsite_builder.zig").Builder;
const walk = @import("../../../../parser/ast_walk.zig");
const SemanticEditor = @import("../../../../semantic/editor.zig").SemanticEditor;
const Receipt = @import("../../graph/legacy_lexical_reads.zig").Receipt;
const ModuleGraph = @import("../../graph/graph.zig").ModuleGraph;
const Linker = @import("../../linking/linker.zig").Linker;
const Updates = @import("../../analysis/statement_updates.zig").Updates;
const strict_functions = @import("../../linking/strict_function_context.zig");
const module_workers = @import("../../graph/module_workers.zig");

test "guarded statement projection preserves native arguments identity and actual entry coordinates" {
    const sources = [_][]const u8{
        "function read(value=1){return arguments[0]}",
        "function outer(){const first=0;const second=1;function read(value=1){return arguments[0]}return read()}",
    };
    for (sources, 0..) |source, source_index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var scanner = try @import("../../../../lexer/scanner.zig").Scanner.init(a, source);
        var parser = @import("../../../../parser/parser.zig").Parser.init(a, &scanner);
        parser.configureFromExtension(".mjs");
        const root = try parser.parse();
        var analyzer = @import("../../../../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
        analyzer.is_module = true;
        analyzer.enable_stmt_info = true;
        analyzer.enable_exact_declaration_anchors = true;
        try analyzer.analyze();
        try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);
        var editor = try @import("../../../../semantic/editor.zig").SemanticEditor.init(
            a,
            &parser.ast,
            analyzer.symbols.items,
            analyzer.scopes.items,
            analyzer.scope_maps.items,
            analyzer.scope_owner_map,
            analyzer.references.items,
            analyzer.symbol_ids.items,
            analyzer.helper_scope_map,
        );
        defer editor.deinit();
        const originals = try a.dupe(Reference, editor.references.items);
        const list = parser.ast.getNode(root).data.list;
        try std.testing.expectEqual(@as(u32, 1), list.len);
        const original_statement = parser.ast.readExtraNode(list.start, 0);
        const prefix = try parser.ast.addNode(.{ .tag = .empty_statement, .span = .{ .start = 0, .end = 0 }, .data = .{ .none = 0 } });
        parser.ast.nodes.items[@backingInt(root)].data.list = try parser.ast.addNodeList(&.{ prefix, original_statement });
        try projectStatementOwners(&editor, root, &analyzer.class_self_symbol_map, a);
        var checked: usize = 0;
        for (originals, editor.references.items) |before, after| {
            try std.testing.expectEqual(before.symbol_id, after.symbol_id);
            try std.testing.expectEqual(before.scope_id, after.scope_id);
            try std.testing.expectEqual(before.flags, after.flags);
            try std.testing.expectEqual(before.node_index, after.node_index);
            try std.testing.expectEqual(before.declaration_node_index, after.declaration_node_index);
            if (!before.flags.declare or !before.declaration_node_index.isNone() or
                editor.symbols.items[@backingInt(before.symbol_id)].synthetic_kind != .implicit_arguments) continue;
            var owners = editor.scope_owner_map.iterator();
            while (owners.next()) |entry| {
                if (entry.value_ptr.* != @backingInt(before.scope_id) or
                    parser.ast.nodes.items[entry.key_ptr.*].tag != .formal_parameters) continue;
                // The exact source form places read at program index 0 or at
                // outer body index 2. Only the new program prefix shifts it.
                try std.testing.expectEqual(@as(u32, 1), after.stmt_idx);
                try std.testing.expectEqual(@as(u32, if (source_index == 0) 1 else 2), after.scope_stmt_idx);
                checked += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), checked);
    }
}

const Initializers = struct { direct: SymbolID, value: SymbolID };
const Call = struct { node: NodeIndex, callee: NodeIndex, symbol: SymbolId, scope: ScopeId, direct_call: bool, shorthand_property: ?NodeIndex };
const Plan = struct { binding: usize, calls: []const Call, targets: Initializers, classic: bool = false };

/// Whether reads of the import ask first if the variable has its value. The provider has to start in
/// front of that question, and only a plan puts it there.
fn testsFlag(module: *const Module, sid: u32) bool {
    for (module.legacy_lexical_reads) |receipt| {
        if (@backingInt(receipt.source_local) == sid and receipt.guarded_projection == null) return true;
    }
    return false;
}

fn hasLiveLocalExport(module: *const Module, sid: u32) bool {
    const ast = &module.ast.?;
    const sem = module.semantic.?;
    for (module.export_bindings) |exported| {
        if (exported.has_default_export_facade) continue;
        const anchor = exported.local_symbol_node orelse continue;
        if (!anchor.isNone() and @backingInt(anchor) < ast.nodes.items.len and @backingInt(anchor) < sem.symbol_ids.len and sem.symbol_ids[@backingInt(anchor)] == sid) return true;
    }
    return false;
}

/// The linker initializes a provider early only for a local declaration that is
/// exported. `import { x }; export { x }` forwards the provider's own export, so
/// its reads stay lazy and must call the initializer themselves.
fn exportsOwnLocal(module: *const Module, sid: u32) bool {
    const sem = module.semantic.?;
    for (module.export_bindings) |exported| {
        if (exported.kind != .local or exported.has_default_export_facade) continue;
        const anchor = exported.local_symbol_node orelse continue;
        if (!anchor.isNone() and @backingInt(anchor) < sem.symbol_ids.len and sem.symbol_ids[@backingInt(anchor)] == sid) return true;
    }
    return false;
}

fn targetsFor(graph: anytype, linker: anytype, module: *const Module, binding: Binding, sid: u32, tests_flag: bool) !?Initializers {
    return targetsForPolicy(graph, linker, module, binding, sid, false, tests_flag);
}

fn targetsForPolicy(graph: anytype, linker: anytype, module: *const Module, binding: Binding, sid: u32, allow_eager_export: bool, tests_flag: bool) !?Initializers {
    if (binding.kind != .named or binding.importsDefault() or binding.is_helper or binding.source_type_only == true or binding.callsite_target != null or binding.guarded_lazy_calls_lowered) return null;
    if (binding.import_record_index >= module.import_records.len) return error.InvalidGuardedImportBinding;
    const record = module.import_records[binding.import_record_index];
    if (record.kind != .static_import or record.resolved.isNone() or record.resolved == module.index or @import("../../linking/linker.zig").isMetroNonInlinedRequireSpecifier(record.specifier)) return null;
    const direct = graph.getModule(record.resolved) orelse return error.InvalidGuardedImportBinding;
    if (direct.wrap_kind != .esm or !direct.shouldGuard(true) or direct.isUserDeclaredSideEffectful() or (linker.tree_shaker_active and !direct.is_included)) return null;
    const canonical = linker.getResolvedBinding(module.index.toU32(), binding.local_span) orelse return null;
    if (canonical.canonical.synthetic_member != null) return null;
    // A name behind `export *` has no symbol in the barrel.
    const behind_star = !binding.symbol.isValid();
    if (behind_star and !tests_flag) return null;
    const value = graph.getModule(canonical.canonical.module_index) orelse return error.InvalidGuardedImportBinding;
    if (!linker.entry_error_guard and (direct.in_async_cone or value.in_async_cone)) return null;
    if (value.wrap_kind != .esm or !value.shouldGuard(true) or value.isUserDeclaredSideEffectful() or (linker.tree_shaker_active and !value.is_included)) return null;
    if (behind_star) {
        if (!preservedEagerTarget(graph, linker, module, direct) or !preservedEagerTarget(graph, linker, module, value)) return null;
    } else if (binding.symbol == .alias) {
        if (!try validForwardingAlias(graph, linker, module, binding, direct)) return null;
        if (!preservedEagerTarget(graph, linker, module, value)) return null;
    } else {
        if (binding.symbol.moduleIndex() != canonical.canonical.module_index) return null;
        const value_semantic = value.semantic orelse return error.InvalidGuardedImportBinding;
        const value_sid = binding.symbol.semanticIndex() orelse return null;
        if (value_sid >= value_semantic.symbols.items.len or value_semantic.symbols.items[value_sid].synthetic_kind != null) return null;
        // Exporting a namespace binding has eager initialization semantics.
        for (value.import_bindings) |other| {
            if (other.kind != .namespace) continue;
            const identity = value.checkedImportBindingIdentity(other) catch return error.InvalidGuardedImportBinding;
            if (identity.symbol.semanticIndex() == value_sid) return null;
        }
    }
    // A live source export must initialize eagerly. Its identifier-only
    // specifier is never a lazy-read rewrite target.
    if (!allow_eager_export and hasLiveLocalExport(module, sid)) return null;
    return .{ .direct = try direct.esmInitSymbol(), .value = try value.esmInitSymbol() };
}

fn preservedEagerTarget(graph: anytype, linker: anytype, module: *const Module, target: *const Module) bool {
    return graph.preserve_modules and (linker.format == .esm or linker.format == .cjs) and module.wrap_kind == .esm and
        target.wrap_kind == .esm and target.shouldGuard(true) and !target.in_async_cone;
}

fn preservedEagerBindingTargets(graph: anytype, linker: anytype, module: *const Module, binding: Binding, sid: u32) !?Initializers {
    if (binding.is_helper or binding.callsite_target != null or binding.source_type_only == true or binding.guarded_eager_init_lowered) return null;
    const record = module.import_records[binding.import_record_index];
    const direct = graph.getModule(record.resolved) orelse return error.InvalidGuardedImportBinding;
    // An explicit sideEffects contract vetoes lazy named reads. Its original
    // import still owns eager initialization, with the same typed guard and
    // initializer identities as default/namespace imports.
    if (!binding.importsDefault() and binding.kind != .namespace and !hasLiveLocalExport(module, sid) and !direct.isUserDeclaredSideEffectful()) return null;
    if (binding.kind == .namespace) {
        if (!preservedEagerTarget(graph, linker, module, direct)) return null;
        _ = try direct.esmNamespaceSymbol();
        const initializer = try direct.esmInitSymbol();
        return .{ .direct = initializer, .value = initializer };
    }
    const resolved = linker.getResolvedBinding(module.index.toU32(), binding.local_span) orelse return null;
    if (resolved.canonical.synthetic_member != null) return null;
    // Evaluation uses the linker's already-resolved module edge, including
    // an unwrapped barrel. No value SID is rediscovered from an export name.
    const value = graph.getModule(resolved.canonical.module_index) orelse return error.InvalidGuardedImportBinding;
    const direct_init: ?SymbolID = if (direct.wrap_kind == .none) null else if (preservedEagerTarget(graph, linker, module, direct)) try direct.esmInitSymbol() else return null;
    const value_init: ?SymbolID = if (value.wrap_kind == .none) null else if (preservedEagerTarget(graph, linker, module, value)) try value.esmInitSymbol() else return null;
    const first = direct_init orelse value_init orelse return null;
    return .{ .direct = first, .value = value_init orelse first };
}

/// A forwarding alias is a different identity space from semantic symbols.
/// Validate its existing row, then select only known module initializer handles.
/// The original local value SID and the linker's value writer stay unchanged.
fn validForwardingAlias(graph: anytype, linker: anytype, module: *const Module, binding: Binding, direct: *const Module) !bool {
    if (graph.dev_mode or !preservedEagerTarget(graph, linker, module, direct)) return false;
    const alias = binding.symbol.alias;
    const table = direct.alias_table orelse return error.InvalidGuardedImportBinding;
    if (alias.module != direct.index or alias.symbol.isNone() or @backingInt(alias.symbol) >= table.count()) return error.InvalidGuardedImportBinding;
    // The row is already selected by its AliasId. Public-key equality only
    // validates that row; it never discovers or converts a semantic SID.
    if (!std.mem.eql(u8, table.getName(alias.symbol), binding.imported_name)) return error.InvalidGuardedImportBinding;
    return true;
}

fn importSourceOwner(ast: *const ast_mod.Ast, root: NodeIndex, source: NodeIndex, bare: bool) !NodeIndex {
    if (source.isNone() or @backingInt(source) >= ast.nodes.items.len or ast.getNode(source).tag != .string_literal) return error.InvalidGuardedImportSource;
    var owner: ?NodeIndex = null;
    var statements = ast.iterateExtraList(ast.getNode(root).data.list);
    while (statements.next()) |statement| {
        const node = ast.getNode(statement);
        if (node.tag != .import_declaration) continue;
        const declaration = @import("../../../../parser/module.zig").readImportDeclExtras(ast, node.data.extra);
        if (declaration.source != source) continue;
        if (owner != null or declaration.is_type_only or (declaration.specs_len == 0) != bare) return error.InvalidGuardedImportSource;
        owner = statement;
    }
    return owner orelse error.InvalidGuardedImportSource;
}

fn validateBindingSource(ast: *const ast_mod.Ast, owner: NodeIndex, binding: Binding) !void {
    if (binding.local_declaration_node != @as(?NodeIndex, owner)) return error.InvalidGuardedImportSource;
    const anchor = binding.local_symbol_node orelse return error.InvalidGuardedImportSource;
    const declaration = @import("../../../../parser/module.zig").readImportDeclExtras(ast, ast.getNode(owner).data.extra);
    var count: usize = 0;
    for (ast.extra_data.items[declaration.specs_start .. declaration.specs_start + declaration.specs_len]) |raw| {
        const specifier: NodeIndex = @fromBackingInt(raw);
        const node = ast.getNode(specifier);
        const local = switch (node.tag) {
            .import_default_specifier => if (binding.kind == .default) specifier else continue,
            .import_namespace_specifier => if (binding.kind == .namespace) specifier else continue,
            .import_specifier => if (binding.kind == .named and node.data.binary.flags & @import("../../../../parser/module.zig").SPEC_FLAG_TYPE_ONLY == 0)
                if (!node.data.binary.right.isNone()) node.data.binary.right else node.data.binary.left
            else
                continue,
            else => continue,
        };
        if (local == anchor) count += 1;
    }
    if (count != 1) return error.InvalidGuardedImportSource;
}

const EagerHelper = struct { record: usize, target: SymbolID, bindings: []const usize, owns_record: bool = false };

/// Validate the scanner's exact source anchor against its live export syntax.
/// A different literal (even with the same spelling) cannot own this record.
fn validateReExportSource(ast: *const ast_mod.Ast, root: NodeIndex, source: NodeIndex) !void {
    if (source.isNone() or @backingInt(source) >= ast.nodes.items.len or ast.getNode(source).tag != .string_literal) return error.InvalidGuardedReExport;
    const parser = @import("../../../../parser/module.zig");
    var owners: usize = 0;
    var statements = ast.iterateExtraList(ast.getNode(root).data.list);
    while (statements.next()) |statement| {
        const node = ast.getNode(statement);
        const current = switch (node.tag) {
            .export_named_declaration => parser.readExportNamedExtras(ast, node.data.extra).source,
            .export_all_declaration => parser.readExportAllExtras(ast, node.data.extra).source,
            else => continue,
        };
        if (current == source) owners += 1;
    }
    if (owners != 1) return error.InvalidGuardedReExport;
}

/// Own supported eager work in original record order. A mixed record keeps
/// original value bindings alive: evaluation and lazy reads have separate
/// per-binding ownership, while bare/re-export records have no local values.
/// This exact constructor already executes synchronously. It has no wrapped
/// initializer to schedule and must not veto another record's owned work.
fn synchronousTdzHelperRecord(graph: anytype, module: *const Module, target: *const Module, record_index: usize) !bool {
    const known = graph.lexical_tdz_builtin orelse return false;
    if (target.index != known.module_index or target.wrap_kind != .none) return false;
    const actual = try @import("../../linking/lexical_initialization_builtin.zig").exact(graph);
    if (graph.getModule(known.module_index) != target or actual.module != known.module_index or actual.inner != known.symbol_id)
        return error.InvalidGuardedImportBinding;
    if (record_index >= module.import_records.len or module.import_records[record_index].kind != .static_import)
        return false;
    const exported = target.export_bindings[known.export_index];
    var count: usize = 0;
    for (module.import_bindings) |binding| {
        if (binding.import_record_index != record_index) continue;
        if (!binding.is_helper or binding.callsite_target != null or binding.kind != .named or
            binding.importsDefault() or binding.source_type_only == true) return false;
        const local = module.checkedImportBindingIdentity(binding) catch return error.InvalidGuardedImportBinding;
        if (local.symbol.moduleIndex() != module.index or local.symbol.semanticIndex() == null or
            !binding.symbol.eql(actual.toRef()) or !std.mem.eql(u8, binding.imported_name, exported.exported_name))
            return error.InvalidGuardedImportBinding;
        count += 1;
    }
    return count != 0;
}

fn eagerHelpers(graph: anytype, linker: anytype, module: *const Module, root: NodeIndex, a: std.mem.Allocator) ![]const EagerHelper {
    var result: std.ArrayList(EagerHelper) = .empty;
    for (module.import_records, 0..) |record, record_index| {
        if (!record.kind.isEagerEvalDependency() or record.callsite_lowered) continue;
        if (record.resolved.isNone()) return &.{};
        const target = graph.getModule(record.resolved) orelse return error.InvalidGuardedImportBinding;
        if (linker.tree_shaker_active and !target.is_included) continue;
        if (try synchronousTdzHelperRecord(graph, module, target, record_index)) continue;
        // A runtime helper without a wrapper has nothing to start.
        if (target.wrap_kind == .none and @import("../../../../runtime_helper_modules.zig").isVirtualId(target.path)) continue;
        if (target.wrap_kind == .none and !(graph.preserve_modules and (linker.format == .esm or linker.format == .cjs) and module.wrap_kind == .esm and record.kind == .static_import)) continue;
        if (record.kind == .re_export) {
            if (module.wrap_kind != .esm or target.wrap_kind != .esm or !target.shouldGuard(true) or target.in_async_cone) return &.{};
            try validateReExportSource(&module.ast.?, root, record.source_node);
            var bound = false;
            for (module.export_bindings) |exported| {
                if (exported.kind.isAnyReExport() and exported.import_record_index != null and exported.import_record_index.? == record_index) bound = true;
            }
            if (!bound) return error.InvalidGuardedReExport;
            try result.append(a, .{ .record = record_index, .target = try target.esmInitSymbol(), .bindings = &.{}, .owns_record = true });
            continue;
        }
        if (record.kind == .side_effect) {
            if (!preservedEagerTarget(graph, linker, module, target)) return &.{};
            _ = try importSourceOwner(&module.ast.?, root, record.source_node, true);
            try result.append(a, .{ .record = record_index, .target = try target.esmInitSymbol(), .bindings = &.{}, .owns_record = true });
            continue;
        }
        if (record.kind != .static_import) return &.{};
        var helpers: std.ArrayList(usize) = .empty;
        // A rebuild keeps the calls that an earlier build wrote into an unchanged module.
        var written_earlier = false;
        var ordinary: usize = 0;
        var eager_bindings: std.ArrayList(usize) = .empty;
        var eager_targets: std.ArrayList(SymbolID) = .empty;
        var source_owner: ?NodeIndex = null;
        for (module.import_bindings, 0..) |binding, index| {
            if (binding.import_record_index != record_index) continue;
            if (binding.is_helper) {
                if (binding.guarded_eager_init_lowered) {
                    written_earlier = true;
                    continue;
                }
                if (binding.kind != .named or binding.importsDefault() or target.wrap_kind != .esm or !target.shouldGuard(true) or
                    !binding.symbol.isValid() or binding.symbol.semanticIndex() == null or binding.symbol.moduleIndex() != target.index) return &.{};
                try helpers.append(a, index);
            } else {
                if (module.wrap_kind != .esm) return &.{};
                if (graph.preserve_modules and (linker.format == .esm or linker.format == .cjs)) {
                    if (source_owner == null) source_owner = try importSourceOwner(&module.ast.?, root, record.source_node, false);
                    try validateBindingSource(&module.ast.?, source_owner.?, binding);
                }
                const local = @import("../../symbol/binding_scanner.zig").resolveImportLocalSymbol(binding, .{ .module_index = module.index, .ast = &module.ast.?, .symbol_ids = module.semantic.?.symbol_ids, .symbols = module.semantic.?.symbols.items });
                const sid = local.semanticIndex() orelse return &.{};
                if (try targetsFor(graph, linker, module, binding, sid, testsFlag(module, sid)) == null) {
                    const targets = try preservedEagerBindingTargets(graph, linker, module, binding, sid) orelse return &.{};
                    try eager_bindings.append(a, index);
                    try eager_targets.append(a, targets.direct);
                    if (!targets.value.eql(targets.direct)) try eager_targets.append(a, targets.value);
                } else ordinary += 1;
            }
        }
        if (eager_bindings.items.len != 0) {
            for (eager_targets.items) |initializer| try result.append(a, .{ .record = record_index, .target = initializer, .bindings = eager_bindings.items });
        }
        if (helpers.items.len == 0 and ordinary == 0 and eager_bindings.items.len == 0 and !written_earlier) return &.{};
        if (helpers.items.len != 0) {
            try result.append(a, .{ .record = record_index, .target = try target.esmInitSymbol(), .bindings = helpers.items });
        }
    }
    return result.items;
}

fn projectStatementOwners(editor: anytype, root: NodeIndex, class_self_symbols: anytype, a: std.mem.Allocator) !void {
    const statement_contexts = try @import("../../linking/statement_owner_projection.zig").collect(a, editor.ast, root);
    var entry_contexts = (try @import("../../linking/implicit_arguments_statement_owner.zig").collect(
        a,
        editor.ast,
        statement_contexts,
        editor.symbols.items,
        editor.scopes.items,
        &editor.scope_owner_map,
        editor.references.items,
    )) orelse return error.InvalidGuardedImplicitArguments;
    defer entry_contexts.deinit(a);
    var wanted: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty;
    for (editor.references.items) |reference| {
        const anchor = if (!reference.node_index.isNone()) reference.node_index else reference.declaration_node_index;
        if (!anchor.isNone()) try wanted.put(a, anchor, {});
    }
    // Native class-self declarations have no leaf anchor. The initial typed
    // role selects the SID; its existing ScopeId selects the current class owner.
    var class_self_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var self_symbols = class_self_symbols.valueIterator();
    while (self_symbols.next()) |sid| try class_self_ids.put(a, sid.*, {});
    var scope_owners = editor.scope_owner_map.iterator();
    while (scope_owners.next()) |entry| {
        const node: NodeIndex = @fromBackingInt(entry.key_ptr.*);
        if (entry.key_ptr.* >= editor.ast.nodes.items.len) continue;
        const tag = editor.ast.getNode(node).tag;
        if (tag == .class_declaration or tag == .class_expression) try wanted.put(a, node, {});
    }
    // Anonymous default exports already carry their facade SID on the export
    // declaration itself, although their declaration Reference has no leaf.
    for (editor.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .export_default_declaration) try wanted.put(a, @fromBackingInt(@as(u32, @intCast(raw))), {});
    }
    // Collecting the coordinates already rejected a node that two statements share.
    var owners: std.AutoHashMapUnmanaged(NodeIndex, u32) = .empty;
    var anchors = wanted.keyIterator();
    while (anchors.next()) |node| {
        if (@backingInt(node.*) >= statement_contexts.len) continue;
        const context = statement_contexts[@backingInt(node.*)] orelse continue;
        if (context.stmt_idx != Reference.NO_STMT) try owners.put(a, node.*, context.stmt_idx);
    }
    const OwnerContext = struct { node: NodeIndex, statement: u32 };
    var class_contexts: std.AutoHashMapUnmanaged(u32, OwnerContext) = .empty;
    scope_owners = editor.scope_owner_map.iterator();
    while (scope_owners.next()) |entry| {
        const node: NodeIndex = @fromBackingInt(entry.key_ptr.*);
        const statement = owners.get(node) orelse continue;
        const tag = editor.ast.getNode(node).tag;
        if (tag != .class_declaration and tag != .class_expression) continue;
        const slot = try class_contexts.getOrPut(a, entry.value_ptr.*);
        if (slot.found_existing and slot.value_ptr.node != node) return error.AmbiguousGuardedClassOwner;
        slot.value_ptr.* = .{ .node = node, .statement = statement };
    }
    var default_contexts: std.AutoHashMapUnmanaged(u32, OwnerContext) = .empty;
    var live_anchors = owners.iterator();
    while (live_anchors.next()) |entry| {
        const node = entry.key_ptr.*;
        const sid = (@import("../../symbol/default_facade_identity.zig").symbolAt(editor.ast, node, editor.symbol_ids.items, editor.symbols.items) catch
            return error.InvalidGuardedDefaultFacade) orelse continue;
        const slot = try default_contexts.getOrPut(a, sid);
        if (slot.found_existing and slot.value_ptr.node != node) return error.AmbiguousGuardedDefaultFacade;
        slot.value_ptr.* = .{ .node = node, .statement = entry.value_ptr.* };
    }
    for (editor.references.items) |*reference| {
        const anchor = if (!reference.node_index.isNone()) reference.node_index else reference.declaration_node_index;
        if (anchor.isNone() and reference.flags.declare) {
            if (entry_contexts.get(@backingInt(reference.symbol_id))) |context| {
                reference.stmt_idx = context.stmt_idx;
                reference.scope_stmt_idx = context.scope_stmt_idx;
                continue;
            }
        }
        reference.stmt_idx = owners.get(anchor) orelse Reference.NO_STMT;
        if (anchor.isNone() and reference.flags.declare) {
            if (default_contexts.get(@backingInt(reference.symbol_id))) |context| {
                if (reference.scope_id.toIndex() != 0) return error.InvalidGuardedDefaultFacade;
                reference.stmt_idx = context.statement;
            }
        }
        if (anchor.isNone() and reference.flags.declare and class_self_ids.contains(@backingInt(reference.symbol_id))) {
            const symbol = editor.symbols.items[@backingInt(reference.symbol_id)];
            const scope = symbol.scope_id;
            if (symbol.kind != .class_decl or scope.isNone() or scope.toIndex() >= editor.scopes.items.len or
                scope != reference.scope_id or editor.scopes.items[scope.toIndex()].kind != .class_body) return error.InvalidGuardedClassSelf;
            if (class_contexts.get(@backingInt(scope))) |context| {
                reference.stmt_idx = context.statement;
                // Only the program statement list changes. Existing nested
                // statement lists retain their original per-scope coordinates.
                if (editor.scopes.items[scope.toIndex()].parent.toIndex() == 0) reference.scope_stmt_idx = context.statement;
            }
        }
        if (reference.scope_id.toIndex() == 0) reference.scope_stmt_idx = reference.stmt_idx;
    }
}

const refreshStatementInfo = @import("../../linking/statement_owner_projection.zig").refresh;

/// Both policies create their real callee at the source read's exact ScopeId.
/// Plain initialization has no guard binding, provider or synthetic argument.
fn initializationCall(builder: *Builder, guard: ?SymbolId, target: SymbolId, scope: ScopeId, source: ?Reference) !NodeIndex {
    const callee = try builder.reference(guard orelse target, scope);
    if (source) |reference| try builder.editor.moveReference(callee, scope, reference.stmt_idx, reference.scope_stmt_idx);
    const call = if (guard != null) blk: {
        const argument = try builder.reference(target, scope);
        if (source) |reference| try builder.editor.moveReference(argument, scope, reference.stmt_idx, reference.scope_stmt_idx);
        break :blk try builder.call(callee, &.{argument});
    } else try builder.call(callee, &.{});
    try builder.editor.recordNodeScopeProvenance(call, scope);
    return call;
}

/// Prepare the existing typed guard only for a checked classic Source read.
pub fn prepareClassicProvider(graph: anytype, linker: anytype, io: std.Io) !void {
    if (!linker.inline_requires or !linker.entry_error_guard or graph.entry_guard_ast_provider != null) return;
    if (graph.preserve_modules and !graph.dev_mode and (linker.format == .esm or linker.format == .cjs)) return;
    for (0..graph.moduleCount()) |raw| {
        const module = graph.getModule(ModuleIndex.fromUsize(raw)) orelse continue;
        if (module.wrap_kind != .esm) continue;
        for (module.legacy_lexical_reads) |receipt| {
            if (receipt.guarded_projection != null) continue;
            for (module.import_bindings, 0..) |binding, index| {
                const identity = module.checkedImportBindingIdentity(binding) catch continue;
                const sid = identity.symbol.semanticIndex() orelse continue;
                if (sid != @backingInt(receipt.source_local)) continue;
                if (try @import("../../linking/metadata.zig").checkedClassicLazyTargets(linker, module, index, sid, exportsOwnLocal(module, sid)) == null) continue;
                try @import("runtime_entry_guard_calls.zig").prepareProvider(graph, io);
                if (graph.entry_guard_ast_provider == null) return error.InvalidGuardedImportBinding;
                return;
            }
        }
    }
}

/// What lowering decides about one module. The decision reads the providers of the module, so
/// all modules are decided on before the first one changes.
const ModulePlan = struct {
    module: *Module,
    reads: []const PlannedRead,
    eager: []const EagerHelper,
};
const PlannedRead = struct { binding: usize, symbol: u32, targets: Initializers, classic: bool };

/// The edit of one module, made next to those of other modules and published after all of them.
const Edited = struct {
    semantic: SemanticEditor.Result,
    receipts: []Receipt,
    added: []const NodeIndex,
    edges: []const ModuleIndex,
};

const no_plan = std.math.maxInt(u32);

/// The nodes of a program, and the parents of the planned reads in it.
const LiveReads = struct {
    nodes: std.DynamicBitSetUnmanaged,
    call_by_callee: std.AutoHashMapUnmanaged(NodeIndex, NodeIndex) = .empty,
    shorthand_by_value: std.AutoHashMapUnmanaged(NodeIndex, NodeIndex) = .empty,

    fn collect(a: std.mem.Allocator, ast: *const ast_mod.Ast, root: NodeIndex, planned: *const std.DynamicBitSetUnmanaged) !LiveReads {
        const nodes = ast.nodes.items;
        var self: LiveReads = .{ .nodes = try .initEmpty(a, nodes.len) };
        var pending: std.ArrayList(NodeIndex) = .empty;
        try pending.append(a, root);
        while (pending.pop()) |index| {
            if (index.isNone() or @backingInt(index) >= nodes.len or self.nodes.isSet(@backingInt(index))) continue;
            self.nodes.set(@backingInt(index));
            const node = nodes[@backingInt(index)];
            switch (node.tag) {
                .object_property => if (node.data.binary.right.isNone()) {
                    const value = node.data.binary.left;
                    if (!value.isNone() and planned.isSet(@backingInt(value))) try self.shorthand_by_value.put(a, value, index);
                },
                .call_expression => {
                    const callee = ast.readExtraNode(node.data.extra, 0);
                    if (!callee.isNone() and planned.isSet(@backingInt(callee))) try self.call_by_callee.put(a, callee, index);
                },
                else => {},
            }
            var children = walk.children(ast, node);
            while (children.next()) |child| try pending.append(a, child);
        }
        return self;
    }
};

/// The reads of the planned bindings that the program still contains, one plan per binding.
fn planCalls(a: std.mem.Allocator, module: *const Module, root: NodeIndex, reads: []const PlannedRead) ![]const Plan {
    if (reads.len == 0) return &.{};
    const ast = &module.ast.?;
    const sem = &module.semantic.?;
    const plan_of_symbol = try a.alloc(u32, sem.symbols.items.len);
    @memset(plan_of_symbol, no_plan);
    const Collected = struct { calls: std.ArrayList(Call) = .empty, supported: bool = true };
    const collected = try a.alloc(Collected, reads.len);
    var exact_reads: std.AutoHashMapUnmanaged(NodeIndex, SymbolId) = .empty;
    for (reads, collected, 0..) |read, *slot, index| {
        slot.* = .{};
        plan_of_symbol[read.symbol] = @intCast(index);
    }
    for (module.legacy_lexical_reads) |receipt| {
        if (receipt.guarded_projection == null) try exact_reads.put(a, receipt.value, receipt.source_local);
    }
    var planned = try std.DynamicBitSetUnmanaged.initEmpty(a, ast.nodes.items.len);
    for (sem.references) |reference| {
        if (plannedRead(plan_of_symbol, reference) == null) continue;
        if (@backingInt(reference.node_index) < planned.bit_length) planned.set(@backingInt(reference.node_index));
    }
    var live = try LiveReads.collect(a, ast, root, &planned);
    for (sem.references) |reference| {
        const index = plannedRead(plan_of_symbol, reference) orelse continue;
        const slot = &collected[index];
        const node = reference.node_index;
        if (!slot.supported or @backingInt(node) >= live.nodes.bit_length or !live.nodes.isSet(@backingInt(node))) continue;
        if (reads[index].classic and exact_reads.get(node) != reference.symbol_id) continue;
        if (ast.getNode(node).tag != .identifier_reference or !reference.flags.read or reference.flags.write) {
            slot.supported = false;
            continue;
        }
        const call = live.call_by_callee.get(node);
        try slot.calls.append(a, .{ .node = call orelse node, .callee = node, .symbol = reference.symbol_id, .scope = reference.scope_id, .direct_call = call != null, .shorthand_property = live.shorthand_by_value.get(node) });
    }
    var plans: std.ArrayList(Plan) = .empty;
    for (reads, collected) |read, slot| {
        if (slot.supported and slot.calls.items.len != 0)
            try plans.append(a, .{ .binding = read.binding, .calls = slot.calls.items, .targets = read.targets, .classic = read.classic });
    }
    return plans.items;
}

fn plannedRead(plan_of_symbol: []const u32, reference: Reference) ?u32 {
    if (reference.symbol_id.isNone() or @backingInt(reference.symbol_id) >= plan_of_symbol.len) return null;
    const index = plan_of_symbol[@backingInt(reference.symbol_id)];
    return if (index == no_plan or reference.node_index.isNone() or !reference.isValueUse()) null else index;
}

pub fn lower(graph: *ModuleGraph, linker: *Linker, shaker: ?Updates) !void {
    return lowerBeforeStrict(null, graph, linker, shaker, null);
}

/// `later`: the strict functions are lowered next. That pass computes the statements of the
/// modules it changes itself, so this one only notes there what it added.
pub fn lowerBeforeStrict(io: ?std.Io, graph: *ModuleGraph, linker: *Linker, shaker: ?Updates, later: ?*strict_functions.AddedStatements) !void {
    if (!linker.inline_requires) return;
    const guarded = linker.entry_error_guard;
    if (guarded and graph.entry_guard_ast_provider == null) return;
    const guard: ?SymbolID = if (guarded) try @import("runtime_entry_guard_ast.zig").exactBinding(graph) else null;
    var arena = std.heap.ArenaAllocator.init(graph.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var plans: std.ArrayList(ModulePlan) = .empty;
    for (0..graph.moduleCount()) |raw| {
        const module = graph.moduleAtMut(ModuleIndex.fromUsize(raw)) orelse continue;
        if (shaker) |s| if (!s.view.isIncluded(@intCast(raw))) continue;
        if (try planModule(graph, linker, module, a)) |plan| try plans.append(a, plan);
    }
    // An edit names its targets by the owner of their symbols. Give every target its owner now,
    // so that the threads only read other modules.
    if (guard) |target| try captureOwner(graph, target);
    for (plans.items) |plan| {
        for (plan.reads) |read| for ([_]SymbolID{ read.targets.direct, read.targets.value }) |target| try captureOwner(graph, target);
        for (plan.eager) |owned| try captureOwner(graph, owned.target);
    }
    const edits = try a.alloc(anyerror!?Edited, plans.items.len);
    const work: Work = .{ .graph = graph, .guard = guard, .plans = plans.items, .edits = edits, .later = later != null };
    module_workers.forEach(io, graph.runtime.parallelism(graph.max_threads), plans.items.len, &work, Work.step);
    var activated = false;
    var failure: ?anyerror = null;
    for (plans.items, edits) |plan, edit| {
        const edited = (edit catch |err| {
            if (failure == null) failure = err;
            continue;
        }) orelse continue;
        const module = plan.module;
        const sem = &module.semantic.?;
        for (edited.edges) |target| try Builder.linkOnce(graph, module, target);
        sem.applyEdit(edited.semantic);
        module.legacy_lexical_reads = edited.receipts;
        if (later != null and strict_functions.changes(module)) {
            later.?.by_module[module.index.toU32()] = edited.added;
        } else try refreshStatementInfo(module, shaker, edited.added);
        if (module.transform_cache) |*cache| cache.symbol_ids = sem.symbol_ids;
        // Publish record ownership only after its real AST calls, semantic
        // rows and statement metadata have all been validated and committed.
        for (plan.eager) |owned| if (owned.owns_record) {
            module.import_records[owned.record].callsite_lowered = true;
        };
        activated = true;
    }
    if (failure) |err| return err;
    if (activated and guarded) try @import("runtime_entry_guard_ast.zig").activate(graph, shaker);
}

fn captureOwner(graph: *ModuleGraph, target: SymbolID) !void {
    const module = graph.moduleAtMut(target.module) orelse return error.InvalidCallsiteTarget;
    const semantic = if (module.semantic) |*value| value else return error.InvalidCallsiteTarget;
    _ = semantic.captureOwnerToken();
}

fn classicOutput(graph: *const ModuleGraph, linker: *const Linker) bool {
    return !graph.preserve_modules or graph.dev_mode or (linker.format != .esm and linker.format != .cjs);
}

/// Lowering is recorded on the module, so after the first build almost none has
/// anything left to lower. This decides it without reading the syntax tree.
fn planModule(graph: *ModuleGraph, linker: *Linker, module: *Module, a: std.mem.Allocator) !?ModulePlan {
    const guarded = linker.entry_error_guard;
    const classic_output = classicOutput(graph, linker);
    const classic = !guarded and classic_output;
    if (module.wrap_kind != .esm and module.wrap_kind != .none) return null;
    if (!guarded and !classic and module.in_async_cone) return null;
    if (classic and (module.wrap_kind != .esm or module.legacy_lexical_reads.len == 0)) return null;
    const ast = if (module.ast) |*value| value else return null;
    const sem = if (module.semantic) |*value| value else return null;
    var reads: std.ArrayList(PlannedRead) = .empty;
    if (module.wrap_kind == .esm) {
        for (module.import_bindings, 0..) |binding, index| {
            const local = @import("../../symbol/binding_scanner.zig").resolveImportLocalSymbol(binding, .{ .module_index = module.index, .ast = ast, .symbol_ids = sem.symbol_ids, .symbols = sem.symbols.items });
            const sid = local.semanticIndex() orelse continue;
            const checked = testsFlag(module, sid);
            if (classic and !checked) continue;
            const selected_classic = if (classic_output and checked)
                try @import("../../linking/metadata.zig").checkedClassicLazyTargets(linker, module, index, sid, exportsOwnLocal(module, sid))
            else
                null;
            const targets: Initializers = if (selected_classic) |actual|
                .{ .direct = actual.direct, .value = actual.value }
            else if (classic) continue else try targetsFor(graph, linker, module, binding, sid, checked) orelse continue;
            try reads.append(a, .{ .binding = index, .symbol = sid, .targets = targets, .classic = selected_classic != null });
        }
    }
    const eager: []const EagerHelper = if (classic) &.{} else try eagerHelpers(graph, linker, module, programRoot(ast), a);
    if (reads.items.len == 0 and eager.len == 0) return null;
    return .{ .module = module, .reads = reads.items, .eager = eager };
}

fn programRoot(ast: *const ast_mod.Ast) NodeIndex {
    return ast.transformed_root orelse @as(NodeIndex, @fromBackingInt(@as(u32, @intCast(ast.nodes.items.len - 1))));
}

const Work = struct {
    graph: *ModuleGraph,
    guard: ?SymbolID,
    plans: []const ModulePlan,
    edits: []anyerror!?Edited,
    later: bool,

    fn step(self: *const Work, index: usize) void {
        var scratch = std.heap.ArenaAllocator.init(self.graph.allocator);
        defer scratch.deinit();
        self.edits[index] = self.editModule(self.plans[index], scratch.allocator());
    }

    fn editModule(self: *const Work, planned: ModulePlan, scratch: std.mem.Allocator) !?Edited {
        const module = planned.module;
        const eager = planned.eager;
        const ast = &module.ast.?;
        const sem = &module.semantic.?;
        const a = module.parse_arena.?.allocator();
        const root = programRoot(ast);
        // An alias read is admitted only if the read-only eager planner really
        // owns its provider. Another unsupported record may veto that plan.
        var plans: std.ArrayList(Plan) = .empty;
        for (try planCalls(scratch, module, root, planned.reads)) |plan| {
            if (!plan.classic and module.import_bindings[plan.binding].symbol == .alias and !testsFlag(module, @backingInt(plan.calls[0].symbol))) {
                const provider_owned = for (eager) |owned| {
                    if (owned.target.eql(plan.targets.direct)) break true;
                } else false;
                if (!provider_owned) continue;
            }
            try plans.append(scratch, plan);
        }
        if (plans.items.len == 0 and eager.len == 0) return null;
        const lexical_receipts = try a.dupe(Receipt, module.legacy_lexical_reads);
        var edges: std.ArrayList(ModuleIndex) = .empty;
        var editor = try sem.beginEdit(a, ast);
        defer editor.deinit();
        var builder: Builder = .{ .allocator = a, .module = module, .graph = self.graph, .ast = ast, .editor = &editor, .edges = &edges };
        const guard_local: ?SymbolId = if (self.guard) |target| try builder.imported(target, .entry_guard) else null;
        var initializer_locals: std.AutoHashMapUnmanaged(SymbolID, SymbolId) = .empty;
        var prologue: std.ArrayList(NodeIndex) = .empty;
        var initialized: std.AutoHashMapUnmanaged(SymbolID, void) = .empty;
        for (eager) |owned| {
            for (owned.bindings) |binding_index| module.import_bindings[binding_index].guarded_eager_init_lowered = true;
            if (initialized.contains(owned.target)) continue;
            try initialized.put(a, owned.target, {});
            const local = try builder.imported(owned.target, .esm_init);
            try initializer_locals.put(a, owned.target, local);
            const scope: ScopeId = @fromBackingInt(@as(u32, 0));
            const call = try initializationCall(&builder, guard_local, local, scope, null);
            const statement = try ast.addNode(.{ .tag = .expression_statement, .span = .EMPTY, .data = .{ .unary = .{ .operand = call, .flags = 0 } } });
            try prologue.append(a, statement);
        }
        for (plans.items) |plan| {
            for (plan.calls) |call| {
                const reference = try editor.referenceForNode(call.callee) orelse return error.InvalidGuardedImportReference;
                if (reference.scope_id != call.scope or reference.symbol_id != call.symbol) return error.InvalidGuardedImportReference;
                const original = ast.getNode(call.node);
                const clone = try ast.addNode(original);
                if (!call.direct_call) {
                    // The expression replaces this leaf, so explicitly move its
                    // original semantic read to the copied identifier first.
                    try editor.cloneReferenceAtSameLocation(call.callee, clone);
                    try editor.removeReference(call.callee);
                    if (call.shorthand_property) |property_node| {
                        const key = try ast.addNode(original);
                        var property = ast.getNode(property_node);
                        property.data.binary.left = key;
                        property.data.binary.right = call.node;
                        ast.nodes.items[@backingInt(property_node)] = property;
                    }
                }
                // A checked lexical read must initialize before its flag test,
                // not merely inside the successful value arm of that test.
                var lexical_read: ?*Receipt = null;
                if (!call.direct_call) for (lexical_receipts) |*receipt| {
                    if (receipt.value != call.node) continue;
                    if (lexical_read != null or receipt.guarded_projection != null or
                        receipt.source_local != call.symbol or receipt.scope != call.scope)
                        return error.InvalidGuardedImportReference;
                    lexical_read = receipt;
                };
                var sequence: std.ArrayList(NodeIndex) = .empty;
                var initializations: std.ArrayList(@import("../../graph/legacy_lexical_reads.zig").GuardedInitializer) = .empty;
                const targets = [_]SymbolID{ plan.targets.direct, plan.targets.value };
                for (targets, 0..) |target, i| {
                    if (i == 1 and target.eql(targets[0])) continue;
                    const local = if (initializer_locals.get(target)) |existing| existing else blk: {
                        const created = try builder.imported(target, .esm_init);
                        try initializer_locals.put(a, target, created);
                        break :blk created;
                    };
                    const initialization = try initializationCall(&builder, guard_local, local, call.scope, reference);
                    try sequence.append(a, initialization);
                    if (lexical_read != null) try initializations.append(a, .{ .call = initialization, .target = target, .local = local });
                }
                try editor.recordNodeScopeProvenance(clone, call.scope);
                const replacement = if (lexical_read) |receipt| receipt.guard else call.node;
                const last = if (lexical_read) |receipt| checked: {
                    var guard_node = ast.getNode(receipt.guard);
                    if (guard_node.tag != .conditional_expression or guard_node.data.ternary.b != call.node)
                        return error.InvalidGuardedImportReference;
                    guard_node.data.ternary.b = clone;
                    const next_guard = try ast.addNode(guard_node);
                    try editor.recordNodeScopeProvenance(next_guard, call.scope);
                    receipt.guarded_projection = .{ .expression = replacement, .source_value = call.node, .guard_local = guard_local, .initializers = try initializations.toOwnedSlice(a) };
                    receipt.guard = next_guard;
                    receipt.value = clone;
                    break :checked next_guard;
                } else clone;
                try sequence.append(a, last);
                const list = try ast.addNodeList(sequence.items);
                ast.nodes.items[@backingInt(replacement)] = .{ .tag = .sequence_expression, .span = original.span, .data = .{ .list = list } };
                try editor.recordNodeScopeProvenance(replacement, call.scope);
            }
            module.import_bindings[plan.binding].guarded_lazy_calls_lowered = true;
            // Its provider evaluation is separately represented by the actual
            // eager plan, while canonical CJS value proxies refresh at the read.
            if (!plan.classic and module.import_bindings[plan.binding].symbol == .alias)
                module.import_bindings[plan.binding].guarded_eager_init_lowered = true;
        }
        var statements: std.ArrayList(NodeIndex) = .empty;
        var original_statements = ast.iterateExtraList(ast.getNode(root).data.list);
        var prologue_inserted = false;
        while (original_statements.next()) |statement| {
            if (!prologue_inserted and ast.getNode(statement).tag != .directive) {
                try statements.appendSlice(a, prologue.items);
                prologue_inserted = true;
            }
            try statements.append(a, statement);
        }
        if (!prologue_inserted) try statements.appendSlice(a, prologue.items);
        try statements.appendSlice(a, builder.declarations.items);
        const replacement = try ast.addNode(.{ .tag = .program, .span = ast.getNode(root).span, .data = .{ .list = try ast.addNodeList(statements.items) } });
        try editor.remapScopeOwner(root, replacement);
        try @import("../../linking/strict_function_context.zig").remapProgram(&sem.strict_output_context, root, replacement);
        ast.transformed_root = replacement;
        if (!self.later or !strict_functions.changes(module)) try projectStatementOwners(&editor, replacement, &sem.class_self_symbol_map, a);
        try builder.validate();
        var added: std.ArrayList(NodeIndex) = .empty;
        try added.appendSlice(a, prologue.items);
        try added.appendSlice(a, builder.declarations.items);
        return .{ .semantic = try editor.finishTrusted(), .receipts = lexical_receipts, .added = added.items, .edges = edges.items };
    }
};

test "guarded lazy source calls preserve original callee identity and actual nested scope" {
    try expectSourceCallScope(true);
}

test "plain source calls preserve original callee identity and actual nested scope" {
    try expectSourceCallScope(false);
}

fn expectSourceCallScope(guarded: bool) !void {
    const Bundler = @import("../../../composition.zig").Bundler;
    const helpers = @import("../../../tests/test_helpers.zig");
    for ([_][]const u8{
        "function run(__zntc_guarded){const offset=1;return value()+offset-1;}globalThis.actual=run(null);",
        "class Box{run(__zntc_guarded){const offset=1;return value()+offset-1;}}globalThis.actual=new Box().run(null);",
        "function* run(__zntc_guarded){yield value();}globalThis.actual=run(null).next().value;",
        "const Box=class Inner{static self(){return Inner;}run(){return value();}};globalThis.actual=new Box().run();",
        "export default function(){return value();}globalThis.actual=42;",
        "export default (globalThis.load=function(){return value();});globalThis.actual=globalThis.load();",
        "function* source(){yield 0;}export default (globalThis.load=function(){return value()+source().next().value;});globalThis.actual=globalThis.load();",
        "class Box{static self(){return Box;}run(){return value();}}globalThis.actual=new Box().run();",
        "function* source(){yield 0;}class Box{static self(){return Box;}run(){return value()+source().next().value;}}globalThis.actual=new Box().run();",
        "function* source(){yield 0;}function run(){const Box=class Inner{static self(){return Inner;}run(){return value()+source().next().value;}};return new Box().run();}globalThis.actual=run();",
        "function run(__zntc_guarded){for(let n=0;n<1;n++){const call=()=>{let offset=1;return value()+offset-1;};return call();}}globalThis.actual=run(null);",
    }) |body| for ([_]bool{ true, false }) |tree_shaking| for ([_]bool{ false, true }) |native_classes| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const source = try std.fmt.allocPrint(std.testing.allocator, "import {{value}} from './dep.mjs';{s}", .{body});
        defer std.testing.allocator.free(source);
        try helpers.writeFile(tmp.dir, "entry.mjs", source);
        try helpers.writeFile(tmp.dir, "second.mjs", "import {value} from './dep.mjs';globalThis.second=value;");
        try helpers.writeFile(tmp.dir, "dep.mjs", "export function value(){return 42;}");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const second = try helpers.absPath(&tmp, "second.mjs");
        defer std.testing.allocator.free(second);
        const options: @import("../../../composition.zig").BundleOptions = .{ .entry_points = &.{ entry, second }, .platform = .react_native, .rn_version_matrix = if (native_classes) .{ .generator = true } else null, .code_splitting = true, .entry_error_guard = guarded, .preserve_modules = !guarded, .strict_execution_order = true, .tree_shaking = tree_shaking, .minify_whitespace = true };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = @import("../../graph/graph.zig").ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        if (!guarded) try std.testing.expect(graph.entry_guard_ast_provider == null);
        const module = graph.getModule(graph.path_to_module.get(entry).?).?;
        const sem = module.semantic.?;
        const ast = &module.ast.?;
        var original: ?Binding = null;
        for (module.import_bindings) |binding| {
            if (binding.callsite_target != null or binding.is_helper) continue;
            try std.testing.expect(original == null);
            original = binding;
        }
        const original_binding = original orelse return error.MissingOriginalImport;
        try std.testing.expect(original_binding.guarded_lazy_calls_lowered);
        const original_sid = original_binding.local_symbol.semanticIndex().?;
        var use_scope: ScopeId = .none;
        var value_node: NodeIndex = .none;
        var original_scope_stmt = Reference.NO_STMT;
        for (sem.references) |reference| {
            if (@backingInt(reference.symbol_id) == original_sid and reference.isValueUse()) {
                try std.testing.expect(use_scope.isNone());
                use_scope = reference.scope_id;
                original_scope_stmt = reference.scope_stmt_idx;
                value_node = reference.node_index;
            }
        }
        try std.testing.expect(!use_scope.isNone() and use_scope.toIndex() != 0);
        try std.testing.expect(original_scope_stmt != Reference.NO_STMT);
        try std.testing.expectEqual(@as(?u32, original_sid), sem.symbol_ids[@backingInt(value_node)]);
        var generated_reads: usize = 0;
        for (module.import_bindings) |binding| {
            const target = binding.callsite_target orelse continue;
            try @import("runtime_callsite_targets.zig").validateTargetRole(&graph, target);
            switch (target.role) {
                .esm_init => {},
                .entry_guard => if (!guarded) return error.UnexpectedSourceCallGuard,
                .tdz_helper, .keep_names_helper, .lexical_initialization_flag => continue,
                else => return error.UnexpectedSourceCallRole,
            }
            for (sem.references) |reference| {
                if (!reference.isValueUse() or binding.local_symbol.semanticIndex() != @backingInt(reference.symbol_id)) continue;
                if (reference.scope_id == use_scope) {
                    try std.testing.expectEqual(original_scope_stmt, reference.scope_stmt_idx);
                    generated_reads += 1;
                } else try std.testing.expectEqual(@as(usize, 0), reference.scope_id.toIndex());
            }
        }
        try std.testing.expectEqual(@as(usize, if (guarded) 2 else 1), generated_reads);
        const current_root = ast.transformed_root.?;
        const current_list = ast.getNode(current_root).data.list;
        try std.testing.expectEqual(current_list.len, @as(u32, @intCast(module.prebuilt_stmt_info.?.stmts.len)));
        var top_statements = ast.iterateExtraList(current_list);
        var top_index: u32 = 0;
        while (top_statements.next()) |statement| : (top_index += 1) {
            for (try walk.collectReachableNodeIndicesFrom(module.parse_arena.?.allocator(), ast, statement)) |raw| {
                for (sem.references) |reference| {
                    const anchor = if (!reference.node_index.isNone()) reference.node_index else reference.declaration_node_index;
                    if (!anchor.isNone() and @backingInt(anchor) == raw) try std.testing.expectEqual(top_index, reference.stmt_idx);
                    if (!reference.flags.declare or !anchor.isNone()) continue;
                    const symbol = sem.symbols.items[@backingInt(reference.symbol_id)];
                    if (ast.nodes.items[raw].tag == .export_default_declaration and symbol.decl_flags.is_default_export and sem.symbol_ids[raw] == @as(?u32, @backingInt(reference.symbol_id))) {
                        try std.testing.expectEqual(top_index, reference.stmt_idx);
                        try std.testing.expectEqual(top_index, reference.scope_stmt_idx);
                        continue;
                    }
                    const scope = symbol.scope_id;
                    const owner_scope = sem.scope_owner_map.get(raw) orelse continue;
                    const tag = ast.nodes.items[raw].tag;
                    if (owner_scope != scope.toIndex() or (tag != .class_declaration and tag != .class_expression)) continue;
                    var known_self = false;
                    var self_symbols = sem.class_self_symbol_map.valueIterator();
                    while (self_symbols.next()) |sid| if (sid.* == @backingInt(reference.symbol_id)) {
                        known_self = true;
                    };
                    if (!known_self) continue;
                    try std.testing.expectEqual(top_index, reference.stmt_idx);
                    if (sem.scopes[scope.toIndex()].parent.toIndex() == 0) try std.testing.expectEqual(top_index, reference.scope_stmt_idx);
                }
            }
        }
        var actual_calls: usize = 0;
        for (try walk.collectReachableNodeIndices(module.parse_arena.?.allocator(), ast)) |raw| {
            const node = ast.nodes.items[raw];
            if (node.tag == .call_expression and ast.readExtraNode(node.data.extra, 0) == value_node) actual_calls += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), actual_calls);
        try helpers.writeFile(tmp.dir, "package.json", "{\"type\":\"module\"}");
        for (output.outputs.?) |file| try helpers.writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try helpers.absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const script = try std.fmt.allocPrint(std.testing.allocator, "await import('file://{s}');console.log(globalThis.actual);", .{emitted});
        defer std.testing.allocator.free(script);
        const execution = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", script }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(execution.stdout);
        defer std.testing.allocator.free(execution.stderr);
        try std.testing.expectEqualStrings("42\n", execution.stdout);
    };
}

test "guarded lazy source calls preserve late reporter and argument evaluation order" {
    const Bundler = @import("../../../composition.zig").Bundler;
    const helpers = @import("../../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "package.json", "{\"type\":\"module\"}");
    try helpers.writeFile(tmp.dir, "entry.mjs", "import{value}from'./dep.mjs';globalThis.load=function(){return value((events.push('argument'),1));};");
    try helpers.writeFile(tmp.dir, "second.mjs", "import{value}from'./dep.mjs';globalThis.second=value;");
    try helpers.writeFile(tmp.dir, "dep.mjs", "throw new Error('dependency');export function value(){return 42;}");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    const second = try helpers.absPath(&tmp, "second.mjs");
    defer std.testing.allocator.free(second);
    const options: @import("../../../composition.zig").BundleOptions = .{ .entry_points = &.{ entry, second }, .platform = .react_native, .code_splitting = true, .entry_error_guard = true, .strict_execution_order = true };
    var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
    defer cache.deinit();
    var graph = @import("../../graph/graph.zig").ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
    defer bundler.deinit();
    const output = try bundler.bundle(std.testing.io);
    defer output.deinit(std.testing.allocator);
    try std.testing.expect(!output.hasErrors());
    for (output.outputs.?) |file| try helpers.writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
    const emitted = try helpers.absPath(&tmp, "entry.js");
    defer std.testing.allocator.free(emitted);
    const script = try std.fmt.allocPrint(std.testing.allocator, "globalThis.events=[];globalThis.ErrorUtils={{reportFatalError(e){{events.push(e.message)}}}};await import('file://{s}');events.push(globalThis.load());console.log(JSON.stringify(events));", .{emitted});
    defer std.testing.allocator.free(script);
    const execution = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", script }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
    defer std.testing.allocator.free(execution.stdout);
    defer std.testing.allocator.free(execution.stderr);
    try std.testing.expectEqualStrings("[\"dependency\",\"argument\",42]\n", execution.stdout);
}

test "guarded imported value reads keep exact local identity scope and receivers" {
    const Bundler = @import("../../../composition.zig").Bundler;
    const helpers = @import("../../../tests/test_helpers.zig");
    const Case = struct { body: []const u8, dependency: []const u8 = "export function value(){return 42;}", expected: []const u8 = "42\n", reads: usize = 1, shorthand_key: ?[]const u8 = null };
    for ([_]Case{
        .{ .body = "function run(__zntc_guarded){return value;}globalThis.actual=run(null)();" },
        .{ .body = "function run(__zntc_guarded){return typeof value;}globalThis.actual=run(null);", .expected = "function\n" },
        .{ .body = "function run(__zntc_guarded){return {value};}globalThis.actual=run(null).value();", .dependency = "globalThis.__guardValueReady=true;export function value(){return globalThis.__guardValueReady?42:-1;}", .shorthand_key = "value" },
        .{ .body = "function run(__zntc_guarded){return [value];}globalThis.actual=run(null)[0]();" },
        .{ .body = "function run(__zntc_guarded){return [...value];}globalThis.actual=run(null)[0];", .dependency = "export const value=[42];" },
        .{ .body = "function run(__zntc_guarded){return new value() instanceof value;}globalThis.actual=run(null);", .expected = "true\n", .reads = 2 },
        .{ .body = "function run(__zntc_guarded){return value`text`;}globalThis.actual=run(null);" },
        .{ .body = "function run(__zntc_guarded){return value.call(undefined);}globalThis.actual=run(null);" },
        .{ .body = "function run(__zntc_guarded){return value?.();}globalThis.actual=run(null);" },
        .{ .body = "function run(__zntc_guarded,choose){return choose?value:value;}globalThis.actual=run(null,false).n;", .dependency = "export const value={n:42};", .reads = 2 },
        .{ .body = "function run(__zntc_guarded){return value.run();}globalThis.actual=run(null);", .dependency = "export const value={run(){return this===value;}};", .expected = "true\n" },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const source = try std.fmt.allocPrint(std.testing.allocator, "import{{value}}from'./dep.mjs';{s}", .{case.body});
        defer std.testing.allocator.free(source);
        try helpers.writeFile(tmp.dir, "entry.mjs", source);
        try helpers.writeFile(tmp.dir, "second.mjs", "import{value}from'./dep.mjs';globalThis.second=value;");
        try helpers.writeFile(tmp.dir, "dep.mjs", case.dependency);
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const second = try helpers.absPath(&tmp, "second.mjs");
        defer std.testing.allocator.free(second);
        const options: @import("../../../composition.zig").BundleOptions = .{ .entry_points = &.{ entry, second }, .platform = .react_native, .code_splitting = true, .entry_error_guard = true, .strict_execution_order = true, .minify_whitespace = true };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = @import("../../graph/graph.zig").ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        const module = graph.getModule(graph.path_to_module.get(entry).?).?;
        const sem = &module.semantic.?;
        const ast = &module.ast.?;
        var original: ?Binding = null;
        for (module.import_bindings) |binding| {
            if (binding.callsite_target != null or binding.is_helper) continue;
            try std.testing.expect(original == null);
            original = binding;
        }
        const binding = original orelse return error.MissingOriginalImport;
        try std.testing.expect(binding.guarded_lazy_calls_lowered);
        const local = @import("../../symbol/binding_scanner.zig").resolveImportLocalSymbol(binding, .{ .module_index = module.index, .ast = ast, .symbol_ids = sem.symbol_ids, .symbols = sem.symbols.items });
        const sid = local.semanticIndex().?;
        try std.testing.expectEqual(binding.local_symbol.semanticIndex().?, sid);
        var reads: usize = 0;
        for (sem.references) |reference| {
            if (@backingInt(reference.symbol_id) != sid or !reference.isValueUse()) continue;
            reads += 1;
            try std.testing.expect(reference.flags.read and !reference.flags.write);
            try std.testing.expect(reference.scope_id.toIndex() != 0);
            try std.testing.expectEqual(ast_mod.Node.Tag.identifier_reference, ast.getNode(reference.node_index).tag);
            try std.testing.expectEqual(@as(?u32, sid), sem.symbol_ids[@backingInt(reference.node_index)]);
            try std.testing.expect(reference.stmt_idx != Reference.NO_STMT and reference.scope_stmt_idx != Reference.NO_STMT);
        }
        try std.testing.expectEqual(case.reads, reads);
        if (case.shorthand_key) |expected_key| {
            var keys: usize = 0;
            for (try walk.collectReachableNodeIndices(module.parse_arena.?.allocator(), ast)) |raw| {
                const property = ast.nodes.items[raw];
                if (property.tag != .object_property or property.data.binary.right.isNone()) continue;
                if (ast.getNode(property.data.binary.right).tag != .sequence_expression) continue;
                const key = property.data.binary.left;
                keys += 1;
                try std.testing.expectEqualStrings(expected_key, ast.getText(ast.getNode(key).span));
                try std.testing.expectEqual(@as(?u32, null), sem.symbol_ids[@backingInt(key)]);
                for (sem.references) |reference| try std.testing.expect(reference.node_index != key);
            }
            try std.testing.expectEqual(@as(usize, 1), keys);
        }
        try helpers.writeFile(tmp.dir, "package.json", "{\"type\":\"module\"}");
        for (output.outputs.?) |file| try helpers.writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try helpers.absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const script = try std.fmt.allocPrint(std.testing.allocator, "await import('file://{s}');console.log(globalThis.actual);", .{emitted});
        defer std.testing.allocator.free(script);
        const execution = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", script }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(execution.stdout);
        defer std.testing.allocator.free(execution.stderr);
        try std.testing.expectEqualStrings("", execution.stderr);
        try std.testing.expect(execution.term == .exited and execution.term.exited == 0);
        try std.testing.expectEqualStrings(case.expected, execution.stdout);
    }
}

test "runtime helpers of an unwrapped module need no start" {
    const Bundler = @import("../../../composition.zig").Bundler;
    const helpers = @import("../../../tests/test_helpers.zig");
    for ([_]bool{ false, true }) |minify| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "package.json", "{\"type\":\"module\",\"sideEffects\":false}");
        try helpers.writeFile(tmp.dir, "entry.mjs", "import{value}from'./dep.mjs';class Box{run(){return value();}}events.push('entry',new Box().run());Object.defineProperty(globalThis,'global',{configurable:true,get(){events.push('late-global');return globalThis;}});");
        try helpers.writeFile(tmp.dir, "second.mjs", "import{value}from'./dep.mjs';globalThis.second=value;");
        try helpers.writeFile(tmp.dir, "dep.mjs", "export function value(){return 42;}");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const second = try helpers.absPath(&tmp, "second.mjs");
        defer std.testing.allocator.free(second);
        const options: @import("../../../composition.zig").BundleOptions = .{ .entry_points = &.{ entry, second }, .platform = .react_native, .code_splitting = true, .entry_error_guard = true, .strict_execution_order = true, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = @import("../../graph/graph.zig").ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        const module = graph.getModule(graph.path_to_module.get(entry).?).?;
        try std.testing.expectEqual(@TypeOf(module.wrap_kind).none, module.wrap_kind);
        var helper_imports: usize = 0;
        for (module.import_bindings) |binding| {
            if (!binding.is_helper) continue;
            helper_imports += 1;
            const provider = graph.getModule(module.import_records[binding.import_record_index].resolved).?;
            try std.testing.expectEqual(@TypeOf(provider.wrap_kind).none, provider.wrap_kind);
            try std.testing.expect(!binding.guarded_eager_init_lowered);
        }
        try std.testing.expect(helper_imports != 0);
        try helpers.writeFile(tmp.dir, "package.json", "{\"type\":\"module\"}");
        for (output.outputs.?) |file| try helpers.writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try helpers.absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const script = try std.fmt.allocPrint(std.testing.allocator, "globalThis.events=[];await import('file://{s}');console.log(JSON.stringify(events));", .{emitted});
        defer std.testing.allocator.free(script);
        const execution = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", script }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(execution.stdout);
        defer std.testing.allocator.free(execution.stderr);
        try std.testing.expectEqualStrings("[\"entry\",42]\n", execution.stdout);
    }
}

test "guarded reexport callers retain explicit producer ownership" {
    const Bundler = @import("../../../composition.zig").Bundler;
    const helpers = @import("../../../tests/test_helpers.zig");
    const Case = struct { body: []const u8 = "export {answer as default} from'./other.mjs';", provider: []const u8 };
    for ([_]Case{
        .{ .provider = "export const answer=42;" },
        .{ .provider = "export let answer=42;" },
        .{ .provider = "export var answer=42;" },
        .{ .provider = "export function answer(){return 42;}" },
        .{ .provider = "export class answer{run(){return 42;}}" },
        .{ .provider = "export const answer={n:42};" },
        .{ .provider = "export const answer=[42];" },
        .{ .provider = "export const answer=(()=>42)();" },
        .{ .body = "export {default} from'./other.mjs';", .provider = "export default 42;" },
        .{ .body = "export {renamed as default} from'./other.mjs';", .provider = "const answer=42;export{answer as renamed};" },
    }) |case| for ([_]bool{ false, true }) |minify| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const source = try std.fmt.allocPrint(std.testing.allocator, "import{{value}}from'./dep.mjs';{s}export const marker=7;export{{marker as publicAlias}};globalThis.entryValue=value;globalThis.order.push('entry');", .{case.body});
        defer std.testing.allocator.free(source);
        try helpers.writeFile(tmp.dir, "package.json", "{\"type\":\"module\"}");
        try helpers.writeFile(tmp.dir, "entry.mjs", source);
        try helpers.writeFile(tmp.dir, "second.mjs", "import{value}from'./dep.mjs';globalThis.second=value;");
        try helpers.writeFile(tmp.dir, "dep.mjs", "export function value(){return 42;}");
        const provider = try std.fmt.allocPrint(std.testing.allocator, "globalThis.order=[];globalThis.order.push('other');{s}", .{case.provider});
        defer std.testing.allocator.free(provider);
        try helpers.writeFile(tmp.dir, "other.mjs", provider);
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const second = try helpers.absPath(&tmp, "second.mjs");
        defer std.testing.allocator.free(second);
        const options: @import("../../../composition.zig").BundleOptions = .{ .entry_points = &.{ entry, second }, .platform = .react_native, .format = .esm, .code_splitting = true, .strict_execution_order = true, .entry_error_guard = true, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = @import("../../graph/graph.zig").ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        const module = graph.getModule(graph.path_to_module.get(entry).?).?;
        try std.testing.expectEqual(@TypeOf(module.wrap_kind).esm, module.wrap_kind);
        var selected_export: ?@import("../../symbol/binding_scanner.zig").ExportBinding = null;
        for (module.export_bindings) |binding| {
            if (binding.kind != .re_export) continue;
            try std.testing.expect(selected_export == null);
            selected_export = binding;
        }
        const original_export = selected_export orelse return error.MissingSourceReExport;
        try std.testing.expectEqualStrings("default", original_export.exported_name);
        const reexport_record = original_export.import_record_index orelse return error.MissingSourceReExportRecord;
        try std.testing.expect(reexport_record < module.import_records.len);
        try std.testing.expectEqual(@import("../../types.zig").ImportKind.re_export, module.import_records[reexport_record].kind);
        try std.testing.expect(module.import_records[reexport_record].callsite_lowered);
        const source_ast = &module.ast.?;
        const current_root = source_ast.transformed_root.?;
        var selected_source_import: ?@import("../../symbol/binding_scanner.zig").ImportBinding = null;
        for (module.import_bindings) |binding| {
            const source_local = binding.source_local_symbol_node orelse continue;
            try std.testing.expect(@backingInt(source_local) < source_ast.nodes.items.len);
            const source_span = source_ast.getNode(source_local).span;
            if (source_span.start & @import("../../../../parser/ast.zig").Ast.STRING_TABLE_BIT != 0 or
                source_span.end <= source_span.start or source_span.end > source_ast.source.len) continue;
            try std.testing.expect(module.importBindingOwnsSource(binding, source_ast));
            try std.testing.expect(selected_source_import == null);
            selected_source_import = binding;
        }
        const original_binding = selected_source_import orelse return error.MissingOriginalSourceImport;
        try std.testing.expect(!original_binding.is_helper and original_binding.callsite_target == null);
        _ = try module.checkedImportBindingIdentity(original_binding);
        const source_import_record = original_binding.import_record_index;
        try std.testing.expect(source_import_record < module.import_records.len and source_import_record != reexport_record);
        try validateReExportSource(source_ast, current_root, module.import_records[reexport_record].source_node);
        try std.testing.expectError(error.InvalidGuardedReExport, validateReExportSource(source_ast, current_root, .none));
        try std.testing.expectError(error.InvalidGuardedReExport, validateReExportSource(source_ast, current_root, @fromBackingInt(@as(u32, @intCast(source_ast.nodes.items.len)))));
        // The other real import's literal is valid syntax, but not the exact
        // owner of this re-export record.
        try std.testing.expectError(error.InvalidGuardedReExport, validateReExportSource(source_ast, current_root, module.import_records[source_import_record].source_node));
        const original_node = original_binding.local_symbol_node.?;
        const original_sid = original_binding.local_symbol.semanticIndex().?;
        const semantic = module.semantic.?;
        try std.testing.expectEqual(original_sid, semantic.symbol_ids[@backingInt(original_node)].?);
        try std.testing.expectEqual(@TypeOf(semantic.symbols.items[original_sid].kind).import_binding, semantic.symbols.items[original_sid].kind);
        // Planning is read-only even on malformed anchors or allocation failure.
        var probe = module.*;
        var record_copy = [_]@import("../../types.zig").ImportRecord{module.import_records[reexport_record]};
        record_copy[0].callsite_lowered = false;
        var export_copy = [_]@import("../../symbol/binding_scanner.zig").ExportBinding{original_export};
        export_copy[0].import_record_index = 0;
        probe.import_records = &record_copy;
        probe.export_bindings = &export_copy;
        probe.import_bindings = &.{};
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        var probe_linker = @import("../../linking/linker.zig").Linker.init(std.testing.allocator, &graph, .esm);
        defer probe_linker.deinit();
        const valid_plan = try eagerHelpers(&graph, &probe_linker, &probe, current_root, scratch.allocator());
        try std.testing.expectEqual(@as(usize, 1), valid_plan.len);
        try std.testing.expect(valid_plan[0].owns_record);
        try std.testing.expect(!record_copy[0].callsite_lowered);
        for ([_]NodeIndex{ .none, original_node, module.import_records[source_import_record].source_node }) |poisoned| {
            record_copy[0].source_node = poisoned;
            try std.testing.expectError(error.InvalidGuardedReExport, eagerHelpers(&graph, &probe_linker, &probe, current_root, scratch.allocator()));
            try std.testing.expect(!record_copy[0].callsite_lowered);
        }
        record_copy[0].source_node = module.import_records[reexport_record].source_node;
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, eagerHelpers(&graph, &probe_linker, &probe, current_root, failing.allocator()));
        try std.testing.expect(!record_copy[0].callsite_lowered);
        try std.testing.expect(module.import_records[reexport_record].callsite_lowered);
        probe.wrap_kind = .none;
        try std.testing.expectEqual(@as(usize, 0), (try eagerHelpers(&graph, &probe_linker, &probe, current_root, scratch.allocator())).len);
        probe.wrap_kind = .esm;
        {
            const dependency = graph.moduleAtMut(record_copy[0].resolved).?;
            const previous = dependency.in_async_cone;
            defer dependency.in_async_cone = previous;
            dependency.in_async_cone = true;
            try std.testing.expectEqual(@as(usize, 0), (try eagerHelpers(&graph, &probe_linker, &probe, current_root, scratch.allocator())).len);
        }
        try std.testing.expect(!record_copy[0].callsite_lowered);
        const target = module.import_records[reexport_record].resolved;
        var init_reads: usize = 0;
        for (module.import_bindings) |binding| {
            const foreign = binding.callsite_target orelse continue;
            if (foreign.role != .esm_init or foreign.symbol.module != target) continue;
            try @import("runtime_callsite_targets.zig").validateTargetRole(&graph, foreign);
            const local = binding.local_symbol.semanticIndex().?;
            for (semantic.references) |reference| {
                if (@backingInt(reference.symbol_id) != local or !reference.flags.read) continue;
                try std.testing.expectEqual(@as(usize, 0), reference.scope_id.toIndex());
                try std.testing.expect(reference.stmt_idx != Reference.NO_STMT);
                try std.testing.expectEqual(reference.stmt_idx, reference.scope_stmt_idx);
                init_reads += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), init_reads);
        for (output.outputs.?) |file| try helpers.writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try helpers.absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const script = try std.fmt.allocPrint(std.testing.allocator, "const ns=await import('file://{s}');const d=ns.default;const result=typeof d==='function'?(d.prototype?.run?new d().run():d()):Array.isArray(d)?d[0]:d?.n??d;console.log(JSON.stringify({{keys:Object.keys(ns),result,marker:ns.marker,alias:ns.publicAlias,order:globalThis.order}}));", .{emitted});
        defer std.testing.allocator.free(script);
        const execution = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", script }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(execution.stdout);
        defer std.testing.allocator.free(execution.stderr);
        try std.testing.expectEqualStrings("{\"keys\":[\"default\",\"marker\",\"publicAlias\"],\"result\":42,\"marker\":7,\"alias\":7,\"order\":[\"other\",\"entry\"]}\n", execution.stdout);
    };
}

test "plain initializer admission preserves non-PM dev and async-cone graphs" {
    const Bundler = @import("../../../composition.zig").Bundler;
    const helpers = @import("../../../tests/test_helpers.zig");
    const Case = enum { non_pm, dev, async_cone };
    for ([_]Case{ .non_pm, .dev, .async_cone }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "import value from'./dep.mjs';export default()=>value()");
        try helpers.writeFile(tmp.dir, "dep.mjs", if (case == .async_cone) "await Promise.resolve();export default function(){return 42}" else "export default function(){return 42}");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const options: @import("../../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .esm, .code_splitting = true, .preserve_modules = case != .non_pm, .entry_error_guard = false };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = @import("../../graph/graph.zig").ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        graph.code_splitting = true;
        graph.preserve_modules = case != .non_pm;
        try graph.build(std.testing.io, &.{entry});
        try std.testing.expectEqual(@as(usize, 0), graph.diagnostics.items.len);
        var linker = @import("../../linking/linker.zig").Linker.init(std.testing.allocator, &graph, .esm);
        defer linker.deinit();
        linker.setEmitFormat(.esm, .{ .inline_requires = true, .entry_error_guard = false });
        try linker.link();
        linker.populateImportSymbols();
        if (case == .dev) {
            graph.dev_mode = true;
            linker.dev_mode = true;
        }
        const module = graph.moduleAtMut(graph.path_to_module.get(entry).?).?;
        if (case == .async_cone) try std.testing.expect(module.in_async_cone);
        const node_count = module.ast.?.nodes.items.len;
        const references = module.semantic.?.references;
        const scope_count = module.semantic.?.scopes.len;
        const symbol_count = module.semantic.?.symbols.items.len;
        const binding_count = module.import_bindings.len;
        const record_count = module.import_records.len;
        const root = module.ast.?.transformed_root;
        const module_count = graph.moduleCount();
        try lower(&graph, &linker, null);
        try std.testing.expectEqual(root, module.ast.?.transformed_root);
        try std.testing.expectEqual(node_count, module.ast.?.nodes.items.len);
        try std.testing.expectEqual(references.ptr, module.semantic.?.references.ptr);
        try std.testing.expectEqual(references.len, module.semantic.?.references.len);
        try std.testing.expectEqual(scope_count, module.semantic.?.scopes.len);
        try std.testing.expectEqual(symbol_count, module.semantic.?.symbols.items.len);
        try std.testing.expectEqual(binding_count, module.import_bindings.len);
        try std.testing.expectEqual(record_count, module.import_records.len);
        try std.testing.expectEqual(module_count, graph.moduleCount());
        try std.testing.expect(graph.entry_guard_ast_provider == null);
        for (module.import_bindings) |binding| {
            try std.testing.expect(binding.callsite_target == null);
            try std.testing.expect(!binding.guarded_eager_init_lowered and !binding.guarded_lazy_calls_lowered);
        }
    }
}

test "mixed record forwarding aliases keep values while owning known provider evaluation" {
    const Bundler = @import("../../../composition.zig").Bundler;
    const helpers = @import("../../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "import run,{value}from'./provider.mjs';export default()=>[run(),value()]");
    try helpers.writeFile(tmp.dir, "provider.mjs", "import{value}from'./dep.mjs';export{value};export default()=>value()");
    try helpers.writeFile(tmp.dir, "dep.mjs", "export function value(){return 42}");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    const options: @import("../../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .cjs, .code_splitting = true, .preserve_modules = true, .entry_error_guard = true };
    var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
    defer cache.deinit();
    var graph = @import("../../graph/graph.zig").ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    graph.code_splitting = true;
    graph.preserve_modules = true;
    try graph.build(std.testing.io, &.{entry});
    try std.testing.expectEqual(@as(usize, 0), graph.diagnostics.items.len);
    var linker = @import("../../linking/linker.zig").Linker.init(std.testing.allocator, &graph, .cjs);
    defer linker.deinit();
    linker.setEmitFormat(.cjs, .{ .inline_requires = true, .entry_error_guard = true });
    try linker.link();
    linker.populateImportSymbols();
    try @import("runtime_entry_guard_calls.zig").prepareProvider(&graph, std.testing.io);
    const module_index = graph.path_to_module.get(entry).?;
    const module = graph.getModule(module_index).?;
    const original = try std.testing.allocator.dupe(Binding, module.import_bindings);
    defer std.testing.allocator.free(original);
    for (module.import_bindings) |binding| {
        const resolved = linker.getResolvedBinding(module.index.toU32(), binding.local_span).?;
        const direct = graph.getModule(module.import_records[binding.import_record_index].resolved).?;
        try std.testing.expect(binding.local_symbol.semanticIndex() != null);
        if (binding.kind == .named) {
            try std.testing.expect(binding.symbol == .alias);
            try std.testing.expect(binding.symbol.semanticIndex() == null);
            try std.testing.expectEqual(direct.index, binding.symbol.moduleIndex());
            try std.testing.expect(direct.index != resolved.canonical.module_index);
            try std.testing.expect(try targetsFor(&graph, &linker, module, binding, binding.local_symbol.semanticIndex().?, false) != null);
        }
    }
    try lower(&graph, &linker, null);
    const lowered = graph.getModule(module_index).?;
    for (original, 0..) |binding, index| {
        try std.testing.expect(lowered.import_bindings[index].symbol.eql(binding.symbol));
        try std.testing.expect(lowered.import_bindings[index].local_symbol.eql(binding.local_symbol));
        try std.testing.expect(lowered.import_bindings[index].guarded_eager_init_lowered);
        try std.testing.expectEqual(binding.kind == .named and !binding.importsDefault(), lowered.import_bindings[index].guarded_lazy_calls_lowered);
    }
}

test "mixed record planning rejects foreign dangling and unsupported alias provenance without publication" {
    const Bundler = @import("../../../composition.zig").Bundler;
    const helpers = @import("../../../tests/test_helpers.zig");
    const Case = enum { valid, foreign_alias, dangling_alias, wrong_alias_row, semantic_alias, synthetic_member, orphan_source, no_eager_provider, vetoed_eager_record };
    for ([_]Case{ .valid, .foreign_alias, .dangling_alias, .wrong_alias_row, .semantic_alias, .synthetic_member, .orphan_source, .no_eager_provider, .vetoed_eager_record }) |case| {
        errdefer std.debug.print("mixed negative {s}\n", .{@tagName(case)});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", if (case == .no_eager_provider) "import{value}from'./provider.mjs';export default()=>value()" else if (case == .vetoed_eager_record) "import run,{value}from'./provider.mjs';import'./extra.mjs';export default()=>[run(),value()]" else "import run,{value}from'./provider.mjs';export default()=>[run(),value()]");
        try helpers.writeFile(tmp.dir, "extra.mjs", "export const unused=0");
        try helpers.writeFile(tmp.dir, "provider.mjs", "import{value,other}from'./dep.mjs';export{value,other};export default()=>value()");
        try helpers.writeFile(tmp.dir, "dep.mjs", "export function value(){return 42}export function other(){return 99}");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const options: @import("../../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .cjs, .code_splitting = true, .preserve_modules = true, .entry_error_guard = true };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = @import("../../graph/graph.zig").ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        graph.code_splitting = true;
        graph.preserve_modules = true;
        try graph.build(std.testing.io, &.{entry});
        try std.testing.expectEqual(@as(usize, 0), graph.diagnostics.items.len);
        var linker = @import("../../linking/linker.zig").Linker.init(std.testing.allocator, &graph, .cjs);
        defer linker.deinit();
        linker.setEmitFormat(.cjs, .{ .inline_requires = true, .entry_error_guard = true });
        try linker.link();
        linker.populateImportSymbols();
        if (case == .vetoed_eager_record or case == .no_eager_provider) try @import("runtime_entry_guard_calls.zig").prepareProvider(&graph, std.testing.io);
        const module = graph.moduleAtMut(graph.path_to_module.get(entry).?).?;
        var alias_index: ?usize = null;
        for (module.import_bindings, 0..) |binding, index| if (binding.kind == .named) {
            alias_index = index;
        };
        const binding = &module.import_bindings[alias_index.?];
        try std.testing.expect(binding.symbol == .alias);
        const direct = graph.getModule(module.import_records[binding.import_record_index].resolved).?;
        const resolved = linker.resolved_bindings.getPtr(.{ .module_index = module.index.toU32(), .span_key = @import("../../types.zig").spanKey(binding.local_span) }).?;
        const original_root = module.ast.?.transformed_root orelse @as(NodeIndex, @fromBackingInt(@as(u32, @intCast(module.ast.?.nodes.items.len - 1))));
        switch (case) {
            .foreign_alias => binding.symbol.alias.module = module.index,
            .dangling_alias => binding.symbol.alias.symbol = @fromBackingInt(direct.alias_table.?.count()),
            .wrong_alias_row => {
                try std.testing.expect(direct.alias_table.?.count() >= 2);
                binding.symbol.alias.symbol = @fromBackingInt((@backingInt(binding.symbol.alias.symbol) + 1) % direct.alias_table.?.count());
            },
            .semantic_alias => binding.symbol = @import("../../symbol/symbol.zig").SymbolRef.makeSemantic(direct.index, 0),
            .synthetic_member => resolved.canonical.synthetic_member = "not-a-semantic-binding",
            .orphan_source => {
                const source = module.import_records[binding.import_record_index].source_node;
                module.import_records[binding.import_record_index].source_node = try module.ast.?.addNode(module.ast.?.getNode(source));
            },
            .vetoed_eager_record => {
                var vetoes: usize = 0;
                for (module.import_records) |*record| if (record.kind == .side_effect) {
                    record.resolved = .none;
                    vetoes += 1;
                };
                try std.testing.expectEqual(@as(usize, 1), vetoes);
            },
            .valid, .no_eager_provider => {},
        }
        const ast = &module.ast.?;
        const root = original_root;
        const count = ast.nodes.items.len;
        const references = module.semantic.?.references;
        const import_count = module.import_bindings.len;
        const module_count = graph.moduleCount();
        const planned = eagerHelpers(&graph, &linker, module, root, module.parse_arena.?.allocator());
        switch (case) {
            .foreign_alias, .dangling_alias, .wrong_alias_row => try std.testing.expectError(error.InvalidGuardedImportBinding, planned),
            .orphan_source => try std.testing.expectError(error.InvalidGuardedImportSource, planned),
            .valid => try std.testing.expect((try planned).len != 0),
            .semantic_alias, .synthetic_member, .no_eager_provider, .vetoed_eager_record => try std.testing.expectEqual(@as(usize, 0), (try planned).len),
        }
        if (case == .vetoed_eager_record or case == .no_eager_provider) try lower(&graph, &linker, null);
        try std.testing.expectEqual(count, ast.nodes.items.len);
        try std.testing.expectEqual(references.ptr, module.semantic.?.references.ptr);
        try std.testing.expectEqual(references.len, module.semantic.?.references.len);
        try std.testing.expectEqual(import_count, module.import_bindings.len);
        try std.testing.expectEqual(module_count, graph.moduleCount());
        for (module.import_bindings) |original| try std.testing.expect(!original.guarded_eager_init_lowered and !original.guarded_lazy_calls_lowered and original.callsite_target == null);
    }
}

test "guarded lazy import recognizes namespace exports from exact source identity" {
    const Bundler = @import("../../../composition.zig").Bundler;
    const helpers = @import("../../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "import{ns}from'./provider.mjs';export default()=>ns;");
    try helpers.writeFile(tmp.dir, "provider.mjs", "import * as ns from './dep.mjs';import{answer}from'./dep.mjs';export{ns};export const decoy=answer;");
    try helpers.writeFile(tmp.dir, "dep.mjs", "export const answer=42;");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    const options: @import("../../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .cjs, .code_splitting = true, .preserve_modules = true, .entry_error_guard = true };
    var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
    defer cache.deinit();
    var graph = @import("../../graph/graph.zig").ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    graph.code_splitting = true;
    graph.preserve_modules = true;
    try graph.build(std.testing.io, &.{entry});
    try std.testing.expectEqual(@as(usize, 0), graph.diagnostics.items.len);
    var linker = @import("../../linking/linker.zig").Linker.init(std.testing.allocator, &graph, .cjs);
    defer linker.deinit();
    linker.setEmitFormat(.cjs, .{ .inline_requires = true, .entry_error_guard = true });
    try linker.link();
    linker.populateImportSymbols();

    const entry_module = graph.getModule(graph.path_to_module.get(entry).?).?;
    const import_binding = entry_module.import_bindings[0];
    try std.testing.expect(import_binding.kind == .named);
    try std.testing.expect(import_binding.symbol != .alias);
    const local_sid = import_binding.local_symbol.semanticIndex() orelse return error.MissingEntryImportSymbol;

    const provider_index = entry_module.import_records[import_binding.import_record_index].resolved;
    const provider = graph.getModule(provider_index).?;
    var namespace_index: ?usize = null;
    var decoy_index: ?usize = null;
    for (provider.import_bindings, 0..) |binding, index| {
        if (binding.kind == .namespace) namespace_index = index else decoy_index = index;
    }
    const namespace_binding = &provider.import_bindings[namespace_index orelse return error.MissingNamespaceImportBinding];
    const decoy_binding = provider.import_bindings[decoy_index orelse return error.MissingDecoyImportBinding];
    const exact = try provider.checkedImportBindingIdentity(namespace_binding.*);
    try std.testing.expect(namespace_binding.local_symbol.eql(exact.symbol));
    try std.testing.expectEqual(import_binding.symbol.semanticIndex(), exact.symbol.semanticIndex());
    try std.testing.expect(decoy_binding.local_symbol.semanticIndex() != exact.symbol.semanticIndex());
    try std.testing.expect((try targetsFor(&graph, &linker, entry_module, import_binding, local_sid, false)) == null);

    namespace_binding.local_symbol = .invalid;
    try std.testing.expect((try targetsFor(&graph, &linker, entry_module, import_binding, local_sid, false)) == null);
    try std.testing.expect(!namespace_binding.local_symbol.isValid());

    namespace_binding.local_symbol = decoy_binding.local_symbol;
    try std.testing.expectError(error.InvalidGuardedImportBinding, targetsFor(&graph, &linker, entry_module, import_binding, local_sid, false));
    try std.testing.expect(namespace_binding.local_symbol.eql(decoy_binding.local_symbol));
}

test "guarded namespace enum calls project actual IIFE parameter and engine coordinates" {
    const Bundler = @import("../../../composition.zig").Bundler;
    const helpers = @import("../../../tests/test_helpers.zig");
    for ([_][]const u8{
        "namespace First{export const answer=value()+arguments.length;}",
        "enum First{Answer=value()+arguments.length}",
        "namespace First{export const answer=value();}",
        "enum First{Answer=value()}",
    }) |body| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const source = try std.fmt.allocPrint(std.testing.allocator, "import{{value}}from'./dep.mjs';{s}", .{body});
        defer std.testing.allocator.free(source);
        try helpers.writeFile(tmp.dir, "entry.ts", source);
        try helpers.writeFile(tmp.dir, "dep.mjs", "export function value(){return 42}");
        const entry = try helpers.absPath(&tmp, "entry.ts");
        defer std.testing.allocator.free(entry);
        const options: @import("../../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .cjs, .code_splitting = true, .preserve_modules = true, .entry_error_guard = true };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = @import("../../graph/graph.zig").ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        graph.code_splitting = true;
        graph.preserve_modules = true;
        try graph.build(std.testing.io, &.{entry});
        try std.testing.expectEqual(@as(usize, 0), graph.diagnostics.items.len);
        var linker = @import("../../linking/linker.zig").Linker.init(std.testing.allocator, &graph, .cjs);
        defer linker.deinit();
        linker.setEmitFormat(.cjs, .{ .inline_requires = true, .entry_error_guard = true });
        try linker.link();
        linker.populateImportSymbols();
        try @import("runtime_entry_guard_calls.zig").prepareProvider(&graph, std.testing.io);
        const module_index = graph.path_to_module.get(entry).?;
        const module = graph.getModule(module_index).?;
        const originals = try std.testing.allocator.dupe(Reference, module.semantic.?.references);
        defer std.testing.allocator.free(originals);
        const original_binding = module.import_bindings[0];
        try lower(&graph, &linker, null);
        const lowered = graph.getModule(module_index).?;
        try std.testing.expect(lowered.import_bindings[0].guarded_lazy_calls_lowered);
        try std.testing.expect(original_binding.local_symbol.eql(lowered.import_bindings[0].local_symbol));
        const sem = &lowered.semantic.?;
        const ast = &lowered.ast.?;
        const root = ast.transformed_root.?;
        const contexts = try @import("../../../../semantic/statement_coordinates.zig").collect(lowered.parse_arena.?.allocator(), ast, root);
        var checked: usize = 0;
        for (originals) |before| {
            if (!before.flags.declare or !before.declaration_node_index.isNone()) continue;
            const symbol = sem.symbols.items[@backingInt(before.symbol_id)];
            if (symbol.synthetic_kind != .implicit_arguments and symbol.synthetic_kind != .namespace_iife_parameter and symbol.synthetic_kind != .enum_iife_parameter) continue;
            var current_row: ?Reference = null;
            for (sem.references) |after| {
                if (after.symbol_id != before.symbol_id or !after.flags.declare) continue;
                try std.testing.expect(current_row == null);
                current_row = after;
            }
            const after = current_row orelse return error.MissingIifeEntryDeclaration;
            try std.testing.expectEqual(before.scope_id, after.scope_id);
            try std.testing.expectEqual(before.flags, after.flags);
            try std.testing.expectEqual(before.node_index, after.node_index);
            try std.testing.expectEqual(before.declaration_node_index, after.declaration_node_index);
            var actual_owners = sem.scope_owner_map.iterator();
            var primary_count: usize = 0;
            while (actual_owners.next()) |owner| {
                if (owner.value_ptr.* != @backingInt(before.scope_id)) continue;
                const tag = ast.nodes.items[owner.key_ptr.*].tag;
                if (tag != .ts_module_declaration and tag != .ts_enum_declaration) continue;
                const expected = contexts[owner.key_ptr.*] orelse continue;
                try std.testing.expectEqual(expected.stmt_idx, after.stmt_idx);
                try std.testing.expectEqual(expected.scope_stmt_idx, after.scope_stmt_idx);
                primary_count += 1;
            }
            try std.testing.expectEqual(@as(usize, 1), primary_count);
            checked += 1;
        }
        // Every case has its implicit parameter even without an arguments read.
        try std.testing.expect(checked >= 1);
    }
}

test "preserved side effectful named imports own eager guarded identities in cycles" {
    const Bundler = @import("../../../composition.zig").Bundler;
    const helpers = @import("../../../tests/test_helpers.zig");
    for ([_]bool{ false, true }) |guard| for ([_]bool{ false, true }) |minify| for ([_]bool{ false, true }) |es5| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "import {read} from \"./left.mjs\";import {events} from \"./trace.mjs\";console.log(JSON.stringify([read(),events]));");
        try helpers.writeFile(tmp.dir, "left.mjs", "import {readRight} from \"./right.mjs\";import {events} from \"./trace.mjs\";events.push(\"left body\");export function left(){return \"left\";}export function read(){return readRight()+left();}");
        try helpers.writeFile(tmp.dir, "package.json", "{\"type\":\"commonjs\",\"sideEffects\":true}");
        try helpers.writeFile(tmp.dir, "right.mjs", "import {left} from \"./left.mjs\";import {events} from \"./trace.mjs\";events.push(\"right body\");events.push(left());export function readRight(){return left()+\"right\";}");
        try helpers.writeFile(tmp.dir, "trace.mjs", "export const events=[];");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const native = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", entry }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(native.stdout);
        defer std.testing.allocator.free(native.stderr);
        try std.testing.expectEqual(@as(u8, 0), native.term.exited);
        const options: @import("../../../composition.zig").BundleOptions = .{ .entry_points = &.{entry}, .platform = .react_native, .format = .cjs, .code_splitting = true, .preserve_modules = true, .unsupported = if (es5) @import("../../../../transformer/transformer.zig").TransformOptions.compat.fromESTarget(.es5) else .{}, .rn_version_matrix = @import("../../../../transformer/transformer.zig").TransformOptions.compat.fromESTarget(if (es5) .es5 else .esnext), .entry_error_guard = guard, .minify_identifiers = minify, .minify_syntax = minify, .minify_whitespace = minify };
        var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
        defer cache.deinit();
        var graph = @import("../../graph/graph.zig").ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const output = try bundler.bundle(std.testing.io);
        defer output.deinit(std.testing.allocator);
        try std.testing.expect(!output.hasErrors());
        const module = graph.getModule(graph.path_to_module.get(entry).?).?;
        var named_owned: usize = 0;
        var guard_owned: usize = 0;
        for (module.import_bindings) |binding| {
            if (!binding.is_helper and binding.kind == .named and binding.guarded_eager_init_lowered) named_owned += 1;
            if (binding.callsite_target) |target| {
                try @import("runtime_callsite_targets.zig").validateTargetRole(&graph, target);
                if (target.role == .entry_guard) guard_owned += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 2), named_owned);
        try std.testing.expectEqual(@as(usize, if (guard) 1 else 0), guard_owned);
        for (output.outputs.?) |file| try helpers.writeFile(tmp.dir, std.fs.path.basename(file.path), file.contents);
        const emitted = try helpers.absPath(&tmp, "entry.js");
        defer std.testing.allocator.free(emitted);
        const execution = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", emitted }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(execution.stdout);
        defer std.testing.allocator.free(execution.stderr);
        if (execution.term != .exited or execution.term.exited != 0) std.debug.print("{s}\n", .{execution.stderr});
        try std.testing.expectEqual(@as(u8, 0), execution.term.exited);
        try std.testing.expectEqualStrings(native.stdout, execution.stdout);
    };
}
