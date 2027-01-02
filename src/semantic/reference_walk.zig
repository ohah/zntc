//! Runtime identifier-reference positions reachable from an AST subtree.
//!
//! This walks *edges*, not just tags: an identifier used as a static property
//! name is not a reference, even though the same NodeIndex may also occur in
//! the value slot. Filtering happens before the visited-node check. Each
//! eligible NodeIndex is reported once; Reference storage is keyed by that
//! index, so repeated eligible edges do not represent distinct References.
//! No name lookup, scope traversal, or Reference creation happens here.
//! Reachability needs only AST edges; callers must use their existing
//! Reference/scope-owner maps to decide whether a surviving node belongs to
//! the migrated loop body and whether its recorded scope is still valid.
//! The AST metadata deliberately omits some syntax-specific children; export
//! specifiers and decorator lists are added explicitly. Const and ambient enum
//! initializers are skipped because their declarations have no runtime IIFE.
//! JSX names use `jsx_identifier`, a different tag, and are outside this API.

const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Ast = ast_mod.Ast;

/// Caller owns the returned slice and must free it with `allocator.free`.
/// Descends into nested functions and classes. `root` may be a program, a
/// statement, or an expression. Traversal order is deterministic structural
/// preorder; decorator lists follow the structural children.
pub fn collectIdentifierReferences(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
) error{OutOfMemory}![]NodeIndex {
    return collectReferences(allocator, ast, root, .all);
}

/// Initial heritage membership stops at nested execution boundaries. A nested
/// class is represented by its exact owner node; its own heritage is indexed
/// separately and can be composed only after its typed transition validates.
pub fn collectHeritageMembers(allocator: std.mem.Allocator, ast: *const Ast, root: NodeIndex) error{OutOfMemory}![]NodeIndex {
    return collectReferences(allocator, ast, root, .heritage_members);
}

/// References evaluated by this heritage expression itself. Function/IIFE
/// bodies and nested classes have their own execution; call arguments remain
/// traversed, including a nested lowered class's external heritage argument.
pub fn collectHeritageEvaluationReferences(allocator: std.mem.Allocator, ast: *const Ast, root: NodeIndex) error{OutOfMemory}![]NodeIndex {
    return collectReferences(allocator, ast, root, .heritage_evaluation);
}

/// What a program contains, found in one walk.
pub const Program = struct {
    root: NodeIndex = .none,
    /// Every node, in the order of `ast_walk.collectReachableNodeIndicesFrom`.
    nodes: []const u32 = &.{},
    reachable: ast_walk.NodeMap(void) = .empty,
    /// The nodes that can use a name: those of `collectIdentifierReferences`, and the tags of JSX,
    /// which are still there when JSX stays as it is.
    uses: ast_walk.NodeMap(void) = .empty,
    /// Preorder names only, without the JSX tags in uses. Kept only when a
    /// later identity check will visit the same final output tree.
    identifiers: ?[]const NodeIndex = null,
    /// Statement coordinates when the output walk could establish them unambiguously.
    positions: ?[]const ?@import("statement_coordinates.zig").Context = null,

    pub fn deinit(self: *Program, allocator: std.mem.Allocator) void {
        allocator.free(self.nodes);
        if (self.identifiers) |ids| allocator.free(ids);
        if (self.positions) |positions| allocator.free(positions);
        self.reachable.deinit(allocator);
        self.uses.deinit(allocator);
        self.* = .{};
    }
};

/// The two walks differ in few edges, so one stack serves both. These bits of an entry say that the
/// edge to it belongs to one of them only.
const no_use: u32 = 1 << 31;
const only_use: u32 = 1 << 30;

pub fn collectProgram(allocator: std.mem.Allocator, ast: *const Ast, root: NodeIndex) error{OutOfMemory}!Program {
    return walkProgram(false, allocator, ast, root);
}

pub fn collectOutputProgram(allocator: std.mem.Allocator, ast: *const Ast, root: NodeIndex) error{OutOfMemory}!Program {
    return walkProgram(true, allocator, ast, root);
}

const coordinates = @import("statement_coordinates.zig");

// The output walk is already following each structural edge. A statement
// starts a new coordinate only at a program or block list. Keep the list
// slot, including holes, and check every incoming edge even for shared nodes.
// Enum preludes and ambiguous or malformed trees use the full collector.
fn inheritPositions(
    positions: []?coordinates.Context,
    ast: *const Ast,
    raw: u32,
    children: []const NodeIndex,
) bool {
    const node = ast.nodes.items[raw];
    const statements = node.tag == .program or node.tag == .block_statement;
    if (statements) {
        const list = node.data.list;
        if (list.start > ast.extra_data.items.len or children.len != list.len) return false;
    }
    if (children.len == 0) return true;
    const enclosing = positions[raw] orelse return false;
    for (children, 0..) |child, i| {
        if (child.isNone()) continue;
        const index = @backingInt(child);
        if (index >= positions.len) return false;
        var context = enclosing;
        if (statements) {
            // pushChildren pushes the last statement first.
            const slot: u32 = @intCast(children.len - i - 1);
            if (node.tag == .program) context.stmt_idx = slot;
            context.scope_stmt_idx = slot;
        }
        if (positions[index]) |known| {
            if (!std.meta.eql(known, context)) return false;
        } else positions[index] = context;
    }
    return true;
}

