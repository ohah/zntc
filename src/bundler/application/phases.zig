//! Build use cases shared by entry, incremental and nested worker builds.
//! Host I/O and ownership of published files stay with the callers.
const std = @import("std");
pub const Lifecycle = @import("lifecycle.zig").Lifecycle;
const types = @import("../domain/types.zig");
const ModuleGraph = @import("../domain/graph/graph.zig").ModuleGraph;
const Linker = @import("../domain/linking/linker.zig").Linker;
const TreeShaker = @import("../domain/tree_shaking/tree_shaker.zig").TreeShaker;
const profile = @import("../../profile.zig");

pub fn configureGraph(graph: *ModuleGraph, options: anytype, base: @import("../../transformer/transformer.zig").TransformOptions, runtime: @import("../ports/runtime.zig").Snapshot) void {
    graph.inline_dynamic_imports = options.inline_dynamic_imports;
    // require.context 등 parser inline scan 의 build-time 정적 평가에 사용 (#1579 Phase 2.6)
    graph.defines = options.define;
    // #1961 PR 1f: minify_whitespace 는 graph.transform_options_base 에서 단일 source.
    // (#1621: binary loader 의 `$tb(...)` 축약 등 graph 자체 사용처도 base 에서 read)
    graph.loader_overrides = options.loader_overrides;
    graph.public_path = options.public_path;
    graph.project_root = options.project_root;
    graph.project_root_auto = false;
    graph.asset_names = options.asset_names;
    graph.outbase = options.outbase;
    graph.asset_inline_limit = options.asset_inline_limit;
    graph.asset_registry = options.asset_registry;
    graph.inject_files = options.inject;
    graph.run_before_main_files = options.run_before_main;
    graph.runtime_polyfills = options.runtime_polyfills;
    graph.pure = options.pure;
    graph.ignore_annotations = options.ignore_annotations;
    graph.plugins = options.plugins;
    graph.max_threads = options.max_threads;
    graph.runtime = runtime;
    graph.dead_toplevel_audit = if (runtime.trace.enabled(.dead_toplevel_audit)) .{ .trace = runtime.trace } else null;
    graph.resolve_cache.resolver.trace = graph.runtime.trace;
    graph.flow = options.flow;
    graph.jsx_in_js = options.jsx_in_js;
    graph.jsx_runtime = options.jsx_runtime;
    graph.jsx_import_source = options.jsx_import_source;

    // #1961: transformer pre-pass 옵션 — graph 와 emitter 가 동일한 base 사용
    // (drift hot spot 단일화). graph 가 직접 사용하는 일부 (worklet_transform /
    // react_refresh / code_splitting) 만 별도 mirror.
    graph.worklet_transform = options.worklet_transform;
    graph.codegen_transform = options.codegen_transform;
    graph.preserve_safe_plugins = options.preserve_safe_plugins;
    graph.react_refresh = options.react_refresh;
    graph.styled_components = options.styled_components;
    graph.styled_components_ssr = options.styled_components_ssr;
    graph.styled_components_minify = options.styled_components_minify;
    graph.styled_components_file_name = options.styled_components_file_name;
    graph.styled_components_pure = options.styled_components_pure;
    graph.styled_components_namespace = options.styled_components_namespace;
    graph.styled_components_meaningless_file_names = options.styled_components_meaningless_file_names;
    graph.styled_components_top_level_import_paths = options.styled_components_top_level_import_paths;
    graph.styled_components_css_prop = options.styled_components_css_prop;
    graph.emotion = options.emotion;
    graph.emotion_auto_label = options.emotion_auto_label;
    graph.emotion_source_map = options.emotion_source_map;
    graph.emotion_label_format = options.emotion_label_format;
    graph.emotion_extra_css_sources = options.emotion_extra_css_sources;
    graph.emotion_extra_styled_sources = options.emotion_extra_styled_sources;
    graph.code_splitting = options.code_splitting;
    graph.module_numbers = options.module_numbers;
    graph.emitted_chunks = options.emitted_chunks;
    graph.preserve_modules = options.preserve_modules;
    graph.output_strictness = if (options.format == .esm) .always else if (options.polyfills.len == 0) .when_all_modules_are else .never;
    graph.pm_cjs_module_environments = options.preserve_modules and options.format == .cjs;
    graph.pm_cjs_default_bindings = options.preserve_modules and options.format == .cjs and
        (options.output_exports == .auto or options.output_exports == .default_);
    graph.minify_identifiers = options.minify_identifiers;
    graph.transform_options_base = base;
}

