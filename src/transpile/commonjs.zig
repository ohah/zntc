//! One file with `import` and `export` as CommonJS.
//!
//! The code generator writes the statements as it does for a bundle: without `import` and
//! `export`, and with `import_pkg.name` in the place of an imported name. The rest stands at the
//! start of the file, because other modules may ask for the exports before the file has run.

const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const NodeIndex = ast_mod.NodeIndex;
const module_parser = @import("../parser/module.zig");
const Codegen = @import("../codegen/codegen.zig").Codegen;
const Scanner = @import("../lexer/scanner.zig").Scanner;
const mangler = @import("../codegen/mangler.zig");
const modules = @import("../codegen/modules.zig");
const LinkingMetadata = @import("../bundler/domain/linking/metadata_types.zig").LinkingMetadata;
const preamble = @import("../bundler/domain/linking/preamble_writer.zig");
const entry_exports = @import("../bundler/domain/emission/entry_exports.zig");
const rt = @import("../bundler/domain/emission/runtime/runtime_helpers.zig");
const helper_names = @import("../runtime_helper_names.zig");
const specifierToParamName = @import("../bundler/domain/types.zig").specifierToParamName;
const OutputExports = @import("../bundler/domain/types.zig").OutputExports;
const isNodeBuiltin = @import("../bundler/domain/dependency/resolve_cache.zig").isNodeBuiltin;

pub const Options = struct {
    /// Node reads the file as a module, so a default import is always `module.exports` (D090).
    node_mode: bool,
    /// `esModuleInterop` of TypeScript.
    interop: bool,
    /// As for a bundle. Null writes `exports.default` and always marks the file with `__esModule`.
    exports: ?OutputExports,
    /// Names that the file reads without declaring them.
    globals: []const []const u8,
    shorten_names: bool,
    es5: bool,
};

pub const Converted = struct {
    /// Goes in front of the first statement.
    head: []const u8,
    /// Goes behind the last one.
    tail: []const u8,
    metadata: LinkingMetadata,
};

const Imported = struct {
    literal: []const u8,
    /// The variable with the module. Null as long as nothing reads from it.
    variable: ?[]const u8 = null,
    /// `import * as name`.
    namespaces: std.ArrayList([]const u8) = .empty,
    needs_default: bool = false,
    star: bool = false,
};

