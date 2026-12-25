const std = @import("std");
const markup = @import("html.zig");
const HtmlEdits = markup.Edits;
const app_env = @import("env.zig");
const DiskOutput = @import("mod.zig").DiskOutput;
const bundler_mod = @import("../bundler/mod.zig");
const transformer_mod = @import("../transformer/transformer.zig");

const Bundler = bundler_mod.Bundler;
const BundleOptions = bundler_mod.BundleOptions;
const bundler_types = bundler_mod.types;
const css_scanner = bundler_mod.css_scanner;
const css_emitter = bundler_mod.css_emitter;
const string_list = @import("../util/string_list.zig");
const url_path = @import("../util/url_path.zig");
const isUnderNodeModules = @import("../util/package_path.zig").isUnderNodeModules;
const wyhash = @import("../util/wyhash.zig");
const Plugin = bundler_mod.plugin.Plugin;
const DefineEntry = transformer_mod.DefineEntry;
const config = @import("../config.zig");
const tsconfig_merge = @import("../tsconfig_merge.zig");

pub const AppBuildOptions = struct {
    config_inputs: []const []const u8 = &.{},
    clean: bool = false,
    allow_overwrite: bool = false,
    root: []const u8 = ".",
    outdir: []const u8 = "dist",
    entry_html: []const u8 = "index.html",
    public_dir: ?[]const u8 = "public",
    base: []const u8 = "/",
    mode: []const u8 = "production",
    env_dir: ?[]const u8 = null,
    env_prefixes: []const []const u8 = app_env.default_prefixes,
    shell: ?app_env.Shell = null,
    /// A caller that already resolved its workspace environment lends that
    /// exact snapshot to HTML and JS. An empty snapshot is authoritative.
    env_values: ?*const app_env.EnvMap = null,
    define: []const DefineEntry = &.{},
    /// import 경로 별칭 (#4649). `zntc.config` 의 `alias` 가 app 파이프라인까지
    /// 내려오도록 — 예전엔 이 필드가 없어 config 의 alias 가 조용히 사라졌다.
    alias: []const bundler_types.AliasEntry = &.{},
    minify: bool = false,
    sourcemap: bool = false,
    splitting: bool = true,
    source_copy: bundler_types.SourceCopy = .{},
    /// A tsconfig file or its folder. Without one the nearest to the entry
    /// applies, which is what the development server uses as well.
    tsconfig_path: ?[]const u8 = null,
    /// Inline tsconfig JSON. Files are not read when it is given.
    tsconfig_raw: ?[]const u8 = null,
    /// Compiler settings the caller was given. They win over the tsconfig.
    explicit: tsconfig_merge.ExplicitFlags = .{},
    /// styled-components 1st-party transform 활성화 (compiler.styledComponents).
    styled_components: bool = false,
    /// styled-components.ssr 옵션 — false 면 componentId 생략.
    styled_components_ssr: bool = true,
    /// styled-components.minify 옵션 — CSS template whitespace collapse.
    styled_components_minify: bool = false,
    /// styled-components.fileName 옵션 — displayName 에 `<basename>__` prefix.
    styled_components_file_name: bool = true,
    /// styled-components.pure 옵션 — `/* @__PURE__ */` annotation (tree-shaking).
    styled_components_pure: bool = false,
    /// styled-components.namespace 옵션 — componentId 에 `<namespace>__` prefix.
    styled_components_namespace: []const u8 = "",
    /// styled-components.meaninglessFileNames 옵션 — basename fallback list (default `["index"]`).
    styled_components_meaningless_file_names: []const []const u8 = &.{"index"},
    /// styled-components.topLevelImportPaths 옵션 — vendored fork import source list.
    styled_components_top_level_import_paths: []const []const u8 = &.{},
    /// styled-components.cssProp 옵션 — `<div css={...}>` JSX prop 을 styled component
    /// 로 extract. transform 구현은 후속 PR — 현재는 옵션 surface 만.
    styled_components_css_prop: bool = false,
    /// emotion 1st-party transform (compiler.emotion).
    emotion: bool = false,
    /// emotion.autoLabel 모드 — `.never` / `.always` (default) / `.dev_only`.
    emotion_auto_label: @import("../transformer/transformer.zig").AutoLabelMode = .always,
    /// emotion.sourceMap 옵션 — true 면 css 템플릿 끝에 inline sourceMap 주석을 append.
    emotion_source_map: bool = false,
    /// emotion.labelFormat 옵션 — label 포맷 템플릿.
    emotion_label_format: []const u8 = "",
    /// emotion.importMap re-export 케이스 단순화 — vendored emotion css source.
    emotion_extra_css_sources: []const []const u8 = &.{},
    /// emotion.importMap re-export 케이스 단순화 — vendored emotion styled source.
    emotion_extra_styled_sources: []const []const u8 = &.{},
    /// 확장자별 로더 오버라이드 (--loader:.ttf=file). 앱 빌더도 번들러와 동일한
    /// loader vocab 을 받는다 — 예전엔 `zntc build` 가 --loader 를 아예 거부해
    /// CSS/JS 가 참조하는 자산을 제어할 방법이 없었다 (#4466).
    loader_overrides: []const bundler_types.LoaderOverride = &.{},
    /// 에셋 파일명 패턴 (--asset-names).
    asset_names: []const u8 = "[name]-[hash]",
    /// 이 크기(byte) 이하의 asset 은 data URL 로 인라인 (--asset-inline-limit).
    /// 0 = 인라인 끔. 기본 4096 (#4466).
    asset_inline_limit: u32 = bundler_types.default_asset_inline_limit,
    /// JS plugin dispatcher 들 — `napiBuildAppSync` 의 `_pluginDispatcherSync` 를
    /// 통해 전달. 비어 있으면 plugin 없는 build. bundle pipeline 의 Bundler.init 에
    /// 그대로 전달 (#2538 4-4 PR-1).
    plugins: []const Plugin = &.{},
    /// Receives the errors behind `error.BundleFailed`.
    failure: ?*std.Io.Writer = null,
    /// Set by a host that prepares stylesheets. Nothing is written when some are missing.
    unprepared: ?*UnpreparedStyles = null,
};

/// Stylesheets from outside the application that a build has reached, but that the host has not
/// prepared: Sass and CSS Modules, and plain CSS if the application uses PostCSS.
pub const UnpreparedStyles = struct {
    allocator: std.mem.Allocator,
    plain_css: bool,
    paths: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *UnpreparedStyles) void {
        for (self.paths.items) |path| self.allocator.free(path);
        self.paths.deinit(self.allocator);
    }

    fn add(self: *UnpreparedStyles, path: []const u8) !void {
        if (string_list.contains(self.paths.items, path)) return;
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.paths.append(self.allocator, owned);
    }

    /// The bundler has no loader for Sass and CSS Modules, unless a plugin provides one.
    fn addBundled(self: *UnpreparedStyles, root: []const u8, result: *const bundler_mod.BundleResult) !void {
        var unloadable = bundler_mod.report.Unloadable.of(result);
        while (unloadable.next()) |path| {
            if (bundler_types.SourceCopy.isSass(path) or std.mem.endsWith(u8, path, ".css")) try self.add(path);
        }
        if (!self.plain_css) return;
        for (result.module_paths orelse &.{}) |path| {
            if (!std.mem.endsWith(u8, path, ".css") or std.mem.endsWith(u8, path, ".module.css")) continue;
            if (std.mem.endsWith(u8, path, bundler_types.SourceCopy.prepared_css)) continue;
            // The host leaves those of installed packages alone.
            if (isOutside(root, path) and !isUnderNodeModules(path)) try self.add(path);
        }
    }

    /// The stylesheets a page links, and those they import.
    fn addLinked(self: *UnpreparedStyles, io: std.Io, root: []const u8, copy: bundler_types.SourceCopy, html_dir: []const u8, hrefs: []const []const u8) !void {
        const allocator = self.allocator;
        var found = Names{ .allocator = allocator };
        defer found.deinit();
        for (hrefs) |href| try addReference(&found, root, html_dir, href);
        var next: usize = 0;
        while (next < found.items.items.len) : (next += 1) {
            const path = found.items.items[next];
            const prepared = try preparedStylesheet(allocator, io, root, copy, path);
            defer if (prepared) |name| allocator.free(name);
            if (prepared == null) {
                const is_sass = bundler_types.SourceCopy.isSass(path);
                if (is_sass or (self.plain_css and isOutside(root, path))) try self.add(path);
                if (is_sass) continue;
            }
            const css = std.Io.Dir.cwd().readFileAlloc(io, prepared orelse path, allocator, .limited(10 * 1024 * 1024)) catch continue;
            defer allocator.free(css);
            const imports = css_scanner.extractCssImportsWithPrefixes(allocator, css);
            defer allocator.free(imports.imports);
            defer allocator.free(imports.prefix_decls);
            for (imports.imports) |import| {
                if (!import.is_external) try addReference(&found, root, std.fs.path.dirname(path) orelse ".", import.specifier);
            }
        }
    }

    fn addReference(found: *Names, root: []const u8, dir: []const u8, reference: []const u8) !void {
        const path = (try resolveHtmlRef(found.allocator, root, dir, reference)) orelse return;
        defer found.allocator.free(path);
        if (!string_list.contains(found.items.items, path)) try found.add(path);
    }
};