pub const Discovery = struct {
    /// Null for full builds, zero for an incremental cache hit.
    count: ?usize = null,
    paths: ?[]const []const u8 = null,

    pub fn deinit(self: Discovery, allocator: std.mem.Allocator) void {
        if (self.paths) |paths| {
            for (paths) |path| allocator.free(path);
            allocator.free(paths);
        }
    }
};

/// HMR compares these identifiers with ModuleDevCode.id. Both must apply
/// root_dir in exactly the same way, including after a topology fallback.
fn copyReparsed(allocator: std.mem.Allocator, graph: *const ModuleGraph, indices: []const types.ModuleIndex, root_dir: ?[]const u8) !Discovery {
    if (indices.len == 0) return .{ .count = 0 };
    const list = try allocator.alloc([]const u8, indices.len);
    var filled: usize = 0;
    errdefer {
        for (list[0..filled]) |path| allocator.free(path);
        allocator.free(list);
    }
    for (indices) |index| {
        const id = if (graph.getModule(index)) |module| @import("../domain/emission/emitter.zig").makeModuleId(module.path, root_dir) else "";
        list[filled] = try allocator.dupe(u8, id);
        filled += 1;
    }
    return .{ .count = filled, .paths = list };
}

pub fn discover(allocator: std.mem.Allocator, io: std.Io, graph: *ModuleGraph, options: anytype, external: bool) !Discovery {
    const fed = @import("../domain/federation/federation.zig");
    var result: Discovery = .{};
    errdefer result.deinit(allocator);
    {
        var scope = profile.begin(.graph_build);
        defer scope.end();
        if (options.module_store) |store| {
            const incremental = if (options.preserve_topology and external)
                try graph.buildIncrementalPreserved(io, options.entry_points, store, options.changed_files)
            else
                try graph.buildIncremental(io, options.entry_points, store, options.changed_files);
            defer graph.allocator.free(incremental.reparsed_indices);
            // A package.json type change can affect a module whose source stayed unchanged.
            @import("../domain/graph/package_info.zig").refreshDefFormats(graph, io, incremental.reparsed_indices);
            result = try copyReparsed(allocator, graph, incremental.reparsed_indices, options.root_dir);
        } else if (options.mf != null and options.mf.?.exposes.len > 0) {
            const entries = try fed.entryWithExposes(options.filesystem, io, allocator, &options.mf.?, options.entry_points);
            defer fed.freeStrList(allocator, entries);
            try graph.build(io, entries);
        } else {
            try graph.build(io, options.entry_points);
        }
    }
    try @import("../domain/diagnostic_policy.zig").rejectUnsupportedTransforms(graph.diagnostics.items);
    if (options.mf) |*mf| {
        try fed.markBoundary(options.filesystem, io, graph, mf, allocator, options.entry_points, options.preserve_modules_root);
        fed.lintOwnershipBoundary(graph);
    }
    return result;
}

/// Borrow explicit startup files when no injected modules precede them.
/// The files whose modules are called before the entry. An injected file needs a
/// call only if it is wrapped. Returns `explicit` itself if there are no others.
pub fn startupOrder(allocator: std.mem.Allocator, graph: *const ModuleGraph, explicit: []const []const u8) ![]const []const u8 {
    const polyfills = graph.runtime_polyfill_roots.items;
    var merged: std.ArrayList([]const u8) = .empty;
    errdefer merged.deinit(allocator);
    try merged.appendSlice(allocator, polyfills);
    for (graph.inject_files) |path| {
        const module = graph.findModuleByPath(path) orelse continue;
        if (module.wrap_kind.isWrapped()) try merged.append(allocator, path);
    }
    if (merged.items.len == 0) return explicit;
    try merged.appendSlice(allocator, explicit);
    return merged.toOwnedSlice(allocator);
}

