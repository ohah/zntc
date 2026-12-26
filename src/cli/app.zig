//! `zntc dev/build/preview` CLI subcommands.

const std = @import("std");
const lib = @import("zntc_lib");

const app_build = lib.app.build;
const bundle_cli = @import("bundle.zig");
const cli_options = @import("options.zig");
const CliOptions = cli_options.CliOptions;

pub const Command = enum { dev, build, preview };

/// What only an application has. All other options are those of a bundle.
pub const Options = struct {
    command: Command,
    root_or_outdir: ?[]const u8 = null,
    outdir: ?[]const u8 = null,
    entry_html: []const u8 = "index.html",
    public_dir: ?[]const u8 = "public",
    base: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    env_dir: ?[]const u8 = null,
    env_prefixes: std.ArrayList([]const u8) = .empty,
    env_prefixes_explicit: bool = false,
    bundle: CliOptions,

    fn envPrefixes(self: *const Options) []const []const u8 {
        return if (self.env_prefixes_explicit) self.env_prefixes.items else lib.app.env.default_prefixes;
    }

    fn baseUrl(self: *const Options) []const u8 {
        return self.base orelse self.bundle.public_path orelse "/";
    }
};

pub fn parseCommandName(name: []const u8) ?Command {
    if (std.mem.eql(u8, name, "dev")) return .dev;
    if (std.mem.eql(u8, name, "build")) return .build;
    if (std.mem.eql(u8, name, "preview")) return .preview;
    return null;
}

/// Flags that a command does nothing with. Each is an error, so nobody waits for an effect.
const Foreign = struct { flags: []const []const u8, only: []const u8 };
const server_flags: Foreign = .{ .flags = &.{ "--port", "--host", "--open", "--proxy", "--allowed-hosts" }, .only = "zntc dev, zntc preview, --serve" };
const foreign_flags = [_]Foreign{
    .{ .flags = &.{ "--certfile", "--keyfile" }, .only = "--serve" },
    .{ .flags = &.{ "--watch", "-w", "--watch-json", "--watch-delay", "--watch-folder", "--watch-include", "--watch-exclude" }, .only = "zntc bundle --watch" },
    .{ .flags = &.{ "--bundle", "--serve", "--dev", "--stop-after", "--tokenize", "--test262" }, .only = "zntc <file>" },
    .{ .flags = &.{ "--rn-platform", "--asset-registry", "--no-asset-registry", "--worklet-transform", "--codegen-transform" }, .only = "--platform=react-native" },
};

fn foreignFlag(command: Command, arg: []const u8) ?struct { flag: []const u8, only: []const u8 } {
    for (foreign_flags ++ [_]Foreign{server_flags}, 0..) |group, i| {
        if (i == foreign_flags.len and command != .build) continue;
        for (group.flags) |flag| {
            if (std.mem.startsWith(u8, arg, flag) and (arg.len == flag.len or arg[flag.len] == '=')) return .{ .flag = flag, .only = group.only };
        }
    }
    return null;
}

