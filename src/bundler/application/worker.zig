//! Recursive worker builds inherit the effective resolver and the parent input ports.
const std = @import("std");
const application = @import("phases.zig");
const types = @import("../domain/types.zig");
const fs = @import("../ports/filesystem.zig");
const BundlerDiagnostic = types.BundlerDiagnostic;
const ModuleGraph = @import("../domain/graph/graph.zig").ModuleGraph;
const ResolveCache = @import("../domain/dependency/resolve_cache.zig").ResolveCache;
const emitter = @import("../domain/emission/emitter.zig");
const EmitOptions = emitter.EmitOptions;
const OutputFile = emitter.OutputFile;
const runtime_polyfills = @import("../domain/graph/polyfill_plan.zig");
const diagnosticSpanBelongsToSource = @import("../ports/diagnostic.zig").diagnosticSpanBelongsToSource;

const WorkerBuildResult = struct {
    filename: []const u8,
    contents: []const u8,
    assets: ?[]OutputFile,
};

fn cloneAsset(self: anytype, path: []const u8, bytes: []const u8) !OutputFile {
    const owned_path = try self.allocator.dupe(u8, path);
    errdefer self.allocator.free(owned_path);
    return .{ .path = owned_path, .contents = try self.allocator.dupe(u8, bytes) };
}

fn addAsset(self: anytype, assets: *?[]OutputFile, path: []const u8, bytes: []const u8) !void {
    const old_count = if (assets.*) |files| files.len else 0;
    const joined = try self.allocator.alloc(OutputFile, old_count + 1);
    errdefer self.allocator.free(joined);
    if (assets.*) |files| @memcpy(joined[0..old_count], files);
    joined[old_count] = try cloneAsset(self, path, bytes);
    if (assets.*) |files| self.allocator.free(files);
    assets.* = joined;
}

pub fn collectGraphAssets(self: anytype, graph: *ModuleGraph) !?[]OutputFile {
    var files: std.ArrayList(OutputFile) = .empty;
    errdefer {
        for (files.items) |file| {
            self.allocator.free(file.path);
            self.allocator.free(file.contents);
        }
        files.deinit(self.allocator);
    }
    var it = graph.modulesIterator();
    while (it.next()) |module| {
        if (module.asset_data) |asset| {
            try files.ensureUnusedCapacity(self.allocator, 1 + asset.scale_variants.len);
            files.appendAssumeCapacity(try cloneAsset(self, asset.output_name, asset.raw_content));
            for (asset.scale_variants) |variant|
                files.appendAssumeCapacity(try cloneAsset(self, variant.output_name, variant.raw_content));
        }
    }
    if (files.items.len == 0) return null;
    return try files.toOwnedSlice(self.allocator);
}

pub fn forwardWorkerDiagnostics(parent: *ModuleGraph, child: *ModuleGraph, items: []const BundlerDiagnostic) !bool {
    var fatal = false;
    diagnostics: for (items) |diagnostic| {
        fatal = fatal or diagnostic.severity == .@"error";
        for (parent.diagnostics.items) |*existing| {
            if (existing.code == diagnostic.code and existing.severity == diagnostic.severity and
                existing.step == diagnostic.step and std.meta.eql(existing.span, diagnostic.span) and
                std.mem.eql(u8, existing.file_path, diagnostic.file_path) and
                std.mem.eql(u8, existing.message, diagnostic.message) and
                ((existing.suggestion == null and diagnostic.suggestion == null) or
                    (existing.suggestion != null and diagnostic.suggestion != null and
                        std.mem.eql(u8, existing.suggestion.?, diagnostic.suggestion.?))))
            {
                // A shared dependency can fail in both the parent and
                // the worker. Deduplication must retain the stricter policy.
                if (diagnostic.severity == .@"error") existing.blocks_output = true;
                continue :diagnostics;
            }
        }
        var owned = diagnostic;
        if (diagnostic.severity == .@"error") owned.blocks_output = true;
        if (child.path_to_module.get(diagnostic.file_path)) |index| {
            const module = child.modules.at(index.toU32());
            if (diagnosticSpanBelongsToSource(diagnostic.span, module.source.len)) {
                if (module.line_offsets.len == 0)
                    module.line_offsets = try @import("../../lexer/scanner.zig").Scanner.computeLineOffsets(child.allocator, module.source);
                const info: @import("../../rich_diagnostic.zig").SourceInfo = .{ .source = module.source, .line_offsets = module.line_offsets };
                const location = info.getLineColumn(diagnostic.span.start);
                owned.captured_location = .{ .span = diagnostic.span, .source_length = module.source.len, .line = location.line + 1, .column = location.column };
            }
        }
        try parent.addOwnedDiagnostic(owned);
    }
    return fatal;
}