const Converter = struct {
    a: std.mem.Allocator,
    cg: *Codegen,
    options: Options,
    renames: std.AutoHashMapUnmanaged(u32, []const u8),
    skip_nodes: std.DynamicBitSet,
    imports: std.StringArrayHashMapUnmanaged(Imported) = .empty,
    exports: std.ArrayList(LinkingMetadata.FinalExportEntry) = .empty,
    default_name: ?[]const u8 = null,
    member_imports: std.AutoHashMapUnmanaged(u32, void) = .empty,
    taken: std.StringHashMapUnmanaged(void) = .empty,
    counter: u32 = 0,

    fn text(self: *Converter, index: NodeIndex) []const u8 {
        return self.cg.ast.getText(self.cg.ast.getNode(index).span);
    }

    fn finalName(self: *Converter, binding: NodeIndex) []const u8 {
        const symbol = self.cg.sourceSymbolId(binding) orelse return self.text(binding);
        return self.renames.get(symbol) orelse self.cg.finalSymbolName(symbol) orelse self.text(binding);
    }

    /// A string of the source with the quotes of the output.
    fn quoted(self: *Converter, literal: []const u8) ![]const u8 {
        const quote: u8 = switch (self.cg.options.quote_style) {
            .double => '"',
            .single => '\'',
            .preserve => return literal,
        };
        const content = preamble.unquoteName(literal);
        if (std.mem.indexOfAny(u8, content, "\\\"'") != null) return literal;
        return std.fmt.allocPrint(self.a, "{c}{s}{c}", .{ quote, content, quote });
    }

    /// A name that no scope of the file has, so that nothing can hide it.
    fn freshName(self: *Converter, wanted: []const u8) ![]const u8 {
        if (self.options.shorten_names) {
            var buf: [8]u8 = undefined;
            while (true) {
                const name = mangler.nextBase54Name(&self.counter, &buf);
                if (mangler.isReservedOrGlobal(name) or self.taken.contains(name)) continue;
                const owned = try self.a.dupe(u8, name);
                try self.taken.put(self.a, owned, {});
                return owned;
            }
        }
        var name = wanted;
        var suffix: u32 = 1;
        while (self.taken.contains(name)) : (suffix += 1) name = try std.fmt.allocPrint(self.a, "{s}${d}", .{ wanted, suffix });
        try self.taken.put(self.a, name, {});
        return name;
    }

    fn symbolName(self: *Converter, symbol: u32) ![]const u8 {
        if (self.cg.finalSymbolName(symbol)) |name| return name;
        return Scanner.decodeIdentifierEscapesAlloc(self.a, self.cg.ast.getText(self.cg.options.semantic_symbols[symbol].name));
    }

    fn collectNames(self: *Converter) !void {
        const symbols = self.cg.options.semantic_symbols;
        for (symbols, 0..) |symbol, id| {
            // The place of `export default value`, which gets its name below.
            if (symbol.kind == .variable_const and symbol.decl_flags.is_default_export) continue;
            try self.taken.put(self.a, try self.symbolName(@intCast(id)), {});
        }
        for (self.options.globals) |name| try self.taken.put(self.a, name, {});
        // The text of the interop helper has variables of its own.
        inline for (@typeInfo(helper_names.EsmInteropRuntimeInternalNames).@"struct".field_names) |field| {
            try self.taken.put(self.a, @field(helper_names.EsmInteropRuntimeInternalNames{}, field), {});
        }
        // A CommonJS file has these as parameters.
        const parameters = [_][]const u8{ "require", "exports", "module", "__filename", "__dirname", "Object" };
        for (parameters) |name| try self.taken.put(self.a, name, {});
        if (self.cg.options.semantic_scope_maps.len == 0) return;
        for (parameters) |name| {
            var top_level = self.cg.options.semantic_scope_maps[0].iterator();
            while (top_level.next()) |entry| {
                const symbol: u32 = @intCast(entry.value_ptr.*);
                const current = self.renames.get(symbol) orelse try self.symbolName(symbol);
                if (std.mem.eql(u8, current, name)) try self.renames.put(self.a, symbol, try self.freshName(name));
            }
        }
    }

    fn imported(self: *Converter, source: NodeIndex) !*Imported {
        const literal = try self.quoted(self.text(source));
        const slot = try self.imports.getOrPut(self.a, preamble.unquoteName(literal));
        if (!slot.found_existing) slot.value_ptr.* = .{ .literal = literal };
        return slot.value_ptr;
    }

    /// A name that other modules use: an identifier without its escapes, or a string with quotes.
    fn publicName(self: *Converter, raw: []const u8) ![]const u8 {
        if (raw[0] == '"' or raw[0] == '\'') return raw;
        return Scanner.decodeIdentifierEscapesAlloc(self.a, raw);
    }

    /// The expression that reads `raw` of a module.
    fn member(self: *Converter, module: *Imported, raw: []const u8) ![]const u8 {
        const name = try self.publicName(raw);
        const specifier = preamble.unquoteName(module.literal);
        const variable = module.variable orelse name: {
            const base = try specifierToParamName(self.a, specifier);
            module.variable = try self.freshName(try std.fmt.allocPrint(self.a, "import_{s}", .{base}));
            break :name module.variable.?;
        };
        if (preamble.isDefaultExportName(name) and self.options.interop) {
            if (isNodeBuiltin(specifier)) return variable;
            module.needs_default = true;
        }
        return std.mem.concat(self.a, u8, &.{ variable, try preamble.allocMemberAccess(self.a, name) });
    }

    fn addImport(self: *Converter, index: NodeIndex, node: ast_mod.Node) !void {
        self.skip_nodes.set(@backingInt(index));
        const statement = module_parser.readImportDeclExtras(self.cg.ast, node.data.extra);
        if (statement.is_type_only) return;
        const module = try self.imported(statement.source);
        for (self.cg.ast.extra_data.items[statement.specs_start..][0..statement.specs_len]) |raw| {
            const spec: NodeIndex = @fromBackingInt(raw);
            if (spec.isNone()) continue;
            const spec_node = self.cg.ast.getNode(spec);
            const local = if (spec_node.tag == .import_specifier) spec_node.data.binary.right else spec;
            if (spec_node.tag == .import_namespace_specifier) {
                try module.namespaces.append(self.a, self.finalName(local));
                continue;
            }
            const name = if (spec_node.tag == .import_specifier) self.text(spec_node.data.binary.left) else "default";
            const symbol = self.cg.sourceSymbolId(local) orelse return error.MissingImportSymbol;
            const value = try self.member(module, name);
            try self.renames.put(self.a, symbol, value);
            if (value.ptr != module.variable.?.ptr) try self.member_imports.put(self.a, symbol, {});
        }
    }

    fn addExport(self: *Converter, raw: []const u8, local: []const u8) !void {
        const exported = try self.publicName(raw);
        try self.exports.append(self.a, .{ .local = local, .exported = exported, .public_key_literal = if (exported[0] == '"' or exported[0] == '\'') exported else null });
    }

    fn addNamedExports(self: *Converter, index: NodeIndex, node: ast_mod.Node) !void {
        const statement = module_parser.readExportNamedExtras(self.cg.ast, node.data.extra);
        if (!statement.decl.isNone()) {
            const declaration = self.cg.ast.getNode(statement.decl);
            if (declaration.tag == .ts_module_declaration) {
                const name = declaration.data.binary.left;
                // A namespace can have several blocks.
                const public = try self.publicName(self.text(name));
                for (self.exports.items) |entry| if (std.mem.eql(u8, entry.exported, public)) return;
                return self.addExport(self.text(name), self.finalName(name));
            }
            var bindings: std.ArrayList(NodeIndex) = .empty;
            try modules.collectExportDeclarationBindings(self.cg, statement.decl, &bindings);
            for (bindings.items) |binding| try self.addExport(modules.sourceExportBindingName(self.cg, binding), self.finalName(binding));
            return;
        }
        self.skip_nodes.set(@backingInt(index));
        const module = if (statement.source.isNone()) null else try self.imported(statement.source);
        for (self.cg.ast.extra_data.items[statement.specs_start..][0..statement.specs_len]) |raw| {
            const spec = self.cg.ast.getNode(@fromBackingInt(raw));
            if (spec.tag != .export_specifier) continue;
            const local = if (module) |from| try self.member(from, self.text(spec.data.binary.left)) else self.finalName(spec.data.binary.left);
            try self.addExport(self.text(spec.data.binary.right), local);
        }
    }

    fn addDefaultExport(self: *Converter, index: NodeIndex, node: ast_mod.Node) !void {
        const value = node.data.unary.operand;
        const value_node = self.cg.ast.getNode(value);
        if (value_node.tag == .function_declaration or value_node.tag == .class_declaration) {
            const binding = self.cg.ast.readExtraNode(value_node.data.extra, 0);
            if (!binding.isNone()) return self.addExport("default", self.finalName(binding));
        } else if (node.data.unary.flags & module_parser.EXPORT_DEFAULT_NAMED_DECLARATION != 0 and value_node.tag == .identifier_reference) {
            self.skip_nodes.set(@backingInt(index));
            return self.addExport("default", self.finalName(value));
        }
        self.default_name = try self.freshName("_default");
        try self.addExport("default", self.default_name.?);
    }

    fn addStar(self: *Converter, index: NodeIndex, node: ast_mod.Node) !void {
        self.skip_nodes.set(@backingInt(index));
        const statement = module_parser.readExportAllExtras(self.cg.ast, node.data.extra);
        const module = try self.imported(statement.source);
        if (statement.exported_name.isNone()) {
            module.star = true;
            return;
        }
        const name = try self.freshName("_namespace");
        try module.namespaces.append(self.a, name);
        try self.addExport(self.text(statement.exported_name), name);
    }

    fn writeRequire(self: *Converter, out: *std.ArrayList(u8), module: *const Imported, to_esm: ?[]const u8) !void {
        if (to_esm) |name| try out.print(self.a, "{s}(", .{name});
        try out.print(self.a, "require({s})", .{module.literal});
        if (to_esm != null) try out.appendSlice(self.a, if (self.options.node_mode) ",1)" else ")");
    }

    /// Whether `module.exports` is the default export itself.
    fn replacesExports(self: *Converter) !bool {
        const mode = self.options.exports orelse return false;
        const stars = for (self.imports.values()) |module| {
            if (module.star) break true;
        } else false;
        const alone = !stars and self.exports.items.len == 1 and preamble.isDefaultExportName(self.exports.items[0].exported);
        if (mode == .default_ and !alone) return error.OutputExportsConflict;
        return alone and mode != .named and mode != .none;
    }

    fn marksModule(self: *Converter) bool {
        var has_default = false;
        for (self.exports.items) |entry| {
            if (std.mem.eql(u8, preamble.unquoteName(entry.exported), "__esModule")) return false;
            if (preamble.isDefaultExportName(entry.exported)) has_default = true;
        }
        return has_default or self.options.exports == null;
    }

    fn writeHead(self: *Converter, has_object: bool) ![]const u8 {
        const minify = self.cg.options.minify_whitespace;
        const equals = if (minify) "=" else " = ";
        var out: std.ArrayList(u8) = .empty;
        const needs_to_esm = self.options.interop and for (self.imports.keys(), self.imports.values()) |specifier, *module| {
            if (module.needs_default or (module.namespaces.items.len > 0 and !isNodeBuiltin(specifier))) break true;
        } else false;
        var names = helper_names.defaultEsmInteropRuntimeNames(minify);
        inline for (@typeInfo(helper_names.EsmInteropRuntimeHelper).@"enum".field_names) |field| {
            const helper = @field(helper_names.EsmInteropRuntimeHelper, field);
            if (needs_to_esm or helper == .def_prop) names.set(helper, try self.freshName(names.get(helper)));
        }
        const def_prop = names.get(.def_prop);
        if (needs_to_esm) {
            try rt.appendToEsmRuntimeWithInternalNames(&out, self.a, minify, self.options.es5, false, false, names, .{});
        } else if (has_object) {
            try out.print(self.a, "var {s}{s}Object.defineProperty;\n", .{ def_prop, equals });
        }
        if (has_object) {
            if (self.marksModule()) try out.print(self.a, "{s}(exports,\"__esModule\",{{value:true}});\n", .{def_prop});
            for (self.exports.items) |entry| try entry_exports.appendCjsExport(&out, self.a, entry, def_prop, false);
        }
        for (self.imports.keys(), self.imports.values()) |specifier, *module| {
            const namespace_to_esm = if (self.options.interop and !isNodeBuiltin(specifier)) names.get(.to_esm) else null;
            const variable = module.variable orelse if (module.namespaces.items.len > 0) module.namespaces.items[0] else null;
            if (variable) |name| {
                try out.print(self.a, "var {s}{s}", .{ name, equals });
                try self.writeRequire(&out, module, if (module.needs_default or module.namespaces.items.len > 0) namespace_to_esm else null);
                for (module.namespaces.items) |other| if (!std.mem.eql(u8, name, other)) try out.print(self.a, "{s}{s}{s}{s}", .{ self.cg.listSep(), other, equals, name });
                try out.appendSlice(self.a, ";\n");
            } else if (!module.star or !has_object) {
                try self.writeRequire(&out, module, null);
                try out.appendSlice(self.a, ";\n");
            }
            if (!module.star or !has_object) continue;
            var source: std.ArrayList(u8) = .empty;
            if (variable) |name| try source.appendSlice(self.a, name) else try self.writeRequire(&source, module, null);
            try entry_exports.appendStarCopies(&out, self.a, &.{source.items}, "exports", false);
            try entry_exports.appendStarHint(&out, self.a, specifier);
        }
        if (!minify) return out.items;
        // The writers above end every statement with a semicolon.
        var length: usize = 0;
        for (out.items) |c| if (c != '\n') {
            out.items[length] = c;
            length += 1;
        };
        return out.items[0..length];
    }
};