pub fn initLinker(allocator: std.mem.Allocator, graph: *ModuleGraph, options: anytype, role: enum { entry, worker }, static_remotes: ?*@import("../domain/federation/federation.zig").MfStaticRemotes) Linker {
    var l = Linker.initWithGlobalIdentifiers(allocator, graph, options.format, options.global_identifiers);
    // Metro+Babel은 named import를 CommonJS property access로 낮추므로, export가
    // 실제로 없어도 런타임 값은 ReferenceError가 아니라 undefined가 된다.
    l.shim_missing_exports = options.shim_missing_exports or options.platform == .react_native;
    l.dev_mode = role == .entry and options.dev_mode;
    l.code_splitting = options.code_splitting;
    l.strict_execution_order = options.strict_execution_order;
    // #1621: preamble/metadata 가 __toESM/__toCommonJS 를 축약 이름으로 emit.
    l.minify_whitespace = options.minify_whitespace;
    l.keep_names = options.keep_names;
    l.configurable_exports = options.configurable_exports;
    // #1791 Phase D: value-ref 0 binding elision 정책을 transformer 와 동기화.
    l.verbatim_module_syntax = options.verbatim_module_syntax;
    // per-emit format-dependent state — setter 일원화로 emit 루프에서 매 format 마다 재호출 가능.
    const mf_opt = options.mf;
    l.setEmitFormat(options.format, .{
        .iife_globals = options.globals,
        .mf_remotes = if (mf_opt) |*m| m.remotes else &.{},
        .mf_static_remotes = if (mf_opt) |_| static_remotes else null,
        .inline_requires = options.platform == .react_native,
        .entry_error_guard = role == .entry and options.entry_error_guard,
    });
    return l;
}

// Both entry and worker graphs need resolved imports before legacy lowering
// and the resulting helper bindings before final naming. The caller owns the
// linker so a worker can forward diagnostics even when lowering fails.
pub fn linkAndLowerLegacy(linker: *Linker) !void {
    const early_reads = @import("../domain/graph/early_reads.zig");
    var early = try early_reads.EarlyFiles.init(linker.graph);
    defer early.deinit();
    // Before the linker copies the symbols of the exports.
    try early_reads.simplify(linker.graph, early);
    try @import("../domain/graph/default_export_alias.zig").apply(linker.graph, early);
    try @import("../domain/graph/namespace_receivers.zig").remove(linker.graph);
    try linker.link();
    _ = try @import("../domain/graph/legacy_lexical_reads.zig").lower(linker.graph, linker, early);
    _ = try @import("../domain/graph/legacy_default_names.zig").lower(linker.graph);
}

// Release a failed main-graph linker before ownership can transfer to Bundle.
pub fn linkAndLowerLegacyOwned(input: Linker) !Linker {
    var linker = input;
    errdefer linker.deinit();
    try linkAndLowerLegacy(&linker);
    return linker;
}

const Naming = struct {
    snapshot: ?@import("../domain/symbol/symbol.zig").PreservedRenames = null,
    invalidated: bool = false,
};