/// What the host has made of a stylesheet, or null.
fn preparedStylesheet(allocator: std.mem.Allocator, io: std.Io, root: []const u8, copy: bundler_types.SourceCopy, path: []const u8) !?[]const u8 {
    const is_sass = bundler_types.SourceCopy.isSass(path);
    // Sass of the application itself is compiled next to its source.
    const prepared = if (!isOutside(root, path) and !is_sass)
        return null
    else if (!isOutside(root, path))
        try std.mem.concat(allocator, u8, &.{ path[0 .. path.len - ".scss".len], ".css" })
    else
        try copy.preparedPath(allocator, path, bundler_types.SourceCopy.prepared_css) orelse return null;
    std.Io.Dir.cwd().access(io, prepared, .{}) catch {
        allocator.free(prepared);
        return null;
    };
    return prepared;
}

/// Whether a file does not belong to the application itself: installed packages do not.
fn isOutside(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return true;
    const rest = path[root.len..];
    return rest.len == 0 or !std.fs.path.isSep(rest[0]) or isUnderNodeModules(rest);
}

pub const AppDevPrepareOptions = struct {
    /// An active server keeps its entry path for the lifetime of its watcher.
    /// Do not publish a different HTML entry during an environment refresh.
    expected_entries: ?[]const []const u8 = null,
    /// Hosts with their own bundle invocation already own its define table.
    emit_defines: bool = true,
    /// Refresh linked CSS after a JS-side preprocessing edit. The active
    /// server already owns HTML with its injected HMR scripts and links.
    styles_only: bool = false,
    /// A server already holding a copy of the public files skips copying all of
    /// them again when only the page changed.
    copy_public: bool = true,
    source_copy: bundler_types.SourceCopy = .{},
    config_inputs: []const []const u8 = &.{},
    clean: bool = false,
    allow_overwrite: bool = false,
    root: []const u8 = ".",
    outdir: []const u8 = ".zntc-dev",
    entry_html: []const u8 = "index.html",
    public_dir: ?[]const u8 = "public",
    base: []const u8 = "/",
    mode: []const u8 = "development",
    env_dir: ?[]const u8 = null,
    env_prefixes: []const []const u8 = app_env.default_prefixes,
    shell: ?app_env.Shell = null,
    /// A caller that already resolved its workspace environment lends that
    /// exact snapshot to HTML and JS. An empty snapshot is authoritative.
    env_values: ?*const app_env.EnvMap = null,
};

pub const AppDevPrepareResult = struct {
    /// Every module script of the page in document order. One bundle runs them all.
    entry_paths: []const []const u8,
    output_count: usize,
    /// Owned separately from the input map so a server may retain the
    /// same values used for HTML after the caller releases its snapshot.
    defines: []DefineEntry,
    // The native server watches the sources. The JS mirror leaves these
    // outputs to the writer that also resolved their asset URLs.
    stylesheets: []Stylesheet,
    /// Sources of the other files the page uses: images, fonts and classic
    /// scripts. Missing ones are listed too, since creating them matters.
    assets: []const []const u8,
    /// Names copied from the public directory, empty when that was skipped.
    public_files: []const []const u8,

    pub const Stylesheet = struct {
        source: []const u8,
        output: []const u8,
    };

    pub fn deinit(self: *AppDevPrepareResult, allocator: std.mem.Allocator) void {
        freeNames(allocator, self.entry_paths);
        app_env.freeDefines(allocator, self.defines);
        for (self.stylesheets) |sheet| {
            allocator.free(sheet.source);
            allocator.free(sheet.output);
        }
        allocator.free(self.stylesheets);
        freeNames(allocator, self.assets);
        freeNames(allocator, self.public_files);
    }
};

fn freeNames(allocator: std.mem.Allocator, names: []const []const u8) void {
    for (names) |name| allocator.free(name);
    allocator.free(names);
}

/// A list of copied names, released as a whole unless it is handed over.
const Names = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList([]const u8) = .empty,

    fn add(self: *Names, name: []const u8) !void {
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.items.append(self.allocator, owned);
    }

    fn deinit(self: *Names) void {
        for (self.items.items) |name| self.allocator.free(name);
        self.items.deinit(self.allocator);
    }
};

/// The files of a page's module scripts, each once. `scripts` receives the `src` values they
/// come from; the browser loads the scripts of other sites itself.
fn moduleEntries(allocator: std.mem.Allocator, root: []const u8, html_dir: []const u8, srcs: []const []const u8, scripts: *std.ArrayList([]const u8)) !Names {
    var entries = Names{ .allocator = allocator };
    errdefer entries.deinit();
    for (srcs) |src| {
        const path = (try resolveHtmlRef(allocator, root, html_dir, src)) orelse continue;
        defer allocator.free(path);
        try scripts.append(allocator, src);
        if (!string_list.contains(entries.items.items, path)) try entries.add(path);
    }
    return if (scripts.items.len == 0) error.UnsupportedEntryUrl else entries;
}

// Resolve both sides of stylesheet path calculations from the actual cwd.
// Resolving "." in isolation leaves it relative, which breaks nested paths.
fn absoluteRoot(allocator: std.mem.Allocator, io: std.Io, root: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(root)) return std.fs.path.resolve(allocator, &.{root});
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    return std.fs.path.resolve(allocator, &.{ cwd, root });
}

fn appEnvironment(allocator: std.mem.Allocator, io: std.Io, root: []const u8, opts: anytype, owned: *app_env.EnvMap) !*const app_env.EnvMap {
    if (opts.env_values) |snapshot| return snapshot;
    owned.* = try app_env.loadEnv(allocator, io, .{
        .mode = opts.mode,
        .env_dir = opts.env_dir orelse root,
        .prefixes = opts.env_prefixes,
        .shell = opts.shell,
    });
    return owned;
}

