//! File-backed TypeScript and app configuration belong to the host. Keep one
//! generation alive while the incremental compiler borrows its option strings.
const std = @import("std");
const lib = @import("../root.zig");
const config = lib.config;
const merge = lib.tsconfig_merge;
const BundleOptions = lib.bundler.BundleOptions;
const Session = lib.bundler.IncrementalBundler;

/// The CLI owns the app until the server has stopped. The watch thread alone
/// publishes HTML, and every eager or lazy HTTP build copies a coherent set of
/// defines into its own configuration arena before releasing the lock.
pub const App = struct {
    // The watcher may have to replace all subscriptions after a build. Detect
    // edits made between the original read and (re)arming, including a file
    // which did not exist when the app started. Only the watch thread polls.
    const Version = struct {
        inode: std.Io.File.INode,
        size: u64,
        mtime: i128,
        ctime: i128,

        fn read(io: std.Io, path: []const u8) ?Version {
            const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
            return .{
                .inode = stat.inode,
                .size = stat.size,
                .mtime = stat.mtime.toNanoseconds(),
                .ctime = stat.ctime.toNanoseconds(),
            };
        }
    };

    paths: [5][]const u8,
    versions: [5]?Version,
    allocator: std.mem.Allocator,
    options: lib.app.build.AppDevPrepareOptions,
    prepared: lib.app.build.AppDevPrepareResult,
    mutex: std.Io.Mutex = .init,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, options: lib.app.build.AppDevPrepareOptions) !App {
        const names = try lib.app.env.fileNames(options.mode, allocator);
        defer lib.app.env.freeFileNames(names, allocator);
        const cwd = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd);
        var paths: [5][]const u8 = undefined;
        var count: usize = 0;
        errdefer for (paths[0..count]) |path| allocator.free(path);
        paths[0] = try std.fs.path.resolve(allocator, &.{ cwd, options.root, options.entry_html });
        count += 1;
        const dir = options.env_dir orelse options.root;
        for (names) |name| {
            paths[count] = try std.fs.path.resolve(allocator, &.{ cwd, dir, name });
            count += 1;
        }
        var versions: [5]?Version = undefined;
        for (paths, &versions) |path, *version| version.* = Version.read(io, path);
        return .{
            .allocator = allocator,
            .paths = paths,
            .versions = versions,
            .options = options,
            .prepared = try lib.app.build.prepareDev(allocator, io, options),
        };
    }

    pub fn deinit(self: *App) void {
        for (self.paths) |path| self.allocator.free(path);
        self.prepared.deinit(self.allocator);
    }

    pub fn changedInput(self: *const App, io: std.Io) ?[]const u8 {
        for (self.paths, self.versions) |path, version| {
            if (!std.meta.eql(version, Version.read(io, path))) return path;
        }
        return null;
    }

    fn reload(self: *App, io: std.Io, config_inputs: []const []const u8) !void {
        var options = self.options;
        options.clean = false;
        options.expected_entry = self.prepared.entry_path;
        options.config_inputs = config_inputs;
        // Readers starting during HTML publication must wait for its matching
        // JS definitions. Existing requests already own their copies.
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.paths, &self.versions) |path, *version| version.* = Version.read(io, path);
        var next = try lib.app.build.prepareDev(self.allocator, io, options);
        defer next.deinit(self.allocator);
        // entry_path remains borrowed by the server until shutdown.
        std.mem.swap([]const u8, &self.prepared.entry_path, &next.entry_path);
        std.mem.swap(lib.app.build.AppDevPrepareResult, &self.prepared, &next);
    }

    fn copyDefines(self: *App, io: std.Io, arena: std.mem.Allocator) ![]const lib.app.env.DefineEntry {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entries = try arena.alloc(lib.app.env.DefineEntry, self.prepared.defines.len);
        for (entries, self.prepared.defines) |*entry, src| {
            entry.* = .{ .key = try arena.dupe(u8, src.key), .value = try arena.dupe(u8, src.value) };
        }
        return entries;
    }
};

