//! Files that can run before the files they import are done.
//!
//! An ES5 bundle turns `export const x` into a `var`, which is readable too early. So the
//! transformer gives each such export a flag, and readers in other files test it. But a file
//! runs after all files it imports, unless files import each other in a circle: then a function
//! of one can be called while others are still waiting. That can also reach files that the
//! circle imports, through a function that is called too early. Which files these are is known
//! when the graph is complete. All others need neither the flag nor the test.

const std = @import("std");
const ast_mod = @import("../../../parser/ast.zig");
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const ast_walk = @import("../../../parser/ast_walk.zig");
const TokenKind = @import("../../../lexer/token.zig").Kind;
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const ModuleGraph = @import("graph.zig").ModuleGraph;
const Module = @import("module.zig").Module;

pub const EarlyFiles = struct {
    /// Null when it can be any file.
    some: ?std.DynamicBitSet,

    pub fn init(graph: *const ModuleGraph) !EarlyFiles {
        const allocator = graph.allocator;
        const count = graph.moduleCount();
        // Files of a split output can run in another order. In a dev build a file can join a
        // circle while the page runs. And a file that waits lets others run meanwhile.
        if (graph.code_splitting or graph.preserve_modules or graph.dev_mode) return .{ .some = null };
        for (0..count) |i| if (graph.getModule(.fromUsize(i))) |module| {
            if (module.uses_top_level_await) return .{ .some = null };
        };

        var early = try std.DynamicBitSet.initEmpty(allocator, count);
        errdefer early.deinit();
        // Only the ES5 form asks.
        if (!graph.transform_options_base.unsupported.block_scoping) return .{ .some = early };

        // Tarjan's algorithm with a stack of its own.
        const unseen = std.math.maxInt(u32);
        const Frame = struct { module: u32, record: usize = 0 };
        const order = try allocator.alloc(u32, count);
        defer allocator.free(order);
        @memset(order, unseen);
        const low = try allocator.alloc(u32, count);
        defer allocator.free(low);
        const reached_by = try allocator.alloc(u32, count);
        defer allocator.free(reached_by);
        @memset(reached_by, unseen);
        var open: std.ArrayList(u32) = .empty;
        defer open.deinit(allocator);
        var is_open = try std.DynamicBitSet.initEmpty(allocator, count);
        defer is_open.deinit();
        var path: std.ArrayList(Frame) = .empty;
        defer path.deinit(allocator);
        var next: u32 = 0;
        for (0..count) |start| {
            if (order[start] != unseen) continue;
            try path.append(allocator, .{ .module = @intCast(start) });
            while (path.items.len > 0) {
                const frame = &path.items[path.items.len - 1];
                const current = frame.module;
                if (frame.record == 0) {
                    order[current] = next;
                    low[current] = next;
                    next += 1;
                    try open.append(allocator, current);
                    is_open.set(current);
                }
                const records = importsOf(graph, current);
                if (frame.record < records.len) {
                    const record = records[frame.record];
                    frame.record += 1;
                    const target = runsFirst(record, count) orelse continue;
                    if (order[target] == unseen) {
                        try path.append(allocator, .{ .module = target });
                    } else if (is_open.isSet(target)) low[current] = @min(low[current], order[target]);
                    continue;
                }
                _ = path.pop();
                if (path.items.len > 0) {
                    const parent = path.items[path.items.len - 1].module;
                    low[parent] = @min(low[parent], low[current]);
                }
                if (low[current] != order[current]) continue;
                const first = std.mem.lastIndexOfScalar(u32, open.items, current).?;
                const circle = open.items[first..];
                for (circle) |member| is_open.unset(member);
                const imports_itself = for (records) |record| {
                    if (runsFirst(record, count) == current) break true;
                } else false;
                if (circle.len > 1 or imports_itself) try markEarly(graph, circle, &early, reached_by);
                open.shrinkRetainingCapacity(first);
            }
        }
        return .{ .some = early };
    }

    pub fn deinit(self: *EarlyFiles) void {
        if (self.some) |*some| some.deinit();
    }

    pub fn contains(self: EarlyFiles, module: ModuleIndex) bool {
        return if (self.some) |some| some.isSet(module.toUsize()) else true;
    }
};

