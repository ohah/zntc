//! `export * as ns` of a file, and `import * as ns` used as a value, are written as one object. The
//! names that the file passes on from CommonJS files and external packages are known only when the
//! program runs, so they are copied onto the object when the turn of the file has come: in front of
//! the next file, also when it has no code of its own.

const std = @import("std");
const Module = @import("../graph/module.zig").Module;
const Linker = @import("../linking/linker.zig").Linker;
const star_sources = @import("../linking/star_sources.zig");

pub const Pending = struct {
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    const Entry = struct {
        file: *const Module,
        sources: []const star_sources.Source,
        done: bool = false,

        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return a.file.exec_index < b.file.exec_index;
        }
    };

    pub fn deinit(self: *Pending, a: std.mem.Allocator) void {
        for (self.entries.items) |entry| a.free(entry.sources);
        self.entries.deinit(a);
    }

    pub fn add(self: *Pending, a: std.mem.Allocator, linker: ?*const Linker, file: *const Module) !void {
        const l = linker orelse return;
        if (file.wrap_kind != .none) return;
        for (file.export_bindings) |binding| {
            if (binding.kind == .re_export_star) break;
        } else return;
        const sources = try star_sources.collect(a, l, file);
        errdefer a.free(sources);
        if (sources.len == 0) return a.free(sources);
        try self.entries.append(a, .{ .file = file, .sources = sources });
    }

    pub fn sort(self: *Pending) void {
        std.mem.sort(Entry, self.entries.items, {}, Entry.lessThan);
    }

    /// `next` is the file that is written now, null behind the last one. Whether a namespace is an
    /// object turns out when a file that reads it is written, so an entry can wait for that.
    pub fn writeBefore(self: *Pending, out: *std.ArrayList(u8), a: std.mem.Allocator, linker: ?*const Linker, next: ?*const Module) !void {
        if (self.entries.items.len == 0) return;
        const l = linker orelse return;
        if (next) |file| if (file.wrap_kind != .none) return;
        for (self.entries.items) |*entry| {
            if (next) |file| if (entry.file.exec_index >= file.exec_index) return;
            if (entry.done) continue;
            const object = l.sharedNamespaceEmittedName(l.sharedNamespaceOutputRef(entry.file.index) orelse continue) orelse continue;
            entry.done = true;
            const copies = try @import("entry_exports.zig").emitStarCopies(a, l, entry.sources, object, false);
            defer a.free(copies);
            try out.appendSlice(a, copies);
        }
    }
};
