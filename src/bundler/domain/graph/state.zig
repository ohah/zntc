const std = @import("std");
const types = @import("../types.zig");
const module_mod = @import("module.zig");
const pkg_json = @import("../dependency/package_json.zig");

pub const PkgInfo = struct {
    is_module: bool,
    side_effects: pkg_json.PackageJson.SideEffects,
    /// 이 디렉토리에 package.json 이 **실제로 있었는지**. `is_module=false` 하나로는
    /// "없음" 과 "있는데 type 이 module 이 아님" 을 구분할 수 없는데, Node 의 형식 판정은
    /// 그 둘을 다르게 다룬다 — 없으면 위로 계속 올라가고, 있으면 거기서 끝난다.
    found: bool = false,
};

pub const WorkerEntry = struct {
    /// Resolved absolute worker file path.
    resolved_path: []const u8,
    /// Module index that references the worker.
    source_module: types.ModuleIndex,
    /// Import record index inside the source module.
    record_index: u32,
};

/// A dependency usually needs just one export. Borrow the name from the
/// importer's parse arena and allocate a list only for a second distinct name.
/// No pointers into the table itself survive a rehash or graph renumbering.
pub const RequestedExports = union(enum) {
    none,
    all,
    one: []const u8,
    many: std.ArrayListUnmanaged([]const u8),

    pub fn deinit(self: *RequestedExports, allocator: std.mem.Allocator) void {
        if (self.* == .many) self.many.deinit(allocator);
        self.* = .none;
    }

    /// The one-element view borrows the receiver. Use it only while the
    /// caller holds the table lock and before any mutation of the request.
    pub fn names(self: *const RequestedExports) []const []const u8 {
        return switch (self.*) {
            .none, .all => &.{},
            .one => |*name| @as(*const [1][]const u8, name),
            .many => |list| list.items,
        };
    }

    pub fn contains(self: *const RequestedExports, name: []const u8) bool {
        for (self.names()) |n| {
            if (std.mem.eql(u8, n, name)) return true;
        }
        return false;
    }

    /// The caller has checked for duplicates and handled wildcard requests.
    pub fn appendNew(self: *RequestedExports, allocator: std.mem.Allocator, name: []const u8) !void {
        switch (self.*) {
            .none => self.* = .{ .one = name },
            .one => |first| {
                var list: std.ArrayListUnmanaged([]const u8) = .empty;
                // Keep the first name intact if promotion fails.
                try list.appendSlice(allocator, &.{ first, name });
                self.* = .{ .many = list };
            },
            .many => |*list| try list.append(allocator, name),
            .all => unreachable,
        }
    }
};

pub const ModuleList = @import("module_list.zig").StableSegmentedList(module_mod.Module);
pub const ModulesIterator = ModuleList.ConstIterator;