pub const Source = struct {
    app: ?*App = null,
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
    app_inputs: []const []const u8 = &.{},
    retry_app: bool = false,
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
        return self.trackGeneration(io, ts, opts, false);
    }

    fn trackGeneration(self: *State, io: std.Io, ts: *const config.TsConfig, opts: *BundleOptions, reload_app: bool) !void {
        const source = self.source orelse return;
        self.out_dir = ts.out_dir;
        const a = self.arena.allocator();
        var inputs: std.ArrayList([]const u8) = .empty;
        try inputs.appendSlice(a, self.inputs);
        for (ts.input_paths.items) |name| try self.trackPath(io, &inputs, try std.fs.path.resolve(a, &.{name}));
        const app_start = inputs.items.len;
        if (source.app) |app| {
            for (app.paths) |path| try self.trackPath(io, &inputs, path);
            if (reload_app) {
                // Prepare validates its own linked files. Track the new HTML's
                // stylesheet set once, after the generation has been replaced.
                const end = inputs.items.len;
                try inputs.appendSlice(a, source.extra_inputs);
                try app.reload(io, inputs.items);
                inputs.items.len = end;
            }
            app.mutex.lockUncancelable(io);
            defer app.mutex.unlock(io);
            for (app.prepared.stylesheets) |sheet| try self.trackPath(io, &inputs, try a.dupe(u8, sheet.source));
            for (app.prepared.assets) |path| try self.trackPath(io, &inputs, try a.dupe(u8, path));
        }
        const count = inputs.items.len;
        try inputs.appendSlice(a, source.extra_inputs);
        self.inputs = inputs.items[0..count];
        self.app_inputs = inputs.items[app_start..count];
        opts.config_inputs = inputs.items;
    }

    /// Keep absent candidates and the lexical name of a symlink. Creation,
    /// retargeting and edits to the physical target can all change config.
    fn trackPath(self: *State, io: std.Io, inputs: *std.ArrayList([]const u8), path: []const u8) !void {
        const a = self.arena.allocator();
        try inputs.append(a, path);
        const real = std.Io.Dir.cwd().realPathFileAlloc(io, path, a) catch |err| {
            if (err == error.OutOfMemory) return err;
            return;
        };
        if (!std.mem.eql(u8, path, real)) try inputs.append(a, real);
    }

    pub fn apply(self: *State, io: std.Io, opts: *BundleOptions) !void {
        try self.applyGeneration(io, opts, false);
    }

    fn applyGeneration(self: *State, io: std.Io, opts: *BundleOptions, reload_app: bool) !void {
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
        opts.ts_paths = if (project != null and ts.paths.len != 0)
            (try config.resolveTsPaths(a, config.tsconfigDirFromPath(project.?), &ts)).entries
        else
            &.{};
        try self.trackGeneration(io, &ts, opts, reload_app);
        if (source.app) |app| opts.define = try app.copyDefines(io, a);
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
        if (self.source == null or (!self.retry_app and !touches(self.inputs, changed))) return;
        const reload_app = self.retry_app or touches(self.app_inputs, changed);
        errdefer self.retry_app = reload_app;
        var next = init(self.arena.child_allocator, self.source);
        errdefer next.deinit();
        var options = session.options;
        try next.applyGeneration(io, &options, reload_app);
        session.reconfigure(options);
        self.deinit();
        self.* = next;
    }

    fn touches(inputs: []const []const u8, changed: []const []const u8) bool {
        for (inputs) |name| for (changed) |path| {
            if (std.mem.eql(u8, name, path)) return true;
        };
        return false;
    }
};