/// The TypeScript settings of an app, owned by the arena they were loaded into.
const Project = struct {
    flags: tsconfig_merge.MergedFlags,
    paths: []const config.TsConfig.PathEntry,
    inputs: []const []const u8,

    fn load(arena: std.mem.Allocator, io: std.Io, opts: AppBuildOptions, entry: []const u8) !Project {
        var explicit = opts.explicit;
        explicit.runnable = true;
        const path = if (opts.tsconfig_raw != null)
            null
        else
            opts.tsconfig_path orelse config.TsConfig.autodiscoverFromEntry(arena, io, entry);
        const ts = if (opts.tsconfig_raw) |raw|
            try config.TsConfig.parseFromString(arena, raw)
        else if (path) |p|
            try config.TsConfig.loadForBuild(arena, io, p)
        else
            config.TsConfig{};
        ts.printWarnings();
        return .{
            .flags = tsconfig_merge.merge(&ts, explicit),
            // Inline JSON has no folder its paths could be relative to.
            .paths = if (path) |p| (try config.resolveTsPaths(arena, config.tsconfigDirFromPath(p), &ts)).entries else &.{},
            .inputs = ts.input_paths.items,
        };
    }
};

pub fn buildApp(allocator: std.mem.Allocator, io: std.Io, opts: AppBuildOptions) !usize {
    const root = try absoluteRoot(allocator, io, opts.root);
    defer allocator.free(root);
    const outdir = try std.fs.path.resolve(allocator, &.{ root, opts.outdir });
    defer allocator.free(outdir);
    const html_path = try std.fs.path.resolve(allocator, &.{ root, opts.entry_html });
    defer allocator.free(html_path);
    const html_dir = std.fs.path.dirname(html_path) orelse root;
    const base = try normalizeBase(allocator, opts.base);
    defer allocator.free(base);

    const raw_html = try std.Io.Dir.cwd().readFileAlloc(io, html_path, allocator, std.Io.Limit.limited(10 * 1024 * 1024));
    defer allocator.free(raw_html);

    var html_entry = try markup.parse(allocator, raw_html);
    defer html_entry.deinit(allocator);
    if (html_entry.module_scripts.items.len == 0) return error.MissingModuleScript;

    var disk = DiskOutput.init(allocator, io, outdir);
    defer disk.deinit();
    disk.allow_overwrite = opts.allow_overwrite;
    disk.clean = opts.clean;
    try disk.protect(html_path);
    try disk.protectAll(opts.config_inputs);
    try protectAppConfig(&disk, root, opts.env_dir orelse root, opts.mode);

    var scripts: std.ArrayList([]const u8) = .empty;
    defer scripts.deinit(allocator);
    var entries = try moduleEntries(allocator, root, html_dir, html_entry.module_scripts.items, &scripts);
    defer entries.deinit();
    const entry_points = entries.items.items;

    var owned_env: app_env.EnvMap = .empty;
    defer app_env.deinitMap(&owned_env, allocator);
    const env_map = try appEnvironment(allocator, io, root, opts, &owned_env);

    const env_defines = try app_env.envToDefine(allocator, env_map, opts.mode, base);
    defer app_env.freeDefines(allocator, env_defines);
    const merged_defines = try mergeDefines(allocator, env_defines, opts.define);
    defer allocator.free(merged_defines);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const project = try Project.load(arena.allocator(), io, opts, entry_points[0]);
    try disk.protectAll(project.inputs);

    var bundle_options: BundleOptions = .{
        .entry_points = entry_points,
        .format = .esm,
        .platform = .browser,
        .define = merged_defines,
        .alias = opts.alias,
        .ts_paths = project.paths,
        .source_copy = opts.source_copy,
        .minify_whitespace = opts.minify,
        .minify_identifiers = opts.minify,
        .minify_syntax = opts.minify,
        .code_splitting = opts.splitting,
        .sourcemap = .{ .enable = opts.sourcemap },
        .public_path = base,
        // Everything that the page loads has a hash in its name: a browser may keep such a file for ever,
        // and an old style sheet never meets a new script.
        .entry_names = hashed_names,
        .chunk_names = hashed_names,
        .css_names = hashed_names,
        .page_links_css = true,
        .asset_names = opts.asset_names,
        .asset_inline_limit = opts.asset_inline_limit,
        .loader_overrides = opts.loader_overrides,
        .output_filename = try SingleScript.nameWithoutHash(arena.allocator(), entry_points[0]),
        .root_dir = root,
        .styled_components = opts.styled_components,
        .styled_components_ssr = opts.styled_components_ssr,
        .styled_components_minify = opts.styled_components_minify,
        .styled_components_file_name = opts.styled_components_file_name,
        .styled_components_pure = opts.styled_components_pure,
        .styled_components_namespace = opts.styled_components_namespace,
        .styled_components_meaningless_file_names = opts.styled_components_meaningless_file_names,
        .styled_components_top_level_import_paths = opts.styled_components_top_level_import_paths,
        .styled_components_css_prop = opts.styled_components_css_prop,
        .emotion = opts.emotion,
        .emotion_auto_label = opts.emotion_auto_label,
        .emotion_source_map = opts.emotion_source_map,
        .emotion_label_format = opts.emotion_label_format,
        .emotion_extra_css_sources = opts.emotion_extra_css_sources,
        .emotion_extra_styled_sources = opts.emotion_extra_styled_sources,
        .plugins = opts.plugins,
    };
    project.flags.apply(&bundle_options);
    var bundler = Bundler.init(allocator, bundle_options);
    defer bundler.deinit();

    var result = try bundler.bundle(io);
    defer result.deinit(allocator);
    if (opts.unprepared) |styles| {
        try styles.addBundled(root, &result);
        try styles.addLinked(io, root, opts.source_copy, html_dir, html_entry.stylesheets.items);
        if (styles.paths.items.len > 0) return 0;
    }
    if (result.hasErrors()) {
        if (opts.failure) |w| try bundler_mod.report.write(w, &result, .@"error", .{ .place_below = true });
        return error.BundleFailed;
    }

    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    defer reserved.deinit(allocator);
    var reserved_keys: std.ArrayList([]const u8) = .empty;
    defer {
        for (reserved_keys.items) |key| allocator.free(key);
        reserved_keys.deinit(allocator);
    }
    // 원본 자산 경로 → 출력 파일명. 같은 자산을 여러 곳에서 참조해도 한 번만
    // 기록하고, 서로 다른 자산이 basename 을 다투면 hash 로 구분한다 (#4466).
    var emitted_assets: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer {
        var it = emitted_assets.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.*);
        }
        emitted_assets.deinit(allocator);
    }
    try addReserved(allocator, &reserved, &reserved_keys, "index.html");

    var emitted_css: std.ArrayList([]const u8) = .empty;
    defer emitted_css.deinit(allocator);
    try result.protectInputs(&disk);
    var sink = AppOutput{
        .disk = &disk,
        .allocator = allocator,
        .reserved = &reserved,
        .reserved_keys = &reserved_keys,
        .emitted_css = &emitted_css,
    };
    var single: ?SingleScript = null;
    if (result.outputs == null) single = try SingleScript.init(arena.allocator(), &result, bundle_options.output_filename);
    const published = if (single) |*script| &script.result else &result;
    const single_path = if (single) |script| script.path else null;
    const stats = try bundler_mod.publication.publish(allocator, published, .{ .single_path = single_path }, &sink);
    var output_count = stats.files;

    var edits = HtmlEdits{ .allocator = allocator, .source = raw_html };
    defer edits.deinit();

    // Entry chunks are emitted sorted by `exec_order` (post-order DFS index),
    // not by `entry_points` array order. Match each `<script type="module">` to
    // its chunk via `module_ids` (chunk → entry path) so the script `src` is
    // rewritten to the correct hashed output even when one entry imports another.
    const default_script_output = if (result.outputs) |outs| outs[0].path else single_path.?;
    // The style sheets that the page needs before anybody opens a lazy page, in the order of the rules.
    var page_css: std.ArrayList([]const u8) = .empty;
    defer page_css.deinit(allocator);
    for (scripts.items) |src| {
        const path = (try resolveHtmlRef(allocator, root, html_dir, src)).?;
        defer allocator.free(path);
        const script_output = if (result.outputs) |outs|
            findEntryOutputPath(outs, path) orelse default_script_output
        else
            default_script_output;
        const parts = splitUrl(src);
        try edits.replaceUrl(src, base, script_output, parts.suffix);
        if (result.outputs) |outs| for (outs) |out| {
            if (!std.mem.eql(u8, out.path, script_output)) continue;
            for (out.stylesheets) |sheet| if (!containsPath(page_css.items, sheet)) try page_css.append(allocator, sheet);
        };
    }
    // What no script brings, for example a file of a plugin, is linked as well. What only a lazy page
    // needs is not: its `import()` loads it.
    for (emitted_css.items) |path| {
        if (containsPath(page_css.items, path) or isSheetOfChunk(result.outputs, path)) continue;
        try page_css.append(allocator, path);
    }

    const public_abs = if (opts.public_dir) |dir| try std.fs.path.resolve(allocator, &.{ root, dir }) else null;
    defer if (public_abs) |dir| allocator.free(dir);
    const page = PageAssets{
        .public_dir = public_abs,
        .allocator = allocator,
        .io = io,
        .root = root,
        .source_copy = opts.source_copy,
        .html_dir = html_dir,
        .base = base,
        .disk = &disk,
        .reserved = &reserved,
        .reserved_keys = &reserved_keys,
        .output_count = &output_count,
        .emitted_assets = &emitted_assets,
    };
    try page.images(&edits, html_entry.asset_refs.items);
    try page.scripts(&edits, html_entry.classic_scripts.items);
    try page.styles(&edits, html_entry.stylesheets.items, null);
    try edits.repeat(html_entry.values.items);
    var html = try edits.render(env_map, opts.mode, base);
    defer allocator.free(html);
    if (opts.splitting) {
        if (result.outputs) |outs| {
            const next = try injectModulePreloads(allocator, html, outs, entry_points.len, base);
            allocator.free(html);
            html = next;
        }
    }

    for (page_css.items) |css_path| {
        const css_url = try markup.url(allocator, base, css_path, "");
        defer allocator.free(css_url);
        if (htmlReferencesPath(html, css_path) or htmlReferencesPath(html, css_url[base.len..])) continue;
        const tag = try std.fmt.allocPrint(allocator, "<link rel=\"stylesheet\" href=\"{s}\">", .{css_url});
        defer allocator.free(tag);
        const next = try injectIntoHtml(allocator, html, tag);
        allocator.free(html);
        html = next;
    }

    if (public_abs) |dir| try copyPublicDir(allocator, io, dir, &disk, &reserved, &output_count, null);

    try disk.writeFile("index.html", html);
    try disk.flush();
    output_count += 1;
    return output_count;
}