fn walkProgram(comptime keep_identifiers: bool, allocator: std.mem.Allocator, ast: *const Ast, root: NodeIndex) error{OutOfMemory}!Program {
    var identifiers: std.ArrayList(NodeIndex) = .empty;
    errdefer identifiers.deinit(allocator);
    const total = ast.nodes.items.len;
    std.debug.assert(total < only_use);
    var result: Program = .{ .root = root };
    errdefer result.deinit(allocator);
    try result.reachable.ensureNodes(allocator, total);
    try result.uses.ensureNodes(allocator, total);
    var nodes: std.ArrayList(u32) = .empty;
    errdefer nodes.deinit(allocator);
    var positions: ?[]?coordinates.Context = null;
    defer if (positions) |items| allocator.free(items);
    var valid_positions = keep_identifiers and !root.isNone() and @backingInt(root) < total;
    if (valid_positions) {
        positions = try allocator.alloc(?coordinates.Context, total);
        @memset(positions.?, null);
        positions.?[@backingInt(root)] = .{};
    }
    var searched = try std.DynamicBitSetUnmanaged.initEmpty(allocator, total);
    defer searched.deinit(allocator);
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);

    while (stack.pop()) |entry| {
        if (entry.isNone()) continue;
        const raw = @backingInt(entry) & ~(no_use | only_use);
        if (raw >= total) continue;
        const is_new = @backingInt(entry) & only_use == 0 and !(try result.reachable.getOrPut(allocator, raw)).found_existing;
        const searches = @backingInt(entry) & no_use == 0 and !searched.isSet(raw);
        if (!is_new and !searches) continue;
        const node = ast.nodes.items[raw];
        if (is_new) {
            if (node.tag == .ts_enum_declaration) valid_positions = false;
            try nodes.append(allocator, raw);
            if (node.tag == .jsx_identifier) try result.uses.put(allocator, raw, {});
        }
        if (searches) {
            searched.set(raw);
            if (isUse(node.tag)) {
                try result.uses.put(allocator, raw, {});
                if (keep_identifiers) try identifiers.append(allocator, @fromBackingInt(raw));
            }
        }
        // Leaves can themselves be uses, but have no structural or extra
        // reference edges. Finish them before setting up a child walk.
        if (node.tag.dataKind() == .leaf) continue;
        const has_uses = searches and !endsSearch(ast, node);
        if (!is_new and !has_uses) continue;
        const edges: u32 = (if (has_uses) 0 else no_use) | (if (is_new) 0 else only_use);
        if (!has_uses or hasOnlyUses(node.tag)) {
            const first = stack.items.len;
            try ast_walk.pushChildren(allocator, ast, node, &stack);
            if (valid_positions and is_new)
                valid_positions = inheritPositions(positions.?, ast, raw, stack.items[first..]);
            if (edges != 0) markEdges(stack.items[first..], edges);
            continue;
        }
        const first = stack.items.len;
        try appendExtraEdges(ast, node, &stack, allocator);
        // collectReferences visits extra edges after the structural children,
        // in source order. Here the stack pops the last entry first.
        if (keep_identifiers) std.mem.reverse(NodeIndex, stack.items[first..]);
        markEdges(stack.items[first..], only_use);
        const structural = stack.items.len;
        var it = ast_walk.children(ast, node);
        while (it.next()) |child| {
            if (child.isNone()) continue;
            // Extra use-only edges have no bearing on statement ownership.
            if (valid_positions and is_new)
                valid_positions = inheritPositions(positions.?, ast, raw, &.{child});
            const unused: u32 = if (acceptChild(ast, node, it.cursor - 1, child)) 0 else no_use;
            try stack.append(allocator, @fromBackingInt(@backingInt(child) | edges | unused));
        }
        std.mem.reverse(NodeIndex, stack.items[structural..]);
    }
    if (keep_identifiers) result.identifiers = try identifiers.toOwnedSlice(allocator);
    result.nodes = try nodes.toOwnedSlice(allocator);
    if (valid_positions) {
        result.positions = positions;
        positions = null;
    }
    return result;
}

/// The result of an earlier walk, when it still holds for `root`. Whoever keeps one does not change
/// the edges of the tree meanwhile, and builds with safety look if that is true.
pub fn knownProgram(allocator: std.mem.Allocator, ast: *const Ast, root: NodeIndex, earlier: ?*const Program) error{OutOfMemory}!?*const Program {
    const program = earlier orelse return null;
    if (program.root != root or program.reachable.values.len != ast.nodes.items.len) return null;
    if (std.debug.runtime_safety) {
        var current = try collectProgram(allocator, ast, root);
        defer current.deinit(allocator);
        std.debug.assert(std.mem.eql(u32, program.nodes, current.nodes) and program.uses.present.eql(current.uses.present));
    }
    return program;
}