pub fn prepareNames(allocator: std.mem.Allocator, io: std.Io, l: *Linker, options: anytype, will_tree_shake: bool) !Naming {
    const graph = l.graph;
    if (options.code_splitting and !options.preserve_modules and !options.dev_mode and options.entry_error_guard)
        try @import("../domain/emission/runtime/runtime_entry_guard_calls.zig").prepare(graph, io);
    if (options.preserve_modules and !options.dev_mode and
        options.entry_error_guard and (options.format == .esm or options.format == .cjs))
        try @import("../domain/emission/runtime/runtime_entry_guard_calls.zig").prepareProvider(graph, io);

    try @import("../domain/emission/runtime/guarded_import_callsite.zig").prepareClassicProvider(graph, l, io);

    // perf/hmr-link-rename-reuse: HMR-incremental 경로에서 가드 통과 시
    // computeRenames 를 skip 하고 초기 빌드 rename_table 을 재주입한다.
    //
    // - capture_eligible: 스냅샷을 *만들* 수 있는 빌드(초기 dev 빌드 포함). 초기
    //   빌드는 `skip_bundle_output=false`(full output 필요)라 capture 는 여기서 허용하되
    //   reuse(inject)는 막는다. minify(prod-deconflict→mangle)는 rename_table 의미가
    //   달라 제외 — dev_mode 는 minify 비활성이라 실질 무관.
    // - reuse_eligible: 스냅샷을 *주입* 할 수 있는 빌드(skip_bundle_output=HMR-incremental).
    // 비-dev/splitting/RN prod 는 `reuse_renames=false` 라 두 경로 모두 비활성 →
    // 기존 computeRenames 경로 byte-identical(회귀 0).
    const capture_eligible = options.reuse_renames and
        options.dev_mode and
        options.collect_module_codes and
        !options.code_splitting and
        !options.minify_identifiers;
    const reuse_eligible = capture_eligible and options.skip_bundle_output;
    var can_reuse = false;
    if (reuse_eligible) {
        if (options.preserved_renames) |snap| {
            const guard_ok = blk_guard: {
                var g = profile.begin(.link_rename_reuse_guard);
                defer g.end();
                try l.adoptReparsedModules(snap);
                break :blk_guard l.renameReuseGuard(snap);
            };
            if (guard_ok) {
                var inj = profile.begin(.link_inject_renames);
                defer inj.end();
                try l.injectPreservedRenames(snap);
                can_reuse = true;
            }
        }
    }

    // Phase 3b (#1328): populateReExportAliases 가 canonical_name 을 채우려면
    // computeRenames 이후여야 한다. populateImportSymbols / NamespaceAccesses /
    // SymbolRefCounts (tree-shaking companion metric) 까지 한 번에 묶어 emit.
    // 재사용 시 compute_renames=false — injectPreservedRenames 가 이미 rename_table 을
    // 채웠고, populate* 는 fresh graph 대상으로 그대로 실행(cross-module 이름 생성에 필요).
    const did_compute_renames = !options.code_splitting and !can_reuse;
    try l.finalize(.{
        .compute_renames = did_compute_renames,
        // (#4532 증상1 minify) preserve-modules 는 per-chunk computeChunkMangling(모든
        // 모듈이 자기 청크)이 mangle 을 전담하므로 finalize 의 전역 mangle 은 중복
        // (rename_table 을 청크마다 clear·재계산). code_splitting 이 did_compute_renames
        // 로 전역 pass 를 통째로 건너뛰는 것과 같은 이유 — 여기선 computeRenames 는 유지하고
        // (일부 populate* 가 canonical 을 참조) 낭비되는 mangle 만 끈다.
        .compute_mangling = options.minify_identifiers and !will_tree_shake and
            !options.preserve_modules,
        // reuse-hit 만 ref_count populate skip. splitting(can_reuse=false)은 per-chunk
        // mangling 이 ref_count 를 소비하므로 반드시 populate(byte-identical 보존).
        .skip_ref_counts = can_reuse,
    });

    // computeRenames 가 실제 실행됐을 때만 스냅샷 박제(초기/fallback). 재사용-hit 는
    // 새 deconflict 가 없으니 caller 의 기존 스냅샷을 유지(여기 null).
    // F5: buildRenameSnapshot 이 null 을 반환하면(불완전 스냅샷 폐기) capture 실패다.
    // 이때 rename_snapshot_out 은 null 로 두되 invalidated 플래그를 켜, caller 가
    // reuse-hit(=유지)과 구분해 stale preserved 를 drop 하게 한다.
    if (did_compute_renames and capture_eligible) {
        const previous = if (reuse_eligible) options.preserved_renames else null;
        if (try l.buildRenameSnapshotAfter(allocator, previous)) |snap| return .{ .snapshot = snap };
        return .{ .invalidated = true };
    }
    return .{};
}

