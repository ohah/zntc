//! Borrowed metadata exposed to manual chunk assignment hooks.
const types = @import("../types.zig");
const ModuleGraph = @import("../graph.zig").ModuleGraph;

pub fn init(graph: *const ModuleGraph) types.ModuleLookup {
    return .{ .context = graph, .info = info, .path = path };
}

fn info(context: *const anyopaque, id: []const u8) ?types.ModuleInfo {
    const graph: *const ModuleGraph = @ptrCast(@alignCast(context));
    const idx = graph.path_to_module.get(id) orelse return null;
    const m = graph.getModule(idx) orelse return null;
    return .{
        .id = m.path,
        .importers = m.importers.items,
        .dynamic_importers = m.dynamic_importers.items,
        .imported_ids = m.dependencies.items,
        .dynamically_imported_ids = m.dynamic_imports.items,
        .is_entry = m.is_entry_point,
        .is_external = m.is_external,
        .has_module_side_effects = m.side_effects,
        // External phantom 은 source 없음, asset/binary 모듈은 source 비어있을 수 있음.
        .code = if (m.is_external or m.source.len == 0) null else m.source,
        .is_included = m.is_included,
        .exports = if (m.is_external) &.{} else m.exported_names,
        .synthetic_named_exports = m.synthetic_named_exports != null,
        // #3664: injectEmittedChunks 가 채운 implicitlyLoadedAfterOneOf 양방향 관계 (Rollup 호환).
        .implicitly_loaded_after_one_of = m.implicitly_loaded_after_one_of.items,
        .implicitly_loaded_before = m.implicitly_loaded_before.items,
        .meta = m.plugin_meta,
    };
}

fn path(context: *const anyopaque, index: types.ModuleIndex) ?[]const u8 {
    const graph: *const ModuleGraph = @ptrCast(@alignCast(context));
    const module = graph.getModule(index) orelse return null;
    return module.path;
}