pub fn prepareDev(allocator: std.mem.Allocator, io: std.Io, opts: AppDevPrepareOptions) !AppDevPrepareResult {
    const root = try absoluteRoot(allocator, io, opts.root);
    defer allocator.free(root);
    const outdir = try std.fs.path.resolve(allocator, &.{ root, opts.outdir });
    defer allocator.free(outdir);
    const html_path = try std.fs.path.resolve(allocator, &.{ root, opts.entry_html });
    defer allocator.free(html_path);
    const html_dir = std.fs.path.dirname(html_path) orelse root;
    const base = try normalizeBase(allocator, opts.base);
    defer allocator.free(base);

    const raw_html = try std.Io.Dir.cwd().readFileAlloc(io, html_path, allocator, std.Io.Limit.limited(10 * 1024 * 1024));
    defer allocator.free(raw_html);

    var html_entry = try markup.parse(allocator, raw_html);
    defer html_entry.deinit(allocator);
    if (html_entry.module_scripts.items.len == 0) return error.MissingModuleScript;

    var bundled_scripts: std.ArrayList([]const u8) = .empty;
    defer bundled_scripts.deinit(allocator);
    var entries = try moduleEntries(allocator, root, html_dir, html_entry.module_scripts.items, &bundled_scripts);
    defer entries.deinit();
    if (opts.expected_entries) |expected| {
        if (expected.len != entries.items.items.len) return error.DevEntryChanged;
        for (expected, entries.items.items) |old, new| if (!std.mem.eql(u8, old, new)) return error.DevEntryChanged;
    }

    var owned_env: app_env.EnvMap = .empty;
    defer app_env.deinitMap(&owned_env, allocator);
    const env_map = try appEnvironment(allocator, io, root, opts, &owned_env);
    const defines: []DefineEntry = if (opts.emit_defines) try app_env.envToDefine(allocator, env_map, opts.mode, base) else &.{};
    errdefer app_env.freeDefines(allocator, defines);

    var disk = DiskOutput.init(allocator, io, outdir);
    defer disk.deinit();
    disk.allow_overwrite = opts.allow_overwrite;
    disk.clean = opts.clean and !opts.styles_only;
    try disk.protect(html_path);
    try disk.protectAll(opts.config_inputs);
    try protectAppConfig(&disk, root, opts.env_dir orelse root, opts.mode);
    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    defer reserved.deinit(allocator);
    var reserved_keys: std.ArrayList([]const u8) = .empty;
    defer {
        for (reserved_keys.items) |key| allocator.free(key);
        reserved_keys.deinit(allocator);
    }
    // 원본 자산 경로 → 출력 파일명. 같은 자산을 여러 곳에서 참조해도 한 번만
    // 기록하고, 서로 다른 자산이 basename 을 다투면 hash 로 구분한다 (#4466).
    var emitted_assets: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer {
        var it = emitted_assets.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.*);
        }
        emitted_assets.deinit(allocator);
    }
    try addReserved(allocator, &reserved, &reserved_keys, "index.html");
    try addReserved(allocator, &reserved, &reserved_keys, "bundle.js");
    for (entries.items.items) |path| try disk.protect(path);

    var edits = HtmlEdits{ .allocator = allocator, .source = raw_html };
    defer edits.deinit();

    var output_count: usize = 0;
    var sheets: std.ArrayList(AppDevPrepareResult.Stylesheet) = .empty;
    errdefer {
        for (sheets.items) |sheet| {
            allocator.free(sheet.source);
            allocator.free(sheet.output);
        }
        sheets.deinit(allocator);
    }
    const public_abs = if (opts.public_dir) |dir| try std.fs.path.resolve(allocator, &.{ root, dir }) else null;
    defer if (public_abs) |dir| allocator.free(dir);
    var assets = Names{ .allocator = allocator };
    defer assets.deinit();
    var public_files = Names{ .allocator = allocator };
    defer public_files.deinit();
    const page = PageAssets{
        .sources = &assets,
        .public_dir = public_abs,
        .allocator = allocator,
        .io = io,
        .root = root,
        .source_copy = opts.source_copy,
        .html_dir = html_dir,
        .base = base,
        .dev = true,
        .disk = &disk,
        .reserved = &reserved,
        .reserved_keys = &reserved_keys,
        .output_count = &output_count,
        .emitted_assets = &emitted_assets,
    };
    // Existing HTML must keep pointing at its original assets when a
    // stylesheet starts referring to a different image with the same name.
    const published = if (opts.styles_only) null else &edits;
    try page.images(published, html_entry.asset_refs.items);
    try page.scripts(published, html_entry.classic_scripts.items);
    try page.styles(&edits, html_entry.stylesheets.items, &sheets);
    if (!opts.styles_only) {
        // A browser runs one module URL once, so every script names the same one.
        const suffix = splitUrl(bundled_scripts.items[0]).suffix;
        for (bundled_scripts.items) |src| try edits.replaceUrl(src, base, "bundle.js", suffix);
        try edits.repeat(html_entry.values.items);
        const html = try edits.render(env_map, opts.mode, base);
        defer allocator.free(html);
        if (opts.copy_public) {
            if (public_abs) |dir| try copyPublicDir(allocator, io, dir, &disk, &reserved, &output_count, &public_files);
        }
        try disk.writeFile("index.html", html);
        output_count += 1;
    }
    const linked = try sheets.toOwnedSlice(allocator);
    errdefer {
        for (linked) |sheet| {
            allocator.free(sheet.source);
            allocator.free(sheet.output);
        }
        allocator.free(linked);
    }
    const asset_names = try assets.items.toOwnedSlice(allocator);
    errdefer freeNames(allocator, asset_names);
    const public_names = try public_files.items.toOwnedSlice(allocator);
    errdefer freeNames(allocator, public_names);
    const entry_paths = try entries.items.toOwnedSlice(allocator);
    errdefer freeNames(allocator, entry_paths);
    try disk.flush();
    return .{
        .entry_paths = entry_paths,
        .output_count = output_count,
        .defines = defines,
        .stylesheets = linked,
        .assets = asset_names,
        .public_files = public_names,
    };
}