/// Worker chunk 의 출력 포맷. Node CJS 빌드일 때만 CJS, 그 외엔 IIFE (브라우저 호환).
fn workerFormat(self: anytype) EmitOptions.Format {
    return if (self.options.platform == .node and self.options.format == .cjs) .cjs else .iife;
}

/// `new Worker(url, { type: 'module' })` 로만 참조되는 worker 는 ESM 으로 방출한다 (#4603).
/// classic(IIFE) 은 `import` 를 표현할 수 없어 external import 가 진단 없이 사라지고 참조만
/// 남았다. module worker 는 브라우저가 `import` 를 지원하므로 그대로 보존한다 — Vite 도 worker
/// 출력이 `es` 일 때 `type: 'module'` 과 짝을 맞춘다.
fn workerFormatFor(self: anytype, module_worker: bool) EmitOptions.Format {
    // Node selects its loader from the output file, not WorkerOptions.type.
    if (self.options.platform == .node and self.options.format == .esm) return .esm;
    const classic = workerFormat(self);
    if (classic == .cjs) return classic;
    return if (module_worker) .esm else classic;
}

fn workerExtension(self: anytype, format: EmitOptions.Format) []const u8 {
    return switch (format) {
        .cjs => ".cjs",
        .esm => if (self.options.platform == .node) ".mjs" else ".js",
        else => ".js",
    };
}

pub const WorkerMap = std.StringHashMapUnmanaged(std.StringHashMapUnmanaged([]const u8));

pub fn freeWorkerMap(allocator: std.mem.Allocator, map: *WorkerMap) void {
    var it = map.valueIterator();
    while (it.next()) |inner| inner.deinit(allocator);
    map.deinit(allocator);
}

pub const WorkerState = struct {
    inputs: *@import("inputs.zig").Inputs,
    files: *std.ArrayList(OutputFile),
    active: std.StringHashMapUnmanaged(void) = .empty,
    modules: std.StringHashMapUnmanaged([]const u8) = .empty,
    classic: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn deinit(self: *WorkerState, allocator: std.mem.Allocator) void {
        self.active.deinit(allocator);
        for ([_]*std.StringHashMapUnmanaged([]const u8){ &self.modules, &self.classic }) |map| {
            var it = map.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                allocator.free(entry.value_ptr.*);
            }
            map.deinit(allocator);
        }
    }
};

/// Where the files of `new URL(…, import.meta.url)` went. They are named like workers are, by
/// what the source says, and the paths live as long as the graph.
fn addAssetUrls(self: anytype, graph: *ModuleGraph, map: *WorkerMap) !void {
    var modules = graph.modulesIterator();
    while (modules.next()) |module| for (module.import_records) |record| {
        const target = graph.getModule(graph.path_to_module.get(record.asset_path orelse continue) orelse continue) orelse continue;
        const asset = target.asset_data orelse continue;
        const a = graph.path_arena.allocator();
        const entry = try map.getOrPut(self.allocator, module.path);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.put(
            self.allocator,
            try std.mem.concat(a, u8, &.{ record.specifier, record.css_url_suffix }),
            try std.mem.concat(a, u8, &.{ self.options.public_path, asset.output_name, record.css_url_suffix }),
        );
    };
}