pub fn reuseProgram(allocator: std.mem.Allocator, ast: *const Ast, root: NodeIndex, earlier: ?*const Program) error{OutOfMemory}!Program {
    if (try knownProgram(allocator, ast, root, earlier)) |program| return program.*;
    return collectProgram(allocator, ast, root);
}

fn markEdges(entries: []NodeIndex, bits: u32) void {
    for (entries) |*entry| entry.* = @fromBackingInt(@backingInt(entry.*) | bits);
}

const Boundaries = enum { all, heritage_members, heritage_evaluation };

fn collectReferences(allocator: std.mem.Allocator, ast: *const Ast, root: NodeIndex, boundaries: Boundaries) error{OutOfMemory}![]NodeIndex {
    if (!root.isNone() and @backingInt(root) < ast.nodes.items.len and ast.getNode(root).tag == .program) {
        var visited: ast_walk.NodeMap(void) = .empty;
        defer visited.deinit(allocator);
        try visited.ensureNodes(allocator, ast.nodes.items.len);
        return collectUnvisited(allocator, ast, root, boundaries, &visited, .{});
    }
    // Only subtree nodes enter this map. Repeating this walk for many loops
    // must not clear arrays proportional to the entire transformed AST.
    var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer visited.deinit(allocator);
    return collectUnvisited(allocator, ast, root, boundaries, &visited, .{});
}

/// How to get from a node to the root of the walk that has met it.
pub const WaysUp = struct {
    /// By node: its parent, or one of the two marks.
    parents: []u32,
    /// By node: its place in the program or block that is its parent.
    places: []u32,

    /// The walk has not met the node.
    pub const unknown = std.math.maxInt(u32);
    /// The node has several parents, or hangs on one by an edge that other walks do not know.
    pub const unclear = unknown - 1;

    pub fn init(allocator: std.mem.Allocator, node_count: usize) error{OutOfMemory}!WaysUp {
        const parents = try allocator.alloc(u32, node_count);
        errdefer allocator.free(parents);
        @memset(parents, unknown);
        return .{ .parents = parents, .places = try allocator.alloc(u32, node_count) };
    }

    pub fn deinit(self: *WaysUp, allocator: std.mem.Allocator) void {
        allocator.free(self.parents);
        allocator.free(self.places);
    }

    fn note(self: *WaysUp, child: NodeIndex, parent: u32) void {
        const raw = @backingInt(child);
        if (raw >= self.parents.len) return;
        const known = &self.parents[raw];
        known.* = if (known.* == unknown or known.* == parent) parent else unclear;
    }

    fn noteStatements(self: *WaysUp, statements: []const u32, parent: u32) void {
        for (statements, 0..) |raw, place| {
            if (raw >= self.parents.len) continue;
            // The same statement twice in a list has no single place.
            self.parents[raw] = if (self.parents[raw] == unknown) parent else unclear;
            self.places[raw] = @intCast(place);
        }
    }
};

/// The references by one of these names, in the order of `collectIdentifierReferences`.
pub fn collectNamedReferences(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    names: []const []const u8,
    ways: *WaysUp,
) error{OutOfMemory}![]NodeIndex {
    var visited: ast_walk.NodeMap(void) = .empty;
    defer visited.deinit(allocator);
    try visited.ensureNodes(allocator, ast.nodes.items.len);
    return collectUnvisited(allocator, ast, root, .all, &visited, .{ .names = names, .ways = ways });
}

const Request = struct {
    /// Null: all of them.
    names: ?[]const []const u8 = null,
    ways: ?*WaysUp = null,

    fn wants(self: Request, ast: *const Ast, node: Node) bool {
        const name = ast.getText(node.data.string_ref);
        for (self.names orelse return true) |wanted| if (std.mem.eql(u8, name, wanted)) return true;
        return false;
    }
};