// Build and dev publish the same HTML references. Both share the bundle's
// reservations, so a copied image cannot overwrite another output.
const PageAssets = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    source_copy: bundler_types.SourceCopy,
    html_dir: []const u8,
    base: []const u8,
    disk: *DiskOutput,
    dev: bool = false,
    public_dir: ?[]const u8,
    reserved: *std.StringHashMapUnmanaged(void),
    reserved_keys: *std.ArrayList([]const u8),
    output_count: *usize,
    emitted_assets: *std.StringHashMapUnmanaged([]const u8),
    /// Receives every file the page refers to, for a server that watches them.
    sources: ?*Names = null,

    fn styles(self: PageAssets, edits: *HtmlEdits, hrefs: []const []const u8, sheets: ?*std.ArrayList(AppDevPrepareResult.Stylesheet)) !void {
        const allocator = self.allocator;
        // The page can link a sheet more than once.
        var names: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer {
            var it = names.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                allocator.free(entry.value_ptr.*);
            }
            names.deinit(allocator);
        }
        for (hrefs) |href| {
            if (try resolveHtmlRef(allocator, self.root, self.html_dir, href)) |style_path| {
                defer allocator.free(style_path);
                try self.disk.protect(style_path);
                const prepared = try preparedStylesheet(allocator, self.io, self.root, self.source_copy, style_path);
                defer if (prepared) |name| allocator.free(name);
                const is_compiled = prepared != null and bundler_types.SourceCopy.isSass(style_path);
                const name = if (is_compiled) style_path[0 .. style_path.len - ".scss".len] else style_path;
                const css_path = try std.mem.concat(allocator, u8, &.{ name, if (is_compiled) ".css" else "" });
                defer allocator.free(css_path);
                const rel = try stylesheetRelFromRoot(allocator, self.root, css_path);
                defer allocator.free(rel);
                const href_parts = splitUrl(href);
                const name_of_sheet = names.get(rel) orelse blk: {
                    const contents = try self.stylesheet(style_path, rel);
                    defer allocator.free(contents);
                    // The development server finds a sheet by its name.
                    const output = if (self.dev) try allocator.dupe(u8, rel) else try hashedName(allocator, rel, contents);
                    errdefer allocator.free(output);
                    // A script can import the same sheet.
                    if (!self.reserved.contains(output)) {
                        try self.disk.writeFile(output, contents);
                        try addReserved(allocator, self.reserved, self.reserved_keys, output);
                        self.output_count.* += 1;
                        if (sheets) |list| {
                            const source = try allocator.dupe(u8, style_path);
                            errdefer allocator.free(source);
                            const listed = try allocator.dupe(u8, output);
                            errdefer allocator.free(listed);
                            try list.append(allocator, .{ .source = source, .output = listed });
                        }
                    }
                    const key = try allocator.dupe(u8, rel);
                    errdefer allocator.free(key);
                    try names.put(allocator, key, output);
                    break :blk output;
                };
                try edits.replaceUrl(href, self.base, name_of_sheet, href_parts.suffix);
            }
        }
    }

    /// The contents to publish for a linked stylesheet. Only the sheet itself has an address,
    /// so the files it imports take the place of their `@import`.
    fn stylesheet(self: PageAssets, path: []const u8, output_path: []const u8) ![]const u8 {
        const allocator = self.allocator;
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(allocator);
        // Imports that stay have to come before every rule.
        var imports: std.ArrayList(u8) = .empty;
        defer imports.deinit(allocator);
        var open: std.ArrayList([]const u8) = .empty;
        defer open.deinit(allocator);
        try self.inlineStylesheet(path, output_path, "", &body, &imports, &open);
        return std.mem.concat(allocator, u8, &.{ imports.items, body.items });
    }

    fn inlineStylesheet(
        self: PageAssets,
        path: []const u8,
        output_path: []const u8,
        conditions: []const u8,
        body: *std.ArrayList(u8),
        kept_imports: *std.ArrayList(u8),
        open: *std.ArrayList([]const u8),
    ) !void {
        const allocator = self.allocator;
        const prepared = try preparedStylesheet(allocator, self.io, self.root, self.source_copy, path);
        defer if (prepared) |name| allocator.free(name);
        const css = try std.Io.Dir.cwd().readFileAlloc(self.io, prepared orelse path, allocator, std.Io.Limit.limited(10 * 1024 * 1024));
        defer allocator.free(css);
        const found = css_scanner.extractCssImportsWithPrefixes(allocator, css);
        defer allocator.free(found.imports);
        defer allocator.free(found.prefix_decls);
        try open.append(allocator, path);
        defer _ = open.pop();

        var cursor: usize = 0;
        // Only the first bytes of a file can name its encoding.
        if (found.prefix_decls.len > 0 and found.prefix_decls[0].kind == .charset and found.imports.len + open.items.len > 1) {
            const end = @intFromPtr(found.prefix_decls[0].text.ptr) - @intFromPtr(css.ptr) + found.prefix_decls[0].text.len;
            cursor = @min(css.len, end + 1);
            if (open.items.len == 1) try kept_imports.appendSlice(allocator, css[0..cursor]);
        }
        for (found.imports) |import| {
            try body.appendSlice(allocator, css[cursor..import.span.start]);
            cursor = import.span.end;
            const target = if (import.is_external) null else try self.importedStylesheet(path, import.specifier);
            defer if (target) |name| allocator.free(name);
            const own = import.condition_tail;
            const effective = if (std.mem.trim(u8, own, " \t\r\n").len > 0) own else conditions;
            if (target) |name| {
                if (string_list.contains(open.items, name)) continue;
                try self.disk.protect(name);
                const closing = try css_emitter.openImportConditions(allocator, body, own);
                try self.inlineStylesheet(name, output_path, effective, body, kept_imports, open);
                try body.appendNTimes(allocator, '}', closing);
                continue;
            }
            // A name from the site root is a public file, which moves with the base.
            const is_public = std.mem.startsWith(u8, import.specifier, "/") and !import.is_external;
            try css_emitter.appendImportRule(
                allocator,
                kept_imports,
                if (is_public) self.base else "",
                if (is_public) import.specifier[1..] else import.specifier,
                effective,
            );
        }
        const rules = try self.rewriteCssUrls(css[cursor..], path, output_path);
        defer allocator.free(rules);
        try body.appendSlice(allocator, rules);
    }

    /// The file an `@import` names, or null when this application does not have it.
    fn importedStylesheet(self: PageAssets, importer: []const u8, specifier: []const u8) !?[]const u8 {
        const allocator = self.allocator;
        const dir = std.fs.path.dirname(importer) orelse ".";
        const path = (try resolveHtmlRef(allocator, self.root, dir, specifier)) orelse return null;
        errdefer allocator.free(path);
        // Creating a missing file matters too.
        if (self.sources) |list| try list.add(path);
        std.Io.Dir.cwd().access(self.io, path, .{}) catch {
            allocator.free(path);
            return null;
        };
        return path;
    }

    fn images(self: PageAssets, edits: ?*HtmlEdits, refs: []const []const u8) !void {
        const allocator = self.allocator;
        for (refs) |ref| {
            if (ref.len == 0 or isExternalUrl(ref) or ref[0] == '#') continue;
            const parts = splitUrl(ref);
            if (parts.path.len == 0 or parts.path[parts.path.len - 1] == '/') continue;
            const asset_path = (try resolveHtmlRef(allocator, self.root, self.html_dir, ref)) orelse continue;
            defer allocator.free(asset_path);
            if (self.sources) |list| try list.add(asset_path);
            if (parts.path[0] == '/') {
                std.Io.Dir.cwd().access(self.io, asset_path, .{}) catch {
                    if (edits) |list| try list.moveUrl(ref, self.base);
                    continue;
                };
            }
            const name = self.copyAssetFile(asset_path, edits != null) catch |err| {
                if (err == error.FileNotFound and self.dev and parts.path[0] != '/') continue;
                return err;
            };
            defer allocator.free(name);
            if (edits) |list| try list.replaceUrl(ref, self.base, name, parts.suffix);
        }
    }

    /// Classic scripts are not bundled, so publish the file itself. A public file
    /// already has its address. Leave anything else as written: a script that
    /// does not exist here is often added at deployment or served by a backend.
    fn scripts(self: PageAssets, edits: ?*HtmlEdits, refs: []const []const u8) !void {
        const allocator = self.allocator;
        for (refs) |ref| {
            const parts = splitUrl(ref);
            if (parts.path.len == 0 or parts.path[parts.path.len - 1] == '/') continue;
            const path = (try resolveHtmlRef(allocator, self.root, self.html_dir, ref)) orelse continue;
            defer allocator.free(path);
            // The page is published at the root of the output directory.
            const file_name = try url_path.fileName(allocator, parts.path);
            defer allocator.free(file_name);
            const address = try std.fs.path.resolvePosix(allocator, &.{ "/", file_name });
            defer allocator.free(address);
            if (try self.publicFileExists(address[1..])) {
                if (parts.path[0] != '/') continue;
                if (edits) |list| try list.replaceUrl(ref, self.base, address[1..], parts.suffix);
                continue;
            }
            if (self.sources) |list| try list.add(path);
            const name = self.copyAssetFile(path, edits != null) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.IsDir => continue,
                else => return err,
            };
            defer allocator.free(name);
            if (edits) |list| try list.replaceUrl(ref, self.base, name, parts.suffix);
        }
    }

    fn publicFileExists(self: PageAssets, name: []const u8) !bool {
        const dir = self.public_dir orelse return false;
        const path = try std.fs.path.join(self.allocator, &.{ dir, name });
        defer self.allocator.free(path);
        std.Io.Dir.cwd().access(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    /// 자산 파일 하나를 outdir 로 복사하고 출력 파일명을 돌려준다.
    ///
    /// 이름 충돌 처리 (#4466): 예전엔 basename 만 쓰고 `reserved` 에 이미 있으면
    /// **쓰기를 건너뛰고 같은 이름을 반환**했다. 그래서 서로 다른 `a/logo.png` 와
    /// `b/logo.png` 가 둘 다 `logo.png` 로 매핑되고, 실제로는 a 의 내용만 기록돼
    /// b 를 참조하던 규칙이 조용히 a 의 이미지를 그렸다 (silent wrong asset).
    ///
    /// 이제 원본 경로별로 출력명을 기억하고, basename 이 *다른* 원본에 이미 잡혀
    /// 있으면 content hash 를 붙여 (`logo-a1b2c3d4.png`) 구분한다. 충돌이 없는
    /// 흔한 경우엔 예전과 똑같이 깨끗한 basename 이 나오므로 기존 출력이 흔들리지
    /// 않는다.
    fn copyAssetFile(self: PageAssets, asset_path: []const u8, publish: bool) ![]const u8 {
        const allocator = self.allocator;
        const disk = self.disk;
        const reserved = self.reserved;
        const emitted = self.emitted_assets;
        // 같은 원본을 두 번 참조 → 첫 결정을 그대로 재사용 (재읽기/재기록 없음).
        if (emitted.get(asset_path)) |name| return try allocator.dupe(u8, name);

        try disk.protect(asset_path);
        const base_name = std.fs.path.basename(asset_path);
        // Public paths and existing HTML addresses are fixed. Preserve their
        // owners during partial updates as well as full builds.
        const conflict = reserved.contains(base_name) or try self.publicFileExists(base_name);
        const contents = if (publish or conflict)
            try std.Io.Dir.cwd().readFileAlloc(self.io, asset_path, allocator, .limited(100 * 1024 * 1024))
        else blk: {
            try std.Io.Dir.cwd().access(self.io, asset_path, .{});
            break :blk "";
        };
        defer if (publish or conflict) allocator.free(contents);
        const name: []const u8 = if (!conflict)
            try allocator.dupe(u8, base_name)
        else blk: {
            const ext = std.fs.path.extension(base_name);
            const stem = base_name[0 .. base_name.len - ext.len];
            const hash = wyhash.hashHex8(contents);
            const hashed = try std.fmt.allocPrint(allocator, "{s}-{s}{s}", .{ stem, hash, ext });
            errdefer allocator.free(hashed);
            if (try self.publicFileExists(hashed)) return error.PublicDirCollision;
            break :blk hashed;
        };
        errdefer allocator.free(name);

        // 해시까지 붙였는데도 이미 있다면 = 같은 내용이 이미 기록된 것. 재기록 불필요.
        if (!reserved.contains(name)) {
            if (publish) {
                try disk.writeFile(name, contents);
                self.output_count.* += 1;
            } else {
                try disk.protect(try std.fs.path.join(disk.arena.allocator(), &.{ disk.outdir, name }));
            }
            try addReserved(allocator, reserved, self.reserved_keys, name);
        }

        // 반환값을 map 에 넣기 *전에* 먼저 만든다. put 이 성공한 뒤에는 name/src_key 의
        // 소유권이 map 으로 넘어가므로, 그 다음에 실패할 수 있는 할당을 두면 errdefer 가
        // map 이 들고 있는 메모리를 free 해 double free 가 된다.
        const ret = try allocator.dupe(u8, name);
        errdefer allocator.free(ret);

        const src_key = try allocator.dupe(u8, asset_path);
        errdefer allocator.free(src_key);

        // 여기서부터는 실패 가능 지점이 없다 — put 이 성공하면 map 이 name/src_key 소유.
        try emitted.put(allocator, src_key, name);
        return ret;
    }

    /// HTML 이 `<link rel="stylesheet">` 로 직접 건 CSS 의 url() 재작성.
    /// (JS 가 `import` 한 CSS 는 번들러 CSS 파이프라인이 처리 — css_emitter.zig)
    ///
    /// 스캔은 css_scanner.extractCssUrls 에 위임한다 (#4466). 예전엔
    /// `indexOf("url(")` + `indexOfScalar(')')` substring 스캔이라 세 가지가 틀렸다:
    ///   - `/* url(x) */` 주석과 `content: "url(y)"` 문자열 안의 것을 자산으로 오인
    ///   - `blur(4px)` 같이 `url` 로 끝나지 않는 함수는 괜찮았지만 `myurl(` 은 오탐
    ///   - `url("a)b.png")` 처럼 따옴표 안에 `)` 가 있으면 거기서 잘려 CSS 파손
    /// 이제 주석/문자열을 토큰으로 인식하는 스캐너를 쓰고 image-set() 도 함께 처리한다.
    fn rewriteCssUrls(self: PageAssets, css: []const u8, style_path: []const u8, output_path: []const u8) ![]const u8 {
        const allocator = self.allocator;
        const base = self.base;
        const style_dir = std.fs.path.dirname(style_path) orelse ".";

        const urls = css_scanner.extractCssUrls(allocator, css, 0);
        defer allocator.free(urls);

        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);

        var cursor: usize = 0;
        for (urls) |u| {
            if (u.span.start < cursor or u.span.end > css.len) continue;

            // 재작성 텍스트 계산. 실패하면 원문을 그대로 흘려보낸다 (빌드 중단 없음).
            const rel_for_url: ?[]const u8 = switch (u.kind) {
                // `/logo.png` — public 디렉토리 규약. 파일로 resolve 하지 않고
                // `--base` prefix 만 붙인다 (기존 동작 유지).
                .root_absolute => null,
                .relative => blk: {
                    const file_name = try url_path.fileName(allocator, u.specifier);
                    defer allocator.free(file_name);
                    const asset_path = try std.fs.path.resolve(allocator, &.{ style_dir, file_name });
                    defer allocator.free(asset_path);
                    if (self.sources) |list| try list.add(asset_path);
                    break :blk self.copyAssetFile(asset_path, true) catch |err| switch (err) {
                        // 참조 대상이 없어도 빌드를 세우지 않는다 — 배포 스크립트가
                        // 나중에 넣는 자산이 흔하다 (번들러 CSS 경로와 동일한 정책).
                        error.FileNotFound => continue,
                        else => return err,
                    };
                },
            };
            defer if (rel_for_url) |r| allocator.free(r);

            const name = if (rel_for_url) |name| try url_path.encode(allocator, name, .markup) else null;
            defer if (name) |owned| allocator.free(owned);
            const url_body = name orelse u.specifier[1..]; // root_absolute 는 선행 `/` 제거
            const css_dir = std.fs.path.dirname(output_path) orelse "";
            const relative = if (base.len == 0 and css_dir.len != 0)
                try bundler_mod.css_emitter.relativeUrlFrom(allocator, css_dir, url_body)
            else
                null;
            defer if (relative) |path| allocator.free(path);
            const rewritten = try std.mem.concat(allocator, u8, &.{ base, relative orelse url_body, u.suffix });
            defer allocator.free(rewritten);

            try out.appendSlice(allocator, css[cursor..u.span.start]);
            try out.append(allocator, '"');
            try css_emitter.appendCssStringEscaped(allocator, &out, rewritten);
            try out.append(allocator, '"');
            cursor = u.span.end;
        }
        try out.appendSlice(allocator, css[cursor..]);
        return try out.toOwnedSlice(allocator);
    }
};