fn importsOf(graph: *const ModuleGraph, module: u32) []const types.ImportRecord {
    return if (graph.getModule(.fromUsize(module))) |found| found.import_records else &.{};
}

/// The file that runs where the record stands. `import()` runs its target later.
fn runsFirst(record: types.ImportRecord, count: usize) ?u32 {
    if (record.kind == .worker or record.kind.isAssetUrl() or record.kind == .dynamic_import) return null;
    if (record.resolved.isNone() or record.resolved.toUsize() >= count) return null;
    return @intCast(record.resolved.toUsize());
}

/// Marks the files of a circle, and those that they import and that are not done when the first
/// file of the circle runs. `reached_by` tells which circle has seen a file.
fn markEarly(graph: *const ModuleGraph, circle: []const u32, early: *std.DynamicBitSet, reached_by: []u32) !void {
    const allocator = graph.allocator;
    var todo: std.ArrayList(u32) = .empty;
    defer todo.deinit(allocator);
    // A file in a wrapper runs when somebody asks for it, so its place says nothing.
    var first: ?u32 = std.math.maxInt(u32);
    for (circle) |member| {
        const module = graph.getModule(.fromUsize(member)) orelse continue;
        first = if (module.wrap_kind != .none or first == null) null else @min(first.?, module.exec_index);
        reached_by[member] = circle[0];
        try todo.append(allocator, member);
    }
    while (todo.pop()) |current| {
        early.set(current);
        for (importsOf(graph, current)) |record| {
            const target = runsFirst(record, reached_by.len) orelse continue;
            if (reached_by[target] == circle[0]) continue;
            reached_by[target] = circle[0];
            const module = graph.getModule(.fromUsize(target)) orelse continue;
            if (first) |position| if (module.wrap_kind == .none and module.exec_index < position) continue;
            try todo.append(allocator, target);
        }
    }
}

/// Simplifies the ES5 form of the files that no other file can read too early: their exports
/// need no flag, and an anonymous default function does not have to exist before the file runs.
pub fn simplify(graph: *ModuleGraph, early: EarlyFiles) !void {
    if (!graph.transform_options_base.unsupported.block_scoping) return;
    for (0..graph.moduleCount()) |i| {
        const module = graph.moduleAtMut(.fromUsize(i)) orelse continue;
        if (early.contains(module.index)) continue;
        if (graph.lexical_tdz_builtin != null) try dropFlagsOf(module);
        if (module.wrap_kind == .none) try nameDefaultFunction(module);
    }
}

/// `export default function () {}` is called "default". `{ "default": function() {} }["default"]`
/// says so without a helper, but has a value only when the file runs.
fn nameDefaultFunction(module: *Module) !void {
    const tree = if (module.ast) |*value| value else return;
    const semantic = if (module.semantic) |*value| value else return;
    const arena = module.parse_arena orelse return;
    const exported = for (module.export_bindings) |binding| {
        if (binding.kind == .local and binding.has_default_export_facade) break binding.default_export_node orelse continue;
    } else return;
    const statement = tree.getNode(exported);
    if (statement.tag != .export_default_declaration) return;
    const function = statement.data.unary.operand;
    if (function.isNone() or tree.getNode(function).tag != .function_declaration or
        !tree.readExtraNode(tree.getNode(function).data.extra, ast_mod.FunctionExtra.name).isNone()) return;

    var editor = try semantic.beginEdit(arena.allocator(), tree);
    defer editor.deinit();
    const span = tree.getNode(function).span;
    const text = try tree.addString("\"default\"");
    const key = ast_mod.Node{ .tag = .string_literal, .span = text, .data = .{ .string_ref = text } };
    tree.nodes.items[@backingInt(function)].tag = .function_expression;
    const property = try tree.addNode(.{ .tag = .object_property, .span = span, .data = .{ .binary = .{ .left = try tree.addNode(key), .right = function, .flags = 0 } } });
    const object = try tree.addNode(.{ .tag = .object_expression, .span = span, .data = .{ .list = try tree.addNodeList(&.{property}) } });
    const member = try tree.addExtras(&.{ @backingInt(object), @backingInt(try tree.addNode(key)), 0 });
    tree.nodes.items[@backingInt(exported)].data.unary.operand = try tree.addNode(.{ .tag = .computed_member_expression, .span = span, .data = .{ .extra = member } });
    try publish(module, tree, semantic, &editor);
}