pub fn buildWorkers(self: anytype, io: std.Io, graph: *ModuleGraph, shaker: ?*const @import("../domain/analysis/reachability.zig").Reachability, original_rbm: []const []const u8, inline_polyfills: []const EmitOptions.PolyfillEntry, state: *WorkerState, worker_map_per_module: *WorkerMap) anyerror!void {
    const worker_output_files = state.files;
    try addAssetUrls(self, graph, worker_map_per_module);
    // Worker subbuilds consume the parent's retained import edges. Dead
    // classic references must not change a live module worker's format.
    {
        // Resolution failures retain their exact source edge until reachability
        // is known, just like successfully resolved worker entries.
        var failed_modules = graph.modulesIterator();
        while (failed_modules.next()) |module| {
            for (module.resolved_deps.items) |dependency| {
                if (dependency.target != .worker_failure) continue;
                const record_index = dependency.record_index orelse return error.InvalidWorkerResolutionFailure;
                if (dependency.kind != .worker or record_index >= module.import_records.len)
                    return error.InvalidWorkerResolutionFailure;
                const record = module.import_records[record_index];
                if (record.kind != .worker or record.resolved != .none or record.is_external or
                    !std.mem.eql(u8, dependency.path.bytes(), record.specifier))
                    return error.InvalidWorkerResolutionFailure;
                if (shaker) |active| if (!active.isImportRecordLive(module, record_index)) continue;
                if (std.mem.startsWith(u8, record.specifier, ".") or std.fs.path.isAbsolute(record.specifier)) {
                    const missing = try std.fs.path.resolve(self.allocator, &.{ std.fs.path.dirname(module.filePath()) orelse ".", record.specifier });
                    defer self.allocator.free(missing);
                    try state.inputs.add(missing);
                }
                const message = try std.fmt.allocPrint(self.allocator, "Cannot resolve worker module \"{s}\"", .{record.specifier});
                defer self.allocator.free(message);
                const diagnostic: BundlerDiagnostic = .{
                    .code = .unresolved_import,
                    .severity = .@"error",
                    .file_path = module.path,
                    .span = record.span,
                    .step = .resolve,
                    .message = message,
                    .suggestion = null,
                };
                _ = try forwardWorkerDiagnostics(graph, graph, &.{diagnostic});
            }
        }
        var gw_scope = @import("../../profile.zig").begin(.graph_worker);
        defer gw_scope.end();
        // 같은 worker 파일을 참조하는 `new Worker` 가 **모두** `type: 'module'` 일 때만 ESM 으로
        // 빌드한다 — classic 으로 로드하는 곳이 하나라도 있으면 ESM 은 거기서 SyntaxError.
        var classic_workers: std.StringHashMapUnmanaged(void) = .empty;
        defer classic_workers.deinit(self.allocator);
        for (graph.worker_entries.items) |we| {
            const mod = graph.getModule(we.source_module) orelse continue;
            if (shaker) |active| if (!active.isImportRecordLive(mod, we.record_index)) continue;
            if (we.record_index >= mod.import_records.len or !mod.import_records[we.record_index].worker_module)
                try classic_workers.put(self.allocator, we.resolved_path, {});
        }
        var failed_worker_paths: std.StringHashMapUnmanaged(void) = .empty;
        defer failed_worker_paths.deinit(self.allocator);
        for (graph.worker_entries.items) |we| {
            if (shaker) |active| {
                const source = graph.getModule(we.source_module) orelse return error.InvalidWorkerResolutionFailure;
                if (!active.isImportRecordLive(source, we.record_index)) continue;
            }
            // Failed paths also have one diagnostic publication despite
            // discovery/prepass replaying the same worker edge.
            if (failed_worker_paths.contains(we.resolved_path)) continue;
            // 같은 worker 파일이 여러 곳에서 참조되면 한 번만 빌드
            const worker_format = workerFormatFor(self, !classic_workers.contains(we.resolved_path));
            const worker_output_map = if (worker_format == .esm) &state.modules else &state.classic;
            if (!worker_output_map.contains(we.resolved_path)) {
                if (state.active.contains(we.resolved_path)) {
                    const mod = graph.getModule(we.source_module) orelse return error.InvalidWorkerResolutionFailure;
                    if (we.record_index >= mod.import_records.len) return error.InvalidWorkerResolutionFailure;
                    const diagnostic: BundlerDiagnostic = .{
                        .code = .unresolved_import,
                        .severity = .@"error",
                        .file_path = mod.path,
                        .span = mod.import_records[we.record_index].span,
                        .step = .resolve,
                        .message = "Cyclic worker dependency cannot be assigned a content-hashed URL",
                        .suggestion = null,
                    };
                    _ = try forwardWorkerDiagnostics(graph, graph, &.{diagnostic});
                    try failed_worker_paths.put(self.allocator, we.resolved_path, {});
                    continue;
                }
                try state.active.put(self.allocator, we.resolved_path, {});
                defer _ = state.active.remove(we.resolved_path);
                const worker_result = try buildWorker(self, io, we.resolved_path, worker_format, graph, original_rbm, inline_polyfills, state) orelse {
                    try failed_worker_paths.put(self.allocator, we.resolved_path, {});
                    continue;
                };
                var result_owned = true;
                defer if (result_owned) {
                    self.allocator.free(worker_result.filename);
                    self.allocator.free(worker_result.contents);
                    if (worker_result.assets) |assets| {
                        for (assets) |file| {
                            self.allocator.free(file.path);
                            self.allocator.free(file.contents);
                        }
                        self.allocator.free(assets);
                    }
                };
                const script_path = try self.allocator.dupe(u8, worker_result.filename);
                errdefer if (result_owned) self.allocator.free(script_path);
                const asset_count = if (worker_result.assets) |assets| assets.len else 0;
                try worker_output_files.ensureUnusedCapacity(self.allocator, asset_count + 1);
                // A nested graph owns its paths only until its local arena is released.
                const path_copy = try self.allocator.dupe(u8, we.resolved_path);
                errdefer if (result_owned) self.allocator.free(path_copy);
                try worker_output_map.put(self.allocator, path_copy, worker_result.filename);
                if (worker_result.assets) |assets| {
                    worker_output_files.appendSliceAssumeCapacity(assets);
                    self.allocator.free(assets);
                }
                worker_output_files.appendAssumeCapacity(.{
                    .path = script_path,
                    .contents = worker_result.contents,
                });
                result_owned = false;
            }

            const filename = worker_output_map.get(we.resolved_path) orelse continue;
            const mod = graph.getModule(we.source_module) orelse continue;
            if (we.record_index >= mod.import_records.len) continue;
            const spec = mod.import_records[we.record_index].specifier;

            const entry = try worker_map_per_module.getOrPut(self.allocator, mod.path);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.put(self.allocator, spec, filename);
        }
    }
}