fn collectUnvisited(allocator: std.mem.Allocator, ast: *const Ast, root: NodeIndex, boundaries: Boundaries, visited: anytype, request: Request) error{OutOfMemory}![]NodeIndex {
    var result: std.ArrayList(NodeIndex) = .empty;
    errdefer result.deinit(allocator);
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(allocator);
    var children: std.ArrayList(NodeIndex) = .empty;
    defer children.deinit(allocator);
    try stack.append(allocator, root);

    while (stack.pop()) |idx| {
        if (idx.isNone() or @backingInt(idx) >= ast.nodes.items.len) continue;
        const raw: u32 = @backingInt(idx);
        if ((try visited.getOrPut(allocator, raw)).found_existing) continue;
        const node = ast.nodes.items[raw];
        if (boundaries != .all) switch (node.tag) {
            .class_declaration, .class_expression => {
                if (boundaries == .heritage_members) try result.append(allocator, idx);
                continue;
            },
            .function_declaration, .function_expression, .arrow_function_expression => continue,
            else => {},
        };
        if (isUse(node.tag) and request.wants(ast, node)) try result.append(allocator, idx);
        if (endsSearch(ast, node)) continue;

        const has_statements = node.tag == .program or node.tag == .block_statement;
        if (request.ways) |ways| if (has_statements) {
            const list = node.data.list;
            const extras = ast.extra_data.items;
            const start = @min(list.start, extras.len);
            ways.noteStatements(extras[start..@min(@as(usize, start) + list.len, extras.len)], raw);
        };
        if (hasOnlyUses(node.tag)) {
            const first = stack.items.len;
            try ast_walk.pushChildren(allocator, ast, node, &stack);
            if (request.ways) |ways| if (!has_statements) for (stack.items[first..]) |child| ways.note(child, raw);
            continue;
        }
        children.clearRetainingCapacity();
        var it = ast_walk.children(ast, node);
        while (it.next()) |child| {
            const slot = it.cursor - 1;
            if (acceptChild(ast, node, slot, child)) try children.append(allocator, child);
        }
        if (request.ways) |ways| if (!has_statements) for (children.items) |child| ways.note(child, raw);
        const own = children.items.len;
        try appendExtraEdges(ast, node, &children, allocator);
        if (request.ways) |ways| for (children.items[own..]) |child| {
            if (@backingInt(child) < ways.parents.len) ways.parents[@backingInt(child)] = WaysUp.unclear;
        };
        var i = children.items.len;
        while (i > 0) {
            i -= 1;
            try stack.append(allocator, children.items[i]);
        }
    }
    return result.toOwnedSlice(allocator);
}

fn isUse(tag: Node.Tag) bool {
    return tag == .identifier_reference or tag == .assignment_target_identifier;
}

/// Nothing below `node` uses a name at run time.
fn endsSearch(ast: *const Ast, node: Node) bool {
    return switch (node.tag) {
        .identifier_reference, .assignment_target_identifier, .import_declaration, .import_specifier, .export_all_declaration => true,
        .ts_module_declaration => node.data.binary.flags == 1,
        .ts_enum_declaration => node.data.extra + 3 >= ast.extra_data.items.len or ast.extra_data.items[node.data.extra + 3] != 0,
        else => isTypeOnly(node.tag),
    };
}

pub fn isTypeOnly(tag: Node.Tag) bool {
    return switch (tag) {
        .ts_type_reference,
        .ts_qualified_name,
        .ts_array_type,
        .ts_named_tuple_member,
        .ts_conditional_type,
        .ts_indexed_access_type,
        .ts_function_type,
        .ts_constructor_type,
        .ts_mapped_type,
        .ts_template_literal_type,
        .ts_infer_type,
        .ts_parenthesized_type,
        .ts_import_type,
        .ts_type_query,
        .ts_type_alias_declaration,
        .ts_interface_declaration,
        .ts_property_signature,
        .ts_method_signature,
        .ts_call_signature,
        .ts_construct_signature,
        .ts_index_signature,
        .ts_getter_signature,
        .ts_setter_signature,
        .ts_type_parameter,
        .ts_this_parameter,
        .ts_class_implements,
        .ts_type_predicate,
        .ts_external_module_reference,
        .ts_namespace_export_declaration,
        .ts_union_type,
        .ts_intersection_type,
        .ts_tuple_type,
        .ts_type_literal,
        .ts_interface_body,
        .ts_type_parameter_declaration,
        .ts_type_parameter_instantiation,
        .ts_optional_type,
        .ts_rest_type,
        .ts_type_operator,
        .ts_literal_type,
        .flow_type_reference,
        .flow_qualified_name,
        .flow_array_type,
        .flow_function_type,
        .flow_parenthesized_type,
        .flow_type_query,
        .flow_type_parameter,
        .flow_this_parameter,
        .flow_type_alias_declaration,
        .flow_opaque_type,
        .flow_interface_declaration,
        .flow_union_type,
        .flow_intersection_type,
        .flow_tuple_type,
        .flow_object_type,
        .flow_exact_object_type,
        .flow_type_parameter_declaration,
        .flow_type_parameter_instantiation,
        .flow_nullable_type,
        .flow_property_signature,
        .flow_object_spread_property,
        => true,
        else => false,
    };
}

fn isComputed(ast: *const Ast, idx: NodeIndex) bool {
    return !idx.isNone() and @backingInt(idx) < ast.nodes.items.len and
        ast.getNode(idx).tag == .computed_property_key;
}

/// The most frequent kinds that `acceptChild` takes every child of and that have no extra edges.
fn hasOnlyUses(tag: Node.Tag) bool {
    return switch (tag) {
        .program, .block_statement, .expression_statement, .return_statement, .if_statement, .variable_declaration, .variable_declarator, .call_expression, .binary_expression, .logical_expression, .assignment_expression, .conditional_expression, .unary_expression, .sequence_expression, .parenthesized_expression, .array_expression, .object_expression, .computed_member_expression, .function_declaration, .function_expression, .arrow_function_expression, .formal_parameters => true,
        else => false,
    };
}