/// Everything is allocated for the whole run. The caller hands in an arena.
pub fn parseArgs(allocator: std.mem.Allocator, io: std.Io, command: Command, args: []const []const u8) !Options {
    // 0.16: deprecatedWriter 제거. length-0 buffer = unbuffered (exit 전 flush 불필요).
    var stderr_state = std.Io.File.stderr().writerStreaming(io, &.{});
    const stderr = &stderr_state.interface;
    var opts: Options = .{ .command = command, .bundle = .{} };
    // The rest is read like the arguments of a bundle, after the name of the program.
    var rest: std.ArrayList([]const u8) = .empty;
    try rest.append(allocator, "zntc");

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return error.HelpRequested;
        } else if (foreignFlag(command, arg)) |foreign| {
            try stderr.print("zntc {s}: {s} has no effect on 'zntc {s}', only on {s}\n", .{ @tagName(command), foreign.flag, @tagName(command), foreign.only });
            std.process.exit(1);
        } else if (try appStringFlag(args, &i, "--outdir")) |value| {
            opts.outdir = value;
        } else if (try appStringFlag(args, &i, "--entry-html")) |value| {
            opts.entry_html = value;
        } else if (try appStringFlag(args, &i, "--public-dir")) |value| {
            opts.public_dir = if (std.mem.eql(u8, value, "false")) null else value;
        } else if (try appStringFlag(args, &i, "--base")) |value| {
            opts.base = value;
        } else if (try appStringFlag(args, &i, "--mode")) |value| {
            opts.mode = value;
        } else if (try appStringFlag(args, &i, "--env-dir")) |value| {
            opts.env_dir = value;
        } else if (try appStringFlag(args, &i, "--env-prefix")) |value| {
            opts.env_prefixes_explicit = true;
            try appendCsv(&opts.env_prefixes, allocator, value);
        } else for ([_][]const u8{ "--port=", "--host=", "--proxy=" }) |flag| {
            // A bundle that is served takes the value as an argument of its own.
            if (!std.mem.startsWith(u8, arg, flag)) continue;
            try rest.appendSlice(allocator, &.{ arg[0 .. flag.len - 1], arg[flag.len..] });
            break;
        } else {
            try rest.append(allocator, arg);
        }
    }

    // The folder of the page is known after a first look, and its config after the second one.
    const start: CliOptions = switch (command) {
        .preview => .{},
        .dev, .build => .{
            .is_bundle = true,
            .dev = command == .dev,
            .splitting = app_build.default_bundle.code_splitting,
            .entry_names = app_build.default_bundle.entry_names,
            .chunk_names = app_build.default_bundle.chunk_names,
            .css_names = app_build.default_bundle.css_names,
        },
    };
    const first = try cli_options.parseFrom(start, null, rest.items, allocator, io) orelse return error.HelpRequested;
    opts.root_or_outdir = first.input_file;
    if (first.extra_inputs.items.len > 0) {
        try stderr.print("zntc {s}: unexpected positional argument: {s}\n", .{ @tagName(command), first.extra_inputs.items[0] });
        std.process.exit(1);
    }
    const config_dir = if (command == .preview) null else opts.root_or_outdir orelse ".";
    opts.bundle = (try cli_options.parseFrom(start, config_dir, rest.items, allocator, io)).?;
    if (command == .preview) return opts;

    var refused = false;
    const bundle = &opts.bundle;
    const esm = "the scripts of a page are ES modules";
    const browser = "a page runs in a browser";
    const files = "a page has several files with names of their own, --outdir says where they go";
    for ([_]struct { []const u8, bool, []const u8 }{
        .{ "entryPoints", bundle.configured_entries.len > 0, "the scripts that the page names are the entries" },
        .{ "format", bundle.bundle_format_explicit and bundle.bundle_format != .esm, esm },
        .{ "outputExports", (bundle.output_exports orelse .auto) != .auto, esm },
        .{ "globalName", bundle.global_name != null, esm },
        .{ "globals", bundle.globals_list.items.len > 0, esm },
        .{ "platform", bundle.platform != .browser, browser },
        .{ "rnVersion", bundle.rn_version != null, browser },
        .{ "outfile", bundle.output_file != null, files },
        .{ "preserveModules", bundle.preserve_modules, files },
        .{ "preserveModulesRoot", bundle.preserve_modules_root != null, files },
    }) |option| {
        const name, const is_set, const reason = option;
        if (!is_set) continue;
        refused = true;
        try stderr.print("zntc {s}: '{s}' cannot be set for an HTML page: {s}\n", .{ @tagName(command), name, reason });
    }
    if (refused) std.process.exit(1);
    return opts;
}

fn appStringFlag(args: []const []const u8, index: *usize, name: []const u8) !?[]const u8 {
    const arg = args[index.*];
    if (std.mem.startsWith(u8, arg, name) and arg.len > name.len and arg[name.len] == '=') {
        return arg[name.len + 1 ..];
    }
    if (!std.mem.eql(u8, arg, name)) return null;
    if (index.* + 1 >= args.len) return error.MissingFlagValue;
    index.* += 1;
    return args[index.*];
}