/// `cg` has the options for the output except for what this returns. Everything belongs to `a`,
/// an arena.
pub fn convert(a: std.mem.Allocator, cg: *Codegen, root: NodeIndex, options: Options) !Converted {
    const ast = cg.ast;
    var self: Converter = .{
        .a = a,
        .cg = cg,
        .options = options,
        .renames = if (cg.options.linking_metadata) |metadata| try metadata.renames.clone(a) else .empty,
        .skip_nodes = try .initEmpty(a, ast.nodes.items.len),
    };
    try self.collectNames();
    const program = ast.getNode(root);
    const statements = ast.extra_data.items[program.data.list.start..][0..program.data.list.len];
    // An export can name an import of a later line.
    for (statements) |raw| {
        const index: NodeIndex = @fromBackingInt(raw);
        const node = ast.getNode(index);
        if (node.tag == .import_declaration) try self.addImport(index, node);
        if (node.tag == .export_named_declaration or node.tag == .export_all_declaration) {
            // Modules load in the order of the lines, those of `export … from` as well.
            const source = if (node.tag == .export_all_declaration)
                module_parser.readExportAllExtras(ast, node.data.extra).source
            else
                module_parser.readExportNamedExtras(ast, node.data.extra).source;
            if (!source.isNone()) _ = try self.imported(source);
        }
    }
    for (statements) |raw| {
        const index: NodeIndex = @fromBackingInt(raw);
        const node = ast.getNode(index);
        switch (node.tag) {
            .export_named_declaration => try self.addNamedExports(index, node),
            .export_default_declaration => try self.addDefaultExport(index, node),
            .export_all_declaration => try self.addStar(index, node),
            else => {},
        }
    }
    const replaces = try self.replacesExports();
    const equals = if (cg.options.minify_whitespace) "=" else " = ";
    return .{ .head = try self.writeHead(!replaces and options.exports != .none), .tail = if (replaces) try std.fmt.allocPrint(a, "module.exports{s}{s};{s}", .{ equals, self.exports.items[0].local, if (cg.options.minify_whitespace) "" else "\n" }) else "", .metadata = .{
        .skip_nodes = self.skip_nodes,
        .renames = self.renames,
        .final_exports = null,
        .symbol_ids = if (cg.options.linking_metadata) |metadata| metadata.symbol_ids else cg.options.semantic_symbol_ids,
        .default_export_name = self.default_name orelse "_default",
        .default_export_is_synthetic = true,
        .member_imports = self.member_imports,
        .allocator = a,
    } };
}
