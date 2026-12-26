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
const Span = @import("../lexer/token.zig").Span;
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
    /// The output is an ES module for Node. That has `__filename` and `__dirname` in `import.meta`.
    paths_in_meta: bool = false,
    /// What `require.main === module` asks, for the options of a build in an entry.
    main: Main = .unknown,

    /// `module` is the object of the wrapper, so the comparison is never true as it stands.
    pub const Main = enum {
        unknown,
        /// Node never starts a file that others load.
        never,
        /// The output is a CommonJS file for Node.
        commonjs,
        /// The output is an ES module for Node.
        esm,
    };

    pub const File = struct {
        /// Node runs it as an ES module, which has none of the names.
        is_node_esm: bool,
        is_commonjs: bool,
        is_runtime: bool,
        is_entry: bool,
    };

    pub fn ofFile(build: HostNames, file: File) HostNames {
        if (!build.require or file.is_runtime) return .{};
        const has_require = !file.is_node_esm or build.to_every_file;
        return .{
            .require = has_require,
            .module = file.is_commonjs,
            .needs_helper = has_require and build.needs_helper,
            .paths_in_meta = has_require and build.paths_in_meta,
            .main = if (!file.is_commonjs) .unknown else if (file.is_entry) build.main else .never,
        };
    }

    fn typeOf(self: HostNames, name: Name) ?[]const u8 {
        return switch (name) {
            .require => if (self.require) "\"function\"" else null,
            .module, .exports => if (self.module) "\"object\"" else null,
            .define => if (self.module) "\"undefined\"" else null,
            .__filename, .__dirname => null,
        };
    }
};

const Name = enum { require, module, exports, define, __filename, __dirname };

fn propertyOfMeta(name: Name) ?[]const u8 {
    return switch (name) {
        .__filename => "filename",
        .__dirname => "dirname",
        else => null,
    };
}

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

const MainTest = struct { require: NodeIndex, module: NodeIndex, is_equal: bool };

fn mainTest(ast: *const Ast, node: Node) ?MainTest {
    if (node.tag != .binary_expression) return null;
    const is_equal = switch (@as(Kind, @fromBackingInt(@intCast(node.data.binary.flags)))) {
        .eq2, .eq3 => true,
        .neq, .neq2 => false,
        else => return null,
    };
    const left = es_helpers.unwrapTransparentWrappersAst(ast, node.data.binary.left);
    const right = es_helpers.unwrapTransparentWrappersAst(ast, node.data.binary.right);
    const member, const module = if (nameOf(ast, right) == .module) .{ left, right } else .{ right, left };
    if (nameOf(ast, module) != .module or member.isNone() or ast.getNode(member).tag != .static_member_expression) return null;
    const extra = ast.getNode(member).data.extra;
    if (!std.mem.eql(u8, ast.getText(ast.getNode(ast.readExtraNode(extra, 1)).span), "main")) return null;
    const require = ast.readExtraNode(extra, 0);
    return if (nameOf(ast, require) == .require) .{ .require = require, .module = module, .is_equal = is_equal } else null;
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
    if (host.paths_in_meta and (free_names.contains("__filename") or free_names.contains("__dirname"))) return true;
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
        if (host.main != .unknown and mainTest(ast, node) != null) return true;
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
fn readsRequire(self: *Transformer, index: NodeIndex) Error!bool {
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
    if (self.options.host_names.main != .unknown) if (mainTest(self.ast, node)) |test_| return replaceMainTest(self, node, test_);
    if (node.tag != .identifier_reference) return null;
    if (try readsPath(self, index)) |property| {
        try self.removeSemanticReference(index);
        return try makeMetaMember(self, property, node.span);
    }
    if (!try readsRequire(self, index)) return null;
    try self.removeSemanticReference(index);
    self.runtime_helpers.runtime_require = true;
    return try es_helpers.makeRuntimeHelperRef(self, HELPER);
}

/// The property of `import.meta` that `index` has to read instead.
fn readsPath(self: *Transformer, index: NodeIndex) Error!?[]const u8 {
    if (!self.options.host_names.paths_in_meta) return null;
    const name = nameOf(self.ast, index) orelse return null;
    const property = propertyOfMeta(name) orelse return null;
    if (self.ast.getNode(index).tag != .identifier_reference or !try isHostName(self, index, name)) return null;
    return if (try define_mod.readsValue(self, index)) property else null;
}

/// Whether the name at `index` becomes another expression. `{ require }` then needs its name in front.
pub fn isReplaced(self: *Transformer, index: NodeIndex) Error!bool {
    return try readsRequire(self, index) or try readsPath(self, index) != null;
}

fn makeMetaMember(self: *Transformer, property: []const u8, span: Span) Error!NodeIndex {
    const text = try self.ast.addString("import.meta");
    const meta = try self.ast.addNode(.{ .tag = .meta_property, .span = text, .data = .{ .none = 0 } });
    return es_helpers.makeStaticMember(self, meta, try es_helpers.makePropertyName(self, property), span);
}

fn replaceMainTest(self: *Transformer, node: Node, asked: MainTest) Error!?NodeIndex {
    if (!try isHostName(self, asked.require, .require) or !try isHostName(self, asked.module, .module)) return null;
    const main = self.options.host_names.main;
    if (main == .commonjs) {
        // The wrapper hides the `module` of the output, but Node keeps it under the name of the file.
        const require = try es_helpers.makeGlobalRef(self, "require");
        const cache = try es_helpers.makeStaticMember(self, require, try es_helpers.makePropertyName(self, "cache"), node.span);
        const own = try es_helpers.makeComputedMember(self, cache, try es_helpers.makeGlobalRef(self, "__filename"), node.span);
        try self.removeSemanticReference(asked.module);
        const left = es_helpers.unwrapTransparentWrappersAst(self.ast, node.data.binary.left);
        const member = if (left == asked.module) node.data.binary.right else node.data.binary.left;
        return try self.ast.addNode(.{ .tag = .binary_expression, .span = node.span, .data = .{ .binary = .{
            .left = try self.visitNode(member),
            .right = own,
            .flags = node.data.binary.flags,
        } } });
    }
    try self.removeSemanticReference(asked.require);
    try self.removeSemanticReference(asked.module);
    if (main == .never) return try es_helpers.makeBoolLiteral(self, !asked.is_equal);
    const is_main = try makeMetaMember(self, "main", node.span);
    return if (asked.is_equal) is_main else try es_helpers.makeUnaryNot(self, is_main, node.span);
}