fn appendCsv(list: *std.ArrayList([]const u8), allocator: std.mem.Allocator, value: []const u8) !void {
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t\r\n");
        if (part.len > 0) try list.append(allocator, part);
    }
}

/// What the bundler says about a page: warnings, the metafile and its analysis.
const Report = struct {
    io: std.Io,
    bundle: *const CliOptions,
    stderr: *std.Io.Writer,

    fn add(context: *anyopaque, result: *const lib.bundler.BundleResult) anyerror!void {
        const self: *Report = @ptrCast(@alignCast(context));
        try lib.bundler.report.write(self.stderr, result, self.bundle.log_level, .{ .limit = self.bundle.log_limit });
        if (self.bundle.metafile_path) |path| if (result.metafile_json) |json|
            try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = json });
        try bundle_cli.writeAnalysis(self.stderr, self.bundle, result);
    }
};

pub fn run(allocator: std.mem.Allocator, io: std.Io, opts: Options, shell: lib.app.env.Shell) !void {
    var stderr_state = std.Io.File.stderr().writerStreaming(io, &.{});
    const stderr = &stderr_state.interface;
    const mode = opts.mode orelse if (opts.command == .build) "production" else "development";
    const root = opts.root_or_outdir orelse ".";
    const bundle = &opts.bundle;

    // Both commands load the tsconfig nearest to the entry and let these win.
    var explicit = bundle.explicitFlags();
    explicit.runnable = true;

    switch (opts.command) {
        .build => {
            const outdir = opts.outdir orelse bundle.output_dir orelse "dist";
            var report: Report = .{ .io = io, .bundle = bundle, .stderr = stderr };
            const written = app_build.buildApp(allocator, io, .{
                .failure = stderr,
                .inspector = .{ .context = &report, .call = Report.add },
                .root = root,
                .outdir = outdir,
                .clean = bundle.clean,
                .allow_overwrite = bundle.allow_overwrite,
                .entry_html = opts.entry_html,
                .public_dir = opts.public_dir,
                .base = opts.baseUrl(),
                .mode = mode,
                .env_dir = opts.env_dir,
                .env_prefixes = opts.envPrefixes(),
                .shell = shell,
                .tsconfig_path = bundle.project_path,
                .tsconfig_raw = bundle.tsconfig_raw,
                .explicit = explicit,
                .bundle = bundle.bundleOptions(),
            }) catch |err| {
                // What is wrong with the source has been printed already.
                if (err != error.BundleFailed) try stderr.print("zntc build: app build failed: {s}\n", .{lib.bundler.report.failure(err)});
                std.process.exit(1);
            };
            if (bundle.log_level != .silent) try stderr.print("[build] wrote {d} files to {s}\n", .{ written, outdir });
        },
        .dev => {
            const dev_outdir = opts.outdir orelse bundle.output_dir orelse ".zntc-dev";
            var tsconfig = try lib.config.TsConfig.loadForBuild(allocator, io, root);
            defer tsconfig.deinit();
            var app = lib.server.watch_config.App.init(allocator, io, .{
                .root = root,
                .outdir = dev_outdir,
                // Our own directory still holds what an earlier session served.
                .clean = bundle.clean or (opts.outdir == null and bundle.output_dir == null),
                .allow_overwrite = bundle.allow_overwrite,
                .config_inputs = tsconfig.input_paths.items,
                .entry_html = opts.entry_html,
                .public_dir = opts.public_dir,
                .base = opts.baseUrl(),
                .mode = mode,
                .env_dir = opts.env_dir,
                .env_prefixes = opts.envPrefixes(),
                .shell = shell,
            }) catch |err| {
                try stderr.print("zntc dev: app prepare failed: {}\n", .{err});
                std.process.exit(1);
            };
            defer app.deinit();
            const base = try app_build.normalizeBase(allocator, opts.baseUrl());
            defer allocator.free(base);

            const root_abs = try std.fs.path.resolve(allocator, &.{root});
            defer allocator.free(root_abs);
            const dev_outdir_abs = try std.fs.path.resolve(allocator, &.{ root_abs, dev_outdir });
            defer allocator.free(dev_outdir_abs);

            const options = bundle.bundleOptions();
            var dev_server = lib.server.DevServer.init(allocator, io, .{
                .root_dir = dev_outdir_abs,
                .config_source = .{ .explicit = explicit, .project = bundle.project_path, .raw = bundle.tsconfig_raw, .app = &app, .define = options.define },
                .port = bundle.serve_port,
                .host = bundle.serve_host,
                .allowed_hosts = bundle.allowed_hosts_list.items,
                .open = bundle.serve_open,
                .quiet = bundle.log_level == .silent,
                .cert_path = bundle.serve_cert_path,
                .key_path = bundle.serve_key_path,
                .entry_points = app.prepared.entry_paths,
                .proxy = bundle.proxy_list.items,
                .base_path = base,
                .bundle = options,
                .loader_overrides = options.loader_overrides,
                .asset_names = options.asset_names,
                .asset_inline_limit = options.asset_inline_limit,
            }) catch |err| {
                try stderr.print("zntc dev: failed to start dev server: {}\n", .{err});
                std.process.exit(1);
            };
            defer dev_server.deinit();
            dev_server.start(io) catch |err| {
                try stderr.print("zntc dev: server failed: {}\n", .{err});
                std.process.exit(1);
            };
        },
        .preview => {
            const base = try app_build.normalizeBase(allocator, opts.baseUrl());
            defer allocator.free(base);
            const preview_dir = opts.root_or_outdir orelse opts.outdir orelse "dist";
            const preview_abs = try std.fs.path.resolve(allocator, &.{preview_dir});
            defer allocator.free(preview_abs);
            var server = lib.server.DevServer.init(allocator, io, .{
                .root_dir = preview_abs,
                .port = bundle.serve_port,
                .host = bundle.serve_host,
                .allowed_hosts = bundle.allowed_hosts_list.items,
                .open = bundle.serve_open,
                .quiet = bundle.log_level == .silent,
                .cert_path = bundle.serve_cert_path,
                .key_path = bundle.serve_key_path,
                .proxy = bundle.proxy_list.items,
                .base_path = base,
            }) catch |err| {
                try stderr.print("zntc preview: failed to start server: {}\n", .{err});
                std.process.exit(1);
            };
            defer server.deinit();
            server.start(io) catch |err| {
                try stderr.print("zntc preview: server failed: {}\n", .{err});
                std.process.exit(1);
            };
        },
    }
}