pub fn analyze(allocator: std.mem.Allocator, io: std.Io, graph: *ModuleGraph, linker: *Linker, entries: []const []const u8) !TreeShaker {
    var shaker = init: {
        var scope = profile.begin(.shake_init);
        defer scope.end();
        break :init try TreeShaker.init(allocator, graph, linker.analysisLinks());
    };
    errdefer shaker.deinit();
    shaker.io = io;
    var scope = profile.begin(.shake_analyze);
    defer scope.end();
    try shaker.analyze(entries);
    return shaker;
}

/// Both paths must lower the same calls in the same order. Reachability
/// belongs to the post-analysis snapshot, never to an earlier link.
pub fn prepareEmission(io: std.Io, graph: *ModuleGraph, linker: *Linker, options: anytype, shaker: ?*TreeShaker) !void {
    const updates = if (shaker) |active| try active.statementUpdates(graph) else null;
    {
        const old = linker.reachability;
        linker.reachability = if (shaker) |active| try active.reachability(graph) else null;
        defer linker.reachability = old;
        const view = if (linker.reachability) |*active| active else null;
        const facade = try @import("../domain/emission/emitter.zig").needsPreservedDefaultFacadeGuard(graph, linker, options.*, view);
        if (graph.entry_guard_invocations.items.len != 0 or facade)
            try @import("../domain/emission/runtime/runtime_entry_guard_ast.zig").activate(graph, updates);
        linker.tree_shaker_active = shaker != null;
        if (try @import("../domain/emission/runtime_helpers.zig").planBundleInterop(graph, linker, options.format, options.output_exports)) |demand|
            try @import("../domain/emission/runtime/runtime_interop_ast.zig").activateForConsumers(graph, demand.wrapped, demand.interop, demand.descriptor, updates);
    }
    try @import("../domain/emission/runtime/pm_dynamic_namespace.zig").lower(graph, options.format);
    try @import("../domain/emission/runtime/interop_callsite.zig").lower(graph, linker, updates);
    try @import("../domain/emission/runtime/static_import_callsite.zig").lower(graph, linker);
    // Functions of a wrapped module stand outside of its strict wrapper, unless the modules run in a
    // strict order. A preserved file is strict as a whole.
    const strict = options.format != .esm and !options.preserve_modules and !options.strict_execution_order and
        (options.polyfills.len != 0 or !@import("../domain/emission/strict_output.zig").areAllStrict(graph, shaker != null));
    const strict_functions = @import("../domain/linking/strict_function_context.zig");
    var added: strict_functions.AddedStatements = .{ .by_module = try graph.allocator.alloc(?[]const @import("../../parser/ast.zig").NodeIndex, graph.moduleCount()) };
    defer graph.allocator.free(added.by_module);
    @memset(added.by_module, null);
    try @import("../domain/emission/runtime/guarded_import_callsite.zig").lowerBeforeStrict(io, graph, linker, updates, if (strict) &added else null);
    const changed = strict and try strict_functions.lower(io, graph, updates, added);
    if (strict or shaker == null) try linker.publishCanonicalStrictFunctionReceipts();
    if (shaker) |active| {
        if (changed) active.ast_mutated_after_link = true;
    }
    const plan = @import("../domain/finalization.zig").select(.{
        .split = options.code_splitting,
        .shake = shaker != null,
        .mutated = if (shaker) |active| active.ast_mutated_after_link else changed,
        .mangle = options.minify_identifiers,
        .dynamic = if (graph.dynamic_import_ast_provider) |provider| provider.active else false,
    });
    try linker.collectCjsImporters();
    const shared_cjs_imports = @import("../domain/linking/shared_cjs_imports.zig");
    const one_file = !options.code_splitting and !options.preserve_modules;
    if (one_file) {
        linker.reachability = if (shaker) |active| try active.reachability(graph) else null;
        const modules = try graph.allocator.alloc(types.ModuleIndex, graph.moduleCount());
        defer graph.allocator.free(modules);
        for (modules, 0..) |*module, index| module.* = .fromUsize(index);
        try shared_cjs_imports.collect(linker, modules);
    }
    if (plan != .none) {
        var scope = profile.begin(.shake_post_link_finalize);
        defer scope.end();
        switch (plan) {
            .none => unreachable,
            .refresh => {
                linker.populateReExportAliases();
                linker.populateImportSymbols();
                try linker.prepareCjsRuntimeInternalNames();
                try linker.prepareEsmRuntimeName();
            },
            .rename, .mangle => try linker.finalize(.{
                .compute_renames = true,
                .compute_mangling = plan == .mangle,
                .clear_first = true,
                .populate_namespace_accesses = !(plan == .mangle and shaker != null),
            }),
        }
    }
    if (one_file) try shared_cjs_imports.assignNames(linker);
    linker.reachability = if (shaker) |active| try active.reachability(graph) else null;
}

