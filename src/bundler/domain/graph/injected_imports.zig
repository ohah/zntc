//! `--inject`: free names are bound to the exports of the injected files.

const std = @import("std");
const Module = @import("module.zig").Module;
const ModuleIndex = @import("../types.zig").ModuleIndex;
const ModuleGraph = @import("graph.zig").ModuleGraph;
const Parser = @import("../../../parser/parser.zig").Parser;
const SemanticAnalyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer;
const wyhash = @import("../../../util/wyhash.zig");

/// Which file provides a name. If several do, the first one named wins.
pub const Names = struct {
    arena: std.heap.ArenaAllocator,
    files: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    pub fn deinit(self: *Names) void {
        self.arena.deinit();
    }

    pub fn hash(self: *const Names) u64 {
        var state = std.hash.Wyhash.init(0);
        for (self.files.keys(), self.files.values()) |name, path| {
            for ([_][]const u8{ name, path }) |text| {
                state.update(std.mem.asBytes(&text.len));
                state.update(text);
            }
        }
        return state.final();
    }
};

/// Reads the names off the injected files, which are parsed already. What
/// `export *` passes on is not known yet and does not count.
pub fn collect(graph: *ModuleGraph, files: []const ModuleIndex) !void {
    if (graph.injected_names) |*names| names.deinit();
    graph.injected_names = .{ .arena = std.heap.ArenaAllocator.init(graph.allocator) };
    const names = &graph.injected_names.?;
    const a = names.arena.allocator();
    for (files) |index| {
        const module = graph.getModule(index) orelse continue;
        for (module.export_bindings) |binding| {
            if (binding.kind == .re_export_star or std.mem.eql(u8, binding.exported_name, "default")) continue;
            if (binding.has_public_key_literal) continue;
            const slot = try names.files.getOrPut(a, binding.exported_name);
            if (slot.found_existing) continue;
            slot.key_ptr.* = try a.dupe(u8, binding.exported_name);
            slot.value_ptr.* = try a.dupe(u8, module.path);
        }
    }
}

/// Imports what `module` uses without declaring it. The declarations are put behind
/// its source, so that every position in it stays valid. Returns whether there are any.
pub fn append(graph: *const ModuleGraph, module: *Module, parser: *Parser, analyzer: *const SemanticAnalyzer, arena: std.mem.Allocator) !bool {
    const names = if (graph.injected_names) |*names| names else return false;
    if (names.files.count() == 0 or std.mem.startsWith(u8, module.path, "\x00")) return false;
    for (graph.inject_files) |path| if (std.mem.eql(u8, path, module.path)) return false;

    var base = graph.transform_options_base;
    base.jsx_transform = parser.ast.has_jsx;
    const options = base.withModuleJsxPragmas(&parser.ast);
    const classic_jsx = parser.ast.has_jsx and options.shouldLowerJsx() and options.jsx_runtime == .classic;

    var source: std.ArrayListUnmanaged(u8) = .empty;
    next: for (names.files.keys(), names.files.values()) |name, path| {
        // JSX becomes a call of its factory only later.
        const from_jsx = classic_jsx and
            (std.mem.eql(u8, name, options.jsxClassicFactoryHead()) or std.mem.eql(u8, name, options.jsxClassicFragmentHead())) and
            (analyzer.scope_maps.items.len == 0 or !analyzer.scope_maps.items[0].contains(name));
        if (!from_jsx and !analyzer.unresolved_references.contains(name)) continue;
        for (graph.transform_options_base.define) |define| if (std.mem.eql(u8, define.key, name)) continue :next;
        if (source.items.len == 0) try source.appendSlice(arena, module.source);
        try source.print(arena, "\nimport {{{s}}} from {f};", .{ name, std.json.fmt(path, .{}) });
    }
    if (source.items.len == 0) return false;
    module.appended_source_len = source.items.len - module.source.len;
    module.source = source.items;
    try parser.appendImports(module.source);
    return true;
}