fn acceptChild(ast: *const Ast, parent: Node, slot: u32, child: NodeIndex) bool {
    if (child.isNone() or @backingInt(child) >= ast.nodes.items.len) return false;
    return switch (parent.tag) {
        .object_property => slot != 0 or parent.data.binary.right.isNone() or isComputed(ast, child),
        .binding_property, .assignment_target_property_property => slot != 0 or isComputed(ast, child),
        // Shorthand target's left is the write; right is its default value.
        .assignment_target_property_identifier => true,
        .method_definition, .property_definition, .accessor_property => slot != 0 or isComputed(ast, child),
        .static_member_expression, .private_field_expression => slot != 1,
        .labeled_statement => slot != 0,
        .break_statement, .continue_statement => false,
        .jsx_attribute, .jsx_namespaced_name => slot != 0,
        .import_attribute => false,
        .export_specifier => slot == 0 and (parent.data.binary.flags & 1) == 0,
        .export_named_declaration => slot == 0,
        .ts_enum_member, .flow_enum_member => slot != 0,
        .ts_module_declaration => slot != 0 or ast.getNode(child).tag == .assignment_target_identifier,
        .ts_import_equals_declaration => slot != 0,
        else => true,
    };
}

fn appendExtraList(
    ast: *const Ast,
    e: u32,
    start_off: u32,
    len_off: u32,
    out: *std.ArrayList(NodeIndex),
    allocator: std.mem.Allocator,
) error{OutOfMemory}!void {
    const extra = ast.extra_data.items;
    if (e >= extra.len or start_off >= extra.len - e or len_off >= extra.len - e) return;
    const start = extra[e + start_off];
    const len = extra[e + len_off];
    if (start > extra.len or len > extra.len - start) return;
    for (extra[start .. start + len]) |raw| try out.append(allocator, @fromBackingInt(@intCast(raw)));
}

fn appendExtraEdges(
    ast: *const Ast,
    node: Node,
    out: *std.ArrayList(NodeIndex),
    allocator: std.mem.Allocator,
) error{OutOfMemory}!void {
    switch (node.tag) {
        .export_named_declaration => {
            const e = node.data.extra;
            const extra = ast.extra_data.items;
            // Re-exports have no local reference position. `children` omits
            // the specifier list, so add it only for `export {local}`.
            if (e < extra.len and extra.len - e >= 4 and
                @as(NodeIndex, @fromBackingInt(@intCast(extra[e + 3]))).isNone())
            {
                try appendExtraList(ast, e, 1, 2, out, allocator);
            }
        },
        .class_declaration, .class_expression => try appendExtraList(ast, node.data.extra, ast_mod.ClassExtra.deco_start, ast_mod.ClassExtra.deco_len, out, allocator),
        .method_definition => try appendExtraList(ast, node.data.extra, ast_mod.MethodExtra.deco_start, ast_mod.MethodExtra.deco_len, out, allocator),
        .property_definition, .accessor_property => try appendExtraList(ast, node.data.extra, ast_mod.PropertyExtra.deco_start, ast_mod.PropertyExtra.deco_len, out, allocator),
        .formal_parameter => try appendExtraList(ast, node.data.extra, ast_mod.FormalParameterExtra.deco_start, ast_mod.FormalParameterExtra.deco_len, out, allocator),
        else => {},
    }
}

const Scanner = @import("../lexer/scanner.zig").Scanner;
const Parser = @import("../parser/parser.zig").Parser;

test "#4819 reference walk: allocation failures propagate without leaks" {
    var scanner = try Scanner.init(std.testing.allocator, "const object = {staticKey: value, [key]: other};");
    defer scanner.deinit();
    var parser = Parser.init(std.testing.allocator, &scanner);
    defer parser.deinit();
    _ = try parser.parse();
    const root: NodeIndex = @fromBackingInt(@intCast(@as(u32, @intCast(parser.ast.nodes.items.len - 1))));
    const Check = struct {
        fn run(allocator: std.mem.Allocator, ast: *const Ast, subtree: NodeIndex) !void {
            const refs = try collectIdentifierReferences(allocator, ast, subtree);
            defer allocator.free(refs);
            try std.testing.expectEqual(@as(usize, 3), refs.len);
            var program = try collectOutputProgram(allocator, ast, subtree);
            try std.testing.expectEqualSlices(NodeIndex, refs, program.identifiers.?);
            defer program.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 3), program.uses.count());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{ &parser.ast, root });
}
const SemanticAnalyzer = @import("analyzer.zig").SemanticAnalyzer;

