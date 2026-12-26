//! Link facts and the atomic install operation consumed by tree shaking.
//! No linker, receipt cache or detached transaction escapes this interface.
const std = @import("std");
const types = @import("../types.zig");
const Module = @import("../graph/module.zig").Module;
const Semantic = @import("../graph/module.zig").ModuleSemanticData;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const profile = @import("../../../profile.zig");
const ModuleIndex = types.ModuleIndex;

pub const SymbolRef = struct {
    module_index: ModuleIndex,
    export_name: []const u8,
    /// Member selected from a syntheticNamedExports fallback.
    synthetic_member: ?[]const u8 = null,
};

pub const Constants = std.AutoHashMapUnmanaged(u32, @import("../../../semantic/symbol.zig").ConstValue);

/// The caller installs its staged graph only after the canonical exports have
/// been prepared and authenticated. This callback cannot allocate or escape.
pub const Commit = struct {
    context: *anyopaque,
    install: *const fn (*anyopaque) bool,
};

pub const Links = struct {
    context: *anyopaque,
    ops: *const Operations,

    pub const ConstValuesProfile = struct {
        resolve: ?profile.Category = null,
        lookup: ?profile.Category = null,
    };
    pub const ConstProviderCollector = struct {
        paths: std.StringHashMapUnmanaged(void) = .empty,
        incomplete: bool = false,
    };

    pub const Operations = struct {
        belongs: *const fn (*anyopaque, *const ModuleGraph) bool,
        allocator: *const fn (*anyopaque) std.mem.Allocator,
        valid_scope: *const fn (*anyopaque, *const Module, *const Semantic, []const u8, usize, usize) bool,
        resolve: *const fn (*anyopaque, ModuleIndex, []const u8, u32) ?SymbolRef,
        local: *const fn (*anyopaque, u32, []const u8) ?[]const u8,
        constants: *const fn (*anyopaque, *const Module, *const Semantic, ConstValuesProfile, ?*ConstProviderCollector) std.mem.Allocator.Error!Constants,
        publish: *const fn (*anyopaque, *const Module, *const Module, Commit) std.mem.Allocator.Error!bool,
        refresh: *const fn (*anyopaque) void,
    };

    pub fn belongsTo(self: Links, graph: *const ModuleGraph) bool {
        return self.ops.belongs(self.context, graph);
    }
    pub fn allocator(self: Links) std.mem.Allocator {
        return self.ops.allocator(self.context);
    }
    pub fn validateMetadataScopeMapOwnerIdentity(self: Links, module: *const Module, semantic: *const Semantic, name: []const u8, scope: usize, symbol: usize) !void {
        if (!self.ops.valid_scope(self.context, module, semantic, name, scope, symbol)) return error.InvalidTopLevelOwnerSymbolIdentity;
    }
    pub fn resolveExportChain(self: Links, index: ModuleIndex, name: []const u8, depth: u32) ?SymbolRef {
        return self.ops.resolve(self.context, index, name, depth);
    }
    pub fn getExportLocalName(self: Links, index: u32, name: []const u8) ?[]const u8 {
        return self.ops.local(self.context, index, name);
    }
    pub fn buildCrossModuleConstValuesProfiled(self: Links, module: *const Module, semantic: Semantic, categories: ConstValuesProfile, collector: ?*ConstProviderCollector) !Constants {
        return self.ops.constants(self.context, module, &semantic, categories, collector);
    }
    pub fn publishCanonicalModule(self: Links, source: *const Module, candidate: *const Module, commit: Commit) !bool {
        return self.ops.publish(self.context, source, candidate, commit);
    }
    pub fn refreshAfterAstMutation(self: Links) void {
        self.ops.refresh(self.context);
    }
};