fn checkReparsedOwnership(allocator: std.mem.Allocator, graph: *ModuleGraph, indices: []const types.ModuleIndex) !void {
    const result = try copyReparsed(allocator, graph, indices, "/project");
    defer result.deinit(allocator);
    const paths = result.paths.?;
    try std.testing.expectEqual(@as(?usize, 2), result.count);
    try std.testing.expect(!std.mem.eql(u8, paths[0], paths[1]));
    try std.testing.expect(std.mem.endsWith(u8, paths[0], "entry.mjs"));
    try std.testing.expect(std.mem.endsWith(u8, paths[1], "dep.mjs"));
}

test "incremental module IDs release every partially copied path on allocation failure" {
    const a = std.testing.allocator;
    var rc = @import("../domain/dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../tests/test_helpers.zig").inputs,
    });
    defer rc.deinit();
    var graph = ModuleGraph.init(a, &rc);
    defer graph.deinit();
    const ids = [_]types.ModuleIndex{
        try graph.addModule(std.testing.io, "/project/entry.mjs"),
        try graph.addModule(std.testing.io, "/project/dep.mjs"),
    };
    try std.testing.checkAllAllocationFailures(a, checkReparsedOwnership, .{ &graph, &ids });
    const unchanged = try copyReparsed(a, &graph, &.{}, null);
    try std.testing.expect(unchanged.count == 0 and unchanged.paths == null);
}

