//! From which point of a body on can the functions inside it run?
//!
//! A function expression cannot run before the body reaches it, and neither can a class.
//! A function declaration can run as soon as something that uses its name does. Reads of a
//! variable from a function that only runs after the declaration of that variable need no
//! check: `const [x, set] = useState(); return <B onPress={() => set(1)} />`.
const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const scope_mod = @import("../semantic/scope.zig");
const symbol_mod = @import("../semantic/symbol.zig");
const NodeIndex = ast_mod.NodeIndex;
const ScopeId = scope_mod.ScopeId;

/// The function may run at any time.
const UNKNOWN: u32 = 0;
/// Nothing calls the function.
const NEVER: u32 = std.math.maxInt(u32);

pub const CallOrder = struct {
    allocator: std.mem.Allocator,
    ast: *const ast_mod.Ast,
    scopes: []const scope_mod.Scope,
    symbols: []const symbol_mod.Symbol,
    symbol_ids: []const ?u32,
    references: []const symbol_mod.Reference,
    /// The function or class that opens a scope.
    owners: std.AutoHashMapUnmanaged(u32, NodeIndex) = .empty,
    /// Other scripts share the top level of a file that is not bundled.
    shared_top_level: bool,
    jsx_callees: [2][]const u8,
    /// The uses of each function declaration, as indices into `references`.
    uses: std.AutoHashMapUnmanaged(u32, std.ArrayListUnmanaged(u32)) = .empty,
    declarations: std.AutoHashMapUnmanaged(NodeIndex, u32) = .empty,

    /// `allocator` is an arena; nothing is freed here.
    pub fn init(allocator: std.mem.Allocator, transformer: anytype) !CallOrder {
        var self: CallOrder = .{
            .allocator = allocator,
            .ast = transformer.ast,
            .scopes = transformer.scopes,
            .symbols = transformer.symbols,
            .symbol_ids = transformer.symbol_ids.items,
            .references = transformer.references,
            .shared_top_level = !transformer.options.emit_runtime_helper_imports,
            .jsx_callees = .{ transformer.options.jsx_factory, transformer.options.jsx_fragment },
        };
        for (0..transformer.parser_node_count) |raw| {
            switch (self.ast.nodes.items[raw].tag) {
                .function_declaration,
                .function_expression,
                .arrow_function_expression,
                .method_definition,
                .class_declaration,
                .class_expression,
                => {},
                else => continue,
            }
            const scope = transformer.scope_owner_map.get(@intCast(raw)) orelse continue;
            try self.owners.put(allocator, scope, @fromBackingInt(@as(u32, @intCast(raw))));
        }
        for (self.references, 0..) |reference, index| {
            if (reference.symbol_id.isNone() or !reference.isValueUse()) continue;
            const symbol = @backingInt(reference.symbol_id);
            if (symbol >= self.symbols.len or !self.symbols[symbol].kind.declFlags().is_function) continue;
            const uses = try self.uses.getOrPut(allocator, symbol);
            if (!uses.found_existing) uses.value_ptr.* = .empty;
            try uses.value_ptr.append(allocator, @intCast(index));
        }
        return self;
    }

    /// The first position in the body `execution` from which code in `scope`, a scope of a
    /// function inside that body, can run.
    pub fn firstRun(self: *CallOrder, scope: ScopeId, execution: u32) !u32 {
        const owner = self.outermostOwner(scope, execution) orelse return UNKNOWN;
        const node = self.ast.getNode(owner);
        if (node.tag != .function_declaration) return node.span.start;
        if (self.declarations.get(owner)) |known| return known;
        const first = try self.firstCall(owner, execution);
        try self.declarations.put(self.allocator, owner, first);
        return first;
    }

    fn outermostOwner(self: *const CallOrder, scope: ScopeId, execution: u32) ?NodeIndex {
        var unit = scope_mod.enclosingExecUnit(self.scopes, scope) orelse return null;
        for (0..self.scopes.len) |_| {
            const outer = scope_mod.enclosingExecUnit(self.scopes, self.scopes[unit].parent) orelse return null;
            if (outer == execution) return self.owners.get(unit);
            if (outer == unit) return null;
            unit = outer;
        }
        return null;
    }

    /// Follows the uses of a declaration, also through the declarations that use it.
    fn firstCall(self: *const CallOrder, declaration: NodeIndex, execution: u32) !u32 {
        var first = NEVER;
        var seen: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty;
        var pending: std.ArrayListUnmanaged(NodeIndex) = .empty;
        try seen.put(self.allocator, declaration, {});
        try pending.append(self.allocator, declaration);
        while (pending.pop()) |current| {
            const name = self.ast.readExtraNode(self.ast.getNode(current).data.extra, ast_mod.FunctionExtra.name);
            if (name.isNone() or @backingInt(name) >= self.symbol_ids.len) return UNKNOWN;
            const symbol_index = self.symbol_ids[@backingInt(name)] orelse return UNKNOWN;
            if (symbol_index >= self.symbols.len) return UNKNOWN;
            const symbol = self.symbols[symbol_index];
            if (!symbol.kind.declFlags().is_function or symbol.isExported()) return UNKNOWN;
            // JSX calls these two without a reference in the source.
            for (self.jsx_callees) |callee| if (std.mem.eql(u8, self.ast.getText(self.ast.getNode(name).span), callee)) return UNKNOWN;
            if (symbol.scope_id.isNone() or symbol.scope_id.toIndex() >= self.scopes.len) return UNKNOWN;
            const home = self.scopes[symbol.scope_id.toIndex()];
            switch (home.kind) {
                .function, .module => {},
                // Sloppy code also has a `var` of that name around the block.
                .block, .switch_block, .catch_clause => if (!home.is_strict) return UNKNOWN,
                .global => if (self.shared_top_level) return UNKNOWN,
                .class_body, .class_static_block => return UNKNOWN,
            }
            const uses = self.uses.get(symbol_index) orelse continue;
            for (uses.items) |index| {
                const use = self.references[index];
                if (use.node_index.isNone()) return UNKNOWN;
                const unit = scope_mod.enclosingExecUnit(self.scopes, use.scope_id) orelse return UNKNOWN;
                if (unit == execution) {
                    first = @min(first, self.ast.getNode(use.node_index).span.start);
                    continue;
                }
                const owner = self.outermostOwner(use.scope_id, execution) orelse return UNKNOWN;
                const node = self.ast.getNode(owner);
                if (node.tag != .function_declaration) {
                    first = @min(first, node.span.start);
                } else if (!(try seen.getOrPut(self.allocator, owner)).found_existing) {
                    try pending.append(self.allocator, owner);
                }
            }
        }
        return first;
    }
};