test "app environment prefix defaults differ from an explicit empty CLI list" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = try parseArgs(a, t.io, .dev, &.{});
    try t.expectEqual(lib.app.env.default_prefixes.len, defaults.envPrefixes().len);
    const empty = try parseArgs(a, t.io, .build, &.{"--env-prefix="});
    try t.expectEqual(@as(usize, 0), empty.envPrefixes().len);
    const explicit = try parseArgs(a, t.io, .dev, &.{ "--env-prefix", "A_, B_", "--env-prefix=C_" });
    try t.expectEqual(@as(usize, 3), explicit.envPrefixes().len);
    try t.expectEqualStrings("B_", explicit.envPrefixes()[1]);
}

test "an app takes the options of a bundle, and its own defaults" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const build = try parseArgs(arena.allocator(), t.io, .build, &.{ "web", "--target=es2015", "--external", "dep", "--project", "other.json", "--minify-syntax" });
    try t.expectEqualStrings("web", build.root_or_outdir.?);
    try t.expectEqualStrings("other.json", build.bundle.project_path.?);
    const options = build.bundle.bundleOptions();
    try t.expect(options.unsupported.hasAny());
    try t.expect(options.minify_syntax and !options.minify_whitespace);
    try t.expectEqualStrings("dep", options.external[0]);
    try t.expect(options.code_splitting);
    try t.expectEqualStrings("[name]-[hash]", options.entry_names);
    try t.expectEqualStrings("[name]-[hash]", options.css_names);
    const dev = try parseArgs(arena.allocator(), t.io, .dev, &.{ "--port=4000", "--no-splitting" });
    try t.expectEqual(4000, dev.bundle.serve_port);
    try t.expect(!dev.bundle.splitting);
}