fn mergeDefines(allocator: std.mem.Allocator, env_defines: []const app_env.DefineEntry, user_defines: []const DefineEntry) ![]DefineEntry {
    var user_keys: std.StringHashMapUnmanaged(void) = .empty;
    defer user_keys.deinit(allocator);
    try user_keys.ensureTotalCapacity(allocator, @intCast(user_defines.len));
    for (user_defines) |entry| user_keys.putAssumeCapacity(entry.key, {});

    var list: std.ArrayList(DefineEntry) = .empty;
    errdefer list.deinit(allocator);
    try list.ensureTotalCapacity(allocator, env_defines.len + user_defines.len);
    for (env_defines) |entry| {
        if (!user_keys.contains(entry.key)) list.appendAssumeCapacity(.{ .key = entry.key, .value = entry.value });
    }
    for (user_defines) |entry| list.appendAssumeCapacity(entry);
    return try list.toOwnedSlice(allocator);
}

pub const normalizeBase = app_env.normalizeBase;

fn resolveHtmlRef(allocator: std.mem.Allocator, root: []const u8, html_dir: []const u8, value: []const u8) !?[]const u8 {
    if (value.len == 0 or value[0] == '#') return null;
    if (isExternalUrl(value)) return null;
    const path = try url_path.fileName(allocator, splitUrl(value).path);
    defer allocator.free(path);
    if (path.len > 0 and path[0] == '/') return try std.fs.path.resolve(allocator, &.{ root, path[1..] });
    return try std.fs.path.resolve(allocator, &.{ html_dir, path });
}

