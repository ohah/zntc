//! The names that Node gives to a CommonJS file. The bundle wraps such a file in a function with
//! `module` and `exports`, and turns `require("…")` into a call of the other file, so what the file
//! asks about them is known: `typeof require` is "function" there, also where the output has no
//! `require`. A read of `require` itself then has to find something, and goes to a helper.

const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const Ast = ast_mod.Ast;
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Kind = @import("../lexer/token.zig").Kind;
const es_helpers = @import("es_helpers.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const define_mod = @import("transformer/define.zig");
const Transformer = @import("transformer.zig").Transformer;
const Error = Transformer.Error;

pub const HELPER = "__runtimeRequire";

pub const HostNames = struct {
    /// `typeof require` is "function".
    require: bool = false,
    /// The file has its own `module` and `exports`, and no AMD loader: `define` is none of its names.
    module: bool = false,
    /// The output has no `require` that a read could use.
    needs_helper: bool = false,
    /// Only for the options of a whole build: React Native gives `require` to ES modules, too.
    to_every_file: bool = false,

    pub const File = struct {
        /// Node runs it as an ES module, which has none of the names.
        is_node_esm: bool,
        is_commonjs: bool,
        is_runtime: bool,
    };

    pub fn ofFile(build: HostNames, file: File) HostNames {
        if (!build.require or file.is_runtime) return .{};
        const has_require = !file.is_node_esm or build.to_every_file;
        return .{
            .require = has_require,
            .module = file.is_commonjs,
            .needs_helper = has_require and build.needs_helper,
        };
    }

    fn typeOf(self: HostNames, name: Name) ?[]const u8 {
        return switch (name) {
            .require => if (self.require) "\"function\"" else null,
            .module, .exports => if (self.module) "\"object\"" else null,
            .define => if (self.module) "\"undefined\"" else null,
        };
    }
};

const Name = enum { require, module, exports, define };

fn nameOf(ast: *const Ast, index: NodeIndex) ?Name {
    if (index.isNone() or @backingInt(index) >= ast.nodes.items.len) return null;
    const node = ast.getNode(index);
    if (node.tag != .identifier_reference and node.tag != .assignment_target_identifier) return null;
    return std.meta.stringToEnum(Name, ast.getText(node.span));
}

fn typeofOperand(ast: *const Ast, node: Node) ?NodeIndex {
    if (node.tag != .unary_expression or !ast.hasExtra(node.data.extra, 1)) return null;
    if (@as(Kind, @fromBackingInt(@intCast(ast.readExtra(node.data.extra, 1) & 0xff))) != .kw_typeof) return null;
    return es_helpers.unwrapTransparentWrappersAst(ast, ast.readExtraNode(node.data.extra, 0));
}

/// `require("./x")` and `require.context(…)` are imports, not reads of a function.
fn importCallee(ast: *const Ast, node: Node) ?NodeIndex {
    if (node.tag != .call_expression or !ast.hasExtra(node.data.extra, 2)) return null;
    const callee = ast.readExtraNode(node.data.extra, 0);
    if (callee.isNone()) return null;
    const target = ast.getNode(callee);
    if (target.tag == .static_member_expression) {
        if (!std.mem.eql(u8, ast.getText(ast.getNode(ast.readExtraNode(target.data.extra, 1)).span), "context")) return null;
        const object = ast.readExtraNode(target.data.extra, 0);
        return if (nameOf(ast, object) == .require) object else null;
    }
    if (nameOf(ast, callee) != .require or ast.readExtra(node.data.extra, 2) != 1) return null;
    const argument = ast.readExtraNode(ast.readExtra(node.data.extra, 1), 0);
    return if (ast.getNode(argument).tag == .string_literal) callee else null;
}

/// Whether the transform has something to do here. May be true for a name that is not read.
pub fn isUsed(ast: *const Ast, host: HostNames, free_names: *const std.StringHashMapUnmanaged(void)) bool {
    var asked: std.EnumSet(Name) = .empty;
    for (std.enums.values(Name)) |name| {
        if (host.typeOf(name) != null and free_names.contains(@tagName(name))) asked.insert(name);
    }
    if (asked.count() == 0) return false;
    // Nearly every CommonJS file calls `require`, and hardly any reads it.
    var reads: usize = 0;
    var imports: usize = 0;
    for (ast.nodes.items, 0..) |node, raw| {
        if (typeofOperand(ast, node)) |operand| if (nameOf(ast, operand)) |name| if (asked.contains(name)) return true;
        if (!host.needs_helper) continue;
        if (nameOf(ast, @fromBackingInt(@intCast(raw))) == .require) reads += 1;
        if (importCallee(ast, node) != null) imports += 1;
    }
    return reads > imports;
}

/// Whether the program reads `require` as a value, for an output that declares one.
pub fn readsRequireIn(ast: *const Ast, symbol_ids: []const ?u32) bool {
    // Only the program counts: what a transform replaced is still in the tree.
    const reachable = ast_walk.collectReachableNodeIndices(ast.allocator, ast) catch return true;
    defer ast.allocator.free(reachable);
    var reads: usize = 0;
    var others: usize = 0;
    for (reachable) |raw| {
        const node = ast.nodes.items[raw];
        if (nameOf(ast, @fromBackingInt(raw)) == .require and (raw >= symbol_ids.len or symbol_ids[raw] == null)) reads += 1;
        const other = importCallee(ast, node) orelse typeofOperand(ast, node) orelse propertyName(ast, node) orelse continue;
        if (nameOf(ast, other) == .require and (@backingInt(other) >= symbol_ids.len or symbol_ids[@backingInt(other)] == null)) others += 1;
    }
    return reads > others;
}

fn propertyName(ast: *const Ast, node: Node) ?NodeIndex {
    return if (node.tag == .static_member_expression) ast.readExtraNode(node.data.extra, 1) else null;
}

/// What the file does with the names besides asking for their types. Collected at the first use.
pub const Uses = struct {
    /// A value of its own can have any type.
    written: std.EnumSet(Name) = .empty,
    import_callees: std.DynamicBitSet,

    fn collect(self: *Transformer) Error!Uses {
        const ast = self.ast;
        const count = self.parser_node_count;
        var uses: Uses = .{ .import_callees = try .initEmpty(self.allocator, count) };
        errdefer uses.import_callees.deinit();
        for (ast.nodes.items[0..count]) |node| {
            if (importCallee(ast, node)) |callee| uses.import_callees.set(@backingInt(callee));
            const target: NodeIndex = switch (node.tag) {
                .assignment_expression => node.data.binary.left,
                .update_expression => ast.readExtraNode(node.data.extra, 0),
                else => continue,
            };
            const inner = es_helpers.unwrapTransparentWrappersAst(ast, target);
            if (nameOf(ast, inner)) |name| if (self.getSymbolIdAt(inner) == null) uses.written.insert(name);
        }
        return uses;
    }

    pub fn deinit(self: *Uses) void {
        self.import_callees.deinit();
    }
};

fn isHostName(self: *Transformer, index: NodeIndex, name: Name) Error!bool {
    const free_names = self.unresolved_references orelse return false;
    if (self.getSymbolIdAt(index) != null or !free_names.contains(@tagName(name)) or self.with_statement_depth > 0) return false;
    if (self.host_name_uses == null) self.host_name_uses = try Uses.collect(self);
    return !self.host_name_uses.?.written.contains(name);
}

/// Whether `index` reads the `require` of the file and has to read the helper instead.
pub fn readsRequire(self: *Transformer, index: NodeIndex) Error!bool {
    if (!self.options.host_names.needs_helper or nameOf(self.ast, index) != .require) return false;
    if (self.ast.getNode(index).tag != .identifier_reference or !try isHostName(self, index, .require)) return false;
    const callees = &self.host_name_uses.?.import_callees;
    if (@backingInt(index) < callees.capacity() and callees.isSet(@backingInt(index))) return false;
    return define_mod.readsValue(self, index);
}

/// The node for `typeof require` and the like, or for a read of `require`. Null for all others.
pub fn replace(self: *Transformer, index: NodeIndex, node: Node) Error!?NodeIndex {
    if (typeofOperand(self.ast, node)) |operand| {
        const name = nameOf(self.ast, operand) orelse return null;
        const text = self.options.host_names.typeOf(name) orelse return null;
        if (!try isHostName(self, operand, name)) return null;
        try self.removeSemanticReference(operand);
        const span = try self.ast.addString(text);
        return try self.ast.addNode(.{ .tag = .string_literal, .span = span, .data = .{ .string_ref = span } });
    }
    if (node.tag != .identifier_reference or !try readsRequire(self, index)) return null;
    try self.removeSemanticReference(index);
    self.runtime_helpers.runtime_require = true;
    return try es_helpers.makeRuntimeHelperRef(self, HELPER);
}