fn expectNamesWithMode(source: []const u8, expected: []const []const u8, flow: bool) !void {
    var scanner = try Scanner.init(std.testing.allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(std.testing.allocator, &scanner);
    defer parser.deinit();
    parser.is_flow = flow;
    parser.is_module = true;
    scanner.is_module = true;
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    const ast = &parser.ast;
    const root = ast.transformed_root orelse @as(NodeIndex, @fromBackingInt(@intCast(@as(u32, @intCast(ast.nodes.items.len - 1)))));
    const refs = try collectIdentifierReferences(std.testing.allocator, ast, root);
    defer std.testing.allocator.free(refs);
    try expectOneWalkFindsTheSame(ast, root, refs);
    try std.testing.expectEqual(expected.len, refs.len);
    var found = try std.testing.allocator.alloc(bool, expected.len);
    defer std.testing.allocator.free(found);
    @memset(found, false);
    for (refs) |idx| {
        const name = ast.identifierNameText(ast.getNode(idx));
        var matched = false;
        for (expected, 0..) |want, i| {
            if (!found[i] and std.mem.eql(u8, name, want)) {
                found[i] = true;
                matched = true;
                break;
            }
        }
        if (!matched) {
            std.debug.print("unexpected reference {s} in {s}\n", .{ name, source });
            return error.UnexpectedReference;
        }
    }
}

fn expectOneWalkFindsTheSame(ast: *const Ast, root: NodeIndex, refs: []const NodeIndex) !void {
    const allocator = std.testing.allocator;
    var program = try collectOutputProgram(allocator, ast, root);
    defer program.deinit(allocator);
    if (program.positions) |cached| {
        const expected = try coordinates.collect(allocator, ast, root);
        defer allocator.free(expected);
        try std.testing.expectEqualDeep(expected, cached);
    }
    try std.testing.expectEqualSlices(NodeIndex, refs, program.identifiers.?);
    const nodes = try ast_walk.collectReachableNodeIndicesFrom(allocator, ast, root);
    defer allocator.free(nodes);
    try std.testing.expectEqualSlices(u32, nodes, program.nodes);
    try std.testing.expectEqual(nodes.len, program.reachable.count());
    for (nodes) |raw| try std.testing.expect(program.reachable.contains(raw));
    var tags: usize = 0;
    for (nodes) |raw| if (ast.nodes.items[raw].tag == .jsx_identifier) {
        try std.testing.expect(program.uses.contains(raw));
        tags += 1;
    };
    for (refs) |node| try std.testing.expect(program.uses.contains(@backingInt(node)));
    try std.testing.expectEqual(refs.len + tags, program.uses.count());
}

fn expectNames(source: []const u8, expected: []const []const u8) !void {
    return expectNamesWithMode(source, expected, false);
}

fn expectFlowNames(source: []const u8, expected: []const []const u8) !void {
    return expectNamesWithMode(source, expected, true);
}

test "#4819 reference walk: shorthand, static and shared key/value" {
    try expectNames("const o = {x}; const p = {x: y};", &.{ "x", "y" });

    var scanner = try Scanner.init(std.testing.allocator, "const o = {x: y};");
    defer scanner.deinit();
    var parser = Parser.init(std.testing.allocator, &scanner);
    defer parser.deinit();
    _ = try parser.parse();
    for (parser.ast.nodes.items) |*node| {
        if (node.tag == .object_property) {
            node.data.binary.right = node.data.binary.left;
            break;
        }
    }
    const ast = &parser.ast;
    const root: NodeIndex = @fromBackingInt(@intCast(@as(u32, @intCast(ast.nodes.items.len - 1))));
    const refs = try collectIdentifierReferences(std.testing.allocator, ast, root);
    defer std.testing.allocator.free(refs);
    try std.testing.expectEqual(@as(usize, 1), refs.len);
    try std.testing.expectEqualStrings("x", ast.identifierNameText(ast.getNode(refs[0])));

    // Two eligible edges to the same leaf still represent one Reference.
    var scanner2 = try Scanner.init(std.testing.allocator, "a + b;");
    defer scanner2.deinit();
    var parser2 = Parser.init(std.testing.allocator, &scanner2);
    defer parser2.deinit();
    _ = try parser2.parse();
    for (parser2.ast.nodes.items) |*node| {
        if (node.tag == .binary_expression) {
            node.data.binary.right = node.data.binary.left;
            break;
        }
    }
    const root2: NodeIndex = @fromBackingInt(@intCast(@as(u32, @intCast(parser2.ast.nodes.items.len - 1))));
    const repeated = try collectIdentifierReferences(std.testing.allocator, &parser2.ast, root2);
    defer std.testing.allocator.free(repeated);
    try std.testing.expectEqual(@as(usize, 1), repeated.len);
}

test "#4819 reference walk: computed keys and assignment writes" {
    try expectNames("const {[key]: local = fallback} = input;", &.{ "key", "fallback", "input" });
    try expectNames("const {staticKey: local = fallback} = input;", &.{ "fallback", "input" });
    try expectNames("({[key]: target = fallback} = input);", &.{ "key", "target", "fallback", "input" });
    try expectNames("({target = fallback} = input);", &.{ "target", "fallback", "input" });
    try expectNames("[first, ...rest] = input;", &.{ "first", "rest", "input" });

    var scanner = try Scanner.init(std.testing.allocator, "[first] = input;");
    defer scanner.deinit();
    var parser = Parser.init(std.testing.allocator, &scanner);
    defer parser.deinit();
    _ = try parser.parse();
    const ast = &parser.ast;
    const root: NodeIndex = @fromBackingInt(@intCast(@as(u32, @intCast(ast.nodes.items.len - 1))));
    const refs = try collectIdentifierReferences(std.testing.allocator, ast, root);
    defer std.testing.allocator.free(refs);
    var saw_write = false;
    for (refs) |idx| {
        if (ast.getNode(idx).tag == .assignment_target_identifier) saw_write = true;
    }
    try std.testing.expect(saw_write);
}

test "output reference walk preserves the order of multiple decorator and export edges" {
    try expectNames("@first @second class C { @one @two [key]() { return read; } }", &.{ "first", "second", "one", "two", "key", "read" });
    try expectNames("export { a as x, b as y, c as z };", &.{ "a", "b", "c" });
}

test "#4819 reference walk: decorators and nested closures" {
    try expectNames("@dec class C { @member [key] = init; }", &.{ "dec", "member", "key", "init" });
    try expectNames("class C { @methodDec [methodKey]() { return bodyRef; } }", &.{ "methodDec", "methodKey", "bodyRef" });
    try expectNames("function outer(a = fallback) { return () => a + captured; }", &.{ "fallback", "a", "captured" });
}

test "#4819 reference walk: exports, labels and members" {
    try expectNames("const local = 1; export {local as exported};", &.{"local"});
    try expectNames("export {remote as alias} from 'mod';", &.{});
    try expectNames("import {remote as local} from 'mod'; local;", &.{"local"});
    try expectNames("export {type TypeName, value as exported};", &.{"value"});
    try expectNames("label: while (condition) { break label; }", &.{"condition"});
    try expectNames("object.property; object[key];", &.{ "object", "object", "key" });
}

test "#4819 reference walk: type-only and runtime enum initializer" {
    try expectNames("const result = value as TypeName;", &.{"value"});
    try expectNames("const result = value satisfies TypeName;", &.{"value"});
    try expectNames("const result = maybe!;", &.{"maybe"});
    try expectNames("const result = <TypeName>value;", &.{"value"});
    try expectFlowNames("const result = (value: TypeName);", &.{"value"});
    try expectNames("enum E { A = init }", &.{"init"});
    try expectNames("const enum E { A = erased }", &.{});
    try expectNames("declare enum Ghost { A = erased } const live = actual;", &.{"actual"});
    try expectNames("namespace Outer { export declare enum Ghost { A = ghost } const live = actual; }", &.{"actual"});
    try expectNames("namespace Outer { export declare const enum Hidden { A = erased } const live = actual; }", &.{"actual"});
    try expectNames("export type { TypeName };", &.{});
    try expectNames("declare namespace Hidden { export const fake = ghost; } const live = actual;", &.{"actual"});
    try expectNames("namespace Live { const nested = actual; }", &.{"actual"});
    try expectNames("namespace Outer { export declare const fake: TypeName; const live = actual; }", &.{"actual"});
    try expectNames("namespace Outer { export declare namespace Hidden { export const fake = ghost; } const live = actual; }", &.{"actual"});
}

test "#4819 reference walk: original Flow match subject, value patterns, guard and body" {
    try expectFlowNames(
        "const out = match (subject) { valuePattern if (guardRef) => bodyRef, _ => fallbackRef };",
        &.{ "subject", "valuePattern", "guardRef", "bodyRef", "fallbackRef" },
    );
    try expectFlowNames(
        "const out = match (subject) { Choice.Member => bodyRef, _ => fallbackRef };",
        &.{ "subject", "Choice", "bodyRef", "fallbackRef" },
    );
    try expectFlowNames(
        "const out = match (subject) { Choice[computed] => bodyRef, _ => fallbackRef };",
        &.{ "subject", "Choice", "computed", "bodyRef", "fallbackRef" },
    );
}

test "#4819 reference walk: value Reference node set matches analyzer on resolved loop-like body" {
    const source =
        \\const key = 'k', fallback = 1, sourceValue = {}, outer = 2;
        \\let target = 0;
        \\function f(param = fallback) {
        \\  const {[key]: local = param} = sourceValue;
        \\  ({[key]: target = fallback} = sourceValue);
        \\  return () => local + target + outer;
        \\}
    ;
    const allocator = std.testing.allocator;
    var scanner = try Scanner.init(allocator, source);
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    defer parser.deinit();
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    const ast = &parser.ast;
    const root: NodeIndex = @fromBackingInt(@intCast(@as(u32, @intCast(ast.nodes.items.len - 1))));
    const positions = try collectIdentifierReferences(allocator, ast, root);
    defer allocator.free(positions);

    var walked: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer walked.deinit(allocator);
    for (positions) |idx| try walked.put(allocator, @backingInt(idx), {});
    try std.testing.expect(walked.count() >= 9);

    var analyzed: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer analyzed.deinit(allocator);
    for (analyzer.references.items) |ref| {
        if (!ref.isValueUse() or ref.node_index.isNone()) continue;
        const raw: u32 = @backingInt(ref.node_index);
        if (raw >= ast.nodes.items.len) continue;
        const tag = ast.nodes.items[raw].tag;
        if (tag != .identifier_reference and tag != .assignment_target_identifier) continue;
        try analyzed.put(allocator, raw, {});
    }

    try std.testing.expectEqual(analyzed.count(), walked.count());
    var it = walked.keyIterator();
    while (it.next()) |raw| {
        if (!analyzed.contains(raw.*)) {
            std.debug.print("walker-only node {d}: {s}\n", .{ raw.*, ast.identifierNameText(ast.nodes.items[raw.*]) });
            return error.WalkerAnalyzerMismatch;
        }
    }
}

test "reference walk skips child checks only for leaves and kinds without slot rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(a,
        \\import { q as r } from "x"; export { r as s }; label: for (const { a: b = 1, ...c } of [1, , ...r]) { if (b) continue label; else break; }
        \\@r class K extends r { #p = 1; [r]() { return this.#p + super.x; } @r get y() { return new.target; } static { r(); } }
        \\const f = (x = r, { y }) => (x, y), g = async function* n(...z) { yield* z?.[r]?.(f); }; r.a.b = !f ? `${f}` : (g && r) || typeof f;
        \\enum E { A = 1, B = A } namespace N { export const v = { r, [f]: g, m() {}, "k": r }; } switch (f) { case r: default: throw g; }
    );
    var parser = @import("../parser/parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    const ast = &parser.ast;
    var seen: usize = 0;
    for (ast.nodes.items) |node| {
        if (node.tag.dataKind() == .leaf) {
            var leaf = ast_walk.children(ast, node);
            try std.testing.expect(leaf.next() == null);
        } else if (hasOnlyUses(node.tag)) {
            seen += 1;
        } else continue;
        var it = ast_walk.children(ast, node);
        while (it.next()) |child| {
            const slot = it.cursor - 1;
            if (!child.isNone()) try std.testing.expect(acceptChild(ast, node, slot, child));
        }
        var extra: std.ArrayList(NodeIndex) = .empty;
        try appendExtraEdges(ast, node, &extra, a);
        try std.testing.expectEqual(@as(usize, 0), extra.items.len);
    }
    try std.testing.expect(seen > 40);
}

test "reference walk preserves block slots, holes and shared children within a statement" {
    const a = std.testing.allocator;
    var ast = Ast.init(a, "");
    defer ast.deinit();
    const id = try ast.addNode(.{ .tag = .identifier_reference, .span = .{ .start = 0, .end = 0 }, .data = .{ .none = 0 } });
    const pair = try ast.addBinaryNode(.binary_expression, ast.getNode(id).span, id, id, 0);
    const block = try ast.addListNode(.block_statement, ast.getNode(id).span, try ast.addNodeList(&.{ .none, pair }));
    const root = try ast.addListNode(.program, ast.getNode(id).span, try ast.addNodeList(&.{ .none, .none, block }));
    var output = try collectOutputProgram(a, &ast, root);
    defer output.deinit(a);
    const context = output.positions.?[@backingInt(id)].?;
    try std.testing.expectEqual(@as(u32, 2), context.stmt_idx);
    try std.testing.expectEqual(@as(u32, 1), context.scope_stmt_idx);
    const expected = try coordinates.collect(a, &ast, root);
    defer a.free(expected);
    try std.testing.expectEqualDeep(expected, output.positions.?);
    var plain = try collectProgram(a, &ast, root);
    defer plain.deinit(a);
    try std.testing.expect(plain.positions == null);
}

test "reference walk leaves ambiguous and invalid statement lists to the validating collector" {
    const a = std.testing.allocator;
    var ast = Ast.init(a, "");
    defer ast.deinit();
    const id = try ast.addNode(.{ .tag = .identifier_reference, .span = .{ .start = 0, .end = 0 }, .data = .{ .none = 0 } });
    const root = try ast.addListNode(.program, ast.getNode(id).span, try ast.addNodeList(&.{ id, id }));
    {
        var output = try collectOutputProgram(a, &ast, root);
        defer output.deinit(a);
        try std.testing.expect(output.positions == null);
        try std.testing.expectError(error.AmbiguousStatementContext, coordinates.collect(a, &ast, root));
    }
    ast.nodes.items[@backingInt(root)].data.list.len += 1;
    var output = try collectOutputProgram(a, &ast, root);
    defer output.deinit(a);
    try std.testing.expect(output.positions == null);
    try std.testing.expectError(error.InvalidStatementList, coordinates.collect(a, &ast, root));
}