const UrlParts = struct {
    path: []const u8,
    suffix: []const u8,
};

/// `?query` / `#fragment` 분리 — CSS 스캐너와 동일 규칙 (단일 구현 재사용).
fn splitUrl(value: []const u8) UrlParts {
    const parts = css_scanner.splitUrlSuffix(value);
    return .{ .path = parts.path, .suffix = parts.suffix };
}

/// external URL 판정 — CSS 스캐너와 동일 규칙 (`http(s):` / `//` / `data:`).
fn isExternalUrl(value: []const u8) bool {
    return css_scanner.isExternalCssSpecifier(value);
}

/// `<link rel=stylesheet>` source 의 outdir-내 emit path 를 결정한다.
/// root 안의 파일은 root-기준 relative path 를 그대로 보존하여 동일 basename 충돌을 차단한다.
/// root 밖(예: 외부 디렉토리에서 symlink)은 fallback 으로 basename 을 사용.
fn stylesheetRelFromRoot(allocator: std.mem.Allocator, root: []const u8, style_path: []const u8) ![]const u8 {
    const rel = std.fs.path.relative(allocator, "", null, root, style_path) catch
        return allocator.dupe(u8, std.fs.path.basename(style_path));
    if (rel.len == 0 or std.mem.startsWith(u8, rel, "..")) {
        allocator.free(rel);
        return allocator.dupe(u8, std.fs.path.basename(style_path));
    }
    return rel;
}

const AppOutput = struct {
    disk: *DiskOutput,
    allocator: std.mem.Allocator,
    reserved: *std.StringHashMapUnmanaged(void),
    reserved_keys: *std.ArrayList([]const u8),
    emitted_css: *std.ArrayList([]const u8),

    pub fn write(self: *AppOutput, file: bundler_mod.publication.Artifact) !void {
        try self.disk.write(file);
        try addReserved(self.allocator, self.reserved, self.reserved_keys, file.path);
        // Asset names are borrowed from BundleResult until HTML rewriting finishes.
        if (file.kind == .asset and std.mem.endsWith(u8, file.path, ".css"))
            try self.emitted_css.append(self.allocator, file.path);
    }
};

fn protectAppConfig(disk: *DiskOutput, root: []const u8, env_dir: []const u8, mode: []const u8) !void {
    const a = disk.arena.allocator();
    for ([_][]const u8{ "tsconfig.json", "zntc.config.json", "package.json" }) |name|
        try disk.protect(try std.fs.path.join(a, &.{ root, name }));
    const names = try app_env.fileNames(mode, a);
    defer app_env.freeFileNames(names, a);
    for (names) |name|
        try disk.protect(try std.fs.path.join(a, &.{ env_dir, name }));
}

fn htmlReferencesPath(html: []const u8, rel_path: []const u8) bool {
    if (std.mem.indexOf(u8, html, rel_path) != null) return true;
    const base = std.fs.path.basename(rel_path);
    return std.mem.indexOf(u8, html, base) != null;
}

fn containsPath(paths: []const []const u8, wanted: []const u8) bool {
    for (paths) |path| if (std.mem.eql(u8, path, wanted)) return true;
    return false;
}

fn isSheetOfChunk(outputs: ?[]const bundler_mod.emitter.OutputFile, path: []const u8) bool {
    for (outputs orelse return false) |out| if (containsPath(out.stylesheets, path)) return true;
    return false;
}

fn injectIntoHtml(allocator: std.mem.Allocator, html: []const u8, tag: []const u8) ![]const u8 {
    const targets = [_][]const u8{ "</head>", "<script" };
    for (targets) |target| {
        if (std.mem.indexOf(u8, html, target)) |idx| {
            var out = std.ArrayList(u8).empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, html[0..idx]);
            try out.appendSlice(allocator, tag);
            try out.append(allocator, '\n');
            try out.appendSlice(allocator, html[idx..]);
            return try out.toOwnedSlice(allocator);
        }
    }
    return std.fmt.allocPrint(allocator, "{s}\n{s}", .{ tag, html });
}