/// Stores the edited names of a file and what is derived from them.
pub fn publish(module: *Module, tree: *Ast, semantic: anytype, editor: anytype) !void {
    semantic.applyEdit(try editor.finish());
    if (module.transform_cache) |*cache| cache.symbol_ids = semantic.symbol_ids;
    module.prebuilt_stmt_info = try @import("../analysis/stmt_info.zig").buildFromSemantic(module.parse_arena.?.allocator(), tree, semantic.symbols.items, semantic.scopes, semantic.references, &semantic.unresolved_references, false, false);
}

fn dropFlagsOf(module: *Module) !void {
    const tree = if (module.ast) |*value| value else return;
    const semantic = if (module.semantic) |*value| value else return;
    const arena = module.parse_arena orelse return;
    const a = arena.allocator();
    var scratch = std.heap.ArenaAllocator.init(arena.child_allocator);
    defer scratch.deinit();
    const s = scratch.allocator();

    // From a flag to the variable that it belongs to.
    var flags: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    for (semantic.symbols.items, 0..) |symbol, sid| {
        if (symbol.lexical_initialization.state == .lowered_module)
            try flags.put(s, @backingInt(symbol.lexical_initialization.flag), @intCast(sid));
    }
    if (flags.count() == 0) return;

    const symbolOf = struct {
        fn of(ids: []const ?u32, node: NodeIndex) ?u32 {
            return if (node.isNone() or @backingInt(node) >= ids.len) null else ids[@backingInt(node)];
        }
    }.of;
    const live = try ast_walk.collectReachableNodeIndices(s, tree);
    var parents: std.AutoHashMapUnmanaged(NodeIndex, NodeIndex) = .empty;
    for (live) |raw| {
        const node: NodeIndex = @fromBackingInt(raw);
        var children = ast_walk.children(tree, tree.getNode(node));
        while (children.next()) |child| if (!child.isNone()) try parents.put(s, child, node);
    }
    const Value = struct { parent: NodeIndex, sequence: NodeIndex, value: NodeIndex };
    var values: std.ArrayList(Value) = .empty;
    var statements: std.ArrayList(NodeIndex) = .empty;
    var declarators: std.ArrayList(NodeIndex) = .empty;
    var unread: std.ArrayList(NodeIndex) = .empty;
    // Every use of a flag has to be one of the forms of the transformer, or all stay.
    var uses: usize = 0;
    for (live) |raw| {
        const node: NodeIndex = @fromBackingInt(raw);
        const sid = symbolOf(semantic.symbol_ids, node) orelse continue;
        const variable = flags.get(sid) orelse continue;
        const parent = parents.get(node) orelse return;
        const use = tree.getNode(parent);
        uses += 1;
        if (use.tag == .variable_declarator and tree.readExtraNode(use.data.extra, 0) == node) {
            if (!tree.readExtraNode(use.data.extra, 2).isNone()) return;
            try declarators.append(s, parent);
            continue;
        }
        if (use.tag != .assignment_expression or use.data.binary.left != node) return;
        try unread.append(s, node);
        const outer = parents.get(parent) orelse return;
        const around = tree.getNode(outer);
        if (around.tag == .expression_statement) {
            // `flag = __tdz;`
            try unread.append(s, use.data.binary.right);
            try statements.append(s, outer);
            continue;
        }
        // `(x = value, flag = true, x)`
        if (around.tag != .sequence_expression or around.data.list.len != 3) return;
        const list = tree.extra_data.items[around.data.list.start..][0..3];
        const initialize = tree.getNode(@fromBackingInt(list[0]));
        const read: NodeIndex = @fromBackingInt(list[2]);
        if (list[1] != @backingInt(parent) or initialize.tag != .assignment_expression or
            symbolOf(semantic.symbol_ids, initialize.data.binary.left) != variable or symbolOf(semantic.symbol_ids, read) != variable) return;
        const holder = parents.get(outer) orelse return;
        const target = tree.getNode(holder);
        const assigns = switch (target.tag) {
            .variable_declarator => symbolOf(semantic.symbol_ids, tree.readExtraNode(target.data.extra, 0)) == variable,
            .assignment_expression => target.data.binary.right == outer and isPlain(target) and symbolOf(semantic.symbol_ids, target.data.binary.left) == variable,
            else => false,
        };
        try unread.append(s, read);
        if (assigns) try unread.append(s, initialize.data.binary.left);
        try values.append(s, .{ .parent = holder, .sequence = outer, .value = if (assigns) initialize.data.binary.right else @fromBackingInt(list[0]) });
    }
    if (uses == 0) return;

    var editor = try semantic.beginEdit(a, tree);
    defer editor.deinit();
    for (values.items) |value| {
        if (!ast_walk.replaceChild(tree, value.parent, value.sequence, value.value)) return error.InvalidLexicalInitializationRead;
    }
    for (statements.items) |statement| clear(tree, statement);
    for (declarators.items) |declarator| {
        const binding = tree.readExtraNode(tree.getNode(declarator).data.extra, 0);
        _ = try editor.removeDeclarationAtNode(binding, @fromBackingInt(semantic.symbol_ids[@backingInt(binding)].?));
        removeDeclarator(tree, parents.get(declarator).?, declarator);
    }
    try editor.removeReferences(unread.items);
    var each = flags.iterator();
    while (each.next()) |entry| {
        const flag = &editor.symbols.items[entry.key_ptr.*];
        const variable = &editor.symbols.items[entry.value_ptr.*];
        variable.lexical_initialization = .{};
        variable.binding_instantiation.lexical_initialization = false;
        flag.synthetic_kind = null;
        flag.synthetic_owner_id = null;
        _ = editor.scope_maps.items[flag.scope_id.toIndex()].remove(flag.nameText(tree.source));
    }
    try publish(module, tree, semantic, &editor);
}

fn isPlain(assignment: ast_mod.Node) bool {
    return assignment.data.binary.flags == 0 or assignment.data.binary.flags == @backingInt(TokenKind.eq);
}

/// The statement keeps its place in the list, which other tables count.
fn clear(tree: *Ast, statement: NodeIndex) void {
    tree.nodes.items[@backingInt(statement)] = .{ .tag = .empty_statement, .span = .EMPTY, .data = .{ .none = 0 } };
}

fn removeDeclarator(tree: *Ast, declaration: NodeIndex, declarator: NodeIndex) void {
    const extra = tree.getNode(declaration).data.extra;
    const start = tree.extra_data.items[extra + 1];
    const len = tree.extra_data.items[extra + 2];
    if (len == 1) return clear(tree, declaration);
    const list = tree.extra_data.items[start..][0..len];
    const at = std.mem.indexOfScalar(u32, list, @backingInt(declarator)).?;
    std.mem.copyForwards(u32, list[at .. len - 1], list[at + 1 ..]);
    tree.extra_data.items[extra + 2] = len - 1;
}
