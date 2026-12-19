//! Linker-owned implementation of the tree-shaking port.
const std = @import("std");
const port = @import("../analysis/analysis_links.zig");
const Links = port.Links;
const Linker = @import("linker.zig").Linker;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const Module = @import("../graph/module.zig").Module;
const Semantic = @import("../graph/module.zig").ModuleSemanticData;
const ModuleIndex = @import("../types.zig").ModuleIndex;

pub fn bind(linker: *Linker) Links {
    return .{ .context = linker, .ops = &operations };
}

const operations: Links.Operations = .{
    .belongs = belongs,
    .allocator = allocator,
    .valid_scope = validScope,
    .resolve = resolve,
    .local = local,
    .constants = constants,
    .publish = publish,
    .refresh = refresh,
};

fn owner(context: *anyopaque) *Linker {
    return @ptrCast(@alignCast(context));
}
fn belongs(context: *anyopaque, graph: *const ModuleGraph) bool {
    return owner(context).graph == graph;
}
fn allocator(context: *anyopaque) std.mem.Allocator {
    return owner(context).allocator;
}
fn validScope(context: *anyopaque, module: *const Module, semantic: *const Semantic, name: []const u8, scope: usize, symbol: usize) bool {
    owner(context).validateMetadataScopeMapOwnerIdentity(module.*, semantic, name, scope, symbol) catch return false;
    return true;
}
fn resolve(context: *anyopaque, index: ModuleIndex, name: []const u8, depth: u32) ?port.SymbolRef {
    return owner(context).resolveExportChain(index, name, depth);
}
fn local(context: *anyopaque, index: u32, name: []const u8) ?[]const u8 {
    return owner(context).getExportLocalName(index, name);
}
fn constants(context: *anyopaque, module: *const Module, semantic: *const Semantic, categories: Links.ConstValuesProfile, collector: ?*Links.ConstProviderCollector) std.mem.Allocator.Error!port.Constants {
    return owner(context).buildCrossModuleConstValuesProfiled(module, semantic.*, categories, collector);
}
fn publish(context: *anyopaque, source: *const Module, candidate: *const Module, commit: port.Commit) std.mem.Allocator.Error!bool {
    var prepared = owner(context).prepareCanonicalModulePublication(source, candidate) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return false;
    };
    defer prepared.deinit();
    if (!prepared.isCurrent() or !commit.install(commit.context)) return false;
    prepared.publishAssumePrepared();
    return true;
}
fn refresh(context: *anyopaque) void {
    owner(context).refreshAfterAstMutation();
}
