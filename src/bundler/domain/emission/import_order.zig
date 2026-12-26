//! The order in which a preserved file loads what it imports.
//!
//! The statements for packages and the statements for other files are two blocks of the output: packages
//! come first in ES modules and last in CommonJS. What is loaded first counts, so a file that mixes both
//! starts with bare imports as far as they are needed to bring them into the order of the source.

const std = @import("std");
const Module = @import("../graph/module.zig").Module;
const ModuleIndex = @import("../types.zig").ModuleIndex;
const isImportElided = @import("../analysis/import_usage.zig").isImportElided;

pub const Load = union(enum) {
    package: []const u8,
    file: ModuleIndex,

    fn eql(a: Load, b: Load) bool {
        return switch (a) {
            .package => |name| b == .package and std.mem.eql(u8, name, b.package),
            .file => |index| b == .file and index == b.file,
        };
    }
};

/// Whether the order of the blocks can differ from the source.
pub fn mixes(module: *const Module) bool {
    if (module.wrap_kind != .none or module.in_async_cone) return false;
    var package = false;
    var file = false;
    for (module.import_records) |record| switch (record.kind) {
        .static_import, .side_effect, .re_export => if (record.is_external) {
            package = true;
        } else if (!record.resolved.isNone()) {
            file = true;
        },
        else => {},
    };
    return package and file;
}

/// The packages that a CommonJS file loads, in the order of its statements.
pub fn packages(arena: std.mem.Allocator, module: *const Module) ![]const Load {
    var loads: std.ArrayList(Load) = .empty;
    for (module.import_records, 0..) |record, index| switch (record.kind) {
        .static_import, .side_effect, .re_export => {
            if (!record.is_external or record.ts_elided or onlyTypes(module, index)) continue;
            try append(arena, &loads, .{ .package = record.externalName() });
        },
        else => {},
    };
    return loads.items;
}

fn onlyTypes(module: *const Module, record: usize) bool {
    const semantic = &(module.semantic orelse return false);
    var found = false;
    for (module.import_bindings) |binding| {
        if (binding.import_record_index != record) continue;
        if (!isImportElided(module, semantic, binding)) return false;
        found = true;
    }
    return found;
}

/// The loads that have to stand in front of the statements, which load `printed` in this order.
pub fn ahead(arena: std.mem.Allocator, module: *const Module, printed: []const Load) ![]const Load {
    var wanted: std.ArrayList(Load) = .empty;
    for (module.import_records) |record| switch (record.kind) {
        .static_import, .side_effect, .re_export => {
            const load: Load = if (record.is_external) .{ .package = record.externalName() } else .{ .file = record.resolved };
            if (has(printed, load)) try append(arena, &wanted, load);
        },
        else => {},
    };
    var count: usize = 0;
    while (!inOrder(wanted.items, count, printed)) count += 1;
    return wanted.items[0..count];
}

/// Whether `printed` has the loads behind the first `count` in the order of `wanted`.
fn inOrder(wanted: []const Load, count: usize, printed: []const Load) bool {
    var next = count;
    for (printed) |load| {
        if (!has(wanted[count..], load)) continue;
        if (!load.eql(wanted[next])) return false;
        next += 1;
    }
    return true;
}

fn append(arena: std.mem.Allocator, loads: *std.ArrayList(Load), load: Load) !void {
    if (!has(loads.items, load)) try loads.append(arena, load);
}

fn has(loads: []const Load, load: Load) bool {
    for (loads) |known| if (known.eql(load)) return true;
    return false;
}