const hashed_names = "[name]-[hash]";

/// Puts the hash of `contents` into the name of a file, as `hashed_names` does it for the bundler.
fn hashedName(allocator: std.mem.Allocator, path: []const u8, contents: []const u8) ![]const u8 {
    var hash: [8]u8 = undefined;
    bundler_mod.emitter.contentHash(contents, &hash);
    const extension = std.fs.path.extension(path);
    return std.fmt.allocPrint(allocator, "{s}-{s}{s}", .{ path[0 .. path.len - extension.len], hash, extension });
}

/// Without splitting there is one script. Its text contains its own name (the comment for the source map),
/// so it is written with a placeholder for the hash first.
const SingleScript = struct {
    path: []const u8,
    /// Borrows from the result of the bundler, apart from what contains the name.
    result: bundler_mod.BundleResult,

    const placeholder = "zntc3f9d61c07be25a48";

    fn nameWithoutHash(allocator: std.mem.Allocator, entry: []const u8) ![]const u8 {
        return std.fmt.allocPrint(allocator, "{s}-{s}.js", .{ std.fs.path.stem(entry), placeholder });
    }

    fn init(allocator: std.mem.Allocator, result: *const bundler_mod.BundleResult, name: []const u8) !SingleScript {
        var hash: [8]u8 = undefined;
        const without_name = try std.mem.replaceOwned(u8, allocator, result.output, placeholder, "");
        bundler_mod.emitter.contentHash(without_name, &hash);
        var named = result.*;
        named.output = try std.mem.replaceOwned(u8, allocator, result.output, placeholder, &hash);
        if (result.sourcemap) |map| named.sourcemap = try std.mem.replaceOwned(u8, allocator, map, placeholder, &hash);
        if (result.asset_outputs) |files| {
            const assets = try allocator.dupe(bundler_mod.emitter.OutputFile, files);
            for (assets) |*asset| asset.path = try std.mem.replaceOwned(u8, allocator, asset.path, placeholder, &hash);
            named.asset_outputs = assets;
        }
        return .{ .path = try std.mem.replaceOwned(u8, allocator, name, placeholder, &hash), .result = named };
    }
};

fn injectModulePreloads(
    allocator: std.mem.Allocator,
    html: []const u8,
    outputs: []const bundler_mod.emitter.OutputFile,
    entry_count: usize,
    base: []const u8,
) ![]const u8 {
    if (outputs.len == 0 or entry_count == 0) return allocator.dupe(u8, html);

    // path → outputs index 를 한 번만 빌드. 이전엔 recursive walker 가 매 import 마다
    // outputs 를 선형 스캔 (O(N²)) 했음. outputs 자체에 대한 alias 라 owned key 불필요.
    var by_path: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_path.deinit(allocator);
    try by_path.ensureTotalCapacity(allocator, @intCast(outputs.len));
    for (outputs, 0..) |out, i| by_path.putAssumeCapacity(out.path, i);

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    var seen_keys: std.ArrayList([]const u8) = .empty;
    defer {
        for (seen_keys.items) |key| allocator.free(key);
        seen_keys.deinit(allocator);
    }
    var tags = std.ArrayList(u8).empty;
    defer tags.deinit(allocator);

    const limit = @min(entry_count, outputs.len);
    for (outputs[0..limit]) |out| {
        try appendModulePreloadImports(allocator, outputs, &by_path, out.imports, base, &seen, &seen_keys, &tags);
    }
    if (tags.items.len == 0) return allocator.dupe(u8, html);
    return injectIntoHtml(allocator, html, tags.items);
}

fn appendModulePreloadImports(
    allocator: std.mem.Allocator,
    outputs: []const bundler_mod.emitter.OutputFile,
    by_path: *const std.StringHashMapUnmanaged(usize),
    imports: []const []const u8,
    base: []const u8,
    seen: *std.StringHashMapUnmanaged(void),
    seen_keys: *std.ArrayList([]const u8),
    tags: *std.ArrayList(u8),
) !void {
    for (imports) |path| {
        if (!isJavaScriptOutput(path) or seen.contains(path)) continue;
        try addReserved(allocator, seen, seen_keys, path);

        const url = try markup.url(allocator, base, path, "");
        defer allocator.free(url);
        const tag = try std.fmt.allocPrint(allocator, "<link rel=\"modulepreload\" href=\"{s}\">", .{url});
        defer allocator.free(tag);
        if (tags.items.len > 0) try tags.append(allocator, '\n');
        try tags.appendSlice(allocator, tag);

        if (by_path.get(path)) |idx| {
            try appendModulePreloadImports(allocator, outputs, by_path, outputs[idx].imports, base, seen, seen_keys, tags);
        }
    }
}

fn findEntryOutputPath(outputs: []const bundler_mod.emitter.OutputFile, entry_path: []const u8) ?[]const u8 {
    for (outputs) |out| if (out.public_entry_facade) |facade| {
        if (std.mem.eql(u8, facade.source_path, entry_path)) return out.path;
    };
    for (outputs) |out| {
        if (out.kind != .chunk) continue;
        for (out.module_ids) |mid| {
            if (std.mem.eql(u8, mid, entry_path)) return out.path;
        }
    }
    return null;
}

fn isJavaScriptOutput(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".js") or std.mem.endsWith(u8, path, ".mjs");
}

fn addReserved(
    allocator: std.mem.Allocator,
    reserved: *std.StringHashMapUnmanaged(void),
    reserved_keys: *std.ArrayList([]const u8),
    key: []const u8,
) !void {
    if (reserved.contains(key)) return;
    const owned = try allocator.dupe(u8, key);
    errdefer allocator.free(owned);
    try reserved.put(allocator, owned, {});
    try reserved_keys.append(allocator, owned);
}

fn copyPublicDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    public_dir: []const u8,
    disk: *DiskOutput,
    reserved: *std.StringHashMapUnmanaged(void),
    output_count: *usize,
    names: ?*Names,
) !void {
    var dir = std.Io.Dir.cwd().openDir(io, public_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    try copyPublicDirInner(allocator, io, public_dir, "", disk, reserved, output_count, names);
}

fn copyPublicDirInner(
    allocator: std.mem.Allocator,
    io: std.Io,
    public_dir: []const u8,
    rel_dir: []const u8,
    disk: *DiskOutput,
    reserved: *std.StringHashMapUnmanaged(void),
    output_count: *usize,
    names: ?*Names,
) !void {
    const abs_dir = if (rel_dir.len == 0) try allocator.dupe(u8, public_dir) else try std.fs.path.join(allocator, &.{ public_dir, rel_dir });
    defer allocator.free(abs_dir);
    var dir = try std.Io.Dir.cwd().openDir(io, abs_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const rel = if (rel_dir.len == 0) try allocator.dupe(u8, entry.name) else try std.fs.path.join(allocator, &.{ rel_dir, entry.name });
        defer allocator.free(rel);
        switch (entry.kind) {
            .directory => try copyPublicDirInner(allocator, io, public_dir, rel, disk, reserved, output_count, names),
            .file => {
                if (reserved.contains(rel)) return error.PublicDirCollision;
                const src = try std.fs.path.join(allocator, &.{ public_dir, rel });
                defer allocator.free(src);
                const contents = try std.Io.Dir.cwd().readFileAlloc(io, src, allocator, std.Io.Limit.limited(100 * 1024 * 1024));
                defer allocator.free(contents);
                try disk.protect(src);
                try disk.writeFile(rel, contents);
                if (names) |list| try list.add(rel);
                output_count.* += 1;
            },
            else => {},
        }
    }
}
