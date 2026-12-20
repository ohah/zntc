//! File-backed TypeScript configuration belongs to the host. Keep one
//! generation alive while the incremental compiler borrows its option strings.
const std = @import("std");
const lib = @import("../root.zig");
const config = lib.config;
const merge = lib.tsconfig_merge;
const BundleOptions = lib.bundler.BundleOptions;
const Session = lib.bundler.IncrementalBundler;

pub const Source = struct {
    project: ?[]const u8 = null,
    raw: ?[]const u8 = null,
    explicit: merge.ExplicitFlags = .{},
    extra_inputs: []const []const u8 = &.{},
    // Only the native CLI inherits target and sourceMap from tsconfig.
    cli_defaults: bool = false,
    /// The CLI makes source paths relative to its working directory. The
    /// development server supplies its own root independently of sourceMap.
    cli_root: ?[]const u8 = null,
};

pub const State = struct {
    arena: std.heap.ArenaAllocator,
    source: ?Source,
    inputs: []const []const u8 = &.{},
    out_dir: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, source: ?Source) State {
        return .{ .arena = .init(allocator), .source = source };
    }

    pub fn deinit(self: *State) void {
        self.arena.deinit();
    }

    /// Called once per configuration generation. All temporary paths and
    /// parsed values for this generation share the same arena.
    pub fn discover(self: *State, io: std.Io, entry_path: []const u8) !?[]const u8 {
        const source = self.source orelse return null;
        if (source.raw != null) return null;
        const a = self.arena.allocator();
        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a);
        if (source.project) |path| return try std.fs.path.resolve(a, &.{ cwd, path });
        const entry = try std.fs.path.resolve(a, &.{ cwd, entry_path });
        var missing: std.ArrayList([]const u8) = .empty;
        const project = try config.TsConfig.findTsconfigTracking(a, io, std.fs.path.dirname(entry) orelse cwd, &missing);
        self.inputs = missing.items;
        return project;
    }

    /// The native CLI also uses the initial config for output policy. Borrow
    /// that parse rather than reading or merging the same file twice.
    pub fn track(self: *State, io: std.Io, ts: *const config.TsConfig, opts: *BundleOptions) !void {
        const source = self.source orelse return;
        self.out_dir = ts.out_dir;
        const a = self.arena.allocator();
        var inputs: std.ArrayList([]const u8) = .empty;
        try inputs.appendSlice(a, self.inputs);
        for (ts.input_paths.items) |name| {
            const path = try std.fs.path.resolve(a, &.{name});
            try inputs.append(a, path);
            const real = std.Io.Dir.cwd().realPathFileAlloc(io, path, a) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            if (!std.mem.eql(u8, path, real)) try inputs.append(a, real);
        }
        const count = inputs.items.len;
        try inputs.appendSlice(a, source.extra_inputs);
        self.inputs = inputs.items[0..count];
        opts.config_inputs = inputs.items;
    }

    pub fn apply(self: *State, io: std.Io, opts: *BundleOptions) !void {
        const source = self.source orelse return;
        if (opts.entry_points.len == 0) return;
        const a = self.arena.allocator();
        const project = try self.discover(io, opts.entry_points[0]);
        const ts = if (source.raw) |raw|
            try config.TsConfig.parseFromString(a, raw)
        else if (project) |path|
            try config.TsConfig.loadForBuild(a, io, path)
        else
            config.TsConfig{};
        try self.track(io, &ts, opts);
        opts.ts_paths = if (project != null and ts.paths.len != 0)
            (try config.resolveTsPaths(a, config.tsconfigDirFromPath(project.?), &ts)).entries
        else
            &.{};
        const flags = merge.merge(&ts, source.explicit);
        opts.experimental_decorators = flags.experimental_decorators;
        opts.emit_decorator_metadata = flags.emit_decorator_metadata;
        opts.use_define_for_class_fields = flags.use_define_for_class_fields;
        opts.verbatim_module_syntax = flags.verbatim_module_syntax;
        opts.jsx_runtime = flags.jsx_runtime;
        opts.jsx_factory = flags.jsx_factory;
        opts.jsx_fragment = flags.jsx_fragment;
        opts.jsx_import_source = flags.jsx_import_source;
        if (source.cli_defaults) {
            if (opts.platform != .react_native) opts.unsupported = flags.unsupported;
            opts.sourcemap.enable = flags.sourcemap;
            if (source.cli_root) |root| opts.root_dir = if (opts.dev_mode or flags.sourcemap) root else null;
        }
    }

    pub fn build(self: *State, io: std.Io, session: *Session, request: Session.Request) !lib.bundler.BundleResult {
        if (self.source != null and self.inputs.len == 0)
            try self.apply(io, &session.options)
        else
            try self.refresh(io, session, request.changed_paths orelse &.{});
        return session.build(io, request);
    }

    pub fn refresh(self: *State, io: std.Io, session: *Session, changed: []const []const u8) !void {
        if (self.source == null) return;
        if (self.inputs.len == 0) return;
        for (self.inputs) |name| {
            for (changed) |path| {
                if (!std.mem.eql(u8, name, path)) continue;
                var next = init(self.arena.child_allocator, self.source);
                errdefer next.deinit();
                var options = session.options;
                try next.apply(io, &options);
                session.reconfigure(options);
                self.deinit();
                self.* = next;
                return;
            }
        }
    }
};