test "reconfiguring a graph replaces host flags, CPU count and diagnostic sinks" {
    const port = @import("../ports/runtime.zig");
    const Probe = struct {
        writer: std.Io.Writer,
        warnings: usize = 0,
        failures: usize = 0,
        reports: usize = 0,

        fn traceMask() u64 {
            const Category = @import("../../debug_category.zig").Category;
            return (@as(u64, 1) << @backingInt(Category.resolve_audit)) |
                (@as(u64, 1) << @backingInt(Category.dead_toplevel_audit));
        }
        fn flags() port.Flags {
            return .{ .ns_rewrite_disabled = true, .debug_symbol_coverage = true, .decl_coalesce_disabled = true };
        }
        fn cpuCount() ?usize {
            return 11;
        }
        fn emit(ctx: ?*anyopaque, level: port.Level, message: port.Message) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (level) {
                .warn => self.warnings += 1,
                .err => self.failures += 1,
                .raw => {},
            }
            self.writer.print("{f}", .{message}) catch unreachable;
        }
        fn audit(ctx: ?*anyopaque, phase: port.SymbolAudit, path: []const u8, report: *const port.ExactReport) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (phase == .source_slots and std.mem.eql(u8, path, "example.ts") and report.generated_bindings == 17)
                self.reports += 1;
        }
    };
    var buffer: [1024]u8 = undefined;
    var probe: Probe = .{ .writer = .fixed(&buffer) };
    const a = std.testing.allocator;
    var rc = @import("../domain/dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../tests/test_helpers.zig").inputs,
    });
    defer rc.deinit();
    var graph = ModuleGraph.init(a, &rc);
    defer graph.deinit();
    var options: @import("../composition.zig").BundleOptions = .{
        .entry_points = &.{"example.ts"},
        .runtime = .{
            .flagsFn = Probe.flags,
            .traceMaskFn = Probe.traceMask,
            .cpuCountFn = Probe.cpuCount,
            .diagnostics = .{ .context = &probe, .emitFn = Probe.emit, .auditFn = Probe.audit },
        },
    };
    configureGraph(&graph, &options, .{}, options.runtime.snapshot(options.max_threads));
    try std.testing.expectEqual(@as(usize, 11), graph.runtime.parallelism(graph.max_threads));
    try std.testing.expect(graph.runtime.flags.ns_rewrite_disabled and graph.runtime.flags.debug_symbol_coverage);
    try std.testing.expect(graph.runtime.flags.decl_coalesce_disabled);
    const audit = graph.deadToplevelAudit() orelse return error.MissingAudit;
    _ = audit.count.fetchAdd(42, .monotonic);
    _ = audit.size.fetchAdd(777, .monotonic);
    const sink = graph.runtime.diagnostics;
    sink.emit(.warn, "{s} ", .{options.entry_points[0]});
    sink.emit(.err, "failed\n", .{});
    sink.audit(.source_slots, "example.ts", &.{ .generated_bindings = 17 });
    const chunks = @import("../domain/emission/chunks.zig");
    chunks.warnRscDirectiveConflict(sink, "'use server';", "ignored");
    try std.testing.expectEqualStrings("example.ts failed\n", probe.writer.buffered());
    chunks.warnRscDirectiveConflict(sink, "'use client'; \"use server\"; 'use cache';", "example.ts");
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, probe.writer.buffered(), "RSC directive conflict"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, probe.writer.buffered(), "(example.ts)"));
    graph.runtime.trace.print(.metadata_audit, "hidden", .{});
    rc.resolver.trace.print(.resolve_audit, "probe {d}\n", .{@as(usize, 9)});
    try std.testing.expect(std.mem.endsWith(u8, probe.writer.buffered(), "[resolve_audit] probe 9\n"));
    try std.testing.expect(std.mem.indexOf(u8, probe.writer.buffered(), "hidden") == null);
    audit.dump();
    try std.testing.expect(std.mem.endsWith(u8, probe.writer.buffered(), "count=42 size=777\n"));
    configureGraph(&graph, &options, .{}, options.runtime.snapshot(options.max_threads));
    graph.deadToplevelAudit().?.dump();
    try std.testing.expect(std.mem.endsWith(u8, probe.writer.buffered(), "count=0 size=0\n"));
    options.runtime = .{};
    options.max_threads = 1;
    configureGraph(&graph, &options, .{}, options.runtime.snapshot(options.max_threads));
    try std.testing.expectEqual(@as(usize, 1), graph.runtime.parallelism(graph.max_threads));
    try std.testing.expect(!graph.runtime.flags.ns_rewrite_disabled and !graph.runtime.flags.debug_symbol_coverage);
    try std.testing.expect(!rc.resolver.trace.enabled(.resolve_audit));
    try std.testing.expect(!graph.runtime.flags.decl_coalesce_disabled);
    try std.testing.expect(graph.deadToplevelAudit() == null);
    graph.runtime.diagnostics.emit(.warn, "stale", .{});
    graph.runtime.diagnostics.audit(.source_slots, "example.ts", &.{ .generated_bindings = 17 });
    try std.testing.expectEqual(@as(usize, 1), probe.warnings);
    try std.testing.expectEqual(@as(usize, 1), probe.failures);
    try std.testing.expectEqual(@as(usize, 1), probe.reports);
}
