//! Who imports whom in a dev build, for the updates that a watch session sends. The runtime
//! follows these edges from a changed module up to the modules that accept the change.
const std = @import("std");
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const ModuleDevCode = types.ModuleDevCode;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;

pub const HotImporters = struct {
    /// `list[starts[i]..starts[i + 1]]` are the importers of module `i`. All numbers are
    /// positions in the `module_dev_codes` of the same build.
    starts: []const u32,
    list: []const u32,

    /// A longer way up is cut off, and the page loads again.
    const max_edges = 2000;

    pub fn init(allocator: std.mem.Allocator, graph: *const ModuleGraph, codes: []const ModuleDevCode) !HotImporters {
        const absent = std.math.maxInt(u32);
        const positions = try allocator.alloc(u32, graph.moduleCount());
        defer allocator.free(positions);
        @memset(positions, absent);
        for (codes, 0..) |code, i| {
            if (code.module.toUsize() < positions.len) positions[code.module.toUsize()] = @intCast(i);
        }
        const starts = try allocator.alloc(u32, codes.len + 1);
        errdefer allocator.free(starts);
        var list: std.ArrayList(u32) = .empty;
        errdefer list.deinit(allocator);
        for (codes, starts[0..codes.len]) |code, *start| {
            start.* = @intCast(list.items.len);
            const module = graph.getModule(code.module) orelse continue;
            for ([_][]const ModuleIndex{ module.importers.items, module.dynamic_importers.items }) |importers| {
                for (importers) |importer| {
                    const position = if (importer.toUsize() < positions.len) positions[importer.toUsize()] else absent;
                    if (position != absent) try list.append(allocator, position);
                }
            }
        }
        starts[codes.len] = @intCast(list.items.len);
        return .{ .starts = starts, .list = try list.toOwnedSlice(allocator) };
    }

    pub fn deinit(self: HotImporters, allocator: std.mem.Allocator) void {
        allocator.free(self.starts);
        allocator.free(self.list);
    }

    /// A statement that tells the runtime the ways up from the modules at `changed`. It has to
    /// run together with their code.
    pub fn allocStatement(self: HotImporters, allocator: std.mem.Allocator, codes: []const ModuleDevCode, changed: []const u32) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;
        var chain: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        defer chain.deinit(allocator);
        for (changed) |position| try chain.put(allocator, position, {});
        try w.writeAll("Object.assign(globalThis.__zntc_make_hot.importers,{");
        var next: usize = 0;
        var edges: usize = 0;
        while (next < chain.count() and edges < max_edges) : (next += 1) {
            const position = chain.keys()[next];
            try std.json.Stringify.value(codes[position].id, .{}, w);
            try w.writeAll(":[");
            for (self.list[self.starts[position]..self.starts[position + 1]]) |importer| {
                try std.json.Stringify.value(codes[importer].id, .{}, w);
                try w.writeAll(",");
                edges += 1;
                try chain.put(allocator, importer, {});
            }
            try w.writeAll("],");
        }
        try w.writeAll("});\n");
        return out.toOwnedSlice();
    }
};

test "HotImporters writes every way up once, also through a cycle" {
    const a = std.testing.allocator;
    const codes = [_]ModuleDevCode{
        .{ .id = "entry", .code = "" },
        .{ .id = "view", .code = "" },
        .{ .id = "a", .code = "" },
        .{ .id = "b", .code = "" },
        .{ .id = "unrelated", .code = "" },
    };
    // entry -> view -> a <-> b, and entry -> unrelated.
    const hot: HotImporters = .{ .starts = &.{ 0, 0, 1, 3, 4, 5 }, .list = &.{ 0, 1, 3, 2, 0 } };
    const statement = try hot.allocStatement(a, &codes, &.{ 2, 3 });
    defer a.free(statement);
    try std.testing.expectEqualStrings(
        "Object.assign(globalThis.__zntc_make_hot.importers,{\"a\":[\"view\",\"b\",],\"b\":[\"a\",],\"view\":[\"entry\",],\"entry\":[],});\n",
        statement,
    );
}