test "native app env creation, replacement, deletion and recovery refresh HTML and compiler together" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "config");
    const source_html = "<title>%VITE_TITLE%:%VITE_FIXED%</title><script type=\"module\" src=\"/main.js\"></script>";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "index.html", .data = source_html });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "main.js", .data = "console.log(import.meta.env.VITE_TITLE, import.meta.env.VITE_FIXED);" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config/.env", .data = "VITE_TITLE=BASE_MARKER\nVITE_FIXED=unwanted\n" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    const dir = try tmp.dir.realPathFileAlloc(t.io, "config", a);
    defer a.free(dir);
    const local = try std.fs.path.join(a, &.{ dir, ".env.development.local" });
    defer a.free(local);
    var shell = std.process.Environ.Map.init(a);
    defer shell.deinit();
    try shell.put("VITE_FIXED", "FROM_SHELL");
    var app = try App.init(a, t.io, .{ .root = root, .env_dir = dir, .shell = lib.app.env.shellFromMap(&shell), .clean = true });
    defer app.deinit();
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".zntc-dev/keep", .data = "kept over reloads" });

    const source: Source = .{ .app = &app, .project = root };
    const entries = [_][]const u8{app.prepared.entry_path};
    var options: BundleOptions = .{ .entry_points = &entries, .dev_mode = true, .platform = .browser };
    // Keep a simulated in-flight HTTP request alive across all replacements.
    var pending = State.init(a, source);
    defer pending.deinit();
    try pending.apply(t.io, &options);
    const original = options.define;
    var state = State.init(a, source);
    defer state.deinit();
    try state.apply(t.io, &options);
    var session = Session.init(a, options);
    defer session.deinit();
    for ([_][]const u8{ "BASE_MARKER", "FIRST_MARKER", "OTHER_MARKER", "BASE_MARKER" }, 0..) |expected, i| {
        if (i == 3) {
            try tmp.dir.deleteFile(t.io, "config/.env.development.local");
        } else if (i != 0) {
            const text = try std.fmt.allocPrint(a, "VITE_TITLE={s}\n", .{expected});
            defer a.free(text);
            try tmp.dir.writeFile(t.io, .{ .sub_path = "config/.env.development.local", .data = text });
        }
        // Simulate an event lost while the watcher replaces subscriptions.
        const detected = if (i == 0) null else app.changedInput(t.io) orelse return error.MissedAppInput;
        const result = try state.build(t.io, &session, .{ .changed_paths = if (detected) |path| &.{path} else null });
        try t.expect(app.changedInput(t.io) == null);
        defer result.deinit(a);
        try t.expect(!result.hasErrors());
        try t.expect(session.full_reload and session.isAuxiliary(local));
        try t.expect(std.mem.indexOf(u8, result.output, expected) != null);
        try t.expect(std.mem.indexOf(u8, result.output, "FROM_SHELL") != null);
        try t.expect(std.mem.indexOf(u8, result.output, "unwanted") == null);
        const html = try tmp.dir.readFileAlloc(t.io, ".zntc-dev/index.html", a, .limited(4096));
        defer a.free(html);
        try t.expect(std.mem.indexOf(u8, html, expected) != null);
        try t.expect(std.mem.indexOf(u8, html, "FROM_SHELL") != null);
        try tmp.dir.access(t.io, ".zntc-dev/keep", .{});
        var http = State.init(a, source);
        defer http.deinit();
        var http_options: BundleOptions = .{ .entry_points = &entries };
        try http.apply(t.io, &http_options);
        for (http_options.define) |entry| {
            if (!std.mem.eql(u8, entry.key, "import.meta.env.VITE_TITLE")) continue;
            try t.expect(std.mem.indexOf(u8, entry.value, expected) != null);
            break;
        } else return error.MissingDefinition;
        for (original) |entry| {
            if (std.mem.eql(u8, entry.key, "import.meta.env.VITE_TITLE")) try t.expectEqualStrings("\"BASE_MARKER\"", entry.value);
        }
    }
    // Files the page uses are inputs of it as well, even before they exist.
    const banner = "<script src=\"/banner.js\"></script>" ++ source_html;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "index.html", .data = banner });
    const page = try tmp.dir.realPathFileAlloc(t.io, "index.html", a);
    defer a.free(page);
    const with_banner = try state.build(t.io, &session, .{ .changed_paths = &.{page} });
    defer with_banner.deinit(a);
    const script = try std.fs.path.join(a, &.{ root, "banner.js" });
    defer a.free(script);
    try t.expect(session.isAuxiliary(script));
    for ([_][]const u8{ "one", "two" }) |text| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "banner.js", .data = text });
        const rebuilt = try state.build(t.io, &session, .{ .changed_paths = &.{script} });
        defer rebuilt.deinit(a);
        const served = try tmp.dir.readFileAlloc(t.io, ".zntc-dev/banner.js", a, .limited(64));
        defer a.free(served);
        try t.expectEqualStrings(text, served);
    }
    // A rejected preparation must leave the previous configuration usable.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "index.html", .data = "<script type=\"module\" src=\"/other.js\"></script>" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config/.env.development.local", .data = "VITE_TITLE=RECOVERED\n" });
    try t.expectError(error.DevEntryChanged, state.refresh(t.io, &session, &.{local}));
    const previous = try tmp.dir.readFileAlloc(t.io, ".zntc-dev/index.html", a, .limited(4096));
    defer a.free(previous);
    try t.expect(std.mem.indexOf(u8, previous, "BASE_MARKER") != null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "index.html", .data = source_html });
    const input_html = try tmp.dir.realPathFileAlloc(t.io, "index.html", a);
    defer a.free(input_html);
    try t.expect(session.isAuxiliary(input_html));
    const recovered = try state.build(t.io, &session, .{ .changed_paths = &.{input_html} });
    defer recovered.deinit(a);
    try t.expect(!recovered.hasErrors());
    try t.expect(std.mem.indexOf(u8, recovered.output, "RECOVERED") != null);
}
