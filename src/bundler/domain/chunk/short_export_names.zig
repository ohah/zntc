//! Short names for what one chunk takes from another.
//!
//! Both chunks contain the name, and a chunk with another text gets another file name, which
//! browsers load again. So the name depends on the file and the export alone: counting the exports
//! would rename most of them when one is added.

const std = @import("std");
const Linker = @import("../linking/linker.zig").Linker;
const Module = @import("../graph/module.zig").Module;
const module_id = @import("../graph/module_id.zig");
const mangler = @import("../../../codegen/mangler.zig");
const Names = std.StringHashMapUnmanaged(void);

const longest = 3;

pub const ShortExportNames = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8 = "",
    /// Names that mean something else already.
    taken: Names = .empty,

    /// Null when names stay as they are in the source.
    pub fn init(allocator: std.mem.Allocator, linker: *const Linker, preserve_modules: bool) !?ShortExportNames {
        const graph = linker.graph;
        if (!graph.minify_identifiers or preserve_modules or graph.lazy_compilation or graph.dev_mode) return null;
        var self: ShortExportNames = .{ .arena = .init(allocator) };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        var paths: std.ArrayList([]const u8) = .empty;
        var modules = graph.modulesIterator();
        while (modules.next()) |module| {
            if (linker.tree_shaker_active and !module.is_included) continue;
            if (std.fs.path.isAbsolute(module.path)) try paths.append(a, module.path);
            // The public names of a chunk stand next to the short ones.
            for (module.export_bindings) |binding| try self.take(binding.exported_name);
            // `eval` keeps the names of the source.
            const semantic = if (module.semantic) |*value| value else continue;
            for (semantic.scopes) |scope| {
                if (!scope.blocksMangling()) continue;
                for (semantic.scope_maps) |scope_map| {
                    var names = scope_map.keyIterator();
                    while (names.next()) |name| try self.take(name.*);
                }
                break;
            }
        }
        self.root = try module_id.commonAncestorDir(a, paths.items);
        return self;
    }

    pub fn deinit(self: *ShortExportNames) void {
        self.arena.deinit();
    }

    fn take(self: *ShortExportNames, name: []const u8) !void {
        if (name.len <= longest) try self.taken.put(self.arena.allocator(), name, {});
    }

    /// The result belongs to `allocator`.
    pub fn select(self: *ShortExportNames, allocator: std.mem.Allocator, module: *const Module, export_name: []const u8, used: *const Names, globals: *const Names) ![]const u8 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(try module_id.moduleId(self.arena.allocator(), module.path, self.root));
        hasher.update("\x00");
        hasher.update(export_name);
        var hash = hasher.final();
        // 54 names have one character. They are left to the chunks themselves.
        const two = 54 * 64;
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            const number: u32 = @intCast(if (attempt < 4) 54 + hash % two else 54 + two + hash % (two * 64));
            hash = std.hash.int(hash);
            var buffer: [8]u8 = undefined;
            const name = mangler.base54(number, &buffer);
            // `$` begins the names of the runtime.
            if (name[0] == '$' or mangler.isReservedOrGlobal(name) or Linker.isReservedName(name)) continue;
            if (self.taken.contains(name) or used.contains(name) or globals.contains(name)) continue;
            return allocator.dupe(u8, name);
        }
    }
};
