//! Adapter for the facts and transactional updates needed during analysis.
//! Keep the graph, export maps and mutable linker internals private here.
const std = @import("std");
const backend = @import("../linker.zig");
const Linker = backend.Linker;
const ModuleGraph = @import("../graph.zig").ModuleGraph;
const Module = @import("../module.zig").Module;
const Semantic = @import("../module.zig").ModuleSemanticData;
const ModuleIndex = @import("../types.zig").ModuleIndex;

pub const Links = struct {
    const Context = opaque {};
    context: *Context,

    pub const ConstProviderCollector = Linker.ConstProviderCollector;
    pub const ConstValuesProfile = Linker.ConstValuesProfile;

    pub fn init(linker: *Linker) Links {
        return .{ .context = @ptrCast(linker) };
    }
    fn owner(self: Links) *Linker {
        return @ptrCast(@alignCast(self.context));
    }
    pub fn belongsTo(self: Links, graph: *const ModuleGraph) bool {
        return self.owner().graph == graph;
    }
    pub fn allocator(self: Links) std.mem.Allocator {
        return self.owner().allocator;
    }
    pub fn validateMetadataScopeMapOwnerIdentity(self: Links, module: Module, semantic: *const Semantic, name: []const u8, scope: usize, symbol: usize) !void {
        try self.owner().validateMetadataScopeMapOwnerIdentity(module, semantic, name, scope, symbol);
    }
    pub fn resolveExportChain(self: Links, index: ModuleIndex, name: []const u8, depth: u32) ?backend.SymbolRef {
        return self.owner().resolveExportChain(index, name, depth);
    }
    pub fn getExportLocalName(self: Links, index: u32, name: []const u8) ?[]const u8 {
        return self.owner().getExportLocalName(index, name);
    }
    pub fn buildCrossModuleConstValuesProfiled(self: Links, module: *const Module, semantic: Semantic, profile: ConstValuesProfile, collector: ?*ConstProviderCollector) !std.AutoHashMapUnmanaged(u32, @import("../../semantic/symbol.zig").ConstValue) {
        return self.owner().buildCrossModuleConstValuesProfiled(module, semantic, profile, collector);
    }
    pub fn prepareCanonicalModulePublication(self: Links, source: *const Module, candidate: *const Module) !Linker.PreparedCanonicalExports {
        return self.owner().prepareCanonicalModulePublication(source, candidate);
    }
    pub fn refreshAfterAstMutation(self: Links) void {
        self.owner().refreshAfterAstMutation();
    }
};