/// Worker 파일을 별도 번들로 빌드한다.
fn buildWorker(self: anytype, io: std.Io, worker_path: []const u8, format: EmitOptions.Format, parent_graph: *ModuleGraph, explicit_run_before_main: []const []const u8, inline_polyfills: []const EmitOptions.PolyfillEntry, state: *WorkerState) anyerror!?WorkerBuildResult {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    // Keep a separate worker cache. Borrow only verified policy slices
    // from the actual parent resolver, including injected caches (#4603).
    var worker_resolve_cache = ResolveCache.init(arena_alloc, .{
        .inputs = .{ .filesystem = self.options.filesystem, .builtins = self.getResolveCache().builtins },
        .platform = self.getResolveCache().platform,
        // Preserve the actual parent resolver's ordered replacement policy,
        // including caches supplied through initWithGraph (#4603).
        .resolve_extensions = self.getResolveCache().resolver.custom_extensions,
        .node_paths = self.getResolveCache().resolver.node_paths,
        .block_list = self.getResolveCache().resolver.block_list,
        .external_patterns = self.getResolveCache().external_patterns,
        .packages_external = self.getResolveCache().packages_external,
        .external_alias = self.getResolveCache().external_alias,
        .alias = self.getResolveCache().resolver.alias,
        .fallback = self.getResolveCache().resolver.fallback,
        .ts_paths = self.getResolveCache().resolver.ts_paths,
        .prepared_styles = self.getResolveCache().resolver.prepared_styles,
        .main_fields = self.getResolveCache().resolver.main_fields,
        .preserve_symlinks = self.getResolveCache().resolver.preserve_symlinks,
        .resolve_symlink_siblings = self.getResolveCache().resolver.resolve_symlink_siblings,
        .disable_hierarchical_lookup = self.getResolveCache().resolver.disable_hierarchical_lookup,
    });

    try worker_resolve_cache.cloneEffectiveConditionsFrom(self.getResolveCache());

    // A worker asset has one physical output even when its parent chunks.
    // Reuse the ordinary options/base producers for that actual layout.
    var worker_options = self.options;
    worker_options.format = format;
    worker_options.code_splitting = false;
    worker_options.emitted_chunks = false;
    worker_options.preserve_modules = false;
    worker_options.inline_dynamic_imports = true;
    var worker_context = @TypeOf(self.*).initWithResolveCache(arena_alloc, worker_options, &worker_resolve_cache);
    defer worker_context.deinit();

    var worker_graph = ModuleGraph.init(arena_alloc, &worker_resolve_cache);
    worker_graph.record_resolution_replay = false;
    // Dependency scanning evaluates require.context arguments and dead branches
    // before the transform applies defines (#4603).
    application.configureGraph(&worker_graph, &worker_context.options, worker_context.buildTransformOptionsBase(format), parent_graph.runtime);
    worker_graph.disk_cache = parent_graph.disk_cache;
    worker_graph.disk_compiler_build_id = parent_graph.disk_compiler_build_id;
    worker_graph.disk_load_enabled = parent_graph.disk_load_enabled;
    if (worker_graph.disk_cache != null) {
        const worker_emit = worker_context.makeEmitOptions(format, &worker_graph);
        worker_graph.disk_options_hash = @import("../domain/cache/compiled_cache.zig").computeDiskOptionsHash(&worker_emit);
    }
    worker_graph.inject_files = parent_graph.inject_files;
    worker_graph.run_before_main_files = explicit_run_before_main;
    worker_graph.runtime_polyfills = parent_graph.runtime_polyfills;
    defer worker_graph.deinit();
    defer if (worker_graph.deadToplevelAudit()) |audit| audit.dump();

    const entry_path = try arena_alloc.dupe(u8, worker_path);
    const entry_arr: [1][]const u8 = .{entry_path};
    worker_graph.build(io, &entry_arr) catch |err| {
        if (err == error.OutOfMemory) return err;
        _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items);
        return err;
    };
    // Keep failed worker inputs observable before releasing the child arena.
    try state.inputs.collectGraph(io, &worker_graph, .worker);
    try @import("../domain/diagnostic_policy.zig").rejectUnsupportedTransforms(worker_graph.diagnostics.items);
    if (try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items)) {
        try state.inputs.addResolver(&worker_resolve_cache);
        return null;
    }

    const worker_run_before_main = try application.startupOrder(arena_alloc, &worker_graph, explicit_run_before_main);
    worker_graph.run_before_main_files = worker_run_before_main;

    // 링킹
    var worker_linker = application.initLinker(arena_alloc, &worker_graph, &worker_context.options, .worker, null);
    defer worker_linker.deinit();
    application.linkAndLowerLegacy(&worker_linker) catch |err| {
        if (err == error.OutOfMemory) return err;
        _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items);
        _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_linker.fatal_diagnostics.items);
        return err;
    };
    worker_linker.finalize(.{
        .compute_renames = true,
        .compute_mangling = self.options.minify_identifiers,
    }) catch |err| {
        if (err == error.OutOfMemory) return err;
        _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_linker.fatal_diagnostics.items);
        return err;
    };
    try state.inputs.addResolver(&worker_resolve_cache);
    const graph_fatal = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items);
    const linker_fatal = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_linker.fatal_diagnostics.items);
    if (graph_fatal or linker_fatal) return null;

    // Resolve children while their parent graph is alive. The shared state owns
    // filenames and the full watch set beyond each sub-build's arena lifetime.
    var nested_map: WorkerMap = .empty;
    defer freeWorkerMap(self.allocator, &nested_map);
    const before_workers = worker_graph.diagnostics.items.len;
    try buildWorkers(self, io, &worker_graph, null, explicit_run_before_main, inline_polyfills, state, &nested_map);
    if (try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items[before_workers..])) return null;

    var emit_opts = worker_context.makeEmitOptions(format, &worker_graph);
    emit_opts.worker_map_per_module = &nested_map;
    emit_opts.run_before_main = worker_run_before_main;
    emit_opts.polyfills = inline_polyfills;
    // Workers use this single emitter even when the parent plans chunks.
    // Do not claim a physical native module boundary from parent options.
    var worker_layout = emit_opts;
    worker_layout.code_splitting = false;
    worker_layout.preserve_modules = false;
    if (try @import("../domain/emission/runtime/native_async_disposal_publication.zig").diagnose(&worker_graph, &worker_layout, null, null)) {
        _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items);
        return null;
    }
    // No-binding runtime imports also require a representable classic host.
    // Named imports are diagnosed by the existing metadata producer.
    if (format == .iife) {
        var modules = worker_graph.modulesIterator();
        while (modules.next()) |module| {
            for (module.import_records) |record| {
                if (record.kind != .side_effect or !record.is_external or record.ts_elided or
                    types.GlobalEntry.lookup(worker_linker.iife_globals, record.specifier) != null) continue;
                const message = try std.fmt.allocPrint(arena_alloc, "unresolved import \"{s}\" cannot be emitted in IIFE format (no require/import available in factory scope)", .{record.specifier});
                try worker_graph.addOwnedDiagnostic(.{
                    .code = .unresolved_import,
                    .severity = .@"error",
                    .file_path = module.path,
                    .span = record.span,
                    .step = .resolve,
                    .message = message,
                    .suggestion = null,
                });
            }
        }
        if (try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items)) return null;
    }
    // Final worker filenames are content-derived. Generate the full map,
    // including function maps, but attach its compiler-owned URL afterwards.
    const worker_map_options = emit_opts.sourcemap;
    if (emit_opts.sourcemap.enable) {
        emit_opts.sourcemap.mode = .external;
        emit_opts.sourcemap.lazy = false;
    }
    // The same goes for the name of the file with the licence comments.
    const legal_mode = emit_opts.legal_comments;
    if (legal_mode == .linked) emit_opts.legal_comments = .external;
    const worker_result = emitter.emitWithTreeShaking(
        io,
        arena_alloc,
        &worker_graph,
        &emit_opts,
        &worker_linker,
        null,
    ) catch |err| {
        if (err == error.OutOfMemory) return err;
        _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items);
        _ = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_linker.fatal_diagnostics.items);
        return err;
    };
    const emitted_graph_fatal = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_graph.diagnostics.items);
    const emitted_linker_fatal = try forwardWorkerDiagnostics(parent_graph, &worker_graph, worker_linker.fatal_diagnostics.items);
    if (emitted_graph_fatal or emitted_linker_fatal) return null;
    const worker_output = worker_result.output;

    // content hash로 파일명 생성
    var content_hash = std.hash.Crc32.init();
    content_hash.update(worker_output);
    if (worker_result.sourcemap) |json| content_hash.update(json);
    const hash = content_hash.final();
    const basename = std.fs.path.stem(std.fs.path.basename(worker_path));
    const filename = try std.fmt.allocPrint(self.allocator, "{s}-{x:0>8}{s}", .{ basename, hash, workerExtension(self, format) });
    errdefer self.allocator.free(filename);
    var finalized_output: std.ArrayList(u8) = .empty;
    try finalized_output.appendSlice(arena_alloc, worker_output);
    const legal_comments = @import("../domain/emission/legal_comments.zig");
    if (worker_result.legal_text != null and legal_mode == .linked) try legal_comments.appendLink(arena_alloc, &finalized_output, filename);
    var map_json: ?[]const u8 = null;
    if (worker_result.sourcemap) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, arena_alloc, json, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidWorkerSourceMap;
        try parsed.value.object.put(arena_alloc, "file", .{ .string = filename });
        map_json = try std.json.Stringify.valueAlloc(arena_alloc, parsed.value, .{});
        try @import("../../codegen/sourcemap.zig").appendSourceMappingURLComment(
            &finalized_output,
            arena_alloc,
            .{ .mode = worker_map_options.mode, .output_filename = filename, .inline_json = map_json },
            &map_json,
        );
    }
    const contents = try self.allocator.dupe(u8, finalized_output.items);
    errdefer self.allocator.free(contents);
    var assets = try collectGraphAssets(self, &worker_graph);
    errdefer if (assets) |files| {
        for (files) |file| {
            self.allocator.free(file.path);
            self.allocator.free(file.contents);
        }
        self.allocator.free(files);
    };
    if (map_json) |json| try addAsset(self, &assets, try std.fmt.allocPrint(arena_alloc, "{s}.map", .{filename}), json);
    if (worker_result.legal_text) |text| try addAsset(self, &assets, try legal_comments.separatePath(arena_alloc, filename), text);
    return .{ .filename = filename, .contents = contents, .assets = assets };
}
