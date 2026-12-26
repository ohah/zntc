//! ES modules are strict. A script, a CommonJS file and the function of a chunk are not.
//!
//! When all modules of an output are strict, its first line says so. Otherwise the modules
//! without a wrapper get a strict function of their own: they stand behind the wrapped ones,
//! and nobody else reads their variables.
const std = @import("std");
const types = @import("../types.zig");
const Module = @import("../graph/module.zig").Module;

pub const Plan = union(enum) {
    /// The output is strict already, or has no strict module without a wrapper.
    none,
    whole,
    /// The strict function starts at this module.
    from: usize,
};

/// `modules` in the order of the output. `has_scripts`: it also contains code that is no module.
pub fn plan(allocator: std.mem.Allocator, modules: []const *const Module, format: types.Format, has_scripts: bool) !Plan {
    if (format == .esm or modules.len == 0) return .none;
    if (allStrict(modules) and !has_scripts) return .whole;

    // Together with what these modules pass on to them.
    var read_by_wrapped: std.AutoArrayHashMapUnmanaged(types.ModuleIndex, void) = .empty;
    defer read_by_wrapped.deinit(allocator);
    var by_index: std.AutoHashMapUnmanaged(types.ModuleIndex, *const Module) = .empty;
    defer by_index.deinit(allocator);
    for (modules) |module| {
        try by_index.put(allocator, module.index, module);
        if (module.wrap_kind.isWrapped()) try addImports(allocator, &read_by_wrapped, module);
    }
    var next: usize = 0;
    while (next < read_by_wrapped.count()) : (next += 1) {
        const module = by_index.get(read_by_wrapped.keys()[next]) orelse continue;
        if (!module.wrap_kind.isWrapped()) try addImports(allocator, &read_by_wrapped, module);
    }
    var first: usize = 0;
    var last_strict: usize = 0;
    for (modules, 0..) |module, position| {
        const outside = module.wrap_kind.isWrapped() or read_by_wrapped.contains(module.index) or
            @import("../../../runtime_helper_modules.zig").isVirtualId(module.path) or isStrict(module) == false;
        if (outside) first = position + 1;
        if (!outside and isStrict(module) == true) last_strict = position + 1;
    }
    return if (last_strict > first) .{ .from = first } else .none;
}

fn addImports(allocator: std.mem.Allocator, found: *std.AutoArrayHashMapUnmanaged(types.ModuleIndex, void), module: *const Module) !void {
    for (module.import_records) |record| {
        if (!record.resolved.isNone()) try found.put(allocator, record.resolved, {});
    }
}

pub const Function = struct {
    arrow: bool,
    minify: bool,
    /// The code inside waits with `await`.
    is_async: bool = false,
    /// The code inside ends with the `return` of the function around it.
    returns: bool = false,

    pub fn open(self: Function, output: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
        if (self.returns) try output.appendSlice(allocator, "return ") else if (self.is_async) try output.appendSlice(allocator, "await ");
        try output.appendSlice(allocator, if (self.is_async) "(async " else "(");
        try output.appendSlice(allocator, if (self.arrow) (if (self.minify) "()=>{" else "() => {\n") else (if (self.minify) "function(){" else "function() {\n"));
        try output.appendSlice(allocator, if (self.minify) DIRECTIVE[0 .. DIRECTIVE.len - 1] else DIRECTIVE);
    }

    pub fn close(self: Function, output: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
        try output.appendSlice(allocator, if (self.minify) "})();" else "})();\n");
    }
};

/// Whether every file of the build is strict. `tree_shaken`: files that are left out do not count.
pub fn areAllStrict(graph: anytype, tree_shaken: bool) bool {
    for (0..graph.moduleCount()) |index| {
        const module = graph.getModule(types.ModuleIndex.fromUsize(index)) orelse continue;
        if (tree_shaken and !module.is_included) continue;
        if (isStrict(module) == false) return false;
    }
    return true;
}

pub fn isDirective(text: []const u8) bool {
    return std.mem.eql(u8, text, "\"use strict\"") or std.mem.eql(u8, text, "'use strict'");
}

pub const DIRECTIVE = "\"use strict\";\n";

fn allStrict(modules: []const *const Module) bool {
    for (modules) |module| if (isStrict(module) == false) return false;
    return true;
}

/// Null for modules without code of their own, such as JSON, assets and CSS.
pub fn isStrict(module: *const Module) ?bool {
    const semantic = module.semantic orelse return null;
    if (semantic.scopes.len == 0) return null;
    return semantic.scopes[0].is_strict;
}
