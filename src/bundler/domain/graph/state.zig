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
/// No pointers into the table itself survive growth or graph renumbering.
pub const RequestedExports = union(enum) {
    /// No consumer has supplied any information, e.g. a synthetic root.
    none,
    /// The module is linked, but no name from this re-export was requested.
    empty,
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
            .none, .empty, .all => &.{},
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
            .none, .empty => self.* = .{ .one = name },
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

/// Discovery assigns contiguous module indices. A slot stays empty until
/// its first request. This is distinct from a wildcard request, including
/// for modules registered without a corresponding import record.
pub const ExportRequests = struct {
    rows: std.ArrayList(RequestedExports) = .empty,

    pub fn ensureLength(self: *ExportRequests, allocator: std.mem.Allocator, len: usize) !void {
        const old = self.rows.items.len;
        if (old >= len) return;
        try self.rows.resize(allocator, len);
        @memset(self.rows.items[old..], .none);
    }

    /// Borrow only while holding requested_exports_mutex during discovery.
    pub fn slot(self: *ExportRequests, allocator: std.mem.Allocator, index: u32) !*RequestedExports {
        try self.ensureLength(allocator, @as(usize, index) + 1);
        return &self.rows.items[index];
    }

    pub fn getPtr(self: *const ExportRequests, index: u32) ?*const RequestedExports {
        if (index >= self.rows.items.len or self.rows.items[index] == .none) return null;
        return &self.rows.items[index];
    }

    pub fn get(self: *const ExportRequests, index: u32) ?RequestedExports {
        return (self.getPtr(index) orelse return null).*;
    }

    pub fn clearRetainingCapacity(self: *ExportRequests, allocator: std.mem.Allocator) void {
        for (self.rows.items) |*row| row.deinit(allocator);
        self.rows.clearRetainingCapacity();
    }

    pub fn deinit(self: *ExportRequests, allocator: std.mem.Allocator) void {
        self.clearRetainingCapacity(allocator);
        self.rows.deinit(allocator);
    }
};

pub const ModuleList = @import("module_list.zig").StableSegmentedList(module_mod.Module);
pub const ModulesIterator = ModuleList.ConstIterator;
