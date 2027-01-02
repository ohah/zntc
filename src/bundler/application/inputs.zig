//! One build collects all paths outside the parent HMR registry. A worker
//! transfers its paths here before releasing its graph and resolver arena.
const std = @import("std");
const FileSystem = @import("../ports/filesystem.zig").FileSystem;
const InputSet = @import("../domain/dependency/input_set.zig").InputSet;
const ModuleGraph = @import("../domain/graph/graph.zig").ModuleGraph;
const ResolveCache = @import("../domain/dependency/resolve_cache.zig").ResolveCache;
const Allocator = std.mem.Allocator;

pub const Inputs = struct {
    reload: InputSet,
    resolver: InputSet,
    missing: InputSet,

    pub fn init(allocator: Allocator) Inputs {
        return .{ .reload = .{ .allocator = allocator }, .resolver = .{ .allocator = allocator }, .missing = .{ .allocator = allocator } };
    }

    pub fn deinit(self: *Inputs) void {
        self.reload.deinit();
        self.resolver.deinit();
        self.missing.deinit();
    }

    pub fn addResolver(self: *Inputs, cache: *ResolveCache) !void {
        try self.resolver.merge(&cache.inputs);
        try self.missing.merge(&cache.missing);
    }

    pub fn add(self: *Inputs, path: []const u8) !void {
        try self.reload.add(path);
    }

    pub fn collectGraph(self: *Inputs, io: std.Io, graph: *ModuleGraph, role: enum { parent, worker }) !void {
        var it = graph.modulesIterator();
        while (it.next()) |module| {
            if (role == .worker) try self.add(module.diskPath());
            if (module.asset_data) |asset| {
                for (asset.scale_inputs) |path| try self.add(path);
            }
            // A new file in one of these folders changes what import.meta.glob stands for.
            for (module.glob_dirs) |dir| {
                const exists = if (graph.filesystem.statFile(io, dir)) |stat| stat.is_dir else |_| false;
                try (if (exists) &self.reload else &self.missing).add(dir);
            }
        }
    }

    pub fn changed(self: *const Inputs, graph: *const ModuleGraph, files: *const std.StringHashMapUnmanaged(void)) bool {
        var it = files.keyIterator();
        while (it.next()) |path| {
            if (self.reload.contains(path.*) or self.resolver.contains(path.*) or self.missing.contains(path.*) or
                graph.resolve_cache.inputs.contains(path.*) or graph.resolve_cache.missing.contains(path.*)) return true;
        }
        return false;
    }

    /// The runtime is found like the package would be by an import: in the folders above
    /// `dir` as it is named, above the place it really is, and above the working directory.
    ///
    /// Keep the lookup path as well as the physical path. A higher-priority
    /// missing candidate can appear while the fallback is still in use.
    pub fn readRefresh(self: *Inputs, filesystem: FileSystem, io: std.Io, dir: []const u8) !?[]const u8 {
        const allocator = self.reload.allocator;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const cwd = try realFolder(filesystem, io, a, ".");
        const named = try std.fs.path.resolve(a, &.{ cwd, dir });
        for ([_][]const u8{ named, try realFolder(filesystem, io, a, named), cwd }) |start| {
            var above: ?[]const u8 = start;
            while (above) |folder| : (above = std.fs.path.dirname(folder)) {
                if (std.mem.eql(u8, std.fs.path.basename(folder), "node_modules")) continue;
                const path = try std.fs.path.join(a, &.{ folder, "node_modules/react-refresh/cjs/react-refresh-runtime.development.js" });
                const real = filesystem.realpath(io, a, path) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    if (err == error.NotFound) try self.missing.add(path);
                    continue;
                };
                try self.add(path);
                try self.add(real);
                return filesystem.readBytes(io, allocator, real, 1024 * 1024) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    continue;
                };
            }
        }
        return null;
    }

    fn realFolder(filesystem: FileSystem, io: std.Io, allocator: Allocator, path: []const u8) ![]const u8 {
        return filesystem.realpath(io, allocator, path) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => path,
        };
    }

    /// A disk file may be both an imported module and an auxiliary input.
    /// Keep it once, in the stronger (full-reload) category. Resolver paths
    /// follow for the existing protectedInputs API, then the names no lookup
    /// found: the build never read those.
    pub fn snapshot(self: *Inputs, graph: *ModuleGraph, result: anytype) !void {
        try self.addResolver(graph.resolve_cache);
        const a = self.reload.allocator;
        const aux = try self.reload.ordered();
        const resolver = try self.resolver.ordered();
        const missing = try self.missing.ordered();
        var css: std.ArrayList([]const u8) = .empty;
        defer css.deinit(a);
        errdefer for (css.items) |path| a.free(path);
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(a);
        errdefer for (paths.items) |path| a.free(path);
        try paths.ensureTotalCapacity(a, graph.moduleCount() + aux.len + missing.len + resolver.len);
        var real: std.ArrayList([]const u8) = .empty;
        errdefer real.deinit(a);
        try real.ensureTotalCapacity(a, graph.moduleCount());
        var it = graph.modulesIterator();
        while (it.next()) |module| {
            const path = module.diskPath();
            // Even a shared worker input can also be a page stylesheet.
            if (module.module_type == .css and module.css_data != null) {
                try css.ensureUnusedCapacity(a, 1);
                css.appendAssumeCapacity(try a.dupe(u8, module.filePath()));
            }
            if (self.reload.contains(path) or self.resolver.contains(path)) continue;
            paths.appendAssumeCapacity(try a.dupe(u8, path));
            if (module.is_real_path and module.prepared_path == null and module.module_type.isJavaScriptLike())
                real.appendAssumeCapacity(paths.items[paths.items.len - 1]);
        }
        const reload_start = paths.items.len;
        for (aux) |path| {
            if (!self.resolver.contains(path)) paths.appendAssumeCapacity(try a.dupe(u8, path));
        }
        const resolver_start = paths.items.len;
        for (resolver) |path| paths.appendAssumeCapacity(try a.dupe(u8, path));
        const missing_start = paths.items.len;
        for (missing) |path| {
            if (self.reload.contains(path) or self.resolver.contains(path) or graph.path_to_module.contains(path)) continue;
            paths.appendAssumeCapacity(try a.dupe(u8, path));
        }
        result.css_module_paths = try css.toOwnedSlice(a);
        result.real_inputs = try real.toOwnedSlice(a);
        if (paths.items.len != 0) {
            const owned = try paths.toOwnedSlice(a);
            result.module_paths = owned;
            result.full_reload_inputs = owned[reload_start..];
            result.protected_inputs = owned[resolver_start..missing_start];
            result.missing_inputs = owned[missing_start..];
        }
    }
};
