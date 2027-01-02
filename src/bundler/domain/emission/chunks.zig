//! Code splitting — emitChunks + hash/naming 유틸리티

const std = @import("std");
const builtin = @import("builtin");
const css_scanner = @import("../dependency/css_scanner.zig");
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const module_workers = @import("../graph/module_workers.zig");
const ModuleType = types.ModuleType;
const WrapKind = types.WrapKind;
const rt = @import("runtime/runtime_helpers.zig");
const module_id = @import("../graph/module_id.zig");
const chunk_mod = @import("../chunk/chunk.zig");
const ChunkGraph = chunk_mod.ChunkGraph;
const Chunk = chunk_mod.Chunk;
const ChunkIndex = types.ChunkIndex;
const Module = @import("../graph/module.zig").Module;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const rt_names = @import("../../../runtime_helper_names.zig");
const ast_mod = @import("../../../parser/ast.zig");
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const Transformer = @import("../../../transformer/transformer.zig").Transformer;
const RuntimeHelpers = @import("../../../transformer/runtime_helper_bits.zig").RuntimeHelpers;
const Codegen = @import("../../../codegen/codegen.zig").Codegen;
const CodegenOptions = @import("../../../codegen/codegen.zig").CodegenOptions;
const SourceMap = @import("../../../codegen/sourcemap.zig");
const line_wrap = @import("line_wrap.zig");
const text_moves = @import("../../../codegen/text_moves.zig");
const TextPosition = text_moves.TextPosition;
const legal_comments = @import("legal_comments.zig");
const strict_output = @import("strict_output.zig");
const linker_mod = @import("../linking/linker.zig");
const Linker = @import("../linking/linker.zig").Linker;
const SymbolID = @import("../symbol/symbol.zig").SymbolID;
const cross_export = @import("../chunk/cross_chunk_export.zig");
const RenameTable = @import("../symbol/symbol.zig").RenameTable;
const LinkingMetadata = @import("../linking/linker.zig").LinkingMetadata;
const Reachability = @import("../analysis/reachability.zig").Reachability;
const ALL_EXPORTS_SENTINEL = @import("../analysis/reachability.zig").ALL_EXPORTS_SENTINEL;
const statement_shaker = @import("../tree_shaking/statement_shaker.zig");
const ExportBinding = @import("../symbol/binding_scanner.zig").ExportBinding;
const parent = @import("emitter.zig");
const url_path = @import("../../../util/url_path.zig");
const worker_base = @import("runtime/browser_worker_base.zig");
const format_wrapper = @import("format_wrapper.zig");
const plugin_mod = @import("../../ports/plugin.zig");
const external_imports = @import("external_imports.zig");
const load_order = @import("import_order.zig");
const EmitOptions = parent.EmitOptions;
const OutputFile = parent.OutputFile;
const emitChunkRuntimeHelpers = @import("runtime_helpers.zig").emitChunkRuntimeHelpersWithFacts;
const emitModule = parent.emitModule;
const appendRunBeforeMainCalls = parent.appendRunBeforeMainCalls;
const wrapper_edge = @import("../analysis/wrapper_edge.zig");
const shouldInsertRunBeforeMainBefore = parent.shouldInsertRunBeforeMainBefore;
const collectRunBeforeMainClosure = parent.collectRunBeforeMainClosure;
const util = @import("../../../util/mod.zig");

fn checkedChunkProvider(l: *const Linker, graph: *const ChunkGraph, chunk: *const Chunk, sym: chunk_mod.CrossChunkSym) !cross_export.Provider {
    if (!graph.ownsModule(chunk.index, ModuleIndex.fromUsize(sym.canonical_module))) return error.InvalidCrossChunkProviderChunk;
    return sym.checkedProvider(l);
}

fn crossChunkPublicName(l: *const Linker, sym: chunk_mod.CrossChunkSym, preserve_modules: bool) ![]const u8 {
    if (l.getCrossChunkGlobalName(sym.canonical_module, sym.name)) |name| return name;
    // PM's unchanged export key is a protocol property, not a local binding.
    if (preserve_modules) return sym.name;
    return error.MissingCrossChunkPublicName;
}

fn firstAsyncChunkModule(chunk: *const Chunk, graph: *const ModuleGraph) ?ModuleIndex {
    for (chunk.modules.items) |index| {
        const module = graph.getModule(index) orelse continue;
        if (module.in_async_cone or module.tla_iife_stmt != null or module.uses_top_level_await) return index;
    }
    return null;
}

/// A synchronous shared chunk has no native ESM binding in a require-based
/// output. Use the same checked Source declaration on both sides of the edge.
fn needsSplitLexicalGetter(provider: cross_export.Provider) !bool {
    if (provider.role != .semantic or provider.owner.wrap_kind == .cjs) return false;
    const binding = provider.role.semantic.binding;
    const plan = (try @import("../linking/lexical_initialization_plan.zig").ReadPlan.fromExport(provider.owner, binding.*)) orelse return false;
    const sid = plan.source.semanticIndex() orelse return error.InvalidLexicalInitializationOwner;
    // The lowering itself contributes an initialization write, including for
    // const. A wrapped binding is initialized only when its factory runs.
    return provider.owner.wrap_kind == .esm or provider.owner.semantic.?.symbols.items[sid].kind != .variable_const;
}

/// Whether the value of the export can change after its chunk has run. A chunk with `exports` offers a
/// getter for it then, and the other chunks read the property each time.
fn changesLater(provider: cross_export.Provider) !bool {
    if (provider.role == .semantic and provider.owner.wrap_kind == .none) {
        if (provider.owner.exportBindingSemanticIndex(provider.role.semantic.binding.*)) |sid| {
            const symbol = provider.owner.semantic.?.symbols.items[sid];
            if (symbol.write_count > 0 and !symbol.decl_flags.is_const) return true;
        }
    }
    return needsSplitLexicalGetter(provider);
}

/// Resolve the registered helper through its actual provider and output chunk.
/// A canonical local is usable only inside the provider's own chunk.
fn readinessHelperExpression(
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    chunk: *const Chunk,
    options: *const EmitOptions,
    linker: *const Linker,
    reg_ids: []const []const u8,
) ![]const u8 {
    const provider = try parent.checkedReadinessAllProvider(graph, linker);
    const helper_chunk_index = chunk_graph.getModuleChunk(provider.module.index);
    if (helper_chunk_index.isNone()) return error.InvalidTlaReadinessHelper;
    if (helper_chunk_index == chunk.index) return try allocator.dupe(u8, provider.local_name);
    const helper_chunk = chunk_graph.getChunk(helper_chunk_index);
    const ext = options.out_extension_js orelse ".js";
    var importer: std.ArrayListUnmanaged(u8) = .empty;
    defer importer.deinit(allocator);
    var helper: std.ArrayListUnmanaged(u8) = .empty;
    defer helper.deinit(allocator);
    try appendChunkOutputPath(chunk, &importer, allocator, options);
    try chunkPlaceholderStem(helper_chunk, &helper, allocator, options);
    const registry = options.format.isWrappedFormat() and !options.preserve_modules;
    const path = if (registry) blk: {
        const raw = @backingInt(helper_chunk_index);
        if (raw >= reg_ids.len) return error.InvalidTlaReadinessHelper;
        break :blk try allocator.dupe(u8, reg_ids[raw]);
    } else if (helper_chunk.explicit_file_name) |file|
        try computeRelativePath(allocator, std.fs.path.dirname(importer.items) orelse "", file, "")
    else if (options.preserve_modules and helper_chunk.rel_dir != null) blk: {
        const target = try computePreserveModulesPath(allocator, helper_chunk.rel_dir.?, ext);
        defer allocator.free(target);
        break :blk try computeRelativePath(allocator, std.fs.path.dirname(importer.items) orelse "", target, "");
    } else try computeRelativePath(allocator, std.fs.path.dirname(importer.items) orelse "", helper.items, ext);
    defer allocator.free(path);
    const quoted_path = try quoteChunkPath(allocator, path);
    defer allocator.free(quoted_path);
    const key = try @import("../symbol/public_export_key.zig").fromSyntax(allocator, provider.binding.exported_name);
    defer key.deinit(allocator);
    const quoted_key = try std.json.Stringify.valueAlloc(allocator, key.text, .{});
    defer allocator.free(quoted_key);
    return try std.fmt.allocPrint(allocator, "{s}({s})[{s}]", .{ if (registry) "__zntc_require" else "require", quoted_path, quoted_key });
}

fn pmDefaultHelperExpression(allocator: std.mem.Allocator, graph: *const ModuleGraph, chunk_graph: *const ChunkGraph, chunk: *const Chunk, options: *const EmitOptions, linker: *const Linker) ![]const u8 {
    const known = graph.pm_default_builtin orelse return error.InvalidPmDefaultBuiltin;
    const actual = try @import("runtime/pm_default_builtin.zig").exact(graph);
    const provider = graph.getModule(actual.module) orelse return error.InvalidPmDefaultBuiltin;
    if (known.export_index >= provider.export_bindings.len) return error.InvalidPmDefaultBuiltin;
    const binding = provider.export_bindings[known.export_index];
    const helper_index = chunk_graph.getModuleChunk(actual.module);
    if (helper_index.isNone()) return error.InvalidPmDefaultBuiltin;
    if (helper_index == chunk.index) return try allocator.dupe(u8, linker.getCanonicalForExport(binding, provider.index.toU32()) orelse return error.InvalidPmDefaultBuiltin);
    const helper_chunk = chunk_graph.getChunk(helper_index);
    var importer: std.ArrayListUnmanaged(u8) = .empty;
    defer importer.deinit(allocator);
    var helper: std.ArrayListUnmanaged(u8) = .empty;
    defer helper.deinit(allocator);
    try appendChunkOutputPath(chunk, &importer, allocator, options);
    try chunkPlaceholderStem(helper_chunk, &helper, allocator, options);
    const ext = options.out_extension_js orelse ".js";
    const path = if (helper_chunk.explicit_file_name) |file|
        try computeRelativePath(allocator, std.fs.path.dirname(importer.items) orelse "", file, "")
    else if (options.preserve_modules and helper_chunk.rel_dir != null) path: {
        const target = try computePreserveModulesPath(allocator, helper_chunk.rel_dir.?, ext);
        defer allocator.free(target);
        break :path try computeRelativePath(allocator, std.fs.path.dirname(importer.items) orelse "", target, "");
    } else try computeRelativePath(allocator, std.fs.path.dirname(importer.items) orelse "", helper.items, ext);
    defer allocator.free(path);
    const quoted_path = try quoteChunkPath(allocator, path);
    defer allocator.free(quoted_path);
    const key = try @import("../symbol/public_export_key.zig").fromSyntax(allocator, binding.exported_name);
    defer key.deinit(allocator);
    const quoted_key = try std.json.Stringify.valueAlloc(allocator, key.text, .{});
    defer allocator.free(quoted_key);
    return try std.fmt.allocPrint(allocator, "(0,require({s})[{s}])", .{ quoted_path, quoted_key });
}

/// Both registration and lookup use the same physical output-path producer.
/// The helper artifact instance supplies the domain; graph-local IDs never do.
fn pmDefaultArtifactKey(allocator: std.mem.Allocator, graph: *const ModuleGraph, chunk_graph: *const ChunkGraph, target: *const Chunk, options: *const EmitOptions) ![]const u8 {
    const actual = try @import("runtime/pm_default_builtin.zig").exact(graph);
    return helperRelativeArtifactKey(allocator, chunk_graph, actual.module, target, options);
}

fn helperRelativeArtifactKey(allocator: std.mem.Allocator, chunk_graph: *const ChunkGraph, helper_module: ModuleIndex, target: *const Chunk, options: *const EmitOptions) ![]const u8 {
    const helper_index = chunk_graph.getModuleChunk(helper_module);
    if (helper_index.isNone()) return error.InvalidPmDefaultBuiltin;
    const helper = chunk_graph.getChunk(helper_index);
    var helper_path: std.ArrayListUnmanaged(u8) = .empty;
    defer helper_path.deinit(allocator);
    var target_path: std.ArrayListUnmanaged(u8) = .empty;
    defer target_path.deinit(allocator);
    try appendChunkOutputPath(helper, &helper_path, allocator, options);
    try appendChunkOutputPath(target, &target_path, allocator, options);
    return computeRelativePath(allocator, std.fs.path.dirname(helper_path.items) orelse "", target_path.items, "");
}

fn synchronousChunkEmitEligible(options: *const EmitOptions) bool {
    for (options.plugins) |plugin| if (plugin.renderChunk != null) return false;
    return options.preserve_modules and options.format == .cjs and
        options.banner_js == null and options.intro_js == null and options.outro_js == null and options.footer_js == null and
        !options.dev_mode and options.run_before_main.len == 0;
}

fn relativeChunkImportPath(allocator: std.mem.Allocator, importer: *const Chunk, provider: *const Chunk, options: *const EmitOptions) ![]const u8 {
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(allocator);
    var target: std.ArrayListUnmanaged(u8) = .empty;
    defer target.deinit(allocator);
    try appendChunkOutputPath(importer, &source, allocator, options);
    try appendChunkOutputPath(provider, &target, allocator, options);
    return computeRelativePath(allocator, std.fs.path.dirname(source.items) orelse "", target.items, "");
}

fn synchronousSlot(dependencies: []const ModuleIndex, target: ModuleIndex) !usize {
    for (dependencies, 0..) |dependency, slot| if (dependency == target) return slot;
    return error.InvalidSynchronousModuleDependency;
}

fn synchronousMember(a: std.mem.Allocator, environment: []const u8, dependencies: []const ModuleIndex, target: ModuleIndex, key: ?[]const u8) ![]const u8 {
    const slot = try synchronousSlot(dependencies, target);
    if (key) |syntax| {
        const decoded = try @import("../symbol/public_export_key.zig").fromSyntax(a, syntax);
        defer decoded.deinit(a);
        const quoted = try std.json.Stringify.valueAlloc(a, decoded.text, .{});
        defer a.free(quoted);
        return std.fmt.allocPrint(a, "{s}[{d}][{s}]", .{ environment, slot, quoted });
    }
    return std.fmt.allocPrint(a, "{s}[{d}]", .{ environment, slot });
}

fn synchronousExportRead(a: std.mem.Allocator, l: *const Linker, module: *const Module, exported: []const u8, environment: []const u8, dependencies: []const ModuleIndex) ![]const u8 {
    if (module.findExportBinding(exported)) |binding| {
        if (binding.kind == .local) {
            const sid = module.exportBindingSemanticIndex(binding.*) orelse return error.InvalidSynchronousModuleExport;
            for (module.import_bindings) |imported| {
                const identity = try module.checkedImportBindingIdentity(imported);
                if (identity.symbol.semanticIndex() != sid or identity.symbol.moduleIndex() != module.index) continue;
                if (imported.import_record_index >= module.import_records.len) return error.InvalidSynchronousModuleExport;
                const record = module.import_records[imported.import_record_index];
                return synchronousMember(a, environment, dependencies, record.resolved, if (imported.kind == .namespace) null else imported.imported_name);
            }
            const local = l.getCanonicalForExport(binding.*, module.index.toU32()) orelse return error.InvalidSynchronousModuleExport;
            return @import("pm_cjs_exports.zig").localReadExpression(l, module, binding.*, local, a);
        }
        if (binding.kind == .re_export or binding.kind == .re_export_namespace) {
            const record_index = binding.import_record_index orelse return error.InvalidSynchronousModuleExport;
            if (record_index >= module.import_records.len) return error.InvalidSynchronousModuleExport;
            const target = module.import_records[record_index].resolved;
            // Nothing in the output reads this name when its file is not there.
            if (l.reachability) |view| if (!target.isNone() and !view.isIncluded(target.toU32())) return a.dupe(u8, "void 0");
            return synchronousMember(a, environment, dependencies, target, if (binding.kind == .re_export_namespace) null else binding.local_name);
        }
    }
    // FinalExports resolves ambiguity. Match the exact resolved binding through
    // a real direct star edge; do not fabricate an edge to a transitive owner.
    const wanted = l.resolveExportChain(module.index, exported, 0) orelse return error.InvalidSynchronousModuleExport;
    const target = try nearestStarSource(a, l.graph, module, exported, wanted) orelse return error.InvalidSynchronousModuleExport;
    return synchronousMember(a, environment, dependencies, target, exported);
}

/// The `export *` of `module` with the shortest way to the module that owns `exported`.
/// Every file on the way picks its own source like this. In a cycle any other choice can lead
/// back to a file that is already being read.
fn nearestStarSource(a: std.mem.Allocator, graph: *const ModuleGraph, module: *const Module, exported: []const u8, wanted: @import("../analysis/analysis_links.zig").SymbolRef) !?ModuleIndex {
    const Step = struct { source: ModuleIndex, module: ModuleIndex, name: []const u8 };
    var steps: std.ArrayList(Step) = .empty;
    defer steps.deinit(a);
    var seen: std.HashMapUnmanaged(@import("../symbol/symbol.zig").ExportKey, void, @import("../symbol/symbol.zig").ExportKeyContext, 80) = .empty;
    defer seen.deinit(a);
    var next: usize = 0;
    var current = module;
    var name = exported;
    var source: ?ModuleIndex = null;
    while (true) {
        const explicit = current.findExportBinding(name);
        for (current.export_bindings) |*binding| {
            if (explicit) |known| if (known != binding) continue;
            if (explicit == null and binding.kind != .re_export_star) continue;
            var record = binding.import_record_index;
            var wanted_name = if (binding.kind == .re_export) binding.local_name else name;
            // `import { x } from ...; export { x };`
            if (binding.kind == .local) for (current.import_bindings) |imported| {
                if (imported.kind == .namespace or !@import("../symbol/canonical_export.zig").sameImportedSourceLocal(current, binding.*, imported)) continue;
                record = imported.import_record_index;
                wanted_name = imported.imported_name;
                break;
            };
            const record_index = record orelse continue;
            if (record_index >= current.import_records.len) return error.InvalidSynchronousModuleExport;
            const target = current.import_records[record_index].resolved;
            if (target.isNone()) continue;
            if ((try seen.getOrPut(a, .{ .module_index = target.toU32(), .name = wanted_name })).found_existing) continue;
            const first = source orelse target;
            if (target == wanted.module_index and std.mem.eql(u8, wanted_name, wanted.export_name)) return first;
            try steps.append(a, .{ .source = first, .module = target, .name = wanted_name });
        }
        if (next == steps.items.len) return null;
        const step = steps.items[next];
        next += 1;
        current = graph.getModule(step.module) orelse return error.InvalidSynchronousModuleExport;
        name = step.name;
        source = step.source;
    }
}

const PhysicalChunkImports = struct {
    order: std.ArrayList(ChunkIndex) = .empty,
    seen: std.AutoHashMapUnmanaged(ChunkIndex, void) = .empty,

    fn record(self: *PhysicalChunkImports, allocator: std.mem.Allocator, target: ChunkIndex) !void {
        if (self.seen.contains(target)) return;
        try self.order.ensureUnusedCapacity(allocator, 1);
        try self.seen.put(allocator, target, {});
        self.order.appendAssumeCapacity(target);
    }

    fn deinit(self: *PhysicalChunkImports, allocator: std.mem.Allocator) void {
        self.order.deinit(allocator);
        self.seen.deinit(allocator);
    }
};

const PhysicalImportsByChunk = std.AutoHashMapUnmanaged(usize, []const ChunkIndex);

fn emitSynchronousPmChunk(allocator: std.mem.Allocator, graph: *const ModuleGraph, chunk_graph: *const ChunkGraph, chunk: *const Chunk, options: *const EmitOptions, l: *Linker, rename_facts: *Linker.ChunkRenameFacts, physical_imports: *PhysicalChunkImports, hashbang_owner: ?*const Module) !OutputFile {
    if (chunk.modules.items.len != 1) return error.InvalidSynchronousModuleChunk;
    const module = graph.getModule(chunk.modules.items[0]) orelse return error.InvalidSynchronousModuleChunk;
    const plan = @import("runtime/pm_cjs_module_plan.zig");
    if (!try plan.contains(graph, module)) return error.InvalidSynchronousModuleChunk;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dependencies = try plan.dependencies(a, graph, module, l.tree_shaker_active);
    const helper = try @import("runtime/pm_module_builtin.zig").exact(graph);
    const helper_chunk_index = chunk_graph.getModuleChunk(helper.module);
    if (helper_chunk_index.isNone()) return error.InvalidSynchronousModuleChunk;
    const helper_chunk = chunk_graph.getChunk(helper_chunk_index);
    var holders = @import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations.init(allocator);
    defer holders.deinit();
    try holders.seed(l);
    var foreign: std.ArrayList([]const u8) = .empty;
    var foreign_keys = holders.names.keyIterator();
    while (foreign_keys.next()) |name| try foreign.append(a, name.*);
    const wrapper = try @import("runtime/synchronous_module_wrapper_program.zig").Program.create(allocator, foreign.items);
    defer wrapper.destroy();
    const environment = try wrapper.environmentLocal();
    // These are local compiler spellings, not namespace or runtime identities.
    // Keep the ordinary path-derived holder API unchanged for other outputs.
    var short_names: @import("../../../transformer/es_helpers.zig").PrivateNameAllocator = .{ .allocator = a };
    var reserved_names = holders.names.keyIterator();
    while (reserved_names.next()) |name| try short_names.reserved.put(a, name.*, {});
    try short_names.reserved.put(a, environment.final_name, {});
    const runtime_name = try short_names.makeUniqueName("__pm");
    const namespace_name = try short_names.makeUniqueName("__ns");
    const done_name = try short_names.makeUniqueName("__done");
    for ([_][]const u8{ runtime_name, namespace_name, done_name }) |name| try holders.reserveDerived(name);
    var occupied: std.ArrayList([]const u8) = .empty;
    try occupied.appendSlice(a, &.{ environment.final_name, runtime_name, namespace_name, done_name });
    var helper_imports: std.ArrayList(u8) = .empty;
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var natural: std.StringHashMapUnmanaged(void) = .empty;
    for (occupied.items) |name| try used.put(a, name, {});
    var aliases: std.ArrayList([]const u8) = .empty;
    for (chunk.cross_chunk_imports.items) |dependency| {
        const provider_chunk = chunk_graph.getChunk(dependency);
        const provider_module = graph.getModule(depChunkModuleIndex(provider_chunk) orelse return error.InvalidSynchronousModuleChunk) orelse return error.InvalidSynchronousModuleChunk;
        if (!try plan.helper(graph, provider_module)) continue;
        const path = try relativeChunkImportPath(a, chunk, provider_chunk, options);
        const quoted_path = try quoteChunkPath(a, path);
        const symbols = chunk.imports_from.get(@backingInt(dependency)) orelse continue;
        for (symbols.items) |symbol| {
            const binding = try crossChunkBindingName(l, symbol);
            const has_global = l.getCrossChunkGlobalName(symbol.canonical_module, symbol.name) != null;
            const local = try deconflictedConsumerLocal(l, symbol, binding, has_global, module.index.toU32(), a, &used, &natural, &aliases);
            const property = try ordinaryConsumerPropertyKey(a, l, symbol, if (has_global) binding else symbol.name, if (has_global) .binding_spelling else .module_export_name);
            const quoted_key = try std.json.Stringify.valueAlloc(a, property.text, .{});
            try helper_imports.print(a, "var {s}=require({s})[{s}];\n", .{ local, quoted_path, quoted_key });
            try physical_imports.record(allocator, dependency);
            try occupied.append(a, local);
        }
    }
    try l.computeChunkRenames(chunk.modules.items, occupied.items, rename_facts);
    const helper_module = graph.getModule(helper.module) orelse return error.InvalidSynchronousModuleChunk;
    var helper_key: ?[]const u8 = null;
    for (helper_module.export_bindings) |binding| if (helper_module.exportBindingSemanticIndex(binding) == @as(?u32, @backingInt(helper.inner))) {
        if (helper_key != null) return error.InvalidSynchronousModuleChunk;
        helper_key = binding.exported_name;
    };
    const decoded_helper_key = try @import("../symbol/public_export_key.zig").fromSyntax(a, helper_key orelse return error.InvalidSynchronousModuleChunk);
    const quoted_helper_key = try std.json.Stringify.valueAlloc(a, decoded_helper_key.text, .{});
    const helper_path = try relativeChunkImportPath(a, chunk, helper_chunk, options);
    const quoted_helper_path = try quoteChunkPath(a, helper_path);
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(a, "\"use strict\";\n");
    if (module.is_entry_point) try parent.appendPolyfills(&output, a, options, null);
    var module_options = options.*;
    module_options.browser_worker_base = null;
    if (worker_base.needed(options, &.{module})) {
        try holders.seed(l);
        for (occupied.items) |name| try holders.reserve(name);
        module_options.browser_worker_base = try worker_base.emit(a, &output, &holders, options);
    }
    var interop_emitted = false;
    try emitChunkRuntimeHelpers(&output, a, chunk, graph, l, options, rename_facts, &interop_emitted);
    try output.appendSlice(a, helper_imports.items);
    try output.print(a, "var {s}=require({s})[{s}];\n", .{ runtime_name, quoted_helper_path, quoted_helper_key });
    try physical_imports.record(allocator, helper_chunk_index);
    var owned: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (owned.items) |value| l.allocator.free(value);
        owned.deinit(l.allocator);
    }
    const final_entries = try l.buildFinalExports(true, module.index.toU32(), module.export_bindings, &owned);
    defer if (final_entries) |values| l.allocator.free(values);
    const entries = final_entries orelse &.{};
    var prefix: std.ArrayList(u8) = .empty;
    try @import("pm_cjs_exports.zig").appendEarlyNames(l, module, &prefix, a, options);
    try prefix.print(a, "yield {s}.namespace([", .{runtime_name});
    var public_keys: std.ArrayList([]const u8) = .empty;
    for (entries, 0..) |entry, i| {
        if (entry.materialize != null) return error.InvalidSynchronousModuleExport;
        const decoded = if (entry.public_key_literal) |literal| try @import("../symbol/public_export_key.zig").fromLiteralSyntax(a, literal) else try @import("../symbol/public_export_key.zig").fromSyntax(a, entry.exported);
        try public_keys.append(a, decoded.text);
        const quoted = try std.json.Stringify.valueAlloc(a, decoded.text, .{});
        const read = try synchronousExportRead(a, l, module, entry.exported, environment.final_name, dependencies);
        if (i != 0) try prefix.append(a, ',');
        try prefix.print(a, "[{s},function(){{return {s};}}]", .{ quoted, read });
    }
    try prefix.appendSlice(a, "]);\n");
    // Registry key nodes are typed producer slots in the Source AST. Mirror
    // ordinary PM emission's exact physical-path projection without AST edits.
    var compiler_literals: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    if (module.legacy_lexical_writes.len != 0) {
        try @import("../graph/legacy_initialization_registry.zig").validate(graph, module);
        for (module.legacy_lexical_writes) |receipt|
            try appendLexicalRegistryModulePath(a, graph, chunk_graph, chunk, options, &.{}, module, module, receipt.key, &compiler_literals);
    }
    if (module.legacy_lexical_reads.len != 0) {
        try @import("../graph/legacy_lexical_reads.zig").validate(graph, module);
        for (module.legacy_lexical_reads) |receipt| if (receipt.registry_key) |key| {
            try appendLexicalRegistryModulePath(a, graph, chunk_graph, chunk, options, &.{}, module, receipt.plan.module, key, &compiler_literals);
        };
    }
    if (compiler_literals.count() != 0) module_options.compiler_literal_overrides = &compiler_literals;
    module_options.synchronous_module_environment = .{ .environment_name = environment.final_name, .dependencies = dependencies, .prefix = prefix.items };
    var body_mappings: ?[]const SourceMap.Mapping = null;
    var body_names: []const []const u8 = &.{};
    var scratch = parent.ModuleScratch.init(a);
    defer scratch.deinit();
    const body = try parent.emitModuleWithHolderReservations(a, &scratch, module, &module_options, l, true, null, chunk_graph.reachability, null, if (options.sourcemap.enable) &body_mappings else null, if (options.sourcemap.enable) .{ .items = &body_names } else null, null, null, null, null, &holders) orelse return error.InvalidSynchronousModuleChunk;
    var emission: ?@import("../../../codegen/compiler_statement_insertions.zig").Emission = null;
    const frame = try wrapper.emitValueTracked(a, body, options.minify_whitespace, &emission);
    const own_key = try helperRelativeArtifactKey(a, chunk_graph, helper.module, chunk, options);
    const quoted_own_key = try std.json.Stringify.valueAlloc(a, own_key, .{});
    try output.print(a, "{s}({s},", .{ runtime_name, quoted_own_key });
    const frame_start = (TextPosition{}).after(output.items);
    const frame_offset = output.items.len;
    try output.appendSlice(a, frame);
    try output.appendSlice(a, ",[");
    const hole = emission orelse return error.InvalidSynchronousModuleChunk;
    var artifact_mappings: std.ArrayList(SourceMap.Mapping) = .empty;
    if (body_mappings) |mappings| {
        const translated = try a.dupe(SourceMap.Mapping, mappings);
        text_moves.placeMappings(translated, .{ .line = hole.line, .column = hole.column }, false);
        text_moves.placeMappings(translated, frame_start, false);
        try artifact_mappings.appendSlice(a, translated);
    }
    for (dependencies, 0..) |dependency, i| {
        const target_index = chunk_graph.getModuleChunk(dependency);
        if (target_index.isNone()) return error.InvalidSynchronousModuleChunk;
        const target = chunk_graph.getChunk(target_index);
        const key = try helperRelativeArtifactKey(a, chunk_graph, helper.module, target, options);
        const quoted_key = try std.json.Stringify.valueAlloc(a, key, .{});
        const path = try relativeChunkImportPath(a, chunk, target, options);
        const quoted_path = try quoteChunkPath(a, path);
        if (i != 0) try output.append(a, ',');
        try output.print(a, "{{key:{s},load:function(){{return require({s});}}}}", .{ quoted_key, quoted_path });
        try physical_imports.record(allocator, target_index);
    }
    try output.print(a, "],function({s},{s}){{", .{ namespace_name, done_name });
    const scalar = public_keys.items.len == 1 and std.mem.eql(u8, public_keys.items[0], "default") and (options.output_exports == .auto or options.output_exports == .default_);
    if (options.output_exports == .default_ and !scalar) return error.OutputExportsDefaultRequiresSingleDefault;
    if (options.output_exports != .none) {
        if (scalar) {
            try output.print(a, "if({s})module.exports={s}.default;", .{ done_name, namespace_name });
        } else if (public_keys.items.len != 0) {
            const define = try l.esmInteropRuntimeHelperName(.def_prop);
            try output.print(a, "if(!{s}){{", .{done_name});
            if (!containsName(public_keys.items, "__esModule")) try output.print(a, "{s}(exports,\"__esModule\",{{value:true}});", .{define});
            for (public_keys.items) |key| {
                const quoted = try std.json.Stringify.valueAlloc(a, key, .{});
                try output.print(a, "{s}(exports,{s},{{enumerable:true{s},get:function(){{return {s}[{s}];}}}});", .{ define, quoted, if (options.configurable_exports) ",configurable:true" else "", namespace_name, quoted });
            }
            try output.append(a, '}');
        }
    }
    try output.appendSlice(a, "});\n");
    var path: std.ArrayListUnmanaged(u8) = .empty;
    try appendChunkOutputPath(chunk, &path, a, options);
    var final_mappings: []const SourceMap.Mapping = artifact_mappings.items;
    const contents = if (options.transform_options_base.unsupported.generator or options.transform_options_base.unsupported.block_scoping) lowered: {
        // The Source-owned provider is planned before artifact lowering. Pass
        // only its physical specifier/public key, never its semantic identity.
        const generator = try @import("runtime/pm_generator_builtin.zig").exact(graph);
        const generator_module = graph.getModule(generator.module) orelse return error.InvalidPmGeneratorBuiltin;
        const generator_index = chunk_graph.getModuleChunk(generator.module);
        if (generator_index.isNone() or generator_index == chunk.index) return error.InvalidPmGeneratorBuiltin;
        const generator_chunk = chunk_graph.getChunk(generator_index);
        var generator_key: ?[]const u8 = null;
        for (generator_module.export_bindings) |binding| if (generator_module.exportBindingLocalNodeSemanticIndex(binding) == @as(?u32, @backingInt(generator.inner))) {
            if (generator_key != null) return error.InvalidPmGeneratorBuiltin;
            generator_key = binding.exported_name;
        };
        const decoded_generator_key = try @import("../symbol/public_export_key.zig").fromSyntax(a, generator_key orelse return error.InvalidPmGeneratorBuiltin);
        const generator_path = try relativeChunkImportPath(a, chunk, generator_chunk, options);
        try physical_imports.record(allocator, generator_index);
        const lowered = try @import("synchronous_module_lowering.zig").lower(a, output.items, path.items, .{
            .runtime = graph.runtime,
            .source_maps = options.sourcemap.enable,
            .minify_whitespace = options.minify_whitespace,
            .input_mappings = artifact_mappings.items,
            .platform = options.platform,
            .generator_runtime = .{ .module_specifier = generator_path, .public_key = decoded_generator_key.text },
        });
        final_mappings = lowered.mappings;
        break :lowered lowered.code;
    } else output.items;
    var final_contents: std.ArrayList(u8) = .empty;
    var banner: ?[]const u8 = null;
    try parent.appendHashbang(&final_contents, a, hashbang_owner, &banner);
    const contents_start = (TextPosition{}).after(final_contents.items);
    const hashbang_len = final_contents.items.len;
    try final_contents.appendSlice(a, contents);
    const meta = if (options.metafile) |report| try report.add(module.index.toU32()) else null;
    if (meta) |file| {
        if (contents.ptr == output.items.ptr) {
            const from = hashbang_len + frame_offset + hole.byte_offset;
            try file.record(module.index, final_contents.items[0 .. from + body.len], from);
        } else try file.record(module.index, final_contents.items, hashbang_len);
    }
    // Node's CJS lexer cannot infer named exports through the descriptor
    // callback. Emit hints after final lowering so its DCE cannot erase them.
    if (options.output_exports != .none and !scalar) for (public_keys.items) |key| {
        const quoted = try std.json.Stringify.valueAlloc(a, key, .{});
        try final_contents.print(a, "0&&(exports[{s}]=0);\n", .{quoted});
    };
    const rewritten = try parent.applyTextOptions(a, a, graph, options, &final_contents, hashbang_len);
    if (meta) |file| if (rewritten) |result| file.rewrite(result.edits);
    const legal_mode = options.legal_comments.resolveDefault(options.dev_mode);
    var legal = legal_comments.List.init(a);
    try legal.addModule(module);
    const legal_text = try legal.finish(a, &final_contents, legal_mode);
    if (legal_text != null and legal_mode == .linked) try legal_comments.appendLink(a, &final_contents, path.items);
    var source_map: ?SourceMap.SourceMapBuilder = if (options.sourcemap.enable) SourceMap.SourceMapBuilder.init(allocator) else null;
    var source_map_moved = false;
    defer if (!source_map_moved) if (source_map) |*builder| builder.deinit();
    if (source_map) |*builder| {
        builder.source_root = options.sourcemap.source_root orelse "";
        builder.sources_content = options.sourcemap.sources_content;
        try @import("dev.zig").addModuleMappingPoints(.{
            .sm = builder,
            .module_id = parent.sourcemapSourcePath(module.path, options),
            .source = module.ownSource(),
            .maps = final_mappings,
            .module_names = body_names,
            .start = contents_start,
            .sources_content = options.sourcemap.sources_content,
            .pre_lines = 0,
            .total_code_lines = 0,
            .post_lines = 0,
            .plugin_source_maps = module.plugin_source_maps,
        });
        if (rewritten) |result| result.edits.moveAll(&builder.mappings);
        if (options.sourcemap.mode == .linked) try SourceMap.appendSourceMappingURLComment(&final_contents, a, .{
            .mode = .linked,
            .output_filename = std.fs.path.basename(path.items),
        }, null);
    }
    const final_path = try allocator.dupe(u8, path.items);
    errdefer allocator.free(final_path);
    const final_code = try allocator.dupe(u8, final_contents.items);
    errdefer allocator.free(final_code);
    const module_ids = try allocator.alloc([]const u8, 1);
    errdefer allocator.free(module_ids);
    module_ids[0] = try allocator.dupe(u8, module.path);
    errdefer allocator.free(module_ids[0]);
    const export_names = try allocator.alloc([]const u8, if (options.output_exports == .none) 0 else public_keys.items.len);
    var exports_filled: usize = 0;
    errdefer {
        for (export_names[0..exports_filled]) |name| allocator.free(name);
        allocator.free(export_names);
    }
    for (export_names, 0..) |*name, i| {
        name.* = try allocator.dupe(u8, public_keys.items[i]);
        exports_filled += 1;
    }
    std.mem.sort([]const u8, export_names, {}, types.stringLessThan);
    const builder = if (source_map) |*value| try value.moveToHeap(allocator) else null;
    source_map_moved = builder != null;
    errdefer if (builder) |value| value.destroy(allocator);
    return .{ .metafile_index = if (meta) |file| file.index else null, .path = final_path, .contents = final_code, .module_ids = module_ids, .exports = export_names, .sourcemap_builder = builder, .legal_text = if (legal_text) |text| try allocator.dupe(u8, text) else null };
}

fn initializationHelperChunk(graph: *const ModuleGraph, chunk_graph: *const ChunkGraph, dependency: ChunkIndex) !bool {
    const candidates = [_]@TypeOf(graph.lexical_tdz_builtin){ graph.lexical_tdz_builtin, graph.legacy_name_builtin };
    for (candidates, 0..) |candidate, index| {
        const known = candidate orelse continue;
        if (chunk_graph.getModuleChunk(known.module_index) != dependency) continue;
        const actual = if (index == 0) try @import("../linking/lexical_initialization_builtin.zig").exact(graph) else try @import("../linking/lexical_initialization_builtin.zig").exactNames(graph);
        const provider = graph.getModule(actual.module) orelse return error.InvalidCallsiteTarget;
        if (provider.dependencies.items.len != 0 or provider.uses_top_level_await) return error.InvalidCallsiteTarget;
        return true;
    }
    if (graph.pm_default_builtin) |known| {
        if (chunk_graph.getModuleChunk(known.module_index) == dependency) {
            _ = try @import("runtime/pm_default_builtin.zig").exact(graph);
            return true;
        }
    }
    return false;
}

/// The key's path slot is compiler-owned AST. Resolve it from the same
/// physical chunk paths used by native import emission, after chunk naming.
/// Source identifiers, export keys, and graph-local indexes are never URLs.
fn appendLexicalRegistryModulePath(
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    chunk: *const Chunk,
    options: *const EmitOptions,
    reg_ids: []const []const u8,
    consumer: *const Module,
    provider: *const Module,
    key: @import("../graph/legacy_initialization_registry.zig").Key,
    literals: *std.AutoHashMapUnmanaged(u32, []const u8),
) !void {
    const target_index = chunk_graph.getModuleChunk(provider.index);
    if (graph.getModule(consumer.index) != consumer or graph.getModule(provider.index) != provider or
        !chunk_graph.ownsModule(chunk.index, consumer.index) or !chunk_graph.ownsModule(target_index, provider.index) or
        options.preserve_modules != graph.preserve_modules)
        return error.InvalidLexicalInitializationRegistry;
    if (key.factory != null) {
        if (options.preserve_modules or !graph.code_splitting or provider.wrap_kind != .esm) return error.InvalidLexicalInitializationRegistry;
        return;
    }
    const target = chunk_graph.getChunk(target_index);
    if (consumer.codegen_output_owner == .unassigned or provider.codegen_output_owner == .unassigned)
        return error.InvalidLexicalInitializationRegistry;
    if (options.preserve_modules) {
        if (chunk.modules.items.len != 1 or target.modules.items.len != 1) return error.InvalidLexicalInitializationRegistry;
    } else if (!graph.code_splitting or provider.wrap_kind != .none) return error.InvalidLexicalInitializationRegistry;
    const quoted = if (target_index == chunk.index)
        try allocator.dupe(u8, "\"\"")
    else relative_path: {
        const relative = if (reg_ids.len != 0)
            try computeRelativePath(allocator, std.fs.path.dirname(reg_ids[@backingInt(chunk.index)]) orelse "", reg_ids[@backingInt(target_index)], "")
        else
            try relativeChunkImportPath(allocator, chunk, target, options);
        defer allocator.free(relative);
        break :relative_path try quoteChunkPath(allocator, relative);
    };
    try putCompilerLiteral(literals, allocator, @backingInt(key.path), quoted);
    const mode = try std.json.Stringify.valueAlloc(allocator, if (options.format == .cjs or reg_ids.len != 0) "cjs" else "esm", .{});
    try putCompilerLiteral(literals, allocator, @backingInt(key.mode), mode);
}

fn quoteChunkPath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '"');
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, path, cursor, HASH_PLACEHOLDER_PREFIX)) |start| {
        const end = start + HASH_PLACEHOLDER_PREFIX.len + PLACEHOLDER_HASH_LEN;
        if (end > path.len) return error.InvalidChunkHashPlaceholder;
        for (path[start + HASH_PLACEHOLDER_PREFIX.len .. end]) |digit| {
            if (!((digit >= '0' and digit <= '9') or (digit >= 'a' and digit <= 'f') or (digit >= 'A' and digit <= 'F')))
                return error.InvalidChunkHashPlaceholder;
        }
        const segment = try std.json.Stringify.valueAlloc(allocator, path[cursor..start], .{});
        defer allocator.free(segment);
        try out.appendSlice(allocator, segment[1 .. segment.len - 1]);
        // Keep only the compiler's physical sentinel until resolveContentHashes.
        // Encoding it as a JS escape would make the final hash pass miss it.
        try out.appendSlice(allocator, path[start..end]);
        cursor = end;
    }
    const tail = try std.json.Stringify.valueAlloc(allocator, path[cursor..], .{});
    defer allocator.free(tail);
    try out.appendSlice(allocator, tail[1 .. tail.len - 1]);
    try out.append(allocator, '"');
    return try out.toOwnedSlice(allocator);
}

test "readiness helper paths retain real late hash slots without changing literal escapes" {
    const a = std.testing.allocator;
    const slot = HASH_PLACEHOLDER_PREFIX ++ "0123456789abcdef";
    const path = "./quoted\"-\\u0000ZHliteral-한글-" ++ slot ++ ".js";
    var final: []const u8 = try quoteChunkPath(a, path);
    defer a.free(final);
    const at = std.mem.indexOf(u8, final, slot) orelse return error.MissingHashSlot;
    try writeHashes(a, &final, &.{.{ .at = at, .target = 0 }}, &.{.{ .placeholder = slot.*, .real_hash = "89abcdef".* }}, null);
    const parsed = try std.json.parseFromSlice([]const u8, a, final, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("./quoted\"-\\u0000ZHliteral-한글-89abcdef.js", parsed.value);
    try std.testing.expect(std.mem.indexOf(u8, final, HASH_PLACEHOLDER_PREFIX) == null);
}

// A node index belongs to one AST. Several modules in the same chunk may
// have the same raw index for entirely different path or identity literals.
const CompilerLiterals = std.AutoHashMapUnmanaged(u32, []const u8);
const ModuleLiterals = std.AutoHashMapUnmanaged(ModuleIndex, CompilerLiterals);

const ChunkModuleEmitResult = struct {
    body: parent.ChunkBody = .{},
    code: ?[]const u8 = null,
    mappings: ?[]const SourceMap.Mapping = null,
    extent: TextPosition = .{},
    names: []const []const u8 = &.{},
    // Wrapped ESM already returns individually owned names. Only a copy
    // from worker scratch supplies the contiguous character storage.
    name_storage: ?[]const u8 = null,
    native_self_import: bool = false,
    weight: u16 = 0,
    err: ?anyerror = null,

    fn deinit(self: *ChunkModuleEmitResult, allocator: std.mem.Allocator) void {
        switch (self.body.storage) {
            .individual => {},
            .borrowed => return,
            .owned => |bytes| return allocator.free(bytes),
        }
        if (self.code) |code| allocator.free(code);
        if (self.mappings) |mappings| allocator.free(mappings);
        if (self.name_storage) |bytes| {
            allocator.free(bytes);
        } else {
            for (self.names) |name| allocator.free(name);
        }
        if (self.names.len > 0) allocator.free(self.names);
    }
};

test "chunk body handoff uses one parallel allocation and a serial borrow" {
    var tracking = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = tracking.allocator();
    var parallel: ChunkModuleEmitResult = .{};
    defer parallel.deinit(a);
    {
        var sm = SourceMap.SourceMapBuilder.init(std.testing.allocator);
        defer sm.deinit();
        var text = "let x=42;".*;
        const id = try sm.addName("한글");
        _ = try sm.addName("");
        _ = try sm.addName("other");
        try sm.addMapping(.{ .generated_line = 0, .generated_column = 4, .original_line = 1, .original_column = 1, .name_index = id });
        var serial: ChunkModuleEmitResult = .{};
        defer serial.deinit(a);
        serial.code = try serial.body.publish(a, true, &text, &sm, &serial.mappings, &serial.names);
        try std.testing.expectEqual(0, tracking.allocations);
        try std.testing.expect(serial.code.?.ptr == text[0..].ptr);
        try std.testing.expect(serial.mappings.?.ptr == sm.mappings.items.ptr);
        try std.testing.expect(serial.names.ptr == sm.names.items.ptr);
        parallel.code = try parallel.body.publish(a, false, &text, &sm, &parallel.mappings, &parallel.names);
        try std.testing.expectEqual(1, tracking.allocations);
        try std.testing.expect(parallel.body.codegen_line);
        @memset(&text, '!');
        sm.mappings.items[0].generated_column = 3;
    }
    try std.testing.expectEqualStrings("let x=42;", parallel.code.?);
    try std.testing.expectEqual(4, parallel.mappings.?[0].generated_column);
    try std.testing.expectEqualStrings("한글", parallel.names[0]);
    try std.testing.expectEqualStrings("", parallel.names[1]);
    try std.testing.expectEqualStrings("other", parallel.names[2]);
}

test "chunk body handoff publishes nothing on allocation failure and rejects unsafe lines" {
    var sm = SourceMap.SourceMapBuilder.init(std.testing.allocator);
    defer sm.deinit();
    try sm.addMapping(.{ .generated_line = 0, .generated_column = 4, .original_line = 0, .original_column = 2, .name_index = try sm.addName("name") });
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var failed: ChunkModuleEmitResult = .{};
    defer failed.deinit(failing.allocator());
    try std.testing.expectError(error.OutOfMemory, failed.body.publish(failing.allocator(), false, "test", &sm, &failed.mappings, &failed.names));
    try std.testing.expect(failed.body.storage == .individual and failed.mappings == null and failed.names.len == 0);
    for ([_]u32{ 1, 0 }) |line| {
        try sm.addMapping(.{ .generated_line = line, .generated_column = 0, .original_line = line, .original_column = 1 });
        var result: ChunkModuleEmitResult = .{};
        defer result.deinit(std.testing.allocator);
        result.code = try result.body.publish(std.testing.allocator, false, "test", &sm, &result.mappings, &result.names);
        try std.testing.expect(!result.body.codegen_line);
    }
}

test "chunk source map names survive worker reuse with two allocations" {
    var tracking = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = tracking.allocator();
    var result: ChunkModuleEmitResult = .{};
    defer result.deinit(a);
    const output = parent.ModuleNameOutput{ .items = &result.names, .storage = &result.name_storage };
    try output.copy(a, &.{});
    try std.testing.expectEqual(0, tracking.allocations);
    var source = "first한글last".*;
    var names: [256][]const u8 = @splat(source[0..5]);
    names[0] = source[5..11];
    names[1] = "";
    names[255] = source[11..];
    try output.copy(a, &names);
    @memset(&source, 'x');
    try std.testing.expectEqual(2, tracking.allocations);
    try std.testing.expectEqual(names.len, result.names.len);
    try std.testing.expectEqualStrings("한글", result.names[0]);
    try std.testing.expectEqualStrings("", result.names[1]);
    for (result.names[2..255]) |name| try std.testing.expectEqualStrings("first", name);
    try std.testing.expectEqualStrings("last", result.names[255]);
}

test "chunk source map names release partial copies and individually owned names" {
    const Check = struct {
        fn run(a: std.mem.Allocator, packed_names: bool) !void {
            var result: ChunkModuleEmitResult = .{};
            defer result.deinit(a);
            const output = parent.ModuleNameOutput{
                .items = &result.names,
                .storage = if (packed_names) &result.name_storage else null,
            };
            try output.copy(a, &.{ "before", "after" });
            try std.testing.expectEqual(packed_names, result.name_storage != null);
            try std.testing.expectEqualStrings("before", result.names[0]);
            try std.testing.expectEqualStrings("after", result.names[1]);
        }
    };
    for ([_]bool{ false, true }) |packed_names|
        try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{packed_names});
}

// The workers already know the sizes of all the bodies about to be joined.
// Reserve once per batch, before the serial join can repeatedly copy a large
// prefix. Headers, import rewrites and gap mappings can still grow the lists.
fn prepareBatchJoin(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    builder: ?*SourceMap.SourceMapBuilder,
    results: []const ChunkModuleEmitResult,
    final_minified_batch: bool,
) !void {
    var bytes: usize = 0;
    var mappings: usize = 0;
    var sources: usize = 0;
    var extra_lines: usize = 0;
    for (results) |result| {
        if (result.err) |err| return err;
        if (result.code) |code| bytes +|= code.len;
        if (result.mappings) |points| {
            mappings +|= points.len;
            sources += @intFromBool(points.len != 0);
            extra_lines +|= result.extent.line;
        }
    }
    if (results.len < 2) return;
    try output.ensureUnusedCapacity(allocator, bytes);
    if (builder) |sm| {
        // The last batch has no later bodies to amortize geometric growth
        // over. A minified body may need one leading point and a fill for
        // each unmapped line. Rewrites can still grow the list on demand.
        const padding = sources +| extra_lines;
        if (final_minified_batch and padding < mappings / 2) {
            const required = std.math.add(usize, sm.mappings.items.len, mappings) catch return error.OutOfMemory;
            try sm.mappings.ensureTotalCapacityPrecise(sm.mapping_allocator, required +| padding);
        } else {
            try sm.mappings.ensureUnusedCapacity(sm.mapping_allocator, mappings);
        }
        try sm.sources.ensureUnusedCapacity(sm.allocator, sources);
        if (sm.sources_content) try sm.source_contents.ensureUnusedCapacity(sm.allocator, sources);
    }
}

test "chunk batch join reserves output and mappings before consuming any result" {
    var tracking = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = tracking.allocator();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(a);
    var sm = SourceMap.SourceMapBuilder.init(a);
    defer sm.deinit();
    const point = SourceMap.Mapping{ .generated_line = 0, .generated_column = 0, .original_line = 0, .original_column = 0 };
    var results: [256]ChunkModuleEmitResult = @splat(.{ .code = "console.log('a');", .mappings = &.{point} });
    results[255].err = error.BadModule;
    try std.testing.expectError(error.BadModule, prepareBatchJoin(a, &output, &sm, &results, false));
    try std.testing.expectEqual(0, tracking.allocations);
    results[255].err = null;
    try prepareBatchJoin(a, &output, &sm, &results, false);
    const allocations = tracking.allocations;
    for (&results, 0..) |result, i| {
        try output.appendSlice(a, result.code.?);
        try sm.mappings.appendSlice(a, result.mappings.?);
        try std.testing.expectEqual(i, try sm.addBorrowedSource("module.js"));
        try sm.addBorrowedSourceContent("console.log('a');");
    }
    try std.testing.expectEqual(allocations, tracking.allocations);
    try std.testing.expectEqual(results.len, sm.mappings.items.len);
}

// Inspect the private join reservation with an existing prefix and a multiline body.
test "chunk batch join bounds retained mapping capacity after the last minified batch" {
    const a = std.testing.allocator;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(a);
    var sm = SourceMap.SourceMapBuilder.init(a);
    defer sm.deinit();
    const points: [256]SourceMap.Mapping = @splat(.{
        .generated_line = 0,
        .generated_column = 0,
        .original_line = 0,
        .original_column = 0,
    });
    try sm.mappings.appendSlice(sm.mapping_allocator, &points);
    const results = [_]ChunkModuleEmitResult{
        .{ .mappings = &points, .extent = .{ .line = 3 } },
        .{ .mappings = &.{} },
        .{ .mappings = &points },
    };
    try prepareBatchJoin(a, &output, &sm, &results, true);
    try std.testing.expectEqual(points.len, sm.mappings.items.len);
    try std.testing.expectEqual(3 * points.len + 2 + 3, sm.mappings.capacity);
}

test "chunk module IDs own one string buffer in execution order" {
    var tracking = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = tracking.allocator();
    var graph_path = "/src/한글.ts".*;
    const paths = try a.alloc([]const u8, 256);
    const path: []const u8 = &graph_path;
    @memset(paths, path);
    paths[0] = "";
    paths[1] = "\x00virtual";
    paths[255] = "/src/last.js";
    tracking.fail_index = tracking.allocations;
    try std.testing.expectError(error.OutOfMemory, OutputFile.packModuleIds(a, paths));
    try std.testing.expect(paths[2].ptr == graph_path[0..].ptr);
    tracking.fail_index = std.math.maxInt(usize);
    const storage = try OutputFile.packModuleIds(a, paths);
    const file = OutputFile{ .path = "", .contents = "", .module_ids = paths, .module_id_storage = storage };
    defer file.deinit(a);
    try std.testing.expectEqual(2, tracking.allocations);
    @memset(&graph_path, '!');
    try std.testing.expectEqualStrings("", file.module_ids[0]);
    try std.testing.expectEqualStrings("\x00virtual", file.module_ids[1]);
    for (file.module_ids[2..255]) |id| try std.testing.expectEqualStrings("/src/한글.ts", id);
    try std.testing.expectEqualStrings("/src/last.js", file.module_ids[255]);
}

test "chunk module IDs retain the individual ownership of other producers" {
    const a = std.testing.allocator;
    const paths = try a.alloc([]const u8, 1);
    paths[0] = try a.dupe(u8, "original.mjs");
    const file = OutputFile{ .path = "", .contents = "", .module_ids = paths };
    defer file.deinit(a);
    try std.testing.expectEqualStrings("original.mjs", file.module_ids[0]);
}

test "chunk batch join traces minified Unicode bodies after a rewritten dynamic import" {
    const helper = @import("../../tests/test_helpers.zig");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var entry: std.ArrayList(u8) = .empty;
    defer entry.deinit(a);
    try helper.writeFile(tmp.dir, "lazy.mjs", "console.log('lazy');");
    const count = 36;
    for (0..count) |i| {
        var path: [40]u8 = undefined;
        var source: [128]u8 = undefined;
        const name = try std.fmt.bufPrint(&path, "mod{d}.mjs", .{i});
        const body = try std.fmt.bufPrint(&source, "globalThis.probe{d}('가😀');{s}", .{ i, if (i == 12) "import('./lazy.mjs');" else "" });
        try helper.writeFile(tmp.dir, name, body);
        try entry.print(a, "import './{s}';\n", .{name});
    }
    try helper.writeFile(tmp.dir, "entry.mjs", entry.items);
    const path = try helper.absPath(&tmp, "entry.mjs");
    defer a.free(path);
    for ([_]u32{ 1, 2 }) |threads| {
        var bundle: helper.GraphBundle = undefined;
        _ = try bundle.build(.{
            .entry_points = &.{path},
            .format = .esm,
            .code_splitting = true,
            .max_threads = threads,
            .minify_whitespace = true,
            .sourcemap = .{ .enable = true },
        });
        defer bundle.deinit();
        const files = bundle.result.outputs orelse return error.MissingOutput;
        const file = for (files) |candidate| {
            if (std.mem.indexOf(u8, candidate.contents, "globalThis.probe0(") != null) break candidate;
        } else return error.MissingEntry;
        try std.testing.expect(std.mem.indexOf(u8, file.contents, "lazy.mjs") == null);
        var map = try @import("../../../codegen/source_map_trace.zig").parse(a, file.sourcemap.?);
        defer map.deinit();
        for (0..count) |i| {
            var buf: [40]u8 = undefined;
            const marker = try std.fmt.bufPrint(&buf, "globalThis.probe{d}(", .{i});
            const at = std.mem.indexOf(u8, file.contents, marker) orelse return error.MissingMarker;
            const position = (TextPosition{}).after(file.contents[0..at]);
            const hit = map.lookup(position.line, position.column) orelse return error.MissingMapping;
            const expected = try std.fmt.bufPrint(&buf, "mod{d}.mjs", .{i});
            try std.testing.expectEqualStrings(expected, std.fs.path.basename(hit.source));
            try std.testing.expectEqual(0, hit.column);
        }
    }
}

// Adjacent modules in execution order often belong to the same package.
// Group by estimated printing work so a run of large modules isn't assigned
// to just one worker. A floor accounts for setup and a cap prevents one huge
// module from leaving the rest of the batch on a single worker.
fn moduleWeight(graph: *const ModuleGraph, index: ModuleIndex) u16 {
    const m = graph.getModule(index) orelse return 1;
    const nodes = if (m.ast) |*ast| ast.nodes.items.len else 0;
    return @intCast(64 + @min(nodes, 32768));
}

fn largeChunk(graph: *const ModuleGraph, modules: []const ModuleIndex) bool {
    if (modules.len >= 32) return true;
    if (modules.len < 2) return false;
    var total: usize = 0;
    for (modules) |index| {
        total += moduleWeight(graph, index);
        if (total >= 8192) return true;
    }
    return false;
}

fn rangeEnd(results: []const ChunkModuleEmitResult, start: usize, target: usize, limit: usize) usize {
    var end = start + 1;
    var work: usize = results[start].weight;
    while (end < results.len and end - start < limit and work < target) : (end += 1) {
        const next = results[end].weight;
        if (next >= target) break;
        work += next;
    }
    return end;
}

test "chunk work ranges isolate heavy modules without reordering the join" {
    const results = [_]ChunkModuleEmitResult{
        .{ .weight = 64 }, .{ .weight = 68 }, .{ .weight = 8000 }, .{ .weight = 72 }, .{ .weight = 64 },
    };
    try std.testing.expectEqual(2, rangeEnd(&results, 0, 500, 4));
    try std.testing.expectEqual(3, rangeEnd(&results, 2, 500, 4));
    try std.testing.expectEqual(5, rangeEnd(&results, 3, 500, 4));
    try std.testing.expectEqual(1, rangeEnd(&results, 0, 500, 1));
}

const max_emit_batch = 2048;
const EmitRange = struct {
    lo: u16,
    hi: u16,

    fn heavier(results: []const ChunkModuleEmitResult, a: EmitRange, b: EmitRange) bool {
        return results[a.lo].weight > results[b.lo].weight;
    }
};

/// Each task consumes many weighted ranges with the same bounded scratch.
/// Start isolated large modules first. They cannot be split further and a
/// late one would leave all the other workers waiting at the batch barrier.
/// Only the ranges move. Results and errors keep their execution indices.
const EmitQueue = struct {
    next: std.atomic.Value(usize) = .init(0),
    len: usize = 0,
    ranges: [max_emit_batch]EmitRange = undefined,

    fn prepare(self: *EmitQueue, results: []const ChunkModuleEmitResult, target: usize, limit: usize) void {
        std.debug.assert(results.len <= self.ranges.len);
        var heavy: usize = 0;
        var start: usize = 0;
        while (start < results.len) {
            const end = rangeEnd(results, start, target, limit);
            self.ranges[self.len] = .{ .lo = @intCast(start), .hi = @intCast(end) };
            if (results[start].weight >= target) {
                if (heavy != self.len) std.mem.swap(EmitRange, &self.ranges[heavy], &self.ranges[self.len]);
                heavy += 1;
            }
            self.len += 1;
            start = end;
        }
        if (heavy > 1) std.mem.sort(EmitRange, self.ranges[0..heavy], results, EmitRange.heavier);
    }

    fn take(self: *EmitQueue) ?EmitRange {
        const index = self.next.fetchAdd(1, .monotonic);
        return if (index < self.len) self.ranges[index] else null;
    }
};

// Exercise the private batch scheduler, including one-range-per-module saturation.
test "workers that emit chunk ranges take heavy bodies first and visit every slot once" {
    const Count = std.atomic.Value(u32);
    const Worker = struct {
        fn run(queue: *EmitQueue, visits: []Count) void {
            while (queue.take()) |range| {
                for (visits[range.lo..range.hi]) |*counter| _ = counter.fetchAdd(1, .monotonic);
            }
        }
    };
    const a = std.testing.allocator;
    const results = try a.alloc(ChunkModuleEmitResult, max_emit_batch);
    defer a.free(results);
    @memset(results, .{ .weight = 80 });
    results[42].weight = 5000;
    results[results.len - 1].weight = 7000;
    for ([_]usize{ 640, 1 }) |target| {
        var queue: EmitQueue = .{};
        queue.prepare(results, target, 32);
        try std.testing.expectEqual(results.len - 1, queue.ranges[0].lo);
        try std.testing.expectEqual(results.len, queue.ranges[0].hi);
        try std.testing.expectEqual(42, queue.ranges[1].lo);
        try std.testing.expectEqual(43, queue.ranges[1].hi);
        if (target == 1) try std.testing.expectEqual(results.len, queue.len);
        var visits: [max_emit_batch]Count = @splat(.init(0));
        var group: std.Io.Group = .init;
        for (0..4) |_| group.async(std.testing.io, Worker.run, .{ &queue, &visits });
        try group.await(std.testing.io);
        for (&visits) |*count| try std.testing.expectEqual(1, count.load(.monotonic));
    }
}

/// Shared inputs live until the group joins. The serial path can borrow
/// scratch until the next module, whereas the parallel join requires ownership.
const ChunkBatch = struct {
    allocator: std.mem.Allocator,
    sorted_mods: []const ModuleIndex,
    graph: *const ModuleGraph,
    options: *const EmitOptions,
    linker: ?*Linker,
    entry_mod_idx: ?u32,
    used_names_by_modidx: []const UsedNamesEntry,
    shaker: ?*const Reachability,
    with_sourcemap: bool,
    initialized_namespaces: *const std.AutoHashMapUnmanaged(SymbolID, void),
    literals_by_module: *const ModuleLiterals,
    results: []ChunkModuleEmitResult,
    holder_reservations: *@import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations,

    fn dispatch(self: *const ChunkBatch, io: std.Io, total: usize, parallelism: usize) void {
        var queue: EmitQueue = .{};
        queue.prepare(self.results, util.chunkSize(total, parallelism), util.chunkSize(self.results.len, parallelism) * 2);
        const workers = @min(parallelism, queue.len);
        std.debug.assert(workers != 0);
        var group: std.Io.Group = .init;
        for (1..workers) |_| {
            // An exhausted I/O pool can run a task inline and drain the queue.
            if (queue.next.load(.monotonic) >= queue.len) break;
            group.async(io, run, .{ self, &queue });
        }
        self.run(&queue);
        group.await(io) catch {};
    }

    fn run(self: *const ChunkBatch, queue: *EmitQueue) void {
        var worker = parent.ModuleScratch.init(self.allocator);
        defer worker.deinit();
        while (queue.take()) |range| self.emit(&worker, range, false);
    }

    fn emit(self: *const ChunkBatch, scratch: *parent.ModuleScratch, range: EmitRange, borrow: bool) void {
        const results = self.results;
        const options = self.options;
        const graph = self.graph;
        const used_names_by_modidx = self.used_names_by_modidx;
        var i: usize = range.lo;
        while (i < range.hi) : (i += 1) {
            const mod_idx = self.sorted_mods[i];
            const mi = @backingInt(mod_idx);
            if (mi >= graph.moduleCount()) continue;
            const module = graph.getModule(mod_idx) orelse continue;
            if (@import("runtime/runtime_entry_guard_calls.zig").isArtifact(graph, mod_idx)) continue;
            const is_entry = if (self.entry_mod_idx) |ei| mi == ei else false;
            if (parent.writesNothing(graph, module, options, self.shaker, is_entry)) continue;
            const used_names: ?[]const []const u8 = if (mi < used_names_by_modidx.len and !used_names_by_modidx[mi].all_used)
                used_names_by_modidx[mi].names
            else
                null;
            var module_options = options.*;
            if (self.literals_by_module.getPtr(mod_idx)) |literals| {
                if (literals.count() != 0) module_options.compiler_literal_overrides = literals;
            }
            if (module_options.native_self_default_import) |*capability|
                capability.emitted = &results[i].native_self_import;
            module_options.preinitialized_esm_namespace = null;
            if (module.exports_symbol) |symbol| {
                const namespace = SymbolID{ .module = module.index, .inner = symbol };
                if (self.initialized_namespaces.contains(namespace)) module_options.preinitialized_esm_namespace = namespace;
            }
            results[i].code = parent.emitModuleWithHolderReservations(
                self.allocator,
                scratch,
                module,
                &module_options,
                self.linker,
                is_entry,
                used_names,
                self.shaker,
                null,
                if (self.with_sourcemap) &results[i].mappings else null,
                if (self.with_sourcemap) .{
                    .items = &results[i].names,
                    .storage = &results[i].name_storage,
                    .chunk = &results[i].body,
                    // This result is joined before the next serial beginModule.
                    .borrow = borrow,
                } else null,
                null,
                null,
                null,
                null,
                self.holder_reservations,
            ) catch |err| {
                results[i].err = err;
                continue;
            };
            if (results[i].mappings != null and options.minify_whitespace)
                if (results[i].code) |code| {
                    results[i].extent = (TextPosition{}).after(code);
                };
        }
    }
};

/// ESM 이 아닌 청크가 자기 CSS 를 런타임 `<link>` 로 로드하는 prologue 를 buf 에 append.
/// 비-DOM(node/worker)에선 no-op. content-hash 계산 전에 호출돼야 JS 청크 해시가
/// prologue 를 포함해 무결성이 유지된다.
///
/// `path` 는 outdir 기준 CSS 경로. 이 포맷의 청크는 classic script 라 `import.meta` 가 있으면 청크 전체가
/// 문법 오류로 죽는다 → JS 청크 로더와 같은 public path 를 쓴다. ESM 은 `appendCssLoading` 이 맡는다.
fn appendCssLinkPrologue(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    path: []const u8,
    dev_mode: bool,
) !void {
    try buf.appendSlice(allocator, "if(typeof document!==\"undefined\"){var __zntc_css=document.createElement(\"link\");__zntc_css.rel=\"stylesheet\";__zntc_css.href=(globalThis.__zntc_public_path||\"\")+");
    const address = try url_path.encode(allocator, path, .script);
    defer allocator.free(address);
    try parent.appendJsStringLiteral(allocator, buf, address);
    try buf.append(allocator, ';');
    if (dev_mode) {
        // The dev server links the entry CSS in the HTML. Appending it again
        // after a theme changes the cascade. Ignore the timestamp from a hot update.
        try buf.appendSlice(allocator, "if(!document.querySelectorAll||![].some.call(document.querySelectorAll(\"link[rel=stylesheet][data-zntc-css]\")," ++
            "function(link){return link.href.replace(/\\?t=\\d+$/,\"\")===__zntc_css.href}))");
    }
    try buf.appendSlice(allocator, "document.head.appendChild(__zntc_css);}\n");
}

/// 청크 앞에 `__zntc_css` 와 그 첫 호출을 넣는다(ESM). 필요 없으면 아무것도 넣지 않는다.
///
/// - `import()` 로만 부르는 청크와 공용 청크는 부르는 쪽이 시트를 기다리므로 스스로 불러오지 않는다.
/// - 나머지(사용자 진입점, federation expose, 플러그인이 낸 청크)는 누가 부를지 모른다. HTML 이 이미 건 시트는
///   `__zntc_css` 가 건너뛴다.
fn appendCssLoading(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    chunk: *const Chunk,
    options: *const EmitOptions,
) !void {
    const sheets = options.chunk_css_sheets orelse return;
    const own = sheets[@backingInt(chunk.index)];
    const loads_own = own.len > 0 and switch (chunk.kind) {
        .entry_point => |info| !info.is_import_call and (info.is_dynamic or !options.page_links_css),
        .common, .manual => false,
    };
    if (!loads_own and !callsPageWithCss(graph, chunk_graph, chunk, sheets)) return;
    try buf.appendSlice(allocator, rt.CSS_LOADER_RUNTIME);
    if (!loads_own) return;
    var path: std.ArrayListUnmanaged(u8) = .empty;
    defer path.deinit(allocator);
    try appendChunkOutputPath(chunk, &path, allocator, options);
    try appendCssCall(allocator, buf, own, std.fs.path.dirname(path.items) orelse "", options.public_path);
    try buf.appendSlice(allocator, ";\n");
}

fn callsPageWithCss(
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    chunk: *const Chunk,
    sheets: []const []const []const u8,
) bool {
    const own = sheets[@backingInt(chunk.index)];
    for (chunk.modules.items) |index| {
        const module = graph.getModule(index) orelse continue;
        for (module.import_records) |record| {
            if (record.kind != .dynamic_import or record.resolved == .none) continue;
            const target = chunk_graph.getModuleChunk(record.resolved);
            if (target.isNone()) continue;
            for (sheets[@backingInt(target)]) |sheet| if (!hasSheet(own, sheet)) return true;
        }
    }
    return false;
}

fn hasSheet(sheets: []const []const u8, wanted: []const u8) bool {
    for (sheets) |sheet| if (std.mem.eql(u8, sheet, wanted)) return true;
    return false;
}

/// `__zntc_css(["./a.css"],import.meta.url)`. 주소는 JS 청크와 같은 규칙이다: public path 가 있으면 그 아래,
/// 없으면 부르는 청크의 폴더(`src_dir`)에서 본 상대 경로.
fn appendCssCall(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    sheets: []const []const u8,
    src_dir: []const u8,
    public_path: []const u8,
) !void {
    try buf.appendSlice(allocator, "__zntc_css([");
    for (sheets, 0..) |sheet, i| {
        if (i > 0) try buf.append(allocator, ',');
        const place = if (public_path.len > 0)
            try allocator.dupe(u8, sheet)
        else
            try computeRelativePath(allocator, src_dir, sheet, "");
        defer allocator.free(place);
        const encoded = try url_path.encode(allocator, place, .script);
        defer allocator.free(encoded);
        const address = try std.mem.concat(allocator, u8, &.{ public_path, encoded });
        defer allocator.free(address);
        try parent.appendJsStringLiteral(allocator, buf, address);
    }
    try buf.appendSlice(allocator, "],import.meta.url)");
}

/// 심볼 수준 cross-chunk import 의 **바인딩명**(destructuring 우변/로컬 식별자).
/// dep 청크는 export 를 그 *키*(`default` 같은 예약어 가능)로 노출하지만, 소비자
/// 코드는 그 키를 식별자로 못 쓴다 — 대신 canonical local 명(`_default`, 또는
/// `export default function foo` → `foo`)을 참조한다. `resolveToLocalName` 이
/// default→_default→named-default 체인을 해석해 그 이름을 돌려준다. 비예약어 키는
/// export 명 == 바인딩명(기존 동작 유지). linker 없으면(단위 테스트) 예약어
/// cross-chunk 가 발생하지 않으므로 export 명 그대로.
fn crossChunkBindingName(linker: ?*Linker, sym: chunk_mod.CrossChunkSym) ![]const u8 {
    if (linker) |l| {
        const provider = try sym.checkedProvider(l);
        if (sym.namespace_output) |reference|
            return l.sharedNamespaceEmittedName(reference) orelse error.SharedNamespaceOwnerMissing;
        // Reuse the validated export row. A spelling lookup here could select
        // a different row after the provider had already proved its identity.
        if (provider.sourceBinding()) |export_binding| {
            if (try provider.owner.quotedExportOrigin(export_binding.*)) |verified| {
                const local = l.getCrossChunkGlobalName(sym.canonical_module, sym.name) orelse
                    l.getCanonicalByRef(export_binding.symbol) orelse verified.binding_value;
                if (std.mem.indexOfScalar(u8, local, '\\') != null or
                    !@import("../linking/identifier_name.zig").isIdentifierName(local) or Linker.isReservedName(local))
                    return error.InvalidQuotedExportCanonical;
                return local;
            }
        }
        if (l.getCrossChunkGlobalName(sym.canonical_module, sym.name)) |g| return g;
        if (Linker.isReservedName(sym.name)) {
            return l.resolveToLocalName(.{
                .module_index = @fromBackingInt(@intCast(sym.canonical_module)),
                .export_name = sym.name,
            }) orelse return error.InvalidCrossChunkLocalName;
        }
    }
    return sym.name;
}

/// (#4576) 소비자 청크에서 `binding` 에 대한 **유일** 로컬명을 발급한다. 아직 안 쓰였으면 binding
/// 그대로, 이미 쓰였으면 `binding$N`(N=2,3,…) 중 `used_locals`(선언됨)·`natural_bindings`(다른 binding
/// 의 자연명)에 없는 첫 이름. per-binding 카운터로는 다른 그룹의 자연 `$N`(또는 사용자 `foo$2`)과
/// 충돌하므로(#4576 리뷰 [0]) 반드시 집합으로 유일성을 판정한다.
/// 반환은 borrowed provider binding 또는 `alias_strs` 소유 slice다. 두 집합은 import phase에만
/// borrow하며, provider canonical reset 전에 actual locals를 owned snapshot하고 keys를 비운다.
/// has_global/lazy 로 이름이 고정된 심볼은 호출 전에 예약해 둔다.
fn mintConsumerLocal(
    allocator: std.mem.Allocator,
    binding: []const u8,
    used_locals: *std.StringHashMapUnmanaged(void),
    natural_bindings: *const std.StringHashMapUnmanaged(void),
    alias_strs: *std.ArrayList([]const u8),
) ![]const u8 {
    if (!used_locals.contains(binding)) {
        try used_locals.put(allocator, binding, {});
        return binding;
    }
    var n: u32 = 2;
    while (true) : (n += 1) {
        const cand = try std.fmt.allocPrint(allocator, "{s}${d}", .{ binding, n });
        if (used_locals.contains(cand) or natural_bindings.contains(cand)) {
            allocator.free(cand);
            continue;
        }
        try alias_strs.append(allocator, cand);
        try used_locals.put(allocator, cand, {});
        return cand;
    }
}

/// Reserve already selected lexical bindings, with chunk-owned bytes. The
/// linker clears its prior canonical strings before consuming this list.
fn appendOwnedOccupied(allocator: std.mem.Allocator, occupied: *std.ArrayList([]const u8), name: []const u8) !void {
    const owned = try allocator.dupe(u8, name);
    errdefer allocator.free(owned);
    try occupied.append(allocator, owned);
}

fn snapshotConsumerLocals(allocator: std.mem.Allocator, used_locals: *const std.StringHashMapUnmanaged(void), occupied: *std.ArrayList([]const u8)) !void {
    var locals = used_locals.keyIterator();
    while (locals.next()) |name| try appendOwnedOccupied(allocator, occupied, name.*);
}

/// (#4572/#4576/#4580/#4579) 소비자 청크에서 `sym` 의 로컬명을 발급하고 body 참조를 정합시킨다.
/// `fixed`(has_global/lazy → 이름 고정)면 binding 그대로, 아니면 mintConsumerLocal 로 유일 발급.
/// 발급한 로컬을 preserve-modules 일 때 `consumer_import_local` 에 적어, 뒤이어 도는 buildMetadataForAst
/// 의 effective_target 이 body 참조를 그 로컬로 맞추게 한다. import 문(여기)이 body 참조의 유일 권위다.
/// ⚠️ (#4579) deconflict 됐을 때만 적으면, minify-identifiers 서 body 의 fallback(target_name)이
/// provider **원본** 로컬명을, import 문은 crossChunkBindingName=provider **mangled** 로컬명을 써 발산
/// (`const t=require();foo()` → foo undefined). default 는 public 명이 없어(=`module.exports=X`) 특히
/// 그렇다. **무조건** 기록으로 둘을 강제 일치시킨다(원인=per-chunk rename_table 이 clearCanonicalNames
/// 로 청크 사이 wipe돼 body path 가 provider mangle 을 못 봄). read(metadata.zig)와 같은 preserve_modules
/// 게이트라 splitting 은 write 도 생략(낭비 방지·gate 를 write 와 co-locate).
/// symbol-level import 블록과 #4580 default 전체바인딩 두 site 공용.
fn exactInitializationHelperCrossExport(linker: *const Linker, sym: chunk_mod.CrossChunkSym) !bool {
    if (linker.graph.entry_guard_ast_provider) |known| {
        if (known.module_index.toU32() == sym.canonical_module) {
            const actual = try @import("runtime/runtime_entry_guard_ast.zig").exactBinding(linker.graph);
            const provider = linker.graph.getModule(actual.module) orelse return error.InvalidCallsiteTarget;
            if (provider.export_bindings.len != 1 or actual.inner != known.binding_id)
                return error.InvalidCallsiteTarget;
            const binding = provider.export_bindings[0];
            if (std.mem.eql(u8, binding.exported_name, sym.name)) {
                if (provider.exportBindingLocalNodeSemanticIndex(binding) != @as(?u32, @backingInt(actual.inner)))
                    return error.InvalidCallsiteTarget;
                return true;
            }
        }
    }
    if (linker.graph.tla_readiness_all) |known| {
        if (known.module_index.toU32() == sym.canonical_module) {
            const provider = linker.graph.getModule(known.module_index) orelse return error.InvalidCallsiteTarget;
            const semantic = provider.semantic orelse return error.InvalidCallsiteTarget;
            if (known.owner_token == .unassigned or semantic.owner_token != known.owner_token or
                known.export_index >= provider.export_bindings.len) return error.InvalidCallsiteTarget;
            const binding = provider.export_bindings[known.export_index];
            if (std.mem.eql(u8, binding.exported_name, sym.name)) {
                const target: @import("../symbol/binding_scanner.zig").CallsiteTarget = .{
                    .role = .readiness_all,
                    .symbol = @import("../symbol/symbol.zig").SymbolID.make(known.module_index, @backingInt(known.symbol_id)),
                    .owner = known.owner_token,
                    .declaration = .none,
                };
                try @import("runtime/runtime_callsite_targets.zig").validateTargetRole(linker.graph, target);
                if (provider.exportBindingLocalNodeSemanticIndex(binding) != @as(?u32, @backingInt(known.symbol_id)))
                    return error.InvalidCallsiteTarget;
                return true;
            }
        }
    }
    const known_helpers = [_]@TypeOf(linker.graph.lexical_tdz_builtin){ linker.graph.lexical_tdz_builtin, linker.graph.legacy_name_builtin };
    for (known_helpers, 0..) |candidate, index| {
        const known = candidate orelse continue;
        if (known.module_index.toU32() != sym.canonical_module) continue;
        const provider = linker.graph.getModule(known.module_index) orelse return error.InvalidCallsiteTarget;
        if (known.export_index >= provider.export_bindings.len) return error.InvalidCallsiteTarget;
        const binding = provider.export_bindings[known.export_index];
        // The catalog's actual export row selects this edge. Text is only
        // the existing CrossChunkSym export-key contract, never a SID lookup.
        if (!std.mem.eql(u8, binding.exported_name, sym.name)) continue;
        const actual = if (index == 0)
            try @import("../linking/lexical_initialization_builtin.zig").exact(linker.graph)
        else
            try @import("../linking/lexical_initialization_builtin.zig").exactNames(linker.graph);
        if (actual.module != known.module_index or actual.inner != known.symbol_id or
            provider.exportBindingLocalNodeSemanticIndex(binding) != @as(?u32, @backingInt(actual.inner)))
            return error.InvalidCallsiteTarget;
        return true;
    }
    return false;
}

fn deconflictedConsumerLocal(
    linker: ?*Linker,
    sym: chunk_mod.CrossChunkSym,
    binding: []const u8,
    fixed: bool,
    consumer_module_index: ?u32,
    allocator: std.mem.Allocator,
    used_locals: *std.StringHashMapUnmanaged(void),
    natural_bindings: *const std.StringHashMapUnmanaged(void),
    alias_strs: *std.ArrayList([]const u8),
) ![]const u8 {
    var helper_local: ?[]const u8 = null;
    if (linker) |l| {
        if (l.graph.preserve_modules) {
            helper_local = l.getConsumerImportLocal(sym.canonical_module, sym.name);
            if (helper_local) |planned| {
                try used_locals.put(allocator, planned, {});
            } else if (consumer_module_index) |consumer| {
                if (l.preserveRuntimeHelperImportIsShadowed(
                    consumer,
                    sym.canonical_module,
                    sym.name,
                    binding,
                )) {
                    var suffix: u32 = 1;
                    while (true) : (suffix += 1) {
                        const candidate = try std.fmt.allocPrint(allocator, "{s}${d}", .{ binding, suffix });
                        if (used_locals.contains(candidate) or natural_bindings.contains(candidate) or
                            !l.preserveRuntimeHelperImportAliasAvailable(consumer, candidate))
                        {
                            allocator.free(candidate);
                            continue;
                        }
                        try alias_strs.append(allocator, candidate);
                        try used_locals.put(allocator, candidate, {});
                        try l.putConsumerImportLocal(sym.canonical_module, sym.name, candidate);
                        helper_local = candidate;
                        break;
                    }
                }
            }
        }
    }
    const local = helper_local orelse if (fixed)
        binding
    else
        try mintConsumerLocal(allocator, binding, used_locals, natural_bindings, alias_strs);
    // Fixed/global/lazy selections do not necessarily pass through the mint
    // function. They are actual declarations too, so publish them to the same
    // lexical set before the import phase ends.
    try used_locals.put(allocator, local, {});
    if (linker) |l| {
        if (helper_local == null and (l.graph.preserve_modules or try exactInitializationHelperCrossExport(l, sym)))
            try l.putConsumerImportLocal(sym.canonical_module, sym.name, local);
    }
    return local;
}

const ConsumerPropertyOrigin = enum { binding_spelling, module_export_name };

/// Decode the producer's known spelling role exactly once before handing a
/// property StringValue to the member-expression builder. A bare module name
/// is already StringValue; quoted ModuleExportName retains its source encoding.
fn consumerImportPropertyValue(allocator: std.mem.Allocator, spelling: []const u8, origin: ConsumerPropertyOrigin) ![]const u8 {
    switch (origin) {
        .binding_spelling => {
            if (!@import("../linking/identifier_name.zig").isIdentifierName(spelling)) return error.InvalidConsumerImportProperty;
            return @import("../../../lexer/scanner.zig").Scanner.decodeIdentifierEscapesAlloc(allocator, spelling);
        },
        .module_export_name => {
            if (@import("../linking/preamble_writer.zig").isQuotedName(spelling))
                return @import("../../../string_escape.zig").decodeJsStringLiteral(allocator, spelling);
            return spelling;
        },
    }
}

/// The selector carries its existing role explicitly. Binding spellings come
/// from canonical/source identifier producers; public keys may be decoded only
/// from the same verified ordinary provider's actual string-literal edge.
fn ordinaryConsumerPropertyKey(
    allocator: std.mem.Allocator,
    linker: ?*Linker,
    sym: chunk_mod.CrossChunkSym,
    spelling: []const u8,
    origin: ConsumerPropertyOrigin,
) !@import("../symbol/public_export_key.zig").Key {
    const keys = @import("../symbol/public_export_key.zig");
    if (origin == .binding_spelling) {
        const value = try consumerImportPropertyValue(allocator, spelling, .binding_spelling);
        return .{ .text = value, .owned = value.ptr != spelling.ptr };
    }
    if (!std.mem.eql(u8, spelling, sym.name)) return error.InvalidQuotedConsumerKey;
    if (linker) |l| if (l.getModule(sym.canonical_module)) |module| {
        if (module.findExportBinding(sym.name)) |binding| {
            if (try module.quotedExportOrigin(binding.*)) |verified|
                return keys.fromLiteralSyntax(allocator, verified.literal_syntax);
        }
    };
    // Not applicable keeps its pre-existing property interpretation. This is
    // not permission to decode arbitrary strings or select another SymbolId.
    return keys.fromStringValue(spelling);
}

/// (#4587 target a) preserve-modules CJS 라이브 바인딩 소비자 import 방출.
/// dep 의 재할당(storage) export 를 구조분해로 잡으면 순환에서 로드 시점 undefined 를 박제하므로:
///   1. `const <ns> = require("<bind_arg>");` holder 를 발급하고
///   2. **모든** 심볼을 holder 에서 구조분해해 렉시컬 바인딩을 낸다(#4587 [1]: ns-member/re-export
///      의 bare export-local 참조가 선언되게 — 안 내면 `ReferenceError`).
///   3. 재할당 심볼은 추가로 body 의 **named** 참조를 `<ns>.<key>`(consumer_import_local)로 라이브화
///      한다 — named=live, ns/re-export=snapshot 공존(문서화된 한계).
/// key/local 규칙은 현행 구조분해 site 와 동일(crossChunkBindingName/deconflictedConsumerLocal).
fn emitPmCjsLiveImport(
    allocator: std.mem.Allocator,
    chunk_output: *std.ArrayListUnmanaged(u8),
    linker: ?*Linker,
    graph: *const ModuleGraph,
    dep_module: ModuleIndex,
    syms: []const chunk_mod.CrossChunkSym,
    bind_arg: []const u8,
    lazy_local_keys: bool,
    min: bool,
    legacy_syntax: bool,
    used_locals: *std.StringHashMapUnmanaged(void),
    natural_bindings: *const std.StringHashMapUnmanaged(void),
    alias_strs: *std.ArrayList([]const u8),
    await_namespace: bool,
    async_import_depth: *usize,
    require_callee: []const u8,
    assign_host: bool,
    holders: *@import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations,
    importer: []const u8,
    dep_chunk: *const Chunk,
    options: *const EmitOptions,
) !void {
    if (!await_namespace) {
        const quoted_path = try quoteChunkPath(allocator, bind_arg);
        defer allocator.free(quoted_path);
        const provider = graph.getModule(dep_module) orelse return error.InvalidCrossChunkExport;
        // Allocation-only reservations include nested Source bindings, globals,
        // eval names and selected Phase B names without renaming those inputs.
        var existing_names = used_locals.keyIterator();
        while (existing_names.next()) |name| try holders.reserve(name.*);
        var natural_names = natural_bindings.keyIterator();
        while (natural_names.next()) |name| try holders.reserve(name.*);
        const namespace = try holders.allocate(allocator, importer, provider.path);
        alias_strs.append(allocator, namespace) catch |err| {
            allocator.free(namespace);
            return err;
        };
        try used_locals.put(allocator, namespace, {});
        const accessor = try holders.allocate(allocator, importer, provider.path);
        alias_strs.append(allocator, accessor) catch |err| {
            allocator.free(accessor);
            return err;
        };
        try used_locals.put(allocator, accessor, {});
        // The host require is lexically outside all Source function scopes.
        // This declaration is callable even while its namespace assignment pauses.
        try chunk_output.print(allocator, "function {s}(){{return {s}({s});}}\n", .{ accessor, require_callee, quoted_path });
        // A var holder exists during reentry; only the paused assignment uses
        // reference-time require. Normal hot reads keep the namespace fastpath.
        // Do not eagerly access public getters before Source InitializeBinding.
        try chunk_output.print(allocator, "var {s}={s}();\n", .{ namespace, accessor });
        for (syms) |sym| {
            const binding = try crossChunkBindingName(linker, sym);
            const has_global = if (linker) |l| l.getCrossChunkGlobalName(sym.canonical_module, sym.name) != null else false;
            const binding_key = lazy_local_keys or (has_global and !entryChunkExportsPublicName(graph, dep_chunk, sym.name, options));
            const key = if (binding_key) binding else sym.name;
            const local = try deconflictedConsumerLocal(linker, sym, binding, lazy_local_keys or has_global, null, allocator, used_locals, natural_bindings, alias_strs);
            if (graph.preserve_modules and sym.namespace_output != null) {
                if (sym.canonical_module != dep_module.toU32() or !std.mem.eql(u8, local, binding))
                    return error.InvalidCrossChunkExport;
                try chunk_output.print(allocator, "var {s}={s};\n", .{ local, namespace });
                continue;
            }
            const property = try ordinaryConsumerPropertyKey(allocator, linker, sym, key, if (binding_key) .binding_spelling else .module_export_name);
            defer property.deinit(allocator);
            if (linker) |l| {
                // Helper calls and ordinary bindings retain real local slots.
                // A shared chunk may contain exports from several modules.
                const live_split = !graph.preserve_modules and try changesLater(try sym.checkedProvider(l));
                if (!graph.preserve_modules or try exactInitializationHelperCrossExport(l, sym)) {
                    const quoted_key = try std.json.Stringify.valueAlloc(allocator, property.text, .{});
                    defer allocator.free(quoted_key);
                    try chunk_output.print(allocator, "var {s}={s}[{s}];\n", .{ local, namespace, quoted_key });
                    if (live_split) try l.putConsumerImportRequireMember(sym.canonical_module, sym.name, accessor, property.text, namespace);
                    continue;
                }
                try l.putConsumerImportRequireMember(sym.canonical_module, sym.name, accessor, property.text, namespace);
            }
            // Keep a physical lexical slot for existing namespace bookkeeping;
            // value reads use the exact published require expression above.
            try chunk_output.print(allocator, "var {s};\n", .{local});
        }
        return;
    }
    // ns holder: `const ns_x = require("<bind_arg>");`
    const dep_mod = graph.getModule(dep_module) orelse return;
    const ns_base = try types.makeNsVarName(allocator, dep_mod.path);
    // 소유권을 청크-스코프 alias_strs 로 이전한다. mintConsumerLocal 이 ns_base 를 used_locals
    // 키(borrow)로 넣을 수 있어(기존 caller 는 안정 slice 를 넘김) `defer free` 하면 UAF 다.
    try alias_strs.append(allocator, ns_base);
    const ns_local = try mintConsumerLocal(allocator, ns_base, used_locals, natural_bindings, alias_strs);
    if (await_namespace) {
        // This holder already owns the consumer's namespace reads. Carry that
        // same output binding as the callback parameter, after the graph-owned
        // asynchronous provider has completed; do not inspect arbitrary thenables.
        try chunk_output.appendSlice(allocator, if (async_import_depth.* == 0) (if (assign_host) "module.exports = " else "") else "return ");
        try chunk_output.appendSlice(allocator, require_callee);
        try chunk_output.appendSlice(allocator, "(\"");
        try chunk_output.appendSlice(allocator, bind_arg);
        try chunk_output.print(allocator, "\").then(function({s}) {{\n", .{ns_local});
        async_import_depth.* += 1;
    } else {
        try chunk_output.appendSlice(allocator, if (legacy_syntax) "var " else "const ");
        try chunk_output.appendSlice(allocator, ns_local);
        try chunk_output.appendSlice(allocator, if (min) "=require(\"" else " = require(\"");
        try chunk_output.appendSlice(allocator, bind_arg);
        try chunk_output.appendSlice(allocator, if (min) "\");" else "\");\n");
    }

    if (graph.preserve_modules) for (syms) |sym| {
        if (sym.namespace_output == null) continue;
        if (sym.canonical_module != dep_module.toU32()) return error.InvalidCrossChunkExport;
        const local = try crossChunkBindingName(linker, sym);
        try used_locals.put(allocator, local, {});
        try chunk_output.print(allocator, "var {s}={s};\n", .{ local, ns_local });
    };
    var destructure_open = false;
    for (syms) |sym| {
        if (graph.preserve_modules and sym.namespace_output != null) continue;
        const binding = try crossChunkBindingName(linker, sym);
        const has_global = if (linker) |l| l.getCrossChunkGlobalName(sym.canonical_module, sym.name) != null else false;
        const key = if (lazy_local_keys or has_global) binding else sym.name;
        const reassigned = isExportReassigned(graph, dep_module, sym.name);

        // (#4587 [1] 회귀 수정) 렉시컬 바인딩은 재할당 여부와 무관하게 **항상** 낸다.
        // 예전엔 재할당 심볼을 holder 만 내고 `continue` 해 심볼의 로컬 선언이 없었다 →
        // ns-member 재작성(`ns.A`→`A`)·re-export bottom(`exports.A = A`)이 bare export-local
        // 명(`A`)을 참조하는데 미선언 → `ReferenceError: A is not defined`.
        if (legacy_syntax) {
            // The already allocated bindings use member reads when destructuring is unsupported.
        } else if (!destructure_open) {
            try chunk_output.appendSlice(allocator, if (min) "const{" else "const { ");
            destructure_open = true;
        } else {
            try chunk_output.appendSlice(allocator, if (min) "," else ", ");
        }

        if (reassigned) {
            // 재할당 심볼: bare key 로 구조분해(스냅샷 바인딩)해 bare 참조(ns-member/re-export)가
            // 선언되게 하고, **named body 참조**는 consumer_import_local(`<ns>.<key>`)로 라이브
            // 유지(effective_target 이 renames 로 흘림, synthetic_member 와 동일 경로). 즉 named=live,
            // ns/re-export=snapshot 이 공존(문서화된 한계). deconflict 없이 key 그대로 — bare 참조가
            // deconflict 안 된 export-local 명을 쓰고, preserve-modules 는 1 모듈=1 청크라 동명
            // top-level 충돌이 없다(같은 이름 import+local 은 소스 단계 SyntaxError). linker 가
            // null 이면(단위 테스트) 라이브 rename 은 못 걸어도 바인딩은 나므로 무크래시(방어적).
            if (!used_locals.contains(key)) try used_locals.put(allocator, key, {});
            if (legacy_syntax) {
                const quoted = try std.json.Stringify.valueAlloc(allocator, key, .{});
                defer allocator.free(quoted);
                try chunk_output.print(allocator, "var {s}={s}[{s}];\n", .{ key, ns_local, quoted });
            } else try chunk_output.appendSlice(allocator, key);
            if (linker) |l| {
                const property_value = try consumerImportPropertyValue(allocator, key, if (lazy_local_keys or has_global) .binding_spelling else .module_export_name);
                defer if (property_value.ptr != key.ptr) allocator.free(property_value);
                try l.putConsumerImportMember(sym.canonical_module, sym.name, ns_local, property_value);
            }
        } else {
            // 비재할당 심볼: 현행 스냅샷 구조분해.
            const local = try deconflictedConsumerLocal(linker, sym, binding, lazy_local_keys or has_global, null, allocator, used_locals, natural_bindings, alias_strs);
            if (legacy_syntax) {
                const property_key = try ordinaryConsumerPropertyKey(allocator, linker, sym, key, if (lazy_local_keys or has_global) .binding_spelling else .module_export_name);
                defer property_key.deinit(allocator);
                const quoted = try std.json.Stringify.valueAlloc(allocator, property_key.text, .{});
                defer allocator.free(quoted);
                try chunk_output.print(allocator, "var {s}={s}[{s}];\n", .{ local, ns_local, quoted });
            } else if (!std.mem.eql(u8, key, local)) {
                try chunk_output.appendSlice(allocator, key);
                try chunk_output.appendSlice(allocator, if (min) ":" else ": ");
                try chunk_output.appendSlice(allocator, local);
            } else {
                try chunk_output.appendSlice(allocator, key);
            }
        }
    }
    if (destructure_open) {
        try chunk_output.appendSlice(allocator, if (min) "}=" else " } = ");
        try chunk_output.appendSlice(allocator, ns_local);
        try chunk_output.appendSlice(allocator, if (min) ";" else ";\n");
    }
}

/// A namespace member (`ns.count`) of a lazily initialized module reads the
/// module's namespace object when the export is assigned again later. The local
/// slot next to it only holds the value seen when the module was initialized.
fn readReassignedExportThroughNamespace(
    allocator: std.mem.Allocator,
    linker: ?*Linker,
    provider: *const Module,
    sym: chunk_mod.CrossChunkSym,
    namespace: ?[]const u8,
) !void {
    const l = linker orelse return;
    const holder = namespace orelse return;
    if (sym.namespace_output != null or sym.canonical_module != provider.index.toU32() or
        !l.readsWrappedExportThroughNamespace(provider, sym.name)) return;
    const property = try consumerImportPropertyValue(allocator, sym.name, .module_export_name);
    defer if (property.ptr != sym.name.ptr) allocator.free(property);
    try l.putConsumerImportMember(sym.canonical_module, sym.name, holder, property);
}

fn emitPmAsyncWrapperImport(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    linker: ?*Linker,
    provider: *const Module,
    syms: []const chunk_mod.CrossChunkSym,
    path: []const u8,
    helper: []const u8,
    consumer: u32,
    used_locals: *std.StringHashMapUnmanaged(void),
    natural_bindings: *const std.StringHashMapUnmanaged(void),
    alias_strs: *std.ArrayList([]const u8),
) !void {
    const names = try wrapperNamesFor(allocator, provider, null);
    defer names.deinit(allocator);
    const quoted_path = try quoteChunkPath(allocator, path);
    defer allocator.free(quoted_path);
    const state = try std.fmt.allocPrint(allocator, "{s}.state(require({s}))", .{ helper, quoted_path });
    defer allocator.free(state);
    if (names.b) |namespace| try out.print(allocator, "var {s}={s}.namespace;\n", .{ namespace, state });
    var locals: std.ArrayListUnmanaged([]const u8) = .empty;
    defer locals.deinit(allocator);
    for (syms) |sym| {
        const binding = try crossChunkBindingName(linker, sym);
        const global = if (linker) |l| l.getCrossChunkGlobalName(sym.canonical_module, sym.name) else null;
        const local = try deconflictedConsumerLocal(linker, sym, binding, global != null, consumer, allocator, used_locals, natural_bindings, alias_strs);
        try readReassignedExportThroughNamespace(allocator, linker, provider, sym, names.b);
        try locals.append(allocator, local);
        try out.print(allocator, "var {s};\n", .{local});
    }
    // Evaluation is owned by publish(), not by an imported forwarding thunk.
    // A real recursive require observes an instantiated namespace and no ready
    // promise yet. Capture that backedge before the provider finishes loading.
    try out.print(allocator, "var {s}=function(){{\n", .{names.a});
    if (names.b) |namespace| try out.print(allocator, "{s}={s}.namespace;\n", .{ namespace, state });
    for (syms, 0..) |sym, index| {
        const global = if (linker) |l| l.getCrossChunkGlobalName(sym.canonical_module, sym.name) else null;
        const binding = try crossChunkBindingName(linker, sym);
        const key = if (global) |value| value else sym.name;
        const property = try ordinaryConsumerPropertyKey(allocator, linker, sym, key, if (global != null) .binding_spelling else .module_export_name);
        defer property.deinit(allocator);
        const quoted_key = try std.json.Stringify.valueAlloc(allocator, property.text, .{});
        defer allocator.free(quoted_key);
        _ = binding;
        try out.print(allocator, "{s}={s}.internals[{s}];\n", .{ locals.items[index], state, quoted_key });
    }
    try out.print(allocator, "return {s}.__zntc_ready;\n}};\n{s}.__zntc_ready={s}.initializing?void 0:{s}.ready;\n", .{ names.a, names.a, state, state });
}

/// (#4580) 모듈이 default 외 **named** export 를 하나라도 내는가 — `export *`(ESM 스펙상 default
/// 제외, named 확장)를 소스로 **재귀 flatten** 한다. provider 는 `collectExportsRecursive` 로 star 를
/// 펼쳐 named 유무를 판정하므로 소비자도 같아야 한다(안 그러면 star 가 named 0 개일 때 provider 는
/// `module.exports = X` 인데 소비자는 구조분해 → TypeError 잔존, #4580 리뷰 [0]). 미해결/external star
/// 는 provider 도 flatten 불가라 보수적으로 true(구조분해 유지).
fn moduleHasAnyNamedExport(
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    m: *const Module,
    seen: *std.AutoHashMapUnmanaged(u32, void),
) bool {
    for (m.export_bindings) |eb| {
        if (eb.kind == .re_export_star) {
            const rec_idx = eb.import_record_index orelse return true;
            if (rec_idx >= m.import_records.len) return true;
            const src_idx = m.import_records[rec_idx].resolved;
            if (src_idx.isNone()) return true; // external → flatten 불가, 보수적 named
            const gop = seen.getOrPut(allocator, @backingInt(src_idx)) catch return true;
            if (gop.found_existing) continue; // 순환 방지
            const src = graph.getModule(src_idx) orelse return true;
            // The names of a CommonJS file are known only when it has run.
            if (src.wrap_kind == .cjs or moduleHasAnyNamedExport(allocator, graph, src, seen)) return true;
        } else if (!std.mem.eql(u8, eb.exported_name, "default")) {
            return true; // 직접 named (re_export / re_export_namespace 포함)
        }
    }
    return false;
}

/// (#5456) ESM entry 청크(래핑 안 된 entry 모듈)는 entry 모듈의 공개 export 를 codegen 의
/// `export {}` 로만 내고, 중복 export 를 피하려 cross-chunk export 블록에서 그 이름을 뺀다.
/// 그래서 전역명이 공개명과 달라도(`v$1`) 전역명으로는 노출되지 않는다. 소비자는 공개명을
/// key 로 import 하고 전역명을 로컬로 받는다(`import { v as v$1 }`, esbuild 와 같은 형태).
/// 조건은 provider 쪽 필터(xchunk_exports 의 entry_exported 제거)와 정확히 같아야 한다.
/// CJS 와 IIFE 의 entry 청크도 공개명만 `exports` 에 싣는다.
fn entryChunkExportsPublicName(
    graph: *const ModuleGraph,
    dep_chunk: *const Chunk,
    name: []const u8,
    options: anytype,
) bool {
    if (options.preserve_modules) return false;
    const entry_module = switch (dep_chunk.kind) {
        .entry_point => |info| info.module,
        else => return false,
    };
    const em = graph.getModule(entry_module) orelse return false;
    if (em.wrap_kind.isWrapped()) return false;
    for (em.export_bindings) |eb| {
        if (std.mem.eql(u8, eb.exported_name, name)) return true;
    }
    return false;
}

/// (#4587 target a) dep 청크가 나타내는 단일 모듈 인덱스 (preserve-modules: 1 청크 = 1 모듈).
/// entry_point(비-import-call) 만 — common/manual/dynamic 은 null.
fn depChunkModuleIndex(dep_chunk: *const Chunk) ?ModuleIndex {
    return switch (dep_chunk.kind) {
        .entry_point => |ep| if (ep.is_import_call) null else ep.module,
        else => null,
    };
}

/// (#4587 target a) `dep_module` 의 export `export_name` 이 재할당되는 storage 바인딩인지.
/// **require 타겟(dep) 모듈**을 본다 — re-export 체인일 땐 dep 이 그 이름을 `.local` 로 소유하지
/// 않아(kind=.re_export) false → 소비자가 구조분해(스냅샷) 유지(라이브 전파는 v1 스코프 밖).
/// provider rename(metadata)·끝-할당 skip(emitter) 과 **동일 술어**(exportBindingIsCjsStorage).
fn isExportReassigned(graph: *const ModuleGraph, dep_module: ModuleIndex, export_name: []const u8) bool {
    const m = graph.getModule(dep_module) orelse return false;
    const eb = m.findExportBinding(export_name) orelse return false;
    return m.exportBindingIsCjsStorage(eb.*);
}

/// (#4532 증상4) export 가 **직접 선언한 function 선언**(hoistable)인지. 순환 import 서 소비자가 그
/// export 를 로드 중 접근하면 provider 의 `exports.X = X`(모듈 본문 끝)가 아직 실행 전이라 undefined 다.
/// ESM 은 function 선언이 hoisting 돼 live-binding 으로 항상 함수 → cjs 도 `exports.X=X` 를 require 전에
/// hoist 해 맞춘다. function 선언만 대상(const/let/class 는 hoisting 불가·ESM 도 순환서 TDZ). re-export 는
/// 소스 모듈이 자기 것 hoist 하므로 `.local` 만.
pub fn exportBindingIsHoistableFn(m: *const Module, eb: ExportBinding) bool {
    if (eb.kind != .local) return false;
    // default 는 제외 — `module.exports = X`(default-only) / `exports.default`(mixed) 모드 로직이
    // 별도 처리(hoist 하면 그 로직과 충돌). named function export 만 대상.
    if (std.mem.eql(u8, eb.exported_name, "default")) return false;
    const idx = m.exportBindingLocalNodeSemanticIndex(eb) orelse return false;
    const sem = m.semantic orelse return false;
    if (idx >= sem.symbols.items.len) return false;
    return sem.symbols.items[idx].decl_flags.is_function;
}

/// (#4532 증상4) unwrapped pm-cjs 모듈의 function-decl named export 를 `exports.<X> = <local>;` 로
/// `out` 에 append. 호출부가 require 블록 **앞**에 insert 한다(function 은 hoisted 라 참조 가능).
/// `appendCjsExportBinding(live=false, min=false)` 재사용 — 같은-파일 bottom(emitCjsEntryExports)이
/// minify 무시하고 ` = `/`;\n` 로 내므로 형식 일치(min=false) + export-line 방출 로직 단일화.
fn emitHoistedFnExports(
    l: *Linker,
    graph: *const ModuleGraph,
    mod_idx: u32,
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
) !void {
    const m = graph.getModule(@fromBackingInt(@intCast(mod_idx))) orelse return;
    for (m.export_bindings) |eb| {
        if (!exportBindingIsHoistableFn(m, eb)) continue;
        const local = l.getCanonicalForExport(eb, mod_idx) orelse return error.InvalidCrossChunkExport;
        const verified = try m.ordinaryQuotedExportLiteral(eb);
        try appendCjsExportBinding(allocator, out, eb.exported_name, if (verified) |value| value.literal_syntax else null, local, false, false);
    }
}

/// Whether loading the preserved file of this CommonJS module may run it. Only ES modules that run
/// when they are loaded import it, so in Node it runs at the place of the import, too. The files
/// that import it can call the wrapper only behind all their imports. Where `require()` or a
/// wrapped module names the file, that decides when it runs. CommonJS output loads packages behind
/// all files unless `import_order.zig` handles the importing file.
fn onlyPlainModulesImport(graph: *const ModuleGraph, module: *const Module, shaken: bool, packages_last: bool) bool {
    var imported = false;
    for (module.importers.items) |index| {
        const importer = graph.getModule(index) orelse return false;
        if (shaken and !importer.is_included) continue;
        if (importer.wrap_kind != .none) return false;
        var follows_package = false;
        for (importer.import_records) |record| switch (record.kind) {
            .static_import, .side_effect, .re_export => if (record.is_external) {
                follows_package = true;
            } else if (record.resolved == module.index) {
                if (packages_last and follows_package and !load_order.mixes(importer)) return false;
                imported = true;
            },
            .dynamic_import => {},
            else => if (record.resolved == module.index) return false,
        };
    }
    return imported;
}

/// (#4580) preserve-modules 단일-모듈 dep 청크의 export shape 가 **default-only** — 즉 provider 가
/// `module.exports = <default>`(default = exports 전체) 를 방출하는지. 이 경우 소비자는 `require()`
/// 결과 **전체**를 default 로 바인딩해야 한다: `const x = require(...)`. `{ default: x }` 구조분해는
/// `.default`=undefined → TypeError(#4580). `.named` OutputExports 는 `exports.default` 를 내므로
/// 호출부에서 auto/default_ 로 게이트한다.
/// The file of a user's entry with nothing but a default: `module.exports` is that value.
fn exportsOnlyDefault(allocator: std.mem.Allocator, graph: *const ModuleGraph, target: *const Chunk, options: anytype) bool {
    if (options.format == .esm or options.preserve_modules or graph.lazy_compilation or
        (options.output_exports != .auto and options.output_exports != .default_)) return false;
    const module = graph.getModule(switch (target.kind) {
        .entry_point => |info| info.module,
        else => return false,
    }) orelse return false;
    if (module.wrap_kind.isWrapped() or @import("runtime_helpers.zig").splitExportsMode(module, options.output_exports) == .named) return false;
    return cjsDepDefaultOnly(allocator, graph, target);
}

fn cjsDepDefaultOnly(allocator: std.mem.Allocator, graph: *const ModuleGraph, dep_chunk: *const Chunk) bool {
    // (#4587 [6]) entry_point(비-import-call) 판정은 depChunkModuleIndex 로 단일화.
    const mod_idx = depChunkModuleIndex(dep_chunk) orelse return false;
    const m = graph.getModule(mod_idx) orelse return false;
    var has_default = false;
    for (m.export_bindings) |eb| {
        if (eb.kind != .re_export_star and std.mem.eql(u8, eb.exported_name, "default")) {
            has_default = true;
            break;
        }
    }
    if (!has_default) return false;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(allocator);
    seen.put(allocator, @backingInt(mod_idx), {}) catch return false;
    return !moduleHasAnyNamedExport(allocator, graph, m, &seen);
}

/// cross-chunk export 의 **provider 측 로컬명**(이 청크에 선언된 실제 식별자, 전역 public 의
/// RHS). owner 모듈 `mi` 가 export `name` 을 어떤 로컬로 들고 있는지 해석한다.
/// - namespace re-export(`export * as X`)는 로컬 심볼이 elided 라 canonical 이 빗나간다 → 청크에
///   materialize 된 shared ns 객체 변수(`ensureSharedNsVar`)가 곧 X 의 실제 값(#3321 후속).
/// - 일반 export 는 canonical rename, 없으면 getExportLocalName(권위 소스)의 비예약어 local
///   (`export { _x as renamed }` 의 `_x`). 예약어 local 은 bare 참조 불가 → null.
/// 못 찾으면 null(호출부가 다른 owner 또는 export 명 fallback 으로 진행). single-owner·collision
/// 양 경로 공용 — 분리돼 있던 단순 해석/full 해석을 하나로 통일.
/// 모듈이 ESM-wrap + top-level await 인가. 그 `init_X()` 호출은 `await` 를 요구하므로 비-async
/// 컨텍스트에선 낼 수 없다: reg_split factory·dev_split factory 는 함수라 top-level await 불가,
/// CJS-format 청크도 top-level await 불가. 세 entry-invoke 지점이 공유해 드리프트를 막는다
/// (각 지점의 컨텍스트별 await-합법성 게이트는 호출부에 남는다 — ESM-format 청크만 허용).
fn isTlaEsmModule(m: anytype) bool {
    return m.wrap_kind == .esm and m.uses_top_level_await;
}

/// (#4120) owner 모듈이 CJS-wrapped 면 cross-chunk export `name` 은 런타임 interop 멤버라 진짜
/// 로컬 바인딩이 없다. provider 청크에 `var <global> = <interop>;` 을 materialize 해 cross-chunk
/// 소비자가 일반 식별자로 import 하게 한다(metadata 의 per-importer preamble 은 #4120 가드로 억제).
/// interop RHS 는 Linker.cjsInteropAccessExpr 로 통합(entry/dynamic buildFinalExports 와 동일 형태).
/// `export {}` *전* 에 1회 emit. require_X 는 모듈 본문에서 이미 정의(var 호이스팅 + memoize).
fn writeCjsInteropMaterialize(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    linker: *Linker,
    owner: *const Module,
    name: []const u8,
    global: []const u8,
    minify: bool,
) !void {
    // `computeCrossChunkLinks` hands out the wrapper instead when the readers do not agree.
    const interop = linker.sharedCjsInterop(owner, name) orelse return error.InvalidCrossChunkExport;
    const rhs = try linker.cjsInteropAccessExpr(allocator, owner, name, interop);
    defer allocator.free(rhs);
    try out.appendSlice(allocator, "var ");
    try out.appendSlice(allocator, global);
    try out.appendSlice(allocator, if (minify) "=" else " = ");
    try out.appendSlice(allocator, rhs);
    try out.appendSlice(allocator, if (minify) ";" else ";\n");
}

pub fn emitChunks(
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    options: *const EmitOptions,
    linker: ?*Linker,
) ![]OutputFile {
    return emitChunksImpl(null, allocator, graph, chunk_graph, options, linker, null);
}

pub fn emitChunksWithIo(
    io: std.Io,
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    options: *const EmitOptions,
    linker: ?*Linker,
) ![]OutputFile {
    return emitChunksImpl(io, allocator, graph, chunk_graph, options, linker, null);
}

/// A synchronous transformation supplied by the application. The callback
/// borrows the output, notes what it changes for the source map, and returns an owned
/// replacement or null to keep it.
pub const HostTransform = struct {
    pub const Output = enum { bundle, entry_chunk, chunk };

    context: *const anyopaque,
    rewrite: *const fn (*const anyopaque, std.mem.Allocator, []const u8, Output, *text_moves.TextEdits) anyerror!?[]const u8,
};

pub fn emitChunksWithHost(
    io: std.Io,
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    options: *const EmitOptions,
    linker: ?*Linker,
    host: ?HostTransform,
) ![]OutputFile {
    return emitChunksImpl(io, allocator, graph, chunk_graph, options, linker, host);
}

fn putCompilerLiteral(map: *std.AutoHashMapUnmanaged(u32, []const u8), allocator: std.mem.Allocator, raw: u32, owned: []const u8) !void {
    errdefer allocator.free(owned);
    const slot = try map.getOrPut(allocator, raw);
    if (slot.found_existing) return error.InvalidPmNamespaceCallsite;
    slot.value_ptr.* = owned;
}

fn sortedChunkIndices(allocator: std.mem.Allocator, chunk_graph: *const ChunkGraph) ![]usize {
    const sorted_indices = try allocator.alloc(usize, chunk_graph.chunkCount());
    for (sorted_indices, 0..) |*index, i| index.* = i;
    const SortCtx = struct {
        chunks: []const Chunk,
        fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            const ca = ctx.chunks[a];
            const cb = ctx.chunks[b];
            // 엔트리 청크 우선
            const a_is_entry: u1 = if (ca.isEntryPoint()) 0 else 1;
            const b_is_entry: u1 = if (cb.isEntryPoint()) 0 else 1;
            if (a_is_entry != b_is_entry) return a_is_entry < b_is_entry;
            // 같은 종류 내에서는 exec_order 순
            return ca.exec_order < cb.exec_order;
        }
    };
    std.mem.sort(usize, sorted_indices, SortCtx{ .chunks = chunk_graph.chunks.items }, SortCtx.lessThan);
    return sorted_indices;
}

// A facade is an output artifact, not a second source module or chunk.
// The shallow chunk view changes only physical filenames; source assignment,
// cross-chunk provider receipts and ModuleIndex/ChunkIndex stay unchanged.
const FacadeGuard = struct {
    target: SymbolID,
    owner: @import("../graph/module.zig").SemanticOwnerToken,
    chunk_index: ChunkIndex,
    public_key: []const u8,
};

const RawFacadeKeys = struct {
    public_keys: []const []const u8 = &.{},
    external_reexports: []const []const u8 = &.{},

    fn deinit(self: RawFacadeKeys, allocator: std.mem.Allocator) void {
        for (self.public_keys) |key| allocator.free(key);
        allocator.free(self.public_keys);
        for (self.external_reexports) |specifier| allocator.free(specifier);
        allocator.free(self.external_reexports);
    }
};

/// Public-key closure follows only constructor-captured parser reexport edges.
/// These strings are Node-CJS lexical metadata, never source SymbolId selectors.
fn collectRawFacadeKeys(allocator: std.mem.Allocator, graph: *const ModuleGraph, source: ModuleIndex) !RawFacadeKeys {
    var pending: std.ArrayListUnmanaged(ModuleIndex) = .empty;
    defer pending.deinit(allocator);
    var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer visited.deinit(allocator);
    var keys: std.StringHashMapUnmanaged(void) = .empty;
    defer keys.deinit(allocator);
    var owned: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (owned.items) |key| allocator.free(key);
        owned.deinit(allocator);
    }
    var externals: std.StringHashMapUnmanaged(void) = .empty;
    defer externals.deinit(allocator);
    var external_names: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (external_names.items) |specifier| allocator.free(specifier);
        external_names.deinit(allocator);
    }
    try pending.append(allocator, source);
    while (pending.pop()) |index| {
        const seen = try visited.getOrPut(allocator, index.toU32());
        if (seen.found_existing) continue;
        const owner = graph.getModule(index) orelse return error.InvalidPublicEntryFacadeOwner;
        const registry = owner.cjs_public_facade_keys orelse {
            if (owner.exports_kind == .commonjs) return error.InvalidPublicEntryFacadeOwner;
            continue;
        };
        try registry.validate(owner);
        for (registry.direct_keys) |key| {
            if (std.mem.eql(u8, key.value, "default")) continue;
            const entry = try keys.getOrPut(allocator, key.value);
            if (entry.found_existing) continue;
            const copy = try allocator.dupe(u8, key.value);
            errdefer allocator.free(copy);
            try owned.append(allocator, copy);
        }
        for (registry.reexports) |edge| {
            var selected: ?*const types.ImportRecord = null;
            for (owner.import_records) |*record| {
                if (record.kind != .require or record.source_node != edge.source_node) continue;
                if (selected != null) return error.InvalidPublicEntryFacadeOwner;
                selected = record;
            }
            const record = selected orelse return error.InvalidPublicEntryFacadeOwner;
            if (record.is_external) {
                const name = record.externalName();
                const entry = try externals.getOrPut(allocator, name);
                if (!entry.found_existing) {
                    const copy = try allocator.dupe(u8, name);
                    errdefer allocator.free(copy);
                    try external_names.append(allocator, copy);
                }
                continue;
            }
            // A missing target does not invent a module or expose transport keys.
            if (record.resolved.isNone()) return error.InvalidPublicEntryFacadeOwner;
            try pending.append(allocator, record.resolved);
        }
    }
    const public_keys = try owned.toOwnedSlice(allocator);
    errdefer {
        for (public_keys) |key| allocator.free(key);
        allocator.free(public_keys);
    }
    return .{ .public_keys = public_keys, .external_reexports = try external_names.toOwnedSlice(allocator) };
}

const PublicEntryFacade = struct {
    module_index: ModuleIndex,
    chunk_index: ChunkIndex,
    init_identity: SymbolID,
    owner_token: @import("../graph/module.zig").SemanticOwnerToken,
    public_path: []const u8,
    implementation_path: []const u8,
    init_key: []const u8,
    projection: union(enum) {
        esm_default: struct {
            namespace_identity: SymbolID,
            namespace_key: []const u8,
            awaited: bool,
            guard: ?FacadeGuard = null,
        },
        // The callable is the actual source CommonJS wrapper, not an ESM
        // namespace synthesized for a primitive or frozen public value.
        // Decoded public data, never selectors of source binding identities.
        cjs_result: RawFacadeKeys,
    },

    fn isAwaited(self: PublicEntryFacade) bool {
        return switch (self.projection) {
            .esm_default => |esm| esm.awaited,
            .cjs_result => false,
        };
    }

    fn entryGuard(self: PublicEntryFacade) ?FacadeGuard {
        return switch (self.projection) {
            .esm_default => |esm| esm.guard,
            .cjs_result => null,
        };
    }

    fn checkedOwner(self: PublicEntryFacade, graph: *const ModuleGraph, chunk_graph: *const ChunkGraph) !*const Module {
        const owner = graph.getModule(self.module_index) orelse return error.InvalidPublicEntryFacadeOwner;
        const semantic = owner.semantic orelse return error.InvalidPublicEntryFacadeOwner;
        if (self.owner_token == .unassigned or semantic.owner_token != self.owner_token or owner.index != self.module_index or
            @backingInt(owner.index) >= chunk_graph.module_to_chunk.len or !owner.is_entry_point or
            chunk_graph.getModuleChunk(owner.index) != self.chunk_index)
            return error.InvalidPublicEntryFacadeOwner;
        const index = @backingInt(self.chunk_index);
        if (index >= chunk_graph.chunks.items.len) return error.InvalidPublicEntryFacadeOwner;
        const chunk = &chunk_graph.chunks.items[index];
        if (chunk.index != self.chunk_index or chunk.modules.items.len != 1 or chunk.modules.items[0] != owner.index)
            return error.InvalidPublicEntryFacadeOwner;
        switch (self.projection) {
            .esm_default => |esm| {
                if (owner.wrap_kind != .esm or owner.in_async_cone != esm.awaited or
                    !((try owner.esmInitSymbol()).eql(self.init_identity)) or
                    !((try owner.esmNamespaceSymbol()).eql(esm.namespace_identity)) or
                    !std.mem.eql(u8, try owner.esmWrapperName(esm.namespace_identity, null), esm.namespace_key) or
                    !std.mem.eql(u8, try owner.esmWrapperName(self.init_identity, null), self.init_key))
                    return error.InvalidPublicEntryFacadeOwner;
            },
            .cjs_result => |raw| {
                const id = owner.require_symbol orelse return error.InvalidPublicEntryFacadeOwner;
                const index_in_owner = @backingInt(id);
                if (owner.wrap_kind != .cjs or owner.in_async_cone or
                    !self.init_identity.eql(SymbolID.make(owner.index, index_in_owner)) or
                    index_in_owner >= semantic.symbols.items.len or
                    semantic.symbols.items[index_in_owner].synthetic_kind != .cjs_require or
                    !std.mem.eql(u8, owner.getRequireName(null) orelse return error.InvalidPublicEntryFacadeOwner, self.init_key))
                    return error.InvalidPublicEntryFacadeOwner;
                const expected_keys = try collectRawFacadeKeys(chunk_graph.allocator, graph, owner.index);
                defer expected_keys.deinit(chunk_graph.allocator);
                if (raw.public_keys.len != expected_keys.public_keys.len or raw.external_reexports.len != expected_keys.external_reexports.len) return error.InvalidPublicEntryFacadeOwner;
                for (raw.external_reexports, expected_keys.external_reexports) |actual, expected| {
                    if (!std.mem.eql(u8, actual, expected)) return error.InvalidPublicEntryFacadeOwner;
                }
                for (raw.public_keys, expected_keys.public_keys) |actual, expected| {
                    if (!std.mem.eql(u8, actual, expected)) return error.InvalidPublicEntryFacadeOwner;
                }
            },
        }
        if (self.entryGuard()) |guard| {
            if (self.isAwaited() or !(try @import("runtime/runtime_entry_guard_ast.zig").exactBinding(graph)).eql(guard.target)) return error.InvalidPublicEntryFacadeOwner;
            const provider = graph.getModule(guard.target.module) orelse return error.InvalidPublicEntryFacadeOwner;
            const guard_index = @backingInt(guard.chunk_index);
            if (guard_index >= chunk_graph.chunks.items.len) return error.InvalidPublicEntryFacadeOwner;
            const guard_chunk = &chunk_graph.chunks.items[guard_index];
            if (guard_chunk.index != guard.chunk_index or guard_chunk.modules.items.len != 1 or guard_chunk.modules.items[0] != provider.index)
                return error.InvalidPublicEntryFacadeOwner;
            if (provider.semantic == null or provider.semantic.?.owner_token != guard.owner or
                chunk_graph.getModuleChunk(provider.index) != guard.chunk_index or provider.export_bindings.len != 1)
                return error.InvalidPublicEntryFacadeOwner;
            const key = try @import("../symbol/public_export_key.zig").fromSyntax(chunk_graph.allocator, provider.export_bindings[0].exported_name);
            defer key.deinit(chunk_graph.allocator);
            if (!std.mem.eql(u8, key.text, guard.public_key)) return error.InvalidPublicEntryFacadeOwner;
        }
        return owner;
    }

    fn deinit(self: PublicEntryFacade, allocator: std.mem.Allocator) void {
        allocator.free(self.public_path);
        allocator.free(self.implementation_path);
        switch (self.projection) {
            .esm_default => |esm| allocator.free(esm.namespace_key),
            .cjs_result => |raw| raw.deinit(allocator),
        }
        allocator.free(self.init_key);
        if (self.entryGuard()) |guard| allocator.free(guard.public_key);
    }
};

fn makePublicEntryFacadeOutput(allocator: std.mem.Allocator, facade: PublicEntryFacade, source_owner: *const Module, implementation_path: []const u8, guard_implementation_path: ?[]const u8) !OutputFile {
    const relative = try computeRelativePath(allocator, std.fs.path.dirname(facade.public_path) orelse "", implementation_path, "");
    defer allocator.free(relative);
    const quoted_path = try std.json.Stringify.valueAlloc(allocator, relative, .{});
    defer allocator.free(quoted_path);
    const quoted_init = try std.json.Stringify.valueAlloc(allocator, facade.init_key, .{});
    defer allocator.free(quoted_init);
    const raw_code = switch (facade.projection) {
        .cjs_result => |raw| blk: {
            var body: std.ArrayListUnmanaged(u8) = .empty;
            errdefer body.deinit(allocator);
            try body.print(allocator, "module.exports=(0,require({s})[{s}])();\n", .{ quoted_path, quoted_init });
            for (raw.public_keys) |key| {
                const quoted_key = try std.json.Stringify.valueAlloc(allocator, key, .{});
                defer allocator.free(quoted_key);
                // Node's lexical CJS discovery sees source public properties;
                // the annotation must never execute or mutate frozen values.
                try body.print(allocator, "0&&(module.exports[{s}]=0);\n", .{quoted_key});
            }
            for (raw.external_reexports) |specifier| {
                const quoted = try std.json.Stringify.valueAlloc(allocator, specifier, .{});
                defer allocator.free(quoted);
                try body.print(allocator, "0&&(module.exports=require({s}));\n", .{quoted});
            }
            break :blk try body.toOwnedSlice(allocator);
        },
        .esm_default => |esm| blk: {
            const quoted_namespace = try std.json.Stringify.valueAlloc(allocator, esm.namespace_key, .{});
            defer allocator.free(quoted_namespace);
            var bootstrap: std.ArrayListUnmanaged(u8) = .empty;
            defer bootstrap.deinit(allocator);
            if (!esm.awaited) {
                if (esm.guard) |guard| {
                    const guard_path = guard_implementation_path orelse return error.InvalidPublicEntryFacadeOwner;
                    const guard_relative = try computeRelativePath(allocator, std.fs.path.dirname(facade.public_path) orelse "", guard_path, "");
                    defer allocator.free(guard_relative);
                    const quoted_guard_path = try std.json.Stringify.valueAlloc(allocator, guard_relative, .{});
                    defer allocator.free(quoted_guard_path);
                    const quoted_guard_key = try std.json.Stringify.valueAlloc(allocator, guard.public_key, .{});
                    defer allocator.free(quoted_guard_key);
                    try bootstrap.print(allocator, "require({s})[{s}](implementation[{s}]);", .{ quoted_guard_path, quoted_guard_key, quoted_init });
                } else try bootstrap.print(allocator, "(0,implementation[{s}])();", .{quoted_init});
            }
            break :blk if (esm.awaited)
                try std.fmt.allocPrint(allocator, "module.exports=require({s}).then(function(namespace){{return namespace[\"default\"];}});\n", .{quoted_path})
            else
                try std.fmt.allocPrint(allocator, "module.exports=(function(implementation){{{s}return implementation[{s}][\"default\"];}})(require({s}));\n", .{ bootstrap.items, quoted_namespace, quoted_path });
        },
    };
    defer allocator.free(raw_code);
    const program = try @import("compiler_output_program.zig").Program.create(allocator, raw_code);
    errdefer program.destroy();
    const body = try program.emit(allocator);
    defer allocator.free(body);
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(allocator);
    var banner: ?[]const u8 = null;
    try parent.appendHashbang(&file, allocator, source_owner, &banner);
    try file.appendSlice(allocator, body);
    const code = try file.toOwnedSlice(allocator);
    errdefer allocator.free(code);
    const path = try allocator.dupe(u8, facade.public_path);
    errdefer allocator.free(path);
    const source_path = try allocator.dupe(u8, source_owner.path);
    errdefer allocator.free(source_path);
    const imports = try allocator.alloc([]const u8, if (facade.entryGuard() != null) 2 else 1);
    errdefer allocator.free(imports);
    imports[0] = try allocator.dupe(u8, implementation_path);
    errdefer allocator.free(imports[0]);
    if (facade.entryGuard() != null) imports[1] = try allocator.dupe(u8, guard_implementation_path orelse return error.InvalidPublicEntryFacadeOwner);
    errdefer if (facade.entryGuard() != null) allocator.free(imports[1]);
    const raw_keys: []const []const u8 = switch (facade.projection) {
        .cjs_result => |raw| raw.public_keys,
        .esm_default => &.{},
    };
    const exports = try allocator.alloc([]const u8, raw_keys.len + 1);
    var filled_exports: usize = 0;
    errdefer {
        for (exports[0..filled_exports]) |key| allocator.free(key);
        allocator.free(exports);
    }
    exports[0] = try allocator.dupe(u8, "default");
    filled_exports = 1;
    for (raw_keys) |key| {
        exports[filled_exports] = try allocator.dupe(u8, key);
        filled_exports += 1;
    }
    return .{
        .path = path,
        .contents = code,
        .compiler_output_program = program,
        .imports = imports,
        .exports = exports,
        .public_entry_facade = .{ .module_index = facade.module_index, .implementation_chunk = facade.chunk_index, .source_path = source_path },
    };
}

fn hasSinglePublicDefault(linker: *Linker, owner: *const Module) !bool {
    var owned: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (owned.items) |item| linker.allocator.free(item);
        owned.deinit(linker.allocator);
    }
    const entries = (try linker.buildFinalExports(true, owner.index.toU32(), owner.export_bindings, &owned)) orelse return false;
    defer linker.allocator.free(entries);
    return entries.len == 1 and !try @import("entry_exports.zig").needsCjsEntryDescriptors(linker.allocator, entries, .auto);
}

/// Actual post-shake public-facade bootstrap demand owns the existing builtin
/// guard export, even though PM has no source bootstrap-call artifact module.
pub fn needsPreservedDefaultFacadeGuard(graph: *const ModuleGraph, linker: *Linker, options: anytype, shaker: ?*const Reachability) !bool {
    if (!options.preserve_modules or options.format != .cjs or options.output_exports != .auto or !options.entry_error_guard) return false;
    var modules = graph.modulesIterator();
    while (modules.next()) |owner| {
        if (shaker) |s| if (!s.isIncluded(owner.index.toU32())) continue;
        if (!owner.is_entry_point or owner.wrap_kind != .esm or owner.in_async_cone or !owner.shouldGuard(true)) continue;
        if (try hasSinglePublicDefault(linker, owner)) return true;
    }
    return false;
}

const PlannedPmGeneratorPath = struct {
    chunk_index: ChunkIndex,
    path: []const u8,
};

/// Fold aliases of the generated ASCII helper name, including Unicode simple
/// folds such as long s and Kelvin. This is an output-path reservation key,
/// not a Source spelling or a general filesystem Unicode canonicalization.
fn physicalPathKey(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const key = try std.fs.path.resolve(allocator, &.{path});
    errdefer allocator.free(key);
    var equivalents: std.ArrayList(u32) = .empty;
    defer equivalents.deinit(allocator);
    var read: usize = 0;
    var written: usize = 0;
    while (read < key.len) {
        if (key[read] < 0x80) {
            key[written] = std.ascii.toLower(key[read]);
            read += 1;
            written += 1;
            continue;
        }
        const decoded = @import("../../../lexer/unicode.zig").decodeUtf8(key[read..]);
        equivalents.clearRetainingCapacity();
        try @import("../../../regexp/iu_case_fold.zig").appendEquivalents(decoded.codepoint, &equivalents, allocator);
        var ascii: ?u8 = null;
        for (equivalents.items) |equivalent| if (equivalent < 0x80) {
            const lower = std.ascii.toLower(@as(u8, @intCast(equivalent)));
            if (ascii == null or lower < ascii.?) ascii = lower;
        };
        if (ascii) |folded| {
            key[written] = folded;
            written += 1;
        } else {
            // Preserve other UTF-8 and even an invalid filename byte rather
            // than inventing a new path or rejecting a previously valid one.
            std.mem.copyForwards(u8, key[written..][0..decoded.len], key[read..][0..decoded.len]);
            written += decoded.len;
        }
        read += decoded.len;
    }
    return if (written == key.len) key else try allocator.realloc(key, written);
}

fn physicalPathReserved(allocator: std.mem.Allocator, paths: *const std.StringHashMapUnmanaged(void), path: []const u8) !bool {
    const key = try physicalPathKey(allocator, path);
    defer allocator.free(key);
    return paths.contains(key);
}

fn reservePhysicalPath(allocator: std.mem.Allocator, paths: *std.StringHashMapUnmanaged(void), path: []const u8) !void {
    const key = try physicalPathKey(allocator, path);
    defer allocator.free(key);
    var part: []const u8 = key;
    while (true) {
        if (!paths.contains(part)) {
            const owned = try allocator.dupe(u8, part);
            errdefer allocator.free(owned);
            try paths.put(allocator, owned, {});
        }
        // A helper file cannot replace a Source output's parent directory,
        // including one which happens to end with the output extension.
        const parent_dir = std.fs.path.dirname(part) orelse break;
        if (parent_dir.len == 0 or std.mem.eql(u8, parent_dir, part)) break;
        part = parent_dir;
    }
}

fn reservePhysicalModulePath(allocator: std.mem.Allocator, paths: *std.StringHashMapUnmanaged(void), path: []const u8, source_maps: bool) !void {
    try reservePhysicalPath(allocator, paths, path);
    if (source_maps) {
        const map = try std.fmt.allocPrint(allocator, "{s}.map", .{path});
        defer allocator.free(map);
        try reservePhysicalPath(allocator, paths, map);
    }
}

/// Only the actual shared-generator producer may relocate its physical file.
/// Source filenames and graph identities remain unchanged. The same chunk view
/// then owns the path used by imports, maps, metadata and final artifact output.
fn planPmGeneratorPath(
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    options: *const EmitOptions,
    facades: []const PublicEntryFacade,
) !?PlannedPmGeneratorPath {
    if (!options.preserve_modules or options.format != .cjs or graph.pm_generator_builtin == null) return null;
    const identity = try @import("runtime/pm_generator_builtin.zig").exact(graph);
    const index = chunk_graph.getModuleChunk(identity.module);
    // An unused helper can disappear when final admission retains the existing
    // backend. There is then no emitted helper path to reserve or relocate.
    if (index.isNone()) return null;
    const helper = chunk_graph.getChunk(index);
    if (helper.index != index or helper.modules.items.len != 1 or helper.modules.items[0] != identity.module)
        return error.InvalidPmGeneratorChunk;

    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var names = reserved.keyIterator();
        while (names.next()) |name| allocator.free(name.*);
        reserved.deinit(allocator);
    }
    var current: std.ArrayListUnmanaged(u8) = .empty;
    defer current.deinit(allocator);
    for (chunk_graph.chunks.items) |*chunk| {
        if (chunk.index == index or chunk.modules.items.len == 0) continue;
        try appendChunkOutputPath(chunk, &current, allocator, options);
        try reservePhysicalModulePath(allocator, &reserved, current.items, options.sourcemap.enable);
    }
    for (facades) |facade| {
        try reservePhysicalModulePath(allocator, &reserved, facade.public_path, options.sourcemap.enable);
        try reservePhysicalModulePath(allocator, &reserved, facade.implementation_path, options.sourcemap.enable);
    }
    try appendChunkOutputPath(helper, &current, allocator, options);
    const helper_map = if (options.sourcemap.enable) try std.fmt.allocPrint(allocator, "{s}.map", .{current.items}) else null;
    defer if (helper_map) |map| allocator.free(map);
    if (!try physicalPathReserved(allocator, &reserved, current.items) and
        (helper_map == null or !try physicalPathReserved(allocator, &reserved, helper_map.?))) return null;

    // Reserve literal paths, rather than hash placeholders whose final value
    // might collide with a real Source filename. Each occupied candidate has
    // at least one reserved path, so reserved.count()+1 candidates suffice.
    const requested_ext = options.out_extension_js orelse ".js";
    const ext = if (std.mem.endsWith(u8, current.items, requested_ext)) requested_ext else std.fs.path.extension(current.items);
    const stem = current.items[0 .. current.items.len - ext.len];
    var ordinal: usize = 1;
    while (ordinal <= reserved.count() + 1) : (ordinal += 1) {
        const candidate = try std.fmt.allocPrint(allocator, "{s}-{d}{s}", .{ stem, ordinal, ext });
        errdefer allocator.free(candidate);
        const candidate_map = if (options.sourcemap.enable) try std.fmt.allocPrint(allocator, "{s}.map", .{candidate}) else null;
        defer if (candidate_map) |map| allocator.free(map);
        if (!try physicalPathReserved(allocator, &reserved, candidate) and
            (candidate_map == null or !try physicalPathReserved(allocator, &reserved, candidate_map.?)))
            return .{ .chunk_index = index, .path = candidate };
        allocator.free(candidate);
    }
    return error.PmGeneratorPathReservationFailed;
}

test "PM shared generator output reservations keep Unicode ASCII aliases and directories distinct" {
    const a = std.testing.allocator;
    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var names = reserved.keyIterator();
        while (names.next()) |name| a.free(name.*);
        reserved.deinit(a);
    }
    try reservePhysicalModulePath(a, &reserved, "./nested/../runtime-generator.cj\u{17f}/user.cjs", true);
    try std.testing.expect(try physicalPathReserved(a, &reserved, "RUNTIME-GENERATOR.CJS"));
    try std.testing.expect(try physicalPathReserved(a, &reserved, "runtime-generator.cjs/user.cjs.map"));
    try std.testing.expect(!try physicalPathReserved(a, &reserved, "runtime-generator-1.cjs"));
    try reservePhysicalModulePath(a, &reserved, "runtime-generator.\u{212a}js/user.kjs", false);
    try std.testing.expect(try physicalPathReserved(a, &reserved, "runtime-generator.kjs"));
    try std.testing.expect(!try physicalPathReserved(a, &reserved, "runtime-generator-1.kjs"));
}

/// For a file without a source map or anything that has to stay as it is.
fn applyTextOptionsToFile(allocator: std.mem.Allocator, graph: *const ModuleGraph, options: *const EmitOptions, file: *OutputFile) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena.allocator(), file.contents);
    if (try parent.applyTextOptions(arena.allocator(), arena.allocator(), graph, options, &text, 0) == null) return;
    const contents = try allocator.dupe(u8, text.items);
    allocator.free(file.contents);
    file.contents = contents;
}

fn emitChunksImpl(
    io: ?std.Io,
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    options: *const EmitOptions,
    linker: ?*Linker,
    host: ?HostTransform,
) ![]OutputFile {
    if (linker) |l| if (l.graph != graph) return error.InvalidChunkGraphOwner;
    if (chunk_graph.reachability) |view| try view.validateOwner(graph);
    var facades: std.ArrayListUnmanaged(PublicEntryFacade) = .empty;
    defer {
        for (facades.items) |facade| facade.deinit(allocator);
        facades.deinit(allocator);
    }
    if (options.preserve_modules and options.format == .cjs) {
        const l = linker orelse return error.MissingPublicEntryFacadeLinker;
        for (chunk_graph.chunks.items) |*chunk| {
            const source = preserveModulesWrapperChunk(chunk, graph, options) orelse continue;
            const owner = graph.getModule(source) orelse return error.InvalidPublicEntryFacadeOwner;
            if (!owner.is_entry_point or !owner.wrap_kind.isWrapped()) continue;
            const raw_cjs = owner.wrap_kind == .cjs;
            if (!raw_cjs and options.output_exports != .auto) continue;
            if (chunk.modules.items.len != 1 or chunk.modules.items[0] != source or
                chunk_graph.getModuleChunk(source) != chunk.index)
                return error.InvalidPublicEntryFacadeOwner;
            if (!raw_cjs and !try hasSinglePublicDefault(l, owner)) continue;
            const semantic = owner.semantic orelse return error.InvalidPublicEntryFacadeOwner;
            if (semantic.owner_token == .unassigned) return error.InvalidPublicEntryFacadeOwner;
            const init_identity = if (raw_cjs)
                SymbolID.make(owner.index, @backingInt(owner.require_symbol orelse return error.InvalidPublicEntryFacadeOwner))
            else
                try owner.esmInitSymbol();
            const namespace_identity = if (raw_cjs) null else try owner.esmNamespaceSymbol();
            const namespace_key = if (namespace_identity) |id| try allocator.dupe(u8, try owner.esmWrapperName(id, null)) else null;
            errdefer if (namespace_key) |key| allocator.free(key);
            const init_key = try allocator.dupe(u8, if (raw_cjs)
                owner.getRequireName(null) orelse return error.InvalidPublicEntryFacadeOwner
            else
                try owner.esmWrapperName(init_identity, null));
            errdefer allocator.free(init_key);
            var guard: ?FacadeGuard = null;
            if (!raw_cjs and !owner.in_async_cone and owner.shouldGuard(options.entry_error_guard)) {
                const target = try @import("runtime/runtime_entry_guard_ast.zig").exactBinding(graph);
                const provider = graph.getModule(target.module) orelse return error.InvalidPublicEntryFacadeOwner;
                if (provider.semantic == null or provider.export_bindings.len != 1) return error.InvalidPublicEntryFacadeOwner;
                const provider_chunk = chunk_graph.getModuleChunk(provider.index);
                if (provider_chunk.isNone()) return error.InvalidPublicEntryFacadeOwner;
                const key = try @import("../symbol/public_export_key.zig").fromSyntax(allocator, provider.export_bindings[0].exported_name);
                defer key.deinit(allocator);
                guard = .{ .target = target, .owner = provider.semantic.?.owner_token, .chunk_index = provider_chunk, .public_key = try allocator.dupe(u8, key.text) };
            }
            errdefer if (guard) |proof| allocator.free(proof.public_key);
            const public_path = if (chunk.explicit_file_name) |path|
                try allocator.dupe(u8, path)
            else
                try computePreserveModulesPath(allocator, chunk.rel_dir orelse return error.InvalidPublicEntryFacadeOwner, options.out_extension_js orelse ".js");
            errdefer allocator.free(public_path);
            // Use the existing generated-chunk naming/hash allocator without
            // creating a second entry role or changing source chunk ownership.
            var naming_view = chunk.*;
            naming_view.explicit_file_name = null;
            naming_view.name_dir = null;
            var naming_options = options.*;
            naming_options.entry_names = options.chunk_names;
            var stem: std.ArrayListUnmanaged(u8) = .empty;
            defer stem.deinit(allocator);
            try chunkPlaceholderStem(&naming_view, &stem, allocator, &naming_options);
            const implementation_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ stem.items, options.out_extension_js orelse ".js" });
            errdefer allocator.free(implementation_path);
            const raw_keys = if (raw_cjs) try collectRawFacadeKeys(allocator, graph, source) else null;
            errdefer if (raw_keys) |keys| keys.deinit(allocator);
            try facades.append(allocator, .{
                .module_index = source,
                .chunk_index = chunk.index,
                .init_identity = init_identity,
                .owner_token = semantic.owner_token,
                .public_path = public_path,
                .implementation_path = implementation_path,
                .init_key = init_key,
                .projection = if (raw_cjs) .{ .cjs_result = raw_keys.? } else .{ .esm_default = .{
                    .namespace_identity = namespace_identity.?,
                    .namespace_key = namespace_key.?,
                    .awaited = owner.in_async_cone,
                    .guard = guard,
                } },
            });
        }
    }
    const generator_path = try planPmGeneratorPath(allocator, graph, chunk_graph, options, facades.items);
    defer if (generator_path) |planned| allocator.free(planned.path);
    if (facades.items.len == 0 and generator_path == null)
        return emitChunksWithoutFacades(io, allocator, graph, chunk_graph, options, linker, &.{}, host);

    const chunks = try allocator.dupe(Chunk, chunk_graph.chunks.items);
    defer allocator.free(chunks);
    var view = chunk_graph.*;
    view.chunks = .empty;
    view.chunks.items = chunks;
    view.chunks.capacity = chunks.len;
    for (facades.items) |facade| {
        const index = @backingInt(facade.chunk_index);
        if (index >= chunks.len or chunks[index].index != facade.chunk_index) return error.InvalidPublicEntryFacadeOwner;
        chunks[index].explicit_file_name = facade.implementation_path;
    }
    if (generator_path) |planned| {
        const index = @backingInt(planned.chunk_index);
        if (index >= chunks.len or chunks[index].index != planned.chunk_index) return error.InvalidPmGeneratorChunk;
        chunks[index].explicit_file_name = planned.path;
    }
    const body_outputs = try emitChunksWithoutFacades(io, allocator, graph, &view, options, linker, facades.items, host);
    var outputs: std.ArrayList(OutputFile) = .empty;
    errdefer {
        for (outputs.items) |output| output.deinit(allocator);
        outputs.deinit(allocator);
    }
    outputs.appendSlice(allocator, body_outputs) catch |err| {
        for (body_outputs) |output| output.deinit(allocator);
        allocator.free(body_outputs);
        return err;
    };
    allocator.free(body_outputs);
    const sorted = try sortedChunkIndices(allocator, &view);
    defer allocator.free(sorted);
    for (facades.items) |facade| {
        const owner = try facade.checkedOwner(graph, chunk_graph);
        // Match the actual chunk emission order, not filenames or source names.
        var ordinal: usize = 0;
        var body: ?*const OutputFile = null;
        for (sorted) |ci| {
            if (chunkRestrictSkip(&chunks[ci], ci, options.restrict_to_chunk)) continue;
            if (chunks[ci].index == facade.chunk_index) {
                if (ordinal >= outputs.items.len) return error.InvalidPublicEntryFacadeOwner;
                body = &outputs.items[ordinal];
                break;
            }
            ordinal += 1;
        }
        const implementation = body orelse continue;
        var guard_path: ?[]const u8 = null;
        if (facade.entryGuard()) |guard| {
            var guard_ordinal: usize = 0;
            for (sorted) |ci| {
                if (chunkRestrictSkip(&chunks[ci], ci, options.restrict_to_chunk)) continue;
                if (chunks[ci].index == guard.chunk_index) {
                    if (guard_ordinal >= outputs.items.len) return error.InvalidPublicEntryFacadeOwner;
                    guard_path = outputs.items[guard_ordinal].path;
                    break;
                }
                guard_ordinal += 1;
            }
            if (guard_path == null) return error.InvalidPublicEntryFacadeOwner;
        }
        var facade_output = try makePublicEntryFacadeOutput(allocator, facade, owner, implementation.path, guard_path);
        errdefer facade_output.deinit(allocator);
        try applyTextOptionsToFile(allocator, graph, options, &facade_output);
        try outputs.append(allocator, facade_output);
    }
    return outputs.toOwnedSlice(allocator);
}

fn emitChunksWithoutFacades(
    io: ?std.Io,
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    incoming_options: *const EmitOptions,
    linker: ?*Linker,
    facades: []const PublicEntryFacade,
    host: ?HostTransform,
) ![]OutputFile {
    // Workers are emitted at the output root. Resolve each URL relative to the
    // final physical source chunk, including custom name patterns and facades.
    var worker_arena = std.heap.ArenaAllocator.init(allocator);
    defer worker_arena.deinit();
    const worker_alloc = worker_arena.allocator();
    var relocated: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged([]const u8)) = .empty;
    var physical_options = incoming_options.*;
    if (incoming_options.worker_map_per_module) |maps| {
        var modules = graph.modulesIterator();
        while (maps.count() != 0) {
            const module = modules.next() orelse break;
            const source = maps.getPtr(module.path) orelse continue;
            const index = chunk_graph.getModuleChunk(module.index);
            if (index == .none) continue;
            var path: std.ArrayList(u8) = .empty;
            try appendChunkOutputPath(chunk_graph.getChunk(index), &path, worker_alloc, incoming_options);
            const directory = std.fs.path.dirname(path.items) orelse "";
            var map: std.StringHashMapUnmanaged([]const u8) = .empty;
            var targets = source.iterator();
            while (targets.next()) |target| {
                const url = target.value_ptr.*;
                const relative = if (css_scanner.isRelativeUrl(url)) try computeRelativePath(worker_alloc, directory, url, "") else url;
                try map.put(worker_alloc, target.key_ptr.*, relative);
            }
            try relocated.put(worker_alloc, module.path, map);
        }
        physical_options.worker_map_per_module = &relocated;
    }
    const options = &physical_options;
    // 청크 경계 해석 방식별 허용 포맷(RFC_CJS_IIFE_CODE_SPLITTING.md):
    // - ESM: 네이티브 import().
    // - CJS: P3-A=preserve-modules(모듈 1:1), P3-B=splitting(네이티브 require, §4.3).
    // - IIFE: P3-B PR3=splitting(런타임 레지스트리 `__zntc_*` + `<script>`
    //   로더, §4.1/§4.3). preserve-modules+IIFE 는 미지원.
    // - UMD/AMD: 아직 미지원(레지스트리 부트스트랩 상이 — 후속).
    if (options.format != .esm) {
        const cjs_ok = options.format == .cjs;
        // iife/umd/amd 모두 동일 레지스트리 기계(PR3) + entry 만 보편 wrapper
        // (umd/amd, PR4). preserve-modules 와는 비호환.
        const reg_ok = options.format.isWrappedFormat() and !options.preserve_modules;
        if (!cjs_ok and !reg_ok) {
            return if (options.preserve_modules)
                error.PreserveModulesRequiresESM
            else
                error.CodeSplittingRequiresESM;
        }
    }

    var rename_facts: Linker.ChunkRenameFacts = .{};
    // splitting / manualChunks 모드에서도 namespace import 의 object literal 을
    // referrer 모듈 self-preamble 이 아닌 정의자 청크 preamble 로 분리해야 entry
    // 청크에 vendor 코드가 누출되지 않음. `use_shared_ns_preamble = true` 면
    // finalizeNamespaceData 가 referrer 측 object_literal 을 빈 문자열로 두고,
    // linker 의 ns_shared_inline_cache 에 정의자 mod_idx + 실 object_literal 저장
    // — 청크 emit 시 정의자 모듈이 속한 청크 preamble 에서 inline.
    if (linker) |l| {
        @constCast(l).use_shared_ns_preamble = true;
        @constCast(l).ns_preamble_chunked = true;
        @constCast(l).namespace_members.clear(l.allocator);
        try l.prepareChunkInteropNamesIfNeeded(&rename_facts);
        try @constCast(l).prepareHmrRuntimeInternalNames();
        try @constCast(l).prepareCjsRuntimeName();
        try @constCast(l).prepareToBinaryRuntimeName();
        try @constCast(l).prepareEsmRuntimeName();
    }
    const hmr_runtime_names = if (options.dev_mode) blk: {
        if (linker) |l| break :blk try l.hmrRuntimeInternalNames();
        break :blk rt_names.HmrRuntimeInternalNames{};
    } else rt_names.HmrRuntimeInternalNames{};

    var outputs: std.ArrayList(OutputFile) = .empty;
    errdefer {
        for (outputs.items) |o| o.deinit(allocator);
        outputs.deinit(allocator);
    }

    // ESM evaluates dependencies before the entry body. Make the startup script
    // the first *dependency*, once per module realm, including preserveModules.
    var startup: ?OutputFile = null;
    defer if (startup) |file| file.deinit(allocator);
    if (options.format == .esm and options.polyfills.len != 0 and options.restrict_to_chunk == null) {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        try parent.appendPolyfills(&bytes, allocator, options, null);
        _ = try parent.applyTextOptions(worker_alloc, allocator, graph, options, &bytes, 0);
        var hash: [HASH_PLACEHOLDER_LEN]u8 = undefined;
        contentHash(bytes.items, &hash);
        const path = try std.fmt.allocPrint(allocator, "polyfills-{s}{s}", .{ hash, options.out_extension_js orelse ".js" });
        errdefer allocator.free(path);
        startup = .{ .path = path, .contents = try bytes.toOwnedSlice(allocator) };
    }

    var physical_imports_by_chunk: PhysicalImportsByChunk = .empty;
    defer {
        var values = physical_imports_by_chunk.valueIterator();
        while (values.next()) |imports| allocator.free(imports.*);
        physical_imports_by_chunk.deinit(allocator);
    }

    // 통합(non-split) 경로와 동일하게 statement-level export DCE 를 splitting 경로에도
    // 적용한다. `generateChunks` 는 shaker 로 *모듈 단위* 포함 여부만 거르므로,
    // 포함된 모듈 안의 미사용 export(예: 사용 안 한 `export function`) 와 그 종속
    // top-level 선언은 emit 까지 살아남는다. 그 미사용 export 가 모듈 단위로 이미
    // 제거된 cross-module import(예: default import)를 참조하면 `X is not defined`
    // 런타임 크래시가 난다. chunk_graph.reachability와 per-module used_export_names
    // 를 emitModule 에 전달해 emitter.zig 의 statement_shaker 게이트를 활성화한다.
    const shaker: ?*const Reachability = chunk_graph.reachability;
    const used_names_by_modidx: []const UsedNamesEntry = if (shaker) |s|
        try collectUsedNames(allocator, io, .{ .split = .{ .chunks = chunk_graph, .only = options.restrict_to_chunk, .for_emit = true } }, graph, s)
    else
        &.{};
    defer {
        for (used_names_by_modidx) |un| allocator.free(un.names);
        allocator.free(used_names_by_modidx);
    }

    // 청크를 exec_order 순으로 정렬하여 결정론적 출력 순서 보장.
    // 엔트리 청크가 먼저, 공통 청크가 나중에 오도록 정렬한다.
    const sorted_indices = try sortedChunkIndices(allocator, chunk_graph);
    defer allocator.free(sorted_indices);

    // IIFE splitting(P3-B PR3): 런타임 레지스트리 활성화. 안정 모듈 ID 의
    // root = preserve_modules_root ?? 모든 entry-point 청크 모듈 절대경로의
    // 공통 조상(module_id, 결정적). 루프 1회 전 계산해 모든 청크가 공유.
    const wrapper_mode = wrapper_edge.Mode.select(options.format, options.preserve_modules, options.dev_mode and graph.lazy_compilation);
    const reg_split = wrapper_mode.isRegistry();
    var iife_id_root: ?[]const u8 = null;
    defer if (iife_id_root) |r| allocator.free(r);
    if (reg_split) {
        if (options.preserve_modules_root) |r| {
            iife_id_root = try allocator.dupe(u8, r);
        } else {
            var entry_paths: std.ArrayList([]const u8) = .empty;
            defer entry_paths.deinit(allocator);
            for (chunk_graph.chunks.items) |*c| {
                switch (c.kind) {
                    .entry_point => |info| {
                        if (graph.getModule(info.module)) |m|
                            try entry_paths.append(allocator, m.path);
                    },
                    .common, .manual => {},
                }
            }
            iife_id_root = try module_id.commonAncestorDir(allocator, entry_paths.items);
        }
    }

    // 청크 레지스트리 ID 캐시(chunkidx→id). self-register 키·cross-chunk
    // `__zntc_require`·동적 import 가 같은 청크 ID 를 여러 번 요구 →
    // 빌드당 1회 채워 borrow(없으면 O(chunks²) alloc). 끝에서 일괄 해제.
    var reg_ids: [][]const u8 = &.{};
    defer {
        for (reg_ids) |id| allocator.free(id);
        if (reg_ids.len > 0) allocator.free(reg_ids);
    }
    // iife_split_factory 만 다른 EmitOptions — 빌드당 1회(모듈 루프 밖).
    var iife_emit_opts: EmitOptions = undefined;
    if (reg_split) {
        reg_ids = try allocator.alloc([]const u8, chunk_graph.chunkCount());
        for (chunk_graph.chunks.items, 0..) |*c, i|
            reg_ids[i] = try chunkRegistryId(allocator, c, graph, iife_id_root, options);
        iife_emit_opts = options.*;
        iife_emit_opts.iife_split_factory = true;
    }

    const HolderReservations = @import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations;
    var program_names: ?HolderReservations.ProgramNames = if (linker) |l| (if (graph.native_async_module_members.count() == 0)
        try .init(allocator, io, l)
    else
        null) else null;
    defer if (program_names) |*names| names.deinit();
    const emission: ChunkEmission = .{
        .io = io,
        .allocator = allocator,
        .graph = graph,
        .chunk_graph = chunk_graph,
        .options = options,
        .iife_emit_opts = &iife_emit_opts,
        .facades = facades,
        .startup = startup,
        .wrapper_mode = wrapper_mode,
        .reg_ids = reg_ids,
        .hmr_runtime_names = hmr_runtime_names,
        .shaker = shaker,
        .used_names_by_modidx = used_names_by_modidx,
        .program_names = if (program_names) |*names| names else null,
    };
    try outputs.ensureUnusedCapacity(allocator, sorted_indices.len);
    try physical_imports_by_chunk.ensureUnusedCapacity(allocator, @intCast(sorted_indices.len));
    const prepared = if (linker) |l| try emission.emitOnThreads(sorted_indices, l, &rename_facts) else null;
    defer if (prepared) |slots| ChunkEmission.freeSlots(allocator, slots);
    for (sorted_indices, 0..) |ci, position| {
        // PR-3b-i: restrict_to_chunk 면 그 청크 하나만 emit(force — lazy seed skip 우회).
        // 아니면 정상 skip predicate(emit 루프 ↔ resolveContentHashes 동일해야 outputs↔
        // sorted_indices 정렬 유지). 비워진 청크 + PR-3a-ii lazy seed 제외.
        if (chunkRestrictSkip(&chunk_graph.chunks.items[ci], ci, options.restrict_to_chunk)) continue;
        const ready = if (prepared) |slots| try slots[position].take(linker.?) else null;
        const emitted = ready orelse try emission.emit(ci, linker, &rename_facts);
        // The map owns the imports and `outputs` the file. Nothing can fail in between.
        outputs.appendAssumeCapacity(emitted.file);
        if (emitted.physical_imports) |imports| physical_imports_by_chunk.putAssumeCapacity(ci, imports);
    }

    // 2패스: content hash 계산 및 placeholder 치환.
    // 각 청크의 content에서 placeholder를 찾아 content hash로 교체한다.
    // esbuild도 동일한 2패스 접근을 사용 (placeholder → content hash).
    try resolveContentHashes(allocator, outputs.items, sorted_indices, chunk_graph, options.restrict_to_chunk, &physical_imports_by_chunk, options.chunk_css_sheets, graph, options.entry_name_salt, host, options.metafile);

    // sourcemap finalize: hash 치환 후 final filename 으로 builder generate.
    // mode 별 분기 (lazy / eager / inline_) 는 finalize 안에서 처리.
    if (options.line_limit > 0) try limitLines(allocator, outputs.items, options.line_limit, options.metafile);
    if (options.sourcemap.enable) {
        const workers = if (io != null and graph.max_threads != 1) graph.runtime.parallelism(graph.max_threads) else 1;
        try finalizeChunkSourceMapsWithIo(io, workers, allocator, outputs.items, options.sourcemap);
    }

    if (startup) |file| {
        try outputs.append(allocator, file);
        startup = null;
    }
    return outputs.toOwnedSlice(allocator);
}

/// How many chunks tests have got from `ChunkEmission.emitOnThreads`. Writing them again looks the same.
pub var chunks_from_threads: if (builtin.is_test) std.atomic.Value(usize) else void = if (builtin.is_test) .init(0) else {};

/// What all chunks of one output have in common. Nothing in it changes while they are written.
const ChunkEmission = struct {
    io: ?std.Io,
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    options: *const EmitOptions,
    /// Only set for the formats that register their chunks.
    iife_emit_opts: *const EmitOptions,
    facades: []const PublicEntryFacade,
    startup: ?OutputFile,
    wrapper_mode: wrapper_edge.Mode,
    reg_ids: []const []const u8,
    hmr_runtime_names: rt_names.HmrRuntimeInternalNames,
    shaker: ?*const Reachability,
    used_names_by_modidx: []const UsedNamesEntry,
    program_names: ?*const HolderReservations.ProgramNames,

    const HolderReservations = @import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations;

    const Emitted = struct {
        file: OutputFile,
        /// Set when the file imports more than the chunk graph says.
        physical_imports: ?[]const ChunkIndex = null,
    };

    /// A chunk that a thread has written, in the order of the output. Null is left to the caller.
    const Slot = struct {
        emitted: ?Emitted = null,
        diagnostics: []const types.BundlerDiagnostic = &.{},

        /// Hands over the file, and what was found while it was written.
        fn take(self: *Slot, linker: *Linker) !?Emitted {
            const emitted = self.emitted orelse return null;
            try linker.fatal_diagnostics.appendSlice(linker.allocator, self.diagnostics);
            linker.allocator.free(self.diagnostics);
            self.* = .{};
            return emitted;
        }
    };

    fn freeSlots(allocator: std.mem.Allocator, slots: []Slot) void {
        for (slots) |slot| {
            if (slot.emitted) |emitted| {
                emitted.file.deinit(allocator);
                if (emitted.physical_imports) |imports| allocator.free(imports);
            }
            for (slot.diagnostics) |diagnostic| allocator.free(diagnostic.message);
            allocator.free(slot.diagnostics);
        }
        allocator.free(slots);
    }

    /// Whether nothing in a chunk depends on the names in the one before it. Other outputs add symbols to
    /// modules, have files that depend on each other, or choose the names of helpers before all others.
    fn hasOwnNames(self: *const ChunkEmission) bool {
        const options = self.options;
        return options.format == .esm and options.platform != .node and
            !options.dev_mode and !options.preserve_modules and !self.graph.lazy_compilation and
            self.facades.len == 0 and self.program_names != null;
    }

    /// Whether nothing but the linker changes while a chunk is written. A report is filled in the order
    /// of the chunks.
    fn canUseThreads(self: *const ChunkEmission, linker: *const Linker) bool {
        const options = self.options;
        const graph = self.graph;
        return self.hasOwnNames() and self.io != null and graph.max_threads != 1 and
            options.restrict_to_chunk == null and options.metafile == null and
            linker.mangle_report == null and linker.mf_static_remotes == null and
            graph.runtime.trace.categories == 0;
    }

    /// The names in a chunk do not depend on those in another one, so each thread chooses them in a linker
    /// of its own. Returns null when the chunks have to be written one after the other. That is also the
    /// answer to every failure: the caller runs into it again and reports it as always.
    fn emitOnThreads(self: *const ChunkEmission, order: []const usize, linker: *Linker, facts: *const Linker.ChunkRenameFacts) !?[]Slot {
        const allocator = self.allocator;
        const graph = self.graph;
        if (order.len < 2 or !self.canUseThreads(linker)) return null;

        var jobs: std.ArrayList(Job) = .empty;
        defer jobs.deinit(allocator);
        var total: usize = 0;
        for (order, 0..) |ci, position| {
            const chunk = &self.chunk_graph.chunks.items[ci];
            if (chunkRestrictSkip(chunk, ci, null)) continue;
            var weight: usize = 0;
            for (chunk.modules.items) |index| weight += moduleWeight(graph, index);
            total += weight;
            try jobs.append(allocator, .{ .position = position, .weight = weight });
        }
        const parallelism = graph.runtime.parallelism(graph.max_threads);
        // The caller splits a chunk by its modules when it would take one thread much longer than the
        // others need for the rest.
        const limit = total / @max(1, @min(parallelism, max_chunk_workers)) * 2;
        var kept: usize = 0;
        for (jobs.items) |job| if (job.weight <= limit) {
            jobs.items[kept] = job;
            kept += 1;
        };
        jobs.shrinkRetainingCapacity(kept);
        const workers = @min(parallelism, max_chunk_workers, jobs.items.len);
        if (workers < 2) return null;
        std.mem.sort(Job, jobs.items, {}, Job.before);

        const slots = try allocator.alloc(Slot, order.len);
        @memset(slots, .{});
        errdefer freeSlots(allocator, slots);
        var run: Run = .{ .emission = self, .linker = linker, .facts = facts, .order = order, .jobs = jobs.items, .slots = slots };
        var group: std.Io.Group = .init;
        for (1..workers) |_| group.async(self.io.?, Run.work, .{&run});
        run.work();
        group.await(self.io.?) catch run.failed.store(true, .monotonic);
        if (run.failed.load(.monotonic)) {
            freeSlots(allocator, slots);
            return null;
        }
        if (builtin.is_test) _ = chunks_from_threads.fetchAdd(jobs.items.len, .monotonic);
        return slots;
    }

    const max_chunk_workers = 12;

    const Job = struct {
        position: usize,
        weight: usize,

        /// The heaviest first: a late one would leave the other threads without work.
        fn before(_: void, a: Job, b: Job) bool {
            return if (a.weight != b.weight) a.weight > b.weight else a.position < b.position;
        }
    };

    const Run = struct {
        emission: *const ChunkEmission,
        linker: *const Linker,
        facts: *const Linker.ChunkRenameFacts,
        order: []const usize,
        jobs: []const Job,
        slots: []Slot,
        next: std.atomic.Value(usize) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),

        fn work(self: *Run) void {
            var fork = self.linker.forkForChunks();
            defer fork.deinitFork();
            var facts = self.facts.*;
            while (!self.failed.load(.monotonic)) {
                const index = self.next.fetchAdd(1, .monotonic);
                if (index >= self.jobs.len) return;
                const position = self.jobs[index].position;
                self.emitInto(&self.slots[position], self.order[position], &fork, &facts) catch {
                    self.failed.store(true, .monotonic);
                };
            }
        }

        fn emitInto(self: *Run, slot: *Slot, ci: usize, fork: *Linker, facts: *Linker.ChunkRenameFacts) !void {
            slot.emitted = try self.emission.emit(ci, fork, facts);
            slot.diagnostics = try fork.fatal_diagnostics.toOwnedSlice(fork.allocator);
        }
    };

    fn emit(self: *const ChunkEmission, ci: usize, linker: ?*Linker, rename_facts: *Linker.ChunkRenameFacts) !Emitted {
        // A fork writes the modules of its chunk itself, the other threads have chunks of their own.
        const io = if (linker != null and linker.?.is_fork) null else self.io;
        const allocator = self.allocator;
        const graph = self.graph;
        const module_count = graph.moduleCount();
        const chunk_graph = self.chunk_graph;
        const options = self.options;
        const iife_emit_opts = self.iife_emit_opts;
        const facades = self.facades;
        const startup = self.startup;
        const wrapper_mode = self.wrapper_mode;
        const reg_split = wrapper_mode.isRegistry();
        const reg_ids = self.reg_ids;
        const hmr_runtime_names = self.hmr_runtime_names;
        const shaker = self.shaker;
        const used_names_by_modidx = self.used_names_by_modidx;
        const program_names = self.program_names;
        // Which chunk came before differs from thread to thread. With one thread the names are the same.
        if (linker) |l| if (self.hasOwnNames()) try l.forgetChunkNames();

        const chunk = &chunk_graph.chunks.items[ci];
        if (synchronousChunkEmitEligible(options) and chunk.modules.items.len == 1) if (linker) |active| {
            const source = graph.getModule(chunk.modules.items[0]) orelse return error.InvalidSynchronousModuleChunk;
            if (try @import("runtime/pm_cjs_module_plan.zig").contains(graph, source)) {
                var physical_imports: PhysicalChunkImports = .{};
                defer physical_imports.deinit(allocator);
                var file = try emitSynchronousPmChunk(allocator, graph, chunk_graph, chunk, options, active, rename_facts, &physical_imports, hashbangOwner(graph, chunk, facades));
                errdefer file.deinit(allocator);
                return .{ .file = file, .physical_imports = try physical_imports.order.toOwnedSlice(allocator) };
            }
        };
        const provider_edges = try allocator.dupe(chunk_mod.CrossChunkSym, chunk.exports_to_bindings.items);
        defer allocator.free(provider_edges);
        std.mem.sort(chunk_mod.CrossChunkSym, provider_edges, {}, struct {
            fn less(_: void, a: chunk_mod.CrossChunkSym, b: chunk_mod.CrossChunkSym) bool {
                if (a.canonical_module != b.canonical_module) return a.canonical_module < b.canonical_module;
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);

        var physical_imports: ?[]const ChunkIndex = null;
        errdefer if (physical_imports) |imports| allocator.free(imports);
        var chunk_output: std.ArrayList(u8) = .empty;
        var compiler_snippets: std.ArrayListUnmanaged(*@import("compiler_output_program.zig").Program) = .empty;
        defer {
            for (compiler_snippets.items) |program| program.destroy();
            compiler_snippets.deinit(allocator);
        }

        var initialized_namespaces: std.AutoHashMapUnmanaged(SymbolID, void) = .empty;
        defer initialized_namespaces.deinit(allocator);
        errdefer chunk_output.deinit(allocator);

        // dev+split per-module HMR code (RFC_LAZY_DEV_MODULE_HMR PR-1):
        // dev_mode and collect_module_codes 일 때 이 청크 내 각 모듈의 wrap 된 HMR code 를
        // 모은다. 성공 시 OutputFile.module_dev_codes 로 소유권 이전(toOwnedSlice). 그 전까지
        // errdefer 가 부분 수집분을 해제. 비-dev 면 빈 채로 남아 append 시 null.
        const collect_dev_codes = options.dev_mode and options.collect_module_codes;
        var chunk_dev_codes: std.ArrayList(types.ModuleDevCode) = .empty;
        var passed: @import("passed_exports.zig").PassedExports = .{ .allocator = allocator, .graph = graph };
        defer passed.deinit();
        // 단일 errdefer 블록 — freeItems(항목 메모리) 후 deinit(백킹 slice) 순서.
        // 두 개의 errdefer 로 나누면 LIFO 실행으로 deinit 가 백킹을 먼저 해제한 뒤
        // freeItems 가 해제된 배열을 순회 → use-after-free.
        errdefer {
            types.ModuleDevCode.freeItems(chunk_dev_codes.items, allocator);
            chunk_dev_codes.deinit(allocator);
        }

        // chunk 별 sourcemap builder. eager 경로는 stack alloc 으로 zero-overhead.
        // lazy 경로는 chunk 끝에서 heap 으로 이관되어 OutputFile.sourcemap_builder
        // 로 caller 에 전달 — 그때는 본 함수의 defer 가 deinit 을 skip 한다.
        var chunk_sm: ?SourceMap.SourceMapBuilder = if (options.sourcemap.enable) blk: {
            var sm = SourceMap.SourceMapBuilder.init(allocator);
            sm.source_root = options.sourcemap.source_root orelse "";
            sm.sources_content = options.sourcemap.sources_content;
            break :blk sm;
        } else null;
        var chunk_sm_moved = false;
        defer if (!chunk_sm_moved) {
            if (chunk_sm) |*sm| sm.deinit();
        };

        // RSC: 디렉티브가 파일 첫 문장이어야 React/Next가 인식.
        var hoisted_directives: std.ArrayList(u8) = .empty;
        defer hoisted_directives.deinit(allocator);
        var moved_mappings: text_moves.MovedMappings = .{ .allocator = allocator };
        defer moved_mappings.deinit();
        var banner_js = options.banner_js;
        var intro_js = options.intro_js;
        const prefix_js = if (banner_js == null and !reg_split) &intro_js else &banner_js;
        try parent.appendHashbang(&chunk_output, allocator, hashbangOwner(graph, chunk, facades), prefix_js);
        const directive_start = chunk_output.items.len;

        // A preserve-modules file has its own strictness boundary. Preserve
        // the source program's strictness outside its initialization wrapper,
        // where exported function declarations are created.
        var strict_scope = false;
        if (options.preserve_modules and options.format == .cjs and chunk.modules.items.len == 1) {
            if (graph.getModule(chunk.modules.items[0])) |module| {
                if (module.semantic) |sem| {
                    if (sem.scopes.len > 0 and sem.scopes[0].is_strict) {
                        try chunk_output.appendSlice(allocator, if (options.quotes == .single) "'use strict';\n" else "\"use strict\";\n");
                        strict_scope = true;
                    }
                }
            }
        }
        // The function of a registered chunk contains no polyfills, a CommonJS file does.
        const has_scripts = !reg_split and options.polyfills.len != 0;
        const chunk_is_strict = !options.preserve_modules and try chunkStrictness(allocator, graph, chunk.modules.items, options.format, has_scripts) == .whole;
        strict_scope = strict_scope or chunk_is_strict;
        if (chunk_is_strict and !reg_split) try chunk_output.appendSlice(allocator, if (options.quotes == .single) "'use strict';\n" else strict_output.DIRECTIVE);

        // 출력 확장자 (cross-chunk import 경로 + 파일명에 공용)
        const ext = options.out_extension_js orelse ".js";
        const chunk_is_user_entry = switch (chunk.kind) {
            .entry_point => |info| !info.is_dynamic,
            .common, .manual => false,
        };
        // RFC_LAZY_DEV_MODULE_HMR PR-2: dev_split(=dev+code_splitting+lazy)의 reg(IIFE/UMD/AMD)
        // 청크는 글로벌 __zntc_modules 등록 prelude + wrapped 모듈 init 트리거를 받는다.
        // bundler.zig:1622 / finalize.zig 의 dev_split 게이트와 같은 의미(여기선 reg_split 한정).
        const dev_split_chunk = wrapper_mode == .dev_registry;

        // banner 삽입 (각 청크 출력 앞)
        if (banner_js) |banner| {
            try chunk_output.appendSlice(allocator, banner);
            try chunk_output.append(allocator, '\n');
        }
        var body_start = chunk_output.items.len;
        // intro: reg_split(IIFE/UMD/AMD self-register factory)면 factory IIFE 안 첫 줄로 옮겨
        // 모듈 본문이 closure scope 로 접근 + chunk 별 module-scope 중복 redeclare 회피. 그 외
        // (preserve_modules / cjs / esm) 는 기존 위치(banner 다음, wrapper 밖) 유지.
        if (!reg_split) {
            if (intro_js) |intro| {
                try chunk_output.appendSlice(allocator, intro);
                try chunk_output.append(allocator, '\n');
            }
        }

        if (chunk_is_user_entry and options.polyfills.len != 0 and
            (graph.getModule(chunk.kind.entry_point.module) orelse return error.InvalidEntryModule).is_entry_point)
        {
            if (startup) |file| {
                var importer: std.ArrayList(u8) = .empty;
                defer importer.deinit(allocator);
                try appendChunkOutputPath(chunk, &importer, allocator, options);
                const relative = try computeRelativePath(allocator, std.fs.path.dirname(importer.items) orelse "", file.path, "");
                defer allocator.free(relative);
                const quoted = try quoteChunkPath(allocator, relative);
                defer allocator.free(quoted);
                try chunk_output.print(allocator, "import {s};\n", .{quoted});
            } else if (options.format != .esm) {
                try parent.appendPolyfills(&chunk_output, allocator, options, null);
            }
        }

        // IIFE splitting(P3-B PR3): 레지스트리 활성화 + self-register factory.
        // 순서: [banner/intro] → [entry: public_path + 해석 계층] →
        //   [factory prefix] → [CSS/runtime-helpers/모듈본문/cross-chunk
        //   exports — 모두 factory 안] → [factory suffix] → [entry: bootstrap].
        // prefix 를 여기서(모듈 루프 전) eager emit → sourcemap 모듈
        // 시작 위치가 자연히 정확(insertSlice 회피, RFC §6 IIFE 스파이크
        // 검증 모델: 자기설치형 register + entry 전용 해석 계층).
        if (reg_split) {
            const id = reg_ids[ci]; // borrow (빌드-1회 캐시)
            const min = options.minify_whitespace;

            if (chunk_is_user_entry) {
                // UMD/AMD(PR4): entry 청크를 보편 wrapper 로 감싼다. factory()
                // 반환값(= bootstrap 의 `return __zntc_require(entryId)`)을
                // CJS module.exports / AMD define / global root.X 로 노출.
                // prologue 를 여기서(모듈 루프 전, eager)
                // emit → 소스맵 base offset 자연 정확(PR3 eager-prefix 모델).
                // 비-entry 청크·iife 는 wrapper 없음(기존). externals 는 split
                // 에서 wrapper 시그니처에 미연결(빈 리스트, 문서화 한계).
                if (options.format == .umd or options.format == .amd)
                    try format_wrapper.emitFormatPrologue(&chunk_output, allocator, options.format, options.global_name, "", &.{}, &.{}, &.{}, false);
                // public_path 는 동적 청크 <script> src 접두사(런타임). 결정적
                // JSON 문자열(따옴표/역슬래시/개행 이스케이프).
                try chunk_output.appendSlice(allocator, "globalThis.__zntc_public_path=");
                try parent.appendJsStringLiteral(allocator, &chunk_output, options.public_path);
                try chunk_output.appendSlice(allocator, if (min) ";" else ";\n");
                // 해석 계층(__zntc_require + 브라우저 <script> 로더), 멱등.
                // Classic targets (including Hermes) must parse the loader too;
                // their DOM/Worker paths do not need a native import-expression fallback.
                try rt.appendZntcResolveBrowser(&chunk_output, allocator, min, !options.unsupported.async_await);
            }
            // self-register factory prefix (모든 청크). 본문·exports 가 안에.
            // ⚠ federation_emit.zig(P1-3)가 `({"<reg_id>"` 부분문자열로 expose
            // 청크를 식별 — 이 prefix 형태 변경 시 동반 수정 필요.
            try chunk_output.appendSlice(allocator, "(function(g){");
            // reg_split intro: factory IIFE 안 첫 줄 — closure scope 로 모듈 본문 접근 가능.
            if (options.intro_js) |intro| {
                try chunk_output.appendSlice(allocator, intro);
                try chunk_output.append(allocator, '\n');
            }
            try chunk_output.appendSlice(allocator, rt.ZNTC_REGISTER_INSTALL);
            try chunk_output.appendSlice(allocator, "({\"");
            try chunk_output.appendSlice(allocator, id);
            try chunk_output.appendSlice(allocator, if (min)
                "\":function(exports,module,require){"
            else
                "\": function(exports, module, require) {\n");
            if (chunk_is_strict) try chunk_output.appendSlice(allocator, strict_output.DIRECTIVE);
        }

        // CSS 코드스플리팅. ESM: 부르는 쪽이 시트를 기다린다. 그 밖: 청크가 자기 CSS 를 <link> 로 넣는다.
        if (options.chunk_css_hrefs) |hrefs| {
            if (options.format == .esm) {
                try appendCssLoading(allocator, &chunk_output, graph, chunk_graph, chunk, options);
            } else if (ci < hrefs.len) {
                if (hrefs[ci]) |path| try appendCssLinkPrologue(allocator, &chunk_output, path, options.dev_mode);
            }
        }

        // 청크별 런타임 헬퍼 주입
        var chunk_interop_emitted = false;
        try emitChunkRuntimeHelpers(&chunk_output, allocator, chunk, graph, linker, options, rename_facts, &chunk_interop_emitted);

        // dev_split (RFC_LAZY_DEV_MODULE_HMR PR-2): 글로벌 __zntc_modules 등록 prelude.
        // emitChunkRuntimeHelpers 가 청크-로컬 __esm/__commonJS 를 정의한 *직후* 에 주입돼야
        // wrap 이 그 orig 를 캡처. entry 청크 = HMR_RUNTIME(register+core 전부, apply_update
        // 등 머신러리 1회), 비-entry(shared/dynamic) = HMR_CHUNK_REGISTER(글로벌 등록만).
        // 글로벌(__zntc_g.__zntc_modules ||)이라 청크 평가 순서 무관 → cross-chunk hot-replace.
        // reg_split(IIFE/UMD/AMD) 만: ESM 출력은 청크가 native import 라 등록 모델 비대상.
        if (dev_split_chunk) {
            const cjs_factory_name = if (linker) |l|
                try l.cjsFactoryRuntimeName()
            else if (options.minify_whitespace)
                rt.NAMES.CJS_FACTORY_MIN
            else
                "__commonJS";
            const esm_factory_name = if (linker) |l|
                try l.esmFactoryRuntimeName()
            else if (options.minify_whitespace)
                rt.NAMES.ESM_FACTORY_MIN
            else
                "__esm";
            if (chunk_is_user_entry) {
                const helper_names = if (linker) |l|
                    try l.currentEsmInteropRuntimeNames()
                else
                    rt_names.defaultEsmInteropRuntimeNames(options.minify_whitespace);
                try rt.appendHmrRuntimeWithInternalNames(&chunk_output, allocator, options.minify_whitespace, cjs_factory_name, esm_factory_name, helper_names, hmr_runtime_names);
            } else {
                try rt.appendHmrChunkRegisterWithInternalNames(&chunk_output, allocator, cjs_factory_name, esm_factory_name, hmr_runtime_names);
            }
        }

        // ESM external imports (#1962): keep their original prologue position,
        // but emit them only after computeRenamesForModules below. Generated
        // helper imports read exact linker-selected local names, and preserve-
        // modules computes those names per chunk.
        const external_imports_pos = chunk_output.items.len;

        // 이 청크의 정의자 모듈에 속한 namespace object literal 만 inline.
        // referrer 청크가 자기 self-preamble 에 inline 하던 동작 (entry 에 vendor
        // 코드 누출) 을 정의자 청크 preamble 로 옮긴다.
        //
        // (#4502) **생성은 아래 `computeRenamesForModules` 뒤로 미룬다.** ns 객체 getter 본문은
        // 이 청크에 선언이 있는 심볼이면 그 청크의 *확정된* chunk-local 이름을 써야 하는데,
        // 여기(rename 전)선 아직 미확정이다 — 이전엔 그 대리물로 cross-chunk 전역 공개명을
        // 썼고, 그 이름은 정작 이 청크 안엔 선언이 없어 ReferenceError 였다. 텍스트가 들어갈
        // **위치만** 기억해 두고 나중에 `insertSlice` 로 꽂는다 (출력 순서는 종전과 동일 —
        // sourcemap 의 모듈 시작 위치는 이 insert 이후에 계산되므로 영향 없음).
        var ns_preamble_pos: ?usize = if (linker) |l|
            (if (l.use_shared_ns_preamble) chunk_output.items.len else null)
        else
            null;

        // 크로스 청크 import deconfliction:
        // 여러 청크에서 같은 이름의 심볼을 import할 때 충돌 방지.
        // 1단계: 모든 청크로부터의 import 이름 출현 횟수 카운트
        // 2단계: 중복 이름은 `import { x as x$2 }` 형태로 alias 부여
        // (#4572) 이 청크 소비자-로컬 import 이름 오버라이드 맵을 리셋(직전 청크 잔재 제거).
        if (linker) |l| l.clearConsumerImportLocal();
        // (#4576) 선언되는 소비자-로컬은 항상 **binding**(crossChunkBindingName)이다 — export 명이
        // 아니라. 동명 export(특히 `export default`, key=`default`≠binding)면 여러 dep 이 같은 로컬을
        // 선언해 SyntaxError. 올바른 해소는 esbuild/rollup 리네이머처럼 **이미 쓰인 이름 집합**으로
        // 유일 이름을 발급하는 것 — per-binding 카운터는 다른 binding 의 자연 `$N` 이름(또는 사용자
        // 심볼 `foo$2`)과 충돌해 전역 유일성을 못 지킨다(#4576 리뷰 [0][1]).
        //   · natural_bindings: imports_from 의 모든 binding 이름 집합. dedup 이름 발급 시 다른 binding
        //     의 자연명을 침범하지 않도록 skip 판정에 쓴다([0]).
        //   · used_locals: 이 청크에 실제 선언된 로컬명. has_global(전역명 고정)/lazy 는 이름을 못 바꾸니
        //     **먼저** 예약해, 비-global 로컬이 그 이름과 충돌하면 deconflict 되게 한다([1] 순서-의존).
        var holder_reservations: HolderReservations = .init(allocator);
        defer holder_reservations.deinit();
        if (program_names) |names| try holder_reservations.seedChunk(linker.?, names) else if (linker) |l| try holder_reservations.seed(l);
        var natural_bindings: std.StringHashMapUnmanaged(void) = .empty;
        defer natural_bindings.deinit(allocator);
        var used_locals: std.StringHashMapUnmanaged(void) = .empty;
        defer used_locals.deinit(allocator);
        for (chunk.cross_chunk_imports.items) |dep_chunk_idx| {
            const dep_ci = @backingInt(dep_chunk_idx);
            const syms = chunk.imports_from.get(dep_ci) orelse continue;
            for (syms.items) |sym| {
                const b = try crossChunkBindingName(linker, sym);
                try natural_bindings.put(allocator, b, {});
                const hg = if (linker) |l| l.getCrossChunkGlobalName(sym.canonical_module, sym.name) != null else false;
                if (hg) try used_locals.put(allocator, b, {});
            }
        }

        // alias 문자열을 임시 저장 (defer free)
        var alias_strs: std.ArrayList([]const u8) = .empty;
        defer {
            for (alias_strs.items) |s| allocator.free(s);
            alias_strs.deinit(allocator);
        }

        // CJS 청크 경계 결합을 ESM import 대신 `const {x}=require("...")` /
        // `require("...")` 로 (export 측은 P3-A=모듈별 exports.x / P3-B=Edit 3
        // 의 cross-chunk exports.x). 내부 모듈 본문은 호이스팅 그대로.
        // - pm_cjs (P3-A): preserve-modules+cjs, resolved_path=상대경로
        // - cjs_split (P3-B): cjs+splitting, resolved_path=청크 stem
        //   (둘 다 Node 네이티브 require 가 정적 string 으로 해석).
        const pm_cjs = options.preserve_modules and options.format == .cjs;
        const importer_identity = if (chunk.modules.items.len != 0)
            (graph.getModule(chunk.modules.items[0]) orelse return error.InvalidCrossChunkExport).path
        else
            options.output_filename;
        var pm_async_import_depth: usize = 0;
        const pm_protocol_owner: ?ModuleIndex = if (pm_cjs and chunk.modules.items.len == 1) blk: {
            const owner = graph.getModule(chunk.modules.items[0]) orelse break :blk null;
            break :blk if (owner.wrap_kind == .esm and owner.in_async_cone) owner.index else null;
        } else null;
        const pm_sync_facade_owner: ?ModuleIndex = blk: {
            for (facades) |facade| if (facade.chunk_index == chunk.index and !facade.isAwaited()) break :blk facade.module_index;
            break :blk null;
        };
        const pm_instantiation_owner: ?ModuleIndex = if (pm_protocol_owner != null) pm_protocol_owner else pm_sync_facade_owner;
        const pm_readiness = if (pm_protocol_owner != null)
            try readinessHelperExpression(allocator, graph, chunk_graph, chunk, options, linker orelse return error.MissingTlaReadinessHelper, reg_ids)
        else
            null;
        defer if (pm_readiness) |value| allocator.free(value);
        var pm_definition_pos = chunk_output.items.len;
        var pm_definition_code: std.ArrayListUnmanaged(u8) = .empty;
        defer pm_definition_code.deinit(allocator);
        var pm_dependency_states: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            for (pm_dependency_states.items) |value| allocator.free(value);
            pm_dependency_states.deinit(allocator);
        }
        var split_async_import_depth: usize = 0;
        const split_assign_host = options.format != .cjs or !chunk_is_user_entry or options.output_exports != .none;
        var split_bridge_entries: std.ArrayList(LinkingMetadata.FinalExportEntry) = .empty;
        defer split_bridge_entries.deinit(allocator);
        const cjs_split = options.format == .cjs and !options.preserve_modules;
        const cjs_require = pm_cjs or cjs_split;

        // PR B-4b-1: stack buf → ArrayList reuse. loop 안 단일 alloc amortize.
        var dep_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer dep_buf.deinit(allocator);
        // src_dir 는 importer chunk 의 *최종 stem* (pattern + baked-in slash 포함)
        // 의 dirname. chunk.name_dir 만 보면 `'static/[name]'` 같은 baked-in
        // dir 를 놓침.
        var importer_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer importer_buf.deinit(allocator);
        try appendChunkOutputPath(chunk, &importer_buf, allocator, options);
        const importer_dir = std.fs.path.dirname(importer_buf.items) orelse "";

        // (#4532 증상4) unwrapped pm-cjs 순환에서 function-decl export 를 require 블록 **앞**에 hoist 할
        // 위치·대상 모듈. require 뒤(모듈 본문 끝)에 두면 순환 소비자가 로드 중 undefined 를 집는다.
        // Prefix policy is selected per actual provider after renaming. Source
        // output.none remains a publisher no-op; private runtime ABI stays named.
        const fn_hoist_entry: ?u32 = if (pm_cjs and
            preserveModulesWrapperChunk(chunk, graph, options) == null)
            (switch (chunk.kind) {
                .entry_point => |info| @backingInt(info.module),
                .common, .manual => null,
            })
        else
            null;
        var fn_hoist_pos: ?usize = if (fn_hoist_entry != null) chunk_output.items.len else null;

        var ordered_imports: std.ArrayList(ChunkIndex) = .empty;
        defer ordered_imports.deinit(allocator);
        const import_order = if (pm_cjs and linker != null) ordered: {
            try ordered_imports.ensureTotalCapacity(allocator, chunk.cross_chunk_imports.items.len);
            inline for (.{ true, false }) |helpers_first| {
                for (chunk.cross_chunk_imports.items) |dependency| {
                    if ((try initializationHelperChunk(graph, chunk_graph, dependency)) == helpers_first)
                        ordered_imports.appendAssumeCapacity(dependency);
                }
            }
            break :ordered ordered_imports.items;
        } else chunk.cross_chunk_imports.items;

        var order_arena = std.heap.ArenaAllocator.init(allocator);
        defer order_arena.deinit();
        const mixed_module: ?*const Module = if (options.preserve_modules and chunk.modules.items.len == 1 and pm_instantiation_owner == null) mixed: {
            const module = graph.getModule(chunk.modules.items[0]) orelse break :mixed null;
            break :mixed if (load_order.mixes(module)) module else null;
        } else null;
        var file_loads: std.ArrayList(load_order.Load) = .empty;
        var file_paths: std.AutoHashMapUnmanaged(ModuleIndex, []const u8) = .empty;
        for (import_order) |dep_chunk_idx| {
            const dep_chunk = chunk_graph.getChunk(dep_chunk_idx);
            try chunkPlaceholderStem(dep_chunk, &dep_buf, allocator, options);
            const dep_stem = dep_buf.items;
            const dep_ci = @backingInt(dep_chunk_idx);

            // IIFE splitting: 청크 경계는 레지스트리 — 경로 대신 dep 청크의
            // 레지스트리 ID 로 `__zntc_require("<id>")`. resolved_path 불필요.
            const dep_id = if (reg_split) reg_ids[@backingInt(dep_chunk_idx)] else "";

            // import 경로 결정: preserve-modules면 상대 경로, 아니면 "./{stem}{ext}"
            // PR7-2d: 명시 fileName 은 preserve-modules 보다 우선 — 출력 파일명(verbatim)과 import
            // 경로가 일치해야 한다(filename 생성부도 explicit 을 먼저 검사). emit chunk 는 rel_dir
            // 이 null 이라 preserve 분기가 verbatim 을 떨어뜨리면 ref 가 실제 출력과 어긋난다.
            const resolved_path = if (reg_split)
                try allocator.dupe(u8, "")
            else if (dep_chunk.explicit_file_name) |efn|
                // efn 도 importer_dir 기준 상대 경로 — efn 가 dir 포함 시 importer
                // 위치를 무시하면 runtime resolve 가 importer dir 기준으로 잘못 해석.
                try computeRelativePath(allocator, importer_dir, efn, "")
            else if (options.preserve_modules) blk: {
                const dep_path = try computePreserveModulesPath(allocator, dep_chunk.rel_dir orelse "./", ext);
                defer allocator.free(dep_path);
                break :blk try computeRelativePath(allocator, importer_dir, dep_path, "");
            } else blk: {
                break :blk try computeRelativePath(allocator, importer_dir, dep_stem, ext);
            };
            defer allocator.free(resolved_path);

            if (mixed_module != null and dep_chunk.modules.items.len == 1) {
                const a = order_arena.allocator();
                const index = dep_chunk.modules.items[0];
                try file_loads.append(a, .{ .file = index });
                try file_paths.put(a, index, try a.dupe(u8, resolved_path));
            }

            if (pm_readiness) |helper_expr| {
                const dep_owner = depChunkModuleIndex(dep_chunk);
                const async_dep = if (dep_owner) |index|
                    if (graph.getModule(index)) |provider| provider.wrap_kind == .esm and provider.in_async_cone else false
                else
                    false;
                if (async_dep) {
                    const quoted = try quoteChunkPath(allocator, resolved_path);
                    defer allocator.free(quoted);
                    const state = try std.fmt.allocPrint(allocator, "{s}.state(require({s}))", .{ helper_expr, quoted });
                    errdefer allocator.free(state);
                    try pm_dependency_states.append(allocator, state);
                }
            }

            // 청크 경계 결합 형태: esm `import{}from""` / cjs `const{}=require("")`
            // / iife `const{}=__zntc_require("<id>")`. brace·alias 표기는 cjs 와
            // iife 가 동일(`const {` / `name: alias`) — reg_like 로 공유.
            const reg_like = cjs_require or reg_split;
            // iife 의 결합 인자는 dep_id, 그 외는 resolved_path.
            const bind_arg = if (reg_split) dep_id else resolved_path;
            const async_dep = if (!options.preserve_modules and options.format != .esm) firstAsyncChunkModule(dep_chunk, graph) else null;

            // imports_from에서 이 청크→dep_chunk로 가져오는 심볼 목록 조회
            var symbols = chunk.imports_from.get(dep_ci);

            // (#4524) preserve-modules + **wrap 된 dep** 은 래퍼 심볼만 가져온다 — 심볼 분기
            // 보다 **먼저** 봐야 한다. wrap 된 모듈은 export 명(`foo`)을 파일 밖으로 내지 않는데
            // (본문이 클로저 안), `imports_from` 에는 re-export 해석(resolveExportChain 의 CJS
            // 폴백)으로 그 이름이 등록된다 → 심볼 분기가 먼저 타면 provider 가 내지도 않는
            // `import { foo } from "./legacy.js"` 를 내고, 소비자 preamble 의 `require_legacy` 는
            // 여전히 미-import 다 → `SyntaxError: Identifier 'foo' has already been declared`.
            // (#4528) **CJS dep 만** 심볼 목록을 버린다. CJS 는 본문 전체가 `__commonJS`
            // 클로저 안이라 top-level 에 export 명이 없다(래퍼뿐) — 심볼을 import 하면
            // provider 가 내지도 않는 이름을 가져와 SyntaxError 다.
            // **ESM-wrap 은 다르다**: 선언(`function tag(){}`)은 파일 top-level 에 남고
            // 소비자도 bare 로 참조하므로, 래퍼 심볼 **과 함께** 심볼도 가져와야 한다.
            const pm_wrapper_dep: ?ModuleIndex = preserveModulesWrapperChunk(dep_chunk, graph, options);
            const pm_cjs_dep = if (pm_wrapper_dep) |mi|
                (if (graph.getModule(mi)) |dm0| dm0.wrap_kind == .cjs else false)
            else
                false;
            // (#4528) cjs + **ESM-wrap dep** 의 심볼은 래퍼 분기에서 lazy 로 다룬다(위 참조).
            // 아래 심볼 분기(구조분해 = 값 스냅샷)를 태우면 안 된다.
            const pm_esm_wrap_dep_syms: ?[]chunk_mod.CrossChunkSym = blk: {
                if (pm_wrapper_dep == null or pm_cjs_dep) break :blk null;
                if (!cjs_require) break :blk null; // esm 은 live binding 이라 named import 로 충분
                const sy = symbols orelse break :blk null;
                if (sy.items.len == 0) break :blk null;
                std.mem.sort(chunk_mod.CrossChunkSym, sy.items, {}, struct {
                    fn lt(_: void, a: chunk_mod.CrossChunkSym, b: chunk_mod.CrossChunkSym) bool {
                        return std.mem.lessThan(u8, a.name, b.name);
                    }
                }.lt);
                break :blk sy.items;
            };

            if (pm_wrapper_dep) |dm_idx| {
                // (#4524) preserve-modules: dep 이 CJS 면 그 파일의 `require_X` 썽크를
                // **named import** 해야 한다. CJS 는 정적 export 가 없어 파일 경계를 넘을
                // 수단이 이 썽크뿐인데, 예전엔 side-effect import 만 내고 소비자가 썽크를
                // **렉시컬 참조**해서 `ReferenceError: require_X is not defined` 였다.
                // interop 은 소비자가 자기 preamble(`var d = require_X()`)로 이미 하고 있으므로
                // 이름만 건너오면 그대로 동작한다 — rolldown 과 같은 형태다.
                // 술어는 provider(export emit) 와 **같은 소스**를 본다.
                const dm = graph.getModule(dm_idx).?;
                // (#4528) provider 와 **같은 소스** — canonical(rename_table 미사용).
                const names = try wrapperNamesFor(allocator, dm, null);
                defer names.deinit(allocator);
                const min = options.minify_whitespace;

                if (pm_readiness) |helper_expr| {
                    if (dm.wrap_kind == .esm and dm.in_async_cone) {
                        try emitPmAsyncWrapperImport(
                            allocator,
                            &chunk_output,
                            linker,
                            dm,
                            pm_esm_wrap_dep_syms orelse &.{},
                            bind_arg,
                            helper_expr,
                            @backingInt(pm_protocol_owner.?),
                            &used_locals,
                            &natural_bindings,
                            &alias_strs,
                        );
                        continue;
                    }
                }

                if (!options.preserve_modules and options.format != .esm and dm.wrap_kind == .esm and dm.in_async_cone) {
                    const ns_base = try types.makeNsVarName(allocator, dm.path);
                    try alias_strs.append(allocator, ns_base);
                    const ns_local = try mintConsumerLocal(allocator, ns_base, &used_locals, &natural_bindings, &alias_strs);
                    try chunk_output.appendSlice(allocator, if (split_async_import_depth == 0) (if (split_assign_host) "module.exports = " else "") else "return ");
                    try chunk_output.print(allocator, "{s}(\"{s}\").then(function({s}) {{\n", .{ if (reg_split) "__zntc_require" else "require", bind_arg, ns_local });
                    split_async_import_depth += 1;
                    for ([_]?[]const u8{ names.a, names.b }) |maybe| {
                        const name = maybe orelse continue;
                        const quoted = try std.json.Stringify.valueAlloc(allocator, name, .{});
                        defer allocator.free(quoted);
                        const helper = try readinessHelperExpression(allocator, graph, chunk_graph, chunk, options, linker orelse return error.MissingTlaReadinessHelper, reg_ids);
                        defer allocator.free(helper);
                        try chunk_output.print(allocator, "var {s}={s}.state({s}(\"{s}\")).internals[{s}];\n", .{ name, helper, if (reg_split) "__zntc_require" else "require", bind_arg, quoted });
                    }
                    continue;
                }

                if (cjs_require) {
                    // (#4526) ⚠️ cjs 는 **구조분해하면 안 된다**.
                    // `const { require_b } = require("./b.js")` 는 **로드 시점에 값을 복사**한다.
                    // CJS↔CJS 순환에서 b.js 가 a.js 를 require 하면 a 는 아직 평가 중이라
                    // `exports.require_a` 가 미할당 → b 가 **undefined 를 박제**하고, 나중에
                    // 호출할 때 `TypeError: require_a is not a function`.
                    // node 는 require 가 lazy 라 순환을 정상 처리하고, ESM 은 live binding 이라
                    // 무사하다. cjs 만 이 지연이 없다.
                    //
                    // 래퍼 심볼(`require_X` / `init_X`)은 **함수**라 호출 시점에 조회하도록
                    // forwarding 하면 지연이 복원된다. 실제 호출은 모듈이 완전히 평가된 뒤에
                    // 일어나므로(`entry` → `require_a()` → a 본문 → `require_b()` → …) 그때는
                    // provider 의 `exports.require_X` 가 이미 채워져 있다.
                    // ⚠️ **holder 변수를 두지 않는다.** `const __zntc_w0 = require(...)` 처럼
                    // 우리가 이름을 지어 top-level 에 깔면 그 이름은 deconflict 를 안 거쳐서
                    // 사용자 코드의 동명 top-level 심볼과 **중복 선언**(SyntaxError)이 난다.
                    // `require()` 는 node 가 memoize 하므로 forwarding 안에서 다시 불러도 싸다.
                    //
                    // side-effect require: 실행/등록 순서 보장(기존 동작 유지).
                    try chunk_output.appendSlice(allocator, if (min) "require(\"" else "require(\"");
                    try chunk_output.appendSlice(allocator, bind_arg);
                    try chunk_output.appendSlice(allocator, if (min) "\");" else "\");\n");

                    // `exports_X` (ESM-wrap dep) 는 **객체**라 forwarding 으로 감쌀 수 없다.
                    // 그런데 소비자의 사용처는 **항상** `(init_X(), __toCommonJS(exports_X))` —
                    // 즉 `init_X()` 가 **먼저** 평가되는 순차식이다. 그래서 `let` 으로 선언해 두고
                    // **init forwarding 안에서 갱신**하면, 순환에서 로드 시점에 undefined 였더라도
                    // 읽히기 직전에 진짜 객체로 채워진다.
                    //
                    // ⚠️ eager 복사(`const exports_X = require(...).exports_X`)만 두면 안 된다.
                    // 순환에서 dep 이 **아직 평가 중**이면 provider 의 `exports.exports_X = …` 가
                    // 아직 안 깔려 **undefined 를 박제**하고, 나중에
                    // `__toCommonJS(undefined)` → `TypeError: Cannot convert undefined or null
                    // to object` 로 죽는다. (첫 수정이 여기까지 못 갔다.)
                    if (names.b) |b| {
                        try chunk_output.appendSlice(allocator, if (options.transform_options_base.unsupported.block_scoping) "var " else "let ");
                        try chunk_output.appendSlice(allocator, b);
                        // In a circle the other file may have no exports yet, and Node warns about the read.
                        if (!dm.isInCycle()) {
                            try chunk_output.appendSlice(allocator, if (min) "=require(\"" else " = require(\"");
                            try chunk_output.appendSlice(allocator, bind_arg);
                            try chunk_output.appendSlice(allocator, if (min) "\")." else "\").");
                            try chunk_output.appendSlice(allocator, b);
                        }
                        try chunk_output.appendSlice(allocator, if (min) ";" else ";\n");
                    }

                    // (#4528) ESM-wrap dep 의 **심볼**도 여기서 다룬다. `const { tag } =
                    // require("./b.js")` 로 구조분해하면 **로드 시점 값 스냅샷**이라, 그 값이
                    // `__esm` 클로저(=`init_X()`) 안에서 늦게 대입되는 `const`/`class` 면
                    // undefined 를 박제하고(함수만 hoisting 으로 우연히 살아남는다), 순환에서도
                    // 미평가 값을 집는다. → `let` 으로 선언하고 **init forwarding 안에서 갱신**한다.
                    // 소비자 preamble 은 그 심볼을 쓰기 **전에** 반드시 `init_X()` 를 부른다.
                    // ⚠️ 같은 export 명을 내는 ESM-wrap dep 이 둘 이상이면 `let tag;` 가 **중복
                    // 선언**된다(SyntaxError, 파싱 불가). 심볼 분기가 쓰는 것과 **같은** `$N`
                    // deconflict 를 적용해야 한다 — 로컬명은 아래 init 갱신과도 일치해야 하므로
                    // 한 번 계산해 재사용한다.
                    var pm_locals: std.ArrayListUnmanaged([]const u8) = .empty;
                    defer {
                        for (pm_locals.items) |x| allocator.free(x);
                        pm_locals.deinit(allocator);
                    }
                    // pm_locals 와 인덱스 병행: 각 sym 의 forwarding **read**(provider export 키).
                    // 항목은 borrowed(전역명 맵 slice 또는 sym.name — 둘 다 emit 수명) → list 만 deinit.
                    var pm_reads: std.ArrayListUnmanaged([]const u8) = .empty;
                    defer pm_reads.deinit(allocator);
                    if (pm_esm_wrap_dep_syms) |syms| {
                        for (syms) |sym| {
                            const bind = try crossChunkBindingName(linker, sym);
                            const global_name: ?[]const u8 = if (linker) |l| l.getCrossChunkGlobalName(sym.canonical_module, sym.name) else null;
                            const has_g = global_name != null;
                            // (#4576) import 블록과 **같은** used_locals 로 유일 로컬 발급(esm=import 블록 /
                            // cjs ESM-wrap=여기, dep 단위 상호배타·집합 공유). has_g 는 전역명 고정(pre-pass
                            // 예약). 발급은 청크 수명 slice → pm_locals 는 항목을 free 하므로 owned 복사.
                            const mint = if (has_g) bind else try mintConsumerLocal(allocator, bind, &used_locals, &natural_bindings, &alias_strs);
                            const local = try allocator.dupe(u8, mint);
                            try pm_locals.append(allocator, local);
                            try readReassignedExportThroughNamespace(allocator, linker, dm, sym, names.b);
                            // read = 전역명(있으면 provider 가 `exports.<global>`) 아니면 export 명(sym.name,
                            // provider 가 `exports.<export명>`). crossChunkBindingName 은 reserved-name 이
                            // 전역명 없을 때 로컬을 반환하므로 read 로는 부적합.
                            try pm_reads.append(allocator, global_name orelse sym.name);
                        }
                        try chunk_output.appendSlice(allocator, if (options.transform_options_base.unsupported.block_scoping) "var " else "let ");
                        for (pm_locals.items, 0..) |local, si| {
                            if (si > 0) try chunk_output.appendSlice(allocator, if (min) "," else ", ");
                            try chunk_output.appendSlice(allocator, local);
                        }
                        try chunk_output.appendSlice(allocator, if (min) ";" else ";\n");
                    }

                    // `require_X` / `init_X` — 함수. 호출 시점에 조회(lazy forwarding).
                    const legacy_proxy = options.transform_options_base.unsupported.block_scoping;
                    try chunk_output.appendSlice(allocator, if (legacy_proxy) "var " else "const ");
                    try chunk_output.appendSlice(allocator, names.a);
                    try chunk_output.appendSlice(allocator, if (legacy_proxy)
                        (if (min) "=function(){var m=require(\"" else " = function() { var m = require(\"")
                    else
                        (if (min) "=function(){const m=require(\"" else " = function() { const m = require(\""));
                    try chunk_output.appendSlice(allocator, bind_arg);
                    try chunk_output.appendSlice(allocator, if (min) "\");" else "\");\n");
                    if (names.b) |b| {
                        // 순환에서 로드 시점엔 undefined 였을 수 있다 — 읽히기 직전에 갱신.
                        try chunk_output.appendSlice(allocator, if (min) "" else "\t\t");
                        try chunk_output.appendSlice(allocator, b);
                        try chunk_output.appendSlice(allocator, if (min) "=m." else " = m.");
                        try chunk_output.appendSlice(allocator, b);
                        try chunk_output.appendSlice(allocator, if (min) ";" else ";\n");
                    }
                    if (pm_esm_wrap_dep_syms) |syms| {
                        // ⚠️ **init 을 먼저 돌리고 그 다음에 갱신**해야 한다. dep 의 `const`/`let`/
                        // `class` 값은 `init_X()`(=`__esm` 클로저) **안에서** 대입되므로, 갱신을
                        // init **전에** 하면 여전히 undefined 를 집는다(함수 선언만 hoisting 으로
                        // 우연히 살아남는다 — 바로 그 은폐 패턴). init 은 memoize 라 이후 재갱신이
                        // 없으니 이 순서가 유일한 기회다.
                        try chunk_output.appendSlice(allocator, if (legacy_proxy)
                            (if (min) "var r=m." else "\t\tvar r = m.")
                        else
                            (if (min) "const r=m." else "\t\tconst r = m."));
                        try chunk_output.appendSlice(allocator, names.a);
                        try chunk_output.appendSlice(allocator, if (min) ".apply(this,arguments);" else ".apply(this, arguments);\n");
                        for (0..syms.len) |si| {
                            try chunk_output.appendSlice(allocator, if (min) "" else "\t\t");
                            try chunk_output.appendSlice(allocator, pm_locals.items[si]);
                            try chunk_output.appendSlice(allocator, if (min) "=m." else " = m.");
                            // (#4532 증상1) read 는 **provider 의 export 키**여야 한다: 전역명이 배정됐으면
                            // provider(`pm_wrapped_esm_provider`, #4528)가 `exports.tag$1` 을 내므로 전역명,
                            // 아니면(minify/dev 로 전역명 off) `exports.<export명>` 이라 sym.name. 첫 루프에서
                            // `global_name orelse sym.name` 로 캡처(pm_reads). ⚠️ crossChunkBindingName 은
                            // reserved-name(`default`)이 전역명 없을 때 provider 로컬(`foo`)을 반환해 export
                            // 키(`default`)와 어긋난다 — 그걸 read 로 쓰면 `m.foo` undefined → TypeError.
                            try chunk_output.appendSlice(allocator, pm_reads.items[si]);
                            try chunk_output.appendSlice(allocator, if (min) ";" else ";\n");
                        }
                        try chunk_output.appendSlice(allocator, if (min) "return r};" else "\t\treturn r;\n\t};\n");
                    } else {
                        try chunk_output.appendSlice(allocator, if (min) "return m." else "\t\treturn m.");
                        try chunk_output.appendSlice(allocator, names.a);
                        try chunk_output.appendSlice(allocator, if (min) ".apply(this,arguments)};" else ".apply(this, arguments);\n\t};\n");
                    }
                } else {
                    // esm: live binding 이라 named import 로 충분하다.
                    // 키는 canonical, 로컬은 mangle 된 이름 — alias 로 잇는다(#4528).
                    try chunk_output.appendSlice(allocator, if (min) "import{" else "import { ");
                    try chunk_output.appendSlice(allocator, names.a);
                    if (names.b) |b| {
                        try chunk_output.appendSlice(allocator, if (min) "," else ", ");
                        try chunk_output.appendSlice(allocator, b);
                    }
                    try chunk_output.appendSlice(allocator, if (min) "}from\"" else " } from \"");
                    try chunk_output.appendSlice(allocator, bind_arg);
                    try chunk_output.appendSlice(allocator, if (min) "\";" else "\";\n");
                }
            }

            // The ledger already joined execution roots, direct wrapper uses and
            // namespace demands. Select one physical declaration for each SID.
            var wrapper_import_emitted = false;
            if (chunk.wrappers.imports.get(dep_chunk_idx)) |imports| {
                const load = if (reg_split) "__zntc_require" else "require";
                var readiness_started = false;
                var required = false;
                for (imports.items) |id| {
                    const publication = try chunk_graph.wrapperPublication(graph, dep_chunk_idx, id);
                    const route = wrapper_mode.route(publication, async_dep != null);
                    if (route == .none) continue;
                    const name = publication.public_name;
                    try used_locals.put(allocator, name, {});
                    switch (route) {
                        .none => unreachable,
                        .native => try chunk_output.print(allocator, "import {{ {s} }} from \"{s}\";\n", .{ name, bind_arg }),
                        .forward => {
                            if (publication.binding.role == .esm_init and publication.binding.owner.legacy_lexical_writes.len != 0) {
                                // Forwarding closures are distinct objects in every consumer.
                                // A TDZ key needs the provider's exact function, even during
                                // reentry. Resolve it lazily without invoking the initializer.
                                const l = linker orelse return error.InvalidLexicalInitializationRegistry;
                                const accessor = try holder_reservations.allocate(allocator, importer_identity, publication.binding.owner.path);
                                alias_strs.append(allocator, accessor) catch |err| {
                                    allocator.free(accessor);
                                    return err;
                                };
                                try used_locals.put(allocator, accessor, {});
                                const path = try quoteChunkPath(allocator, bind_arg);
                                defer allocator.free(path);
                                try chunk_output.print(allocator, "function {s}(){{return {s}({s}).{s};}}\n", .{ accessor, load, path, name });
                                const expression = try std.fmt.allocPrint(l.allocator, "{s}()", .{accessor});
                                errdefer l.allocator.free(expression);
                                const read = try l.split_factory_reads.getOrPut(l.allocator, id);
                                if (read.found_existing) return error.InvalidLexicalInitializationRegistry;
                                read.value_ptr.* = expression;
                            }
                            if (publicCjsEntry(graph, dep_chunk, options)) |entry| if (entry == publication.binding.owner.index and options.output_exports != .named) {
                                // Loading the chunk runs the module, so that waits for the call. Its exports are the
                                // value itself in the end; a file in a circle finds the function there before.
                                try chunk_output.print(allocator, "var {s}=function(){{var m={s}(\"{s}\");return m&&m.{s}?m.{s}():m}};\n", .{ name, load, bind_arg, name, name });
                                wrapper_import_emitted = true;
                                continue;
                            };
                            // Resolve functions at call time. Copying a partially
                            // evaluated CJS namespace would freeze undefined.
                            if (!required and publication.binding.role == .cjs_require) {
                                try chunk_output.print(allocator, "{s}(\"{s}\");\n", .{ load, bind_arg });
                                required = true;
                            }
                            try chunk_output.print(allocator, "var {s}=function(){{return {s}(\"{s}\").{s}.apply(this,{s}arguments)}};\n", .{ name, load, bind_arg, name, if (options.minify_whitespace) "" else " " });
                        },
                        .namespace => try chunk_output.print(allocator, "var {s}={s}(\"{s}\").{s};\n", .{ name, load, bind_arg, name }),
                        .readiness => {
                            if (!readiness_started) {
                                try chunk_output.appendSlice(allocator, if (split_async_import_depth == 0) (if (split_assign_host) "module.exports = " else "") else "return ");
                                try chunk_output.print(allocator, "{s}(\"{s}\").then(function() {{\n", .{ load, bind_arg });
                                split_async_import_depth += 1;
                                readiness_started = true;
                            }
                            const quoted = try std.json.Stringify.valueAlloc(allocator, name, .{});
                            defer allocator.free(quoted);
                            const helper = try readinessHelperExpression(allocator, graph, chunk_graph, chunk, options, linker orelse return error.MissingTlaReadinessHelper, reg_ids);
                            defer allocator.free(helper);
                            try chunk_output.print(allocator, "var {s}={s}.state({s}(\"{s}\")).internals[{s}];\n", .{ name, helper, load, bind_arg, quoted });
                        },
                    }
                    wrapper_import_emitted = true;
                }
            }

            // In preserve-modules a plain provider publishes only its Source
            // exports. A shared namespace denotes that module object itself,
            // never an extra public property named after our private holder.
            // Wrapped providers have a separate explicit wrapper protocol.
            var pm_named: std.ArrayListUnmanaged(chunk_mod.CrossChunkSym) = .empty;
            defer pm_named.deinit(allocator);
            if (options.preserve_modules and pm_wrapper_dep == null and (options.format == .esm or pm_cjs)) {
                if (symbols) |all| {
                    for (all.items) |sym| {
                        if (sym.namespace_output == null) continue;
                        const l = linker orelse return error.MissingCrossChunkProvider;
                        const owner = try checkedChunkProvider(l, chunk_graph, dep_chunk, sym);
                        if (owner.owner.wrap_kind != .none or depChunkModuleIndex(dep_chunk) != owner.owner.index)
                            return error.InvalidCrossChunkProviderChunk;
                        // The normal CJS path already owns a live require holder.
                        // A scalar default instead uses the artifact's getter registry.
                        const scalar = pm_cjs and (options.output_exports == .auto or options.output_exports == .default_) and
                            cjsDepDefaultOnly(allocator, graph, dep_chunk);
                        if (pm_cjs and !scalar) break;
                        const local = try crossChunkBindingName(l, sym);
                        try used_locals.put(allocator, local, {});
                        const quoted = try quoteChunkPath(allocator, bind_arg);
                        defer allocator.free(quoted);
                        if (scalar) {
                            const bridge = try pmDefaultHelperExpression(allocator, graph, chunk_graph, chunk, options, l);
                            defer allocator.free(bridge);
                            const key = try pmDefaultArtifactKey(allocator, graph, chunk_graph, dep_chunk, options);
                            defer allocator.free(key);
                            const quoted_key = try std.json.Stringify.valueAlloc(allocator, key, .{});
                            defer allocator.free(quoted_key);
                            try chunk_output.print(allocator, "var {s}=({s})(require({s}),0,{s},1);\n", .{ local, bridge, quoted, quoted_key });
                        } else {
                            try chunk_output.print(allocator, "import * as {s} from {s};\n", .{ local, quoted });
                        }
                        for (all.items) |named| {
                            if (named.namespace_output == null) try pm_named.append(allocator, named);
                        }
                        symbols = pm_named;
                        break;
                    }
                    if (symbols.?.items.len == 0 and all.items.len != 0) continue;
                }
            }

            // (#4580) default-only provider(`module.exports = X`)에서 default 단일 import → require()
            // 결과 **전체**가 default 다. `{ default: x }` 구조분해는 `.default`=undefined(TypeError)
            // 이므로 `const <local> = require("...")` 로 전체를 바인딩한다. dep 이 완전 unwrapped(래퍼
            // 경로 아님)이고 default-only(cjsDepDefaultOnly)이며 auto/default_ 모드일 때만.
            const bind_whole_default = pm_cjs and !pm_cjs_dep and pm_esm_wrap_dep_syms == null and
                pm_wrapper_dep == null and symbols != null and symbols.?.items.len == 1 and
                std.mem.eql(u8, symbols.?.items[0].name, "default") and
                (options.output_exports == .auto or options.output_exports == .default_) and
                cjsDepDefaultOnly(allocator, graph, dep_chunk);
            if (bind_whole_default) {
                const sym = symbols.?.items[0];
                const binding = try crossChunkBindingName(linker, sym);
                // pm_cjs 라 lazy(reg_split/cjs_split=!preserve_modules)는 여기 안 옴 → has_global 만 고정.
                const has_global = if (linker) |l| l.getCrossChunkGlobalName(sym.canonical_module, sym.name) != null else false;
                const consumer_module_index = if (options.preserve_modules and chunk.modules.items.len == 1)
                    @as(?u32, @backingInt(chunk.modules.items[0]))
                else
                    null;
                const local = try deconflictedConsumerLocal(linker, sym, binding, has_global, consumer_module_index, allocator, &used_locals, &natural_bindings, &alias_strs);
                const quoted_path = try quoteChunkPath(allocator, bind_arg);
                defer allocator.free(quoted_path);
                try chunk_output.print(allocator, "require({s});\nvar {s};\n", .{ quoted_path, local });
                if (linker) |l| {
                    const bridge = try pmDefaultHelperExpression(allocator, graph, chunk_graph, chunk, options, l);
                    defer allocator.free(bridge);
                    const provider = graph.getModule(depChunkModuleIndex(dep_chunk) orelse return error.InvalidCrossChunkExport) orelse return error.InvalidCrossChunkExport;
                    const accessor = try holder_reservations.allocate(allocator, importer_identity, provider.path);
                    alias_strs.append(allocator, accessor) catch |err| {
                        allocator.free(accessor);
                        return err;
                    };
                    try used_locals.put(allocator, accessor, {});
                    const reader = try holder_reservations.allocate(allocator, importer_identity, provider.path);
                    alias_strs.append(allocator, reader) catch |err| {
                        allocator.free(reader);
                        return err;
                    };
                    try used_locals.put(allocator, reader, {});
                    const artifact_key = try pmDefaultArtifactKey(allocator, graph, chunk_graph, dep_chunk, options);
                    defer allocator.free(artifact_key);
                    const quoted_key = try std.json.Stringify.valueAlloc(allocator, artifact_key, .{});
                    defer allocator.free(quoted_key);
                    try chunk_output.print(allocator, "var {s};function {s}(){{return({s}||({s}=({s})(require({s}),0,{s},0)))();}}\n", .{ reader, accessor, reader, reader, bridge, quoted_path, quoted_key });
                    try l.putConsumerImportRequireDefault(sym.canonical_module, sym.name, accessor);
                }
            } else if (!pm_cjs_dep and pm_esm_wrap_dep_syms == null and symbols != null and symbols.?.items.len > 0) {
                // 심볼 수준 import: import { a, b } from './chunk-xxx.js';
                // 결정론적 출력을 위해 심볼명(export 키) 정렬
                const SymSort = struct {
                    fn lessThan(_: void, a: chunk_mod.CrossChunkSym, b: chunk_mod.CrossChunkSym) bool {
                        return std.mem.lessThan(u8, a.name, b.name);
                    }
                };
                std.mem.sort(chunk_mod.CrossChunkSym, symbols.?.items, {}, SymSort.lessThan);
                // dep 청크가 심볼을 노출하는 **프로퍼티 키**: lazy(emitLazyEntryExportAll)
                // 는 hoisted 로컬을 *local 명*으로 export-all 하므로 키=바인딩명(예: `_default`)
                // → 축약 `{ _default }`. 비-lazy(production)은 *export 명*(`default`)으로 노출
                // → `{ default: _default }` alias. 키가 dep 노출과 어긋나면 값이 undefined.
                // 조건은 emitLazyEntryExportAll 발동 조건(`reg_fmt and !preserve_modules and
                // lazy`)과 정확히 일치해야 한다 — reg_split(iife/umd/amd) 뿐 아니라 cjs_split
                // 도 emitLazyEntryExportAll 로 local 명 키를 노출하므로 둘 다 포함.
                const lazy_local_keys = graph.lazy_compilation and (reg_split or cjs_split);
                var seen_lazy_symbols: std.AutoHashMapUnmanaged(SymbolID, void) = .empty;
                defer seen_lazy_symbols.deinit(allocator);
                var lazy_unique_symbols: std.ArrayListUnmanaged(chunk_mod.CrossChunkSym) = .empty;
                defer lazy_unique_symbols.deinit(allocator);
                var import_symbols = symbols.?.items;
                if (lazy_local_keys) {
                    try lazy_unique_symbols.ensureTotalCapacity(allocator, import_symbols.len);
                    for (symbols.?.items) |sym| {
                        const identity = if (linker) |l| try sym.lazyIdentity(l) else null;
                        if (identity) |symbol_id| {
                            const gop = try seen_lazy_symbols.getOrPut(allocator, symbol_id);
                            if (gop.found_existing) continue;
                        }
                        lazy_unique_symbols.appendAssumeCapacity(sym);
                    }
                    import_symbols = lazy_unique_symbols.items;
                }

                if (!options.preserve_modules and options.format != .esm) {
                    if (async_dep) |async_provider| {
                        try emitPmCjsLiveImport(allocator, &chunk_output, linker, graph, async_provider, import_symbols, bind_arg, lazy_local_keys, options.minify_whitespace, options.transform_options_base.unsupported.block_scoping or options.transform_options_base.unsupported.destructuring, &used_locals, &natural_bindings, &alias_strs, true, &split_async_import_depth, if (reg_split) "__zntc_require" else "require", split_assign_host, &holder_reservations, importer_identity, dep_chunk, options);
                        continue;
                    }
                    if (!lazy_local_keys and !exportsOnlyDefault(allocator, graph, dep_chunk, options)) {
                        if (linker) |l| {
                            const live_provider: ?ModuleIndex = for (import_symbols) |sym| {
                                const provider = try sym.checkedProvider(l);
                                if (try changesLater(provider)) break provider.owner.index;
                            } else null;
                            if (live_provider) |index| {
                                try emitPmCjsLiveImport(allocator, &chunk_output, linker, graph, index, import_symbols, bind_arg, false, options.minify_whitespace, true, &used_locals, &natural_bindings, &alias_strs, false, &split_async_import_depth, if (reg_split) "__zntc_require" else "require", split_assign_host, &holder_reservations, importer_identity, dep_chunk, options);
                                continue;
                            }
                        }
                    }
                }

                // (#4587 target a) preserve-modules CJS 라이브 바인딩: dep 의 재할당(storage)
                // export 를 구조분해(로드 시점 스냅샷)로 잡으면 순환에서 undefined 를 박제한다.
                // 재할당 심볼은 ns holder(`const ns=require()`) + body 참조 `ns.<key>`
                // (consumer_import_local → metadata effective_target), 비재할당은 현행 구조분해.
                // output.exports 게이트(#4587 [3]): provider 가 storage(exports.X) 를 안 내는
                // none/default_ 에서는 소비자도 ns-access 를 하면 안 된다(provider·metadata·codegen
                // 게이트와 동일 값이어야 정합).
                const storage_output_gate = options.output_exports == .auto or options.output_exports == .named;
                const dep_mod_idx: ?ModuleIndex = if (pm_cjs and storage_output_gate) depChunkModuleIndex(dep_chunk) else null;
                const await_pm_namespace = if (pm_protocol_owner != null) false else if (dep_mod_idx) |dmi|
                    if (graph.getModule(dmi)) |provider| provider.in_async_cone else false
                else
                    false;
                if (dep_mod_idx != null) {
                    try emitPmCjsLiveImport(
                        allocator,
                        &chunk_output,
                        linker,
                        graph,
                        dep_mod_idx.?,
                        import_symbols,
                        bind_arg,
                        lazy_local_keys,
                        options.minify_whitespace,
                        options.transform_options_base.unsupported.block_scoping or options.transform_options_base.unsupported.destructuring,
                        &used_locals,
                        &natural_bindings,
                        &alias_strs,
                        await_pm_namespace,
                        &pm_async_import_depth,
                        "require",
                        true,
                        &holder_reservations,
                        importer_identity,
                        dep_chunk,
                        options,
                    );
                    continue;
                }

                if (import_symbols.len == 1 and std.mem.eql(u8, import_symbols[0].name, "default") and exportsOnlyDefault(allocator, graph, dep_chunk, options)) {
                    const sym = import_symbols[0];
                    const has_global = if (linker) |l| l.getCrossChunkGlobalName(sym.canonical_module, sym.name) != null else false;
                    const local = try deconflictedConsumerLocal(linker, sym, try crossChunkBindingName(linker, sym), lazy_local_keys or has_global, null, allocator, &used_locals, &natural_bindings, &alias_strs);
                    try chunk_output.print(allocator, "var {s}={s}(\"{s}\");\n", .{ local, if (reg_split) "__zntc_require" else "require", bind_arg });
                    continue;
                }

                if (cjs_require and (options.transform_options_base.unsupported.block_scoping or options.transform_options_base.unsupported.destructuring)) {
                    for (import_symbols) |sym| {
                        const binding = try crossChunkBindingName(linker, sym);
                        const has_global = if (linker) |l| l.getCrossChunkGlobalName(sym.canonical_module, sym.name) != null else false;
                        const binding_key = lazy_local_keys or (has_global and !entryChunkExportsPublicName(graph, dep_chunk, sym.name, options));
                        const key = if (binding_key) binding else sym.name;
                        const consumer = if (options.preserve_modules and chunk.modules.items.len == 1) @as(?u32, @backingInt(chunk.modules.items[0])) else null;
                        const local = try deconflictedConsumerLocal(linker, sym, binding, lazy_local_keys or has_global, consumer, allocator, &used_locals, &natural_bindings, &alias_strs);
                        const property_key = try ordinaryConsumerPropertyKey(allocator, linker, sym, key, if (binding_key) .binding_spelling else .module_export_name);
                        defer property_key.deinit(allocator);
                        const quoted = try std.json.Stringify.valueAlloc(allocator, property_key.text, .{});
                        defer allocator.free(quoted);
                        try chunk_output.print(allocator, "var {s}=require(\"{s}\")[{s}];\n", .{ local, bind_arg, quoted });
                    }
                    continue;
                }

                if (!options.minify_whitespace) {
                    try chunk_output.appendSlice(allocator, if (reg_like) "const { " else "import { ");
                } else {
                    try chunk_output.appendSlice(allocator, if (reg_like) "const{" else "import{");
                }
                for (import_symbols, 0..) |sym, si| {
                    const name = sym.name;
                    const binding = try crossChunkBindingName(linker, sym);
                    // #4101 cross-chunk 전역 네이밍: 심볼이 전역 이름을 가지면 그 이름이 곧
                    // provider 노출 키(dev=emitLazyEntryExportAll local-key, production=브리지
                    // `export { local as global }` public)라, 소비자 import key 도 전역명이어야
                    // 동명 다른 모듈(`v`/`v$1`)을 구별한다. lazy 는 항상 binding-key. 전역명
                    // 없으면(map 미populate/비-cross-chunk) export 명 키(기존).
                    const has_global = if (linker) |l| l.getCrossChunkGlobalName(sym.canonical_module, sym.name) != null else false;
                    const key = if (lazy_local_keys or (has_global and !entryChunkExportsPublicName(graph, dep_chunk, name, options)))
                        binding
                    else
                        name;

                    // (#4572/#4576) 선언 로컬은 항상 binding. has_global/lazy 는 고정, 그 외 유일 발급 +
                    // deconflict 시 body 정합(deconflictedConsumerLocal, #4580 전체바인딩 site 와 공용).
                    const consumer_module_index = if (options.preserve_modules and chunk.modules.items.len == 1)
                        @as(?u32, @backingInt(chunk.modules.items[0]))
                    else
                        null;
                    const local = try deconflictedConsumerLocal(linker, sym, binding, lazy_local_keys or has_global, consumer_module_index, allocator, &used_locals, &natural_bindings, &alias_strs);

                    if (!std.mem.eql(u8, key, local)) {
                        // key != local → `key: local` / `key as local`. key!=binding(예약어 export 키
                        // `default`→소비자 local) 또는 deconflict(`binding$N`) 모두 alias 로 방출.
                        try chunk_output.appendSlice(allocator, key);
                        try chunk_output.appendSlice(allocator, if (reg_like) ": " else " as ");
                        try chunk_output.appendSlice(allocator, local);
                    } else {
                        // key == local → 축약 `{ key }`.
                        try chunk_output.appendSlice(allocator, key);
                    }
                    if (si + 1 < import_symbols.len) {
                        if (!options.minify_whitespace) {
                            try chunk_output.appendSlice(allocator, ", ");
                        } else {
                            try chunk_output.append(allocator, ',');
                        }
                    }
                }
                // 결합 open: iife=`__zntc_require("`, cjs=`require("`, esm=`from"`
                const sym_open = if (reg_split)
                    (if (options.minify_whitespace) "}=__zntc_require(\"" else " } = __zntc_require(\"")
                else if (cjs_require)
                    (if (options.minify_whitespace) "}=require(\"" else " } = require(\"")
                else
                    (if (options.minify_whitespace) "}from\"" else " } from \"");
                const sym_close = if (reg_like)
                    (if (options.minify_whitespace) "\");" else "\");\n")
                else
                    (if (options.minify_whitespace) "\";" else "\";\n");
                try chunk_output.appendSlice(allocator, sym_open);
                try chunk_output.appendSlice(allocator, bind_arg);
                try chunk_output.appendSlice(allocator, sym_close);
            } else if (pm_wrapper_dep == null and !wrapper_import_emitted) {
                // 심볼 정보 없음 → side-effect (실행/등록 순서 보장용)
                // ⚠️ 래퍼 분기(preserve-modules) 또는 #4541 wrapper named import 가 이미 결합을
                // 냈으면 여기서 또 내면 중복이다.
                if (async_dep != null) {
                    try chunk_output.appendSlice(allocator, if (split_async_import_depth == 0) (if (split_assign_host) "module.exports = " else "") else "return ");
                    try chunk_output.appendSlice(allocator, if (reg_split) "__zntc_require(\"" else "require(\"");
                    try chunk_output.appendSlice(allocator, bind_arg);
                    try chunk_output.appendSlice(allocator, "\").then(function() {\n");
                    split_async_import_depth += 1;
                    continue;
                }
                if (pm_cjs and pm_protocol_owner == null and (options.output_exports == .auto or options.output_exports == .named)) {
                    const async_provider = if (depChunkModuleIndex(dep_chunk)) |dmi|
                        if (graph.getModule(dmi)) |provider| provider.in_async_cone else false
                    else
                        false;
                    if (async_provider) {
                        try chunk_output.appendSlice(allocator, if (pm_async_import_depth == 0) "module.exports = require(\"" else "return require(\"");
                        try chunk_output.appendSlice(allocator, bind_arg);
                        try chunk_output.appendSlice(allocator, "\").then(function() {\n");
                        pm_async_import_depth += 1;
                        continue;
                    }
                }
                const se_open = if (reg_split)
                    "__zntc_require(\""
                else if (cjs_require)
                    "require(\""
                else if (options.minify_whitespace) "import\"" else "import \"";
                const se_close = if (reg_like)
                    (if (options.minify_whitespace) "\");" else "\");\n")
                else
                    (if (options.minify_whitespace) "\";" else "\";\n");
                try chunk_output.appendSlice(allocator, se_open);
                try chunk_output.appendSlice(allocator, bind_arg);
                try chunk_output.appendSlice(allocator, se_close);
            }
        }

        // These declarations now belong to the readiness callback. Hoist their
        // public function values inside that same function scope, after its
        // dependency holders exist, rather than reading an unbound outer name.
        if (pm_async_import_depth > 0 and fn_hoist_entry != null) fn_hoist_pos = chunk_output.items.len;

        // 청크 내 모듈을 정렬. 단일번들(bundleOrderLessThan)과 동일하게 **래핑 모듈
        // (__commonJS/__esm) 먼저, 그 안에서 exec_index** — `var require_X = __commonJS(...)`/
        // `var init_X = __esm(...)` 선언이 그것을 참조하는 비-래핑 코드보다 앞서야 한다.
        // (#4120) 예전 exec_index-only 는 동적 re-export 청크에서 비-래핑 entry(Route, 낮은
        // exec_index)를 그 CJS dep(cjslib) *앞* 에 둬, entry final_exports 의 interop materialize
        // (`__toESM(require_cjslib())`)가 require_cjslib 할당 전에 실행 → TypeError. 래핑은 lazy
        // (body 는 첫 require/init 호출 시 실행)라 선언 reorder 가 side-effect 순서를 바꾸지 않는다.
        const sorted_mods = try allocator.alloc(ModuleIndex, chunk.modules.items.len);
        defer allocator.free(sorted_mods);
        @memcpy(sorted_mods, chunk.modules.items);

        const ModSortCtx = struct {
            graph: *const ModuleGraph,
            fn lessThan(ctx: @This(), a: ModuleIndex, b: ModuleIndex) bool {
                // This real AST module owns the guard's captured global/state.
                // Its Scope0 initialization must precede every consumer body;
                // the ordinary module emitter still publishes it exactly once.
                if (ctx.graph.entry_guard_ast_provider) |provider| {
                    const a_provider = a == provider.module_index;
                    const b_provider = b == provider.module_index;
                    if (a_provider != b_provider) return a_provider;
                }
                const ma = ctx.graph.getModule(a);
                const mb = ctx.graph.getModule(b);
                if (ma == null or mb == null) {
                    const a_exec = if (ma) |m| m.exec_index else std.math.maxInt(u32);
                    const b_exec = if (mb) |m| m.exec_index else std.math.maxInt(u32);
                    return a_exec < b_exec;
                }
                return Module.bundleOrderLessThan({}, ma.?, mb.?);
            }
        };
        std.mem.sort(ModuleIndex, sorted_mods, ModSortCtx{ .graph = graph }, ModSortCtx.lessThan);
        const provider_is_async = !options.preserve_modules and options.format != .esm and firstAsyncChunkModule(chunk, graph) != null;
        const split_needs_readiness = !options.preserve_modules and options.format != .esm and
            (split_async_import_depth > 0 or provider_is_async);
        // A chunk that has to be awaited closes functions of its own behind the modules.
        const strictness = if (options.preserve_modules or split_needs_readiness) .none else try chunkStrictness(allocator, graph, sorted_mods, options.format, has_scripts);
        var strict_function: ?strict_output.Function = null;
        var strict_namespaces: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer strict_namespaces.deinit(allocator);

        // Import emission already selected these exact lexical locals. Do
        // not reselect provider names or treat live namespace member reads as
        // bare declarations. Every reservation owns its bytes across the
        // linker's clearCanonicalNames and the rest of this chunk's emission.
        var occupied: std.ArrayList([]const u8) = .empty;
        defer {
            for (occupied.items) |name| allocator.free(name);
            occupied.deinit(allocator);
        }
        {
            try snapshotConsumerLocals(allocator, &used_locals, &occupied);
            // CJS member edges create chunk locals outside source lexical
            // scopes. Reserve their negotiated output names before renaming.
            if (linker) |l| {
                for (provider_edges) |edge| {
                    const provider = try checkedChunkProvider(l, chunk_graph, chunk, edge);
                    if (provider.role != .cjs_member) continue;
                    const global = try crossChunkPublicName(l, edge, options.preserve_modules);
                    try appendOwnedOccupied(allocator, &occupied, global);
                }
                // The helpers in front of the modules have chosen a name for `createRequire`.
                for (sorted_mods) |module_index| {
                    const m = graph.getModule(module_index) orelse continue;
                    const shim = m.require_shim_local_symbol orelse continue;
                    const name = l.rename_table.get(SymbolID.make(m.index, @backingInt(shim))) orelse continue;
                    try appendOwnedOccupied(allocator, &occupied, name);
                }
            }
        }

        // These import-phase tables borrow provider canonical strings. No
        // later phase reads them; drop their keys before that storage is freed.
        used_locals.clearRetainingCapacity();
        natural_bindings.clearRetainingCapacity();

        // per-chunk 리네임 계산: 각 청크는 독립된 네임스페이스이므로
        // 청크 내 모듈들만 대상으로 이름 충돌을 감지한다.
        if (linker) |l| {
            try l.computeChunkRenames(sorted_mods, occupied.items, rename_facts);
        }

        // The names that this chunk has chosen by now.
        if (program_names) |names| try holder_reservations.seedChunk(linker.?, names) else if (linker) |l| try holder_reservations.seed(l);
        for (occupied.items) |name| try holder_reservations.reserve(name);

        var browser_worker_base: ?[]const u8 = null;
        defer if (browser_worker_base) |name| allocator.free(name);
        // Helper-import aliases must agree with body references after this
        // chunk's final names are selected. Generate the ESM import block now,
        // then place it at its original prologue offset before the saved
        // preamble insertion points.
        {
            var chunk_mods: std.ArrayListUnmanaged(*const Module) = .empty;
            defer chunk_mods.deinit(allocator);
            try chunk_mods.ensureTotalCapacity(allocator, chunk.modules.items.len);
            for (chunk.modules.items) |mod_idx| {
                if (graph.getModule(mod_idx)) |m| chunk_mods.appendAssumeCapacity(m);
            }
            var imports_output: std.ArrayList(u8) = .empty;
            defer imports_output.deinit(allocator);
            var packages: std.ArrayList([]const u8) = .empty;
            defer packages.deinit(allocator);
            try external_imports.emitInOrder(
                &imports_output,
                allocator,
                options.format == .esm,
                chunk_mods.items,
                if (chunk.kind == .entry_point) graph.getModule(chunk.kind.entry_point.module) else null,
                linker,
                options.minify_whitespace,
                &packages,
            );
            if (mixed_module) |module| {
                const a = order_arena.allocator();
                var printed: std.ArrayList(load_order.Load) = .empty;
                for (packages.items) |name| try printed.append(a, .{ .package = name });
                try printed.appendSlice(a, file_loads.items);
                if (pm_cjs) try printed.appendSlice(a, try load_order.packages(a, module));
                var first: std.ArrayList(u8) = .empty;
                for (try load_order.ahead(a, module, printed.items)) |load| {
                    const path = try quoteChunkPath(a, switch (load) {
                        .package => |name| name,
                        .file => |index| file_paths.get(index).?,
                    });
                    if (pm_cjs) try first.print(a, "require({s});", .{path}) else try first.print(a, "import{s};", .{path});
                    if (!options.minify_whitespace) try first.append(a, '\n');
                }
                // Functions are exported before anything is loaded: a file in a circle may ask for them.
                if (pm_cjs)
                    try chunk_output.insertSlice(allocator, fn_hoist_pos orelse external_imports_pos, first.items)
                else
                    try imports_output.insertSlice(allocator, 0, first.items);
            }
            if (worker_base.needed(options, chunk_mods.items)) {
                browser_worker_base = try worker_base.emit(allocator, &imports_output, &holder_reservations, options);
            }
            if (imports_output.items.len > 0) {
                try chunk_output.insertSlice(allocator, external_imports_pos, imports_output.items);
                pm_definition_pos += imports_output.items.len;
                if (ns_preamble_pos) |*pos| pos.* += imports_output.items.len;
                if (fn_hoist_pos) |*pos| pos.* += imports_output.items.len;
            }
        }

        // (#4532 증상4) 리네임 확정 후 function-decl export 를 require 블록 앞에 insert.
        // ns_preamble insert(아래)보다 **먼저** — ns_preamble_pos(더 앞) 을 먼저 넣으면 fn_hoist_pos 가
        // 밀린다. 여기서 넣고 나서 ns_preamble 을 더 앞에 넣으면 순서/위치 모두 정확.
        if (fn_hoist_pos) |pos| if (fn_hoist_entry) |emi| if (linker) |l| {
            var fn_exports: std.ArrayList(u8) = .empty;
            defer fn_exports.deinit(allocator);
            const provider = graph.getModule(ModuleIndex.fromUsize(emi)) orelse return error.InvalidCrossChunkExport;
            const bridge = if (graph.pm_default_builtin != null) try pmDefaultHelperExpression(allocator, graph, chunk_graph, chunk, options, l) else null;
            defer if (bridge) |value| allocator.free(value);
            var provider_options = options.*;
            if (try @import("runtime_helpers.zig").pmInternalNamedProvider(graph, provider))
                provider_options.output_exports = .named;
            const own_key = if (bridge != null) try pmDefaultArtifactKey(allocator, graph, chunk_graph, chunk, options) else null;
            defer if (own_key) |value| allocator.free(value);
            try @import("pm_cjs_exports.zig").append(l, provider, &fn_exports, allocator, &provider_options, bridge, own_key);
            if (fn_exports.items.len > 0) {
                try chunk_output.insertSlice(allocator, pos, fn_exports.items);
            }
        };

        // (#4502) 이제 이 청크의 chunk-local 이름이 확정됐다 — 공유 namespace preamble 을
        // 생성해 위에서 잡아 둔 자리에 삽입. getter 본문이 (같은 청크 선언 → 확정 local 명 /
        // 다른 청크 선언 → cross-chunk 전역 공개명) 으로 정확히 해석된다.
        if (ns_preamble_pos) |pos| if (linker) |l| {
            var chunk_targets: std.AutoHashMapUnmanaged(u32, u32) = .empty;
            defer chunk_targets.deinit(allocator);
            try chunk_targets.ensureTotalCapacity(allocator, @intCast(chunk.modules.items.len));
            for (chunk.modules.items) |mod_idx| {
                chunk_targets.putAssumeCapacity(@backingInt(mod_idx), @backingInt(mod_idx));
            }
            if (chunk.modules.items.len > 0) {
                var copies = l.ns_object_copies.keyIterator();
                while (copies.next()) |copy| if (copy.chunk == chunk.index)
                    try chunk_targets.put(allocator, copy.target.toU32(), chunk.modules.items[0].toU32());
            }
            // They stand where the variables of their module can be read.
            if (strictness == .from) for (sorted_mods[strictness.from..]) |module| {
                _ = chunk_targets.remove(module.toU32());
                try strict_namespaces.put(allocator, module.toU32(), module.toU32());
            };
            // appendSharedNamespacePreambleFiltered 는 linker 의 allocator 로 append 하므로
            // deinit 도 같은 allocator 로 (기존엔 chunk_output 에 직접 append 했었다).
            var ns_preamble: std.ArrayList(u8) = .empty;
            defer ns_preamble.deinit(l.allocator);
            try l.appendSharedNamespacePreambleFiltered(&ns_preamble, &chunk_targets);
            if (ns_preamble.items.len > 0) {
                try chunk_output.insertSlice(allocator, pos, ns_preamble.items);
                pm_definition_pos += ns_preamble.items.len;
            }
        };

        // Both publication phases consume the same ordered typed identities.
        var publications: std.ArrayList(wrapper_edge.Publication) = .empty;
        defer publications.deinit(allocator);
        var wrapper_keys = chunk.wrappers.exports.keyIterator();
        while (wrapper_keys.next()) |id| {
            const publication = try chunk_graph.wrapperPublication(graph, chunk.index, id.*);
            if (wrapper_mode.route(publication, provider_is_async) != .none) try publications.append(allocator, publication);
        }
        std.mem.sort(wrapper_edge.Publication, publications.items, {}, wrapper_edge.Publication.before);

        // Namespace allocation is an instantiation step, before dependency evaluation.
        if ((wrapper_mode == .cjs or wrapper_mode == .registry) and linker != null and linker.?.usesCjsLiveWrapperNamespaces()) {
            var prefix: std.ArrayList(u8) = .empty;
            defer prefix.deinit(allocator);
            for (publications.items) |publication| {
                const binding = publication.binding;
                const id = binding.symbol;
                if (binding.role != .esm_namespace) continue;
                const local = try binding.name(&linker.?.rename_table);
                const public = publication.public_name;
                try prefix.print(allocator, "var {s}={{}};exports.{s}={s};\n", .{ local, public, local });
                try initialized_namespaces.put(allocator, id, {});
            }
            if (prefix.items.len > 0) try chunk_output.insertSlice(allocator, external_imports_pos, prefix.items);
        }

        // 엔트리 모듈 인덱스 (final exports용). manual/common 은 엔트리 모듈 없음.
        const entry_mod_idx: ?u32 = switch (chunk.kind) {
            .entry_point => |info| @backingInt(info.module),
            .common, .manual => null,
        };
        const metafile = if (options.metafile) |report| try report.add(entry_mod_idx) else null;
        // `import()` reads the names of a wrapped module from its namespace object, not from the chunk.
        const body_entry_idx: ?u32 = if (entry_mod_idx) |ei|
            if (chunk.kind.entry_point.is_import_call and !options.preserve_modules and wrapper_mode != .dev_registry and
                wrapper_edge.runsOnImportCall(graph.getModule(ModuleIndex.fromUsize(ei)) orelse return error.InvalidEntryModule)) null else ei
        else
            null;
        const emit_top_level_rbm = chunk_is_user_entry and options.run_before_main.len > 0 and
            (graph.getModule(chunk.kind.entry_point.module) orelse return error.InvalidEntryModule).is_entry_point;
        var run_before_main_closure: ?std.DynamicBitSet = null;
        defer if (run_before_main_closure) |*closure| closure.deinit();
        if (emit_top_level_rbm) {
            const closure = try collectRunBeforeMainClosure(allocator, graph, options.run_before_main);
            run_before_main_closure = closure;
        }
        const rbm_insert_after_pos = if (run_before_main_closure) |*closure|
            findLastRunBeforeMainPosition(sorted_mods, closure)
        else
            null;
        var rbm_calls_emitted = false;

        // chunk_output 의 끝 위치. 매핑이 있는 module 앞에서만 읽는다 → sourcemap 비활성이면
        // 추적 비용 0. 여기서부터 chunk_output 은 뒤로만 늘어난다.
        var module_end: text_moves.EndPosition = .{};
        var mapping_names: std.ArrayList(u32) = .empty;
        defer mapping_names.deinit(allocator);

        // CommonJS modules this chunk's hoisted modules import run at their
        // import position (#5666).
        var early_cjs_inits: std.ArrayList(parent.EarlyCjsInit) = .empty;
        defer early_cjs_inits.deinit(allocator);
        {
            // Only CJS targets are queried. Pure ESM chunks need neither a
            // graph-sized membership set nor a second walk of all imports.
            var in_chunk: ?std.DynamicBitSet = null;
            defer if (in_chunk) |*set| set.deinit();
            for (sorted_mods) |mod_idx| {
                const m = graph.getModule(mod_idx) orelse continue;
                if (m.wrap_kind != .cjs) continue;
                if (in_chunk == null) in_chunk = try std.DynamicBitSet.initEmpty(allocator, module_count);
                in_chunk.?.set(@backingInt(mod_idx));
            }
            if (in_chunk) |*set| for (sorted_mods) |mod_idx| {
                const m = graph.getModule(mod_idx) orelse continue;
                try parent.collectEarlyCjsInits(allocator, graph, linker, m, set, &early_cjs_inits);
            };
            parent.sortEarlyCjsInits(&early_cjs_inits);
        }
        var pending_cjs: []const parent.EarlyCjsInit = early_cjs_inits.items;
        var star_copies: @import("star_copies.zig").Pending = .{};
        defer star_copies.deinit(allocator);
        for (sorted_mods) |mod_idx| try star_copies.add(allocator, linker, graph.getModule(mod_idx) orelse continue);
        star_copies.sort();

        // Each module body is independent after this chunk's rename table is
        // finalized. Emit large chunks in parallel, then keep import rewriting,
        // sourcemap assembly, and output concatenation in deterministic order.
        var pm_deferred_exports: parent.DeferredAsyncEntryExports = .{ .module_index = entry_mod_idx orelse 0 };
        defer if (pm_deferred_exports.value) |value| allocator.free(value);
        defer if (pm_deferred_exports.init_name) |value| allocator.free(value);
        defer if (pm_deferred_exports.namespace_name) |value| allocator.free(value);
        var pm_emit_options = if (reg_split) iife_emit_opts.* else options.*;
        if (pm_async_import_depth > 0 or pm_protocol_owner != null) {
            if (entry_mod_idx == null) return error.MissingAsyncEntryExportOwner;
            pm_emit_options.defer_async_entry_exports = &pm_deferred_exports;
            pm_deferred_exports.pm_protocol = pm_protocol_owner != null;
            // The implementation remains a namespace/readiness provider. Only
            // its separately planned public facade projects the default scalar.
            for (facades) |facade| if (facade.chunk_index == chunk.index) {
                if (pm_protocol_owner != facade.module_index) return error.InvalidPublicEntryFacadeOwner;
                pm_deferred_exports.cjs_value = false;
                break;
            };
        }
        var split_deferred_exports: parent.DeferredAsyncEntryExports = .{ .module_index = entry_mod_idx orelse 0, .cjs_value = !chunk_is_user_entry or options.format == .cjs };
        defer if (split_deferred_exports.value) |value| allocator.free(value);
        var split_emit_options = if (reg_split) iife_emit_opts.* else options.*;
        const split_contexts = try allocator.alloc(parent.DeferredAsyncEntryExports, if (split_needs_readiness) module_count else 0);
        defer allocator.free(split_contexts);
        for (split_contexts, 0..) |*context, index| context.* = .{ .module_index = @intCast(index), .cjs_value = !chunk_is_user_entry or options.format == .cjs };
        defer for (split_contexts) |context| {
            if (context.value) |value| allocator.free(value);
            if (context.init_name) |value| allocator.free(value);
            if (context.namespace_name) |value| allocator.free(value);
        };
        if (split_needs_readiness) {
            for (sorted_mods) |index| {
                const owner = graph.getModule(index) orelse return error.InvalidTlaReadinessOwner;
                if (owner.wrap_kind == .esm and owner.in_async_cone)
                    split_contexts[index.toU32()].internal_module = true;
            }
            split_emit_options.deferred_module_exports = split_contexts;
            if (!chunk_is_user_entry) split_emit_options.output_exports = .named;
            if (entry_mod_idx != null) split_emit_options.defer_async_entry_exports = &split_deferred_exports;
        }
        const is_internal_file = !options.preserve_modules and options.format != .esm and entry_mod_idx != null and
            @import("runtime_helpers.zig").splitExportsMode(graph.getModule(@fromBackingInt(entry_mod_idx.?)) orelse return error.InvalidEntryModule, options.output_exports) != options.output_exports;
        if (is_internal_file) split_emit_options.output_exports = .named;
        const internal_readiness_helper = if (graph.tla_readiness_all) |known|
            chunk.modules.items.len == 1 and chunk.modules.items[0] == known.module_index
        else
            false;
        if (internal_readiness_helper) pm_emit_options.output_exports = .named;
        const base_module_emit_options = if (pm_async_import_depth > 0 or pm_protocol_owner != null or internal_readiness_helper) &pm_emit_options else if (split_needs_readiness or is_internal_file) &split_emit_options else if (reg_split) iife_emit_opts else options;
        var literals_by_module: ModuleLiterals = .empty;
        defer {
            var maps = literals_by_module.valueIterator();
            while (maps.next()) |literals| {
                var values = literals.valueIterator();
                while (values.next()) |value| allocator.free(value.*);
                literals.deinit(allocator);
            }
            literals_by_module.deinit(allocator);
        }
        for (chunk.modules.items) |index| {
            const owner = graph.getModule(index) orelse return error.InvalidPmNamespaceCallsite;
            const registry = @import("../graph/legacy_initialization_registry.zig");
            if (!options.preserve_modules and owner.legacy_lexical_writes.len == 0 and owner.legacy_lexical_reads.len == 0) continue;
            const slot = try literals_by_module.getOrPut(allocator, index);
            if (slot.found_existing) return error.InvalidLexicalInitializationRegistry;
            const compiler_literals = slot.value_ptr;
            compiler_literals.* = .empty;
            if (reg_split) if (owner.legacy_module_identity) |identity| {
                // Registry factories execute in a private cache keyed by the
                // same ID as require(). Root it for relativeFile's ".." rule.
                const id = try std.fmt.allocPrint(allocator, "/{s}", .{reg_ids[ci]});
                defer allocator.free(id);
                for (identity.captures.items) |capture|
                    try putCompilerLiteral(compiler_literals, allocator, @backingInt(capture.meta), try quoteChunkPath(allocator, id));
            };
            if (owner.legacy_lexical_writes.len != 0) {
                try registry.validate(graph, owner);
                for (owner.legacy_lexical_writes) |receipt|
                    try appendLexicalRegistryModulePath(allocator, graph, chunk_graph, chunk, options, reg_ids, owner, owner, receipt.key, compiler_literals);
            }
            if (owner.legacy_lexical_reads.len != 0) {
                try @import("../graph/legacy_lexical_reads.zig").validate(graph, owner);
                for (owner.legacy_lexical_reads) |receipt| if (receipt.registry_key) |key| {
                    try appendLexicalRegistryModulePath(allocator, graph, chunk_graph, chunk, options, reg_ids, owner, receipt.plan.module, key, compiler_literals);
                };
            }
            for (owner.import_records) |record| {
                const proof = record.pm_namespace_projection orelse continue;
                if (!options.preserve_modules or options.format != .cjs or chunk.modules.items.len != 1) return error.InvalidPmNamespaceCallsite;
                try @import("runtime/pm_dynamic_namespace.zig").validate(graph, owner, record);
                const helper = graph.tla_readiness_all orelse return error.InvalidPmNamespaceCallsite;
                const helper_chunk = chunk_graph.getModuleChunk(helper.module_index);
                const target_chunk = chunk_graph.getModuleChunk(record.resolved);
                if (helper_chunk.isNone() or target_chunk.isNone()) return error.InvalidPmNamespaceCallsite;
                var helper_path: std.ArrayListUnmanaged(u8) = .empty;
                defer helper_path.deinit(allocator);
                var target_path: std.ArrayListUnmanaged(u8) = .empty;
                defer target_path.deinit(allocator);
                try appendChunkOutputPath(chunk_graph.getChunk(helper_chunk), &helper_path, allocator, options);
                try appendChunkOutputPath(chunk_graph.getChunk(target_chunk), &target_path, allocator, options);
                const relative = try computeRelativePath(allocator, std.fs.path.dirname(helper_path.items) orelse "", target_path.items, "");
                defer allocator.free(relative);
                const target = graph.getModule(record.resolved) orelse return error.InvalidPmNamespaceCallsite;
                const quoted = try quoteChunkPath(allocator, relative);
                try putCompilerLiteral(compiler_literals, allocator, @backingInt(proof.path_node), quoted);
                const init_key = try std.json.Stringify.valueAlloc(allocator, try target.esmWrapperName(try target.esmInitSymbol(), null), .{});
                try putCompilerLiteral(compiler_literals, allocator, @backingInt(proof.init_node), init_key);
                const namespace_key = try std.json.Stringify.valueAlloc(allocator, try target.esmWrapperName(try target.esmNamespaceSymbol(), null), .{});
                try putCompilerLiteral(compiler_literals, allocator, @backingInt(proof.namespace_node), namespace_key);
            }
        }
        var literal_emit_options = base_module_emit_options.*;
        literal_emit_options.browser_worker_base = browser_worker_base;
        literal_emit_options.strict_scope = strict_scope;
        var native_self_specifier: ?[]const u8 = null;
        defer if (native_self_specifier) |specifier| allocator.free(specifier);
        if (options.preserve_modules and options.format == .esm and chunk.modules.items.len == 1) {
            const owner = graph.getModule(chunk.modules.items[0]) orelse return error.InvalidDefaultNameProducer;
            if (owner.wrap_kind == .none and @import("../graph/legacy_default_names.zig").hasDemand(owner)) {
                const path = try relativeChunkImportPath(allocator, chunk, chunk, options);
                defer allocator.free(path);
                native_self_specifier = try quoteChunkPath(allocator, path);
                literal_emit_options.native_self_default_import = .{
                    .owner = owner,
                    .quoted_specifier = native_self_specifier.?,
                };
            }
        }
        const module_emit_options = &literal_emit_options;
        const parallelism = graph.runtime.parallelism(graph.max_threads);
        const parallel_emit = io != null and graph.max_threads != 1 and parallelism > 1 and
            (sorted_mods.len >= 32 or (options.format == .esm and !options.dev_mode and !options.preserve_modules and
                graph.native_async_module_members.count() == 0 and largeChunk(graph, sorted_mods)));
        // Keep enough bodies in flight to balance workers while bounding the
        // code and source map memory retained until their ordered join.
        const emit_batch_size = if (parallel_emit)
            @min(sorted_mods.len, @min(@as(usize, max_emit_batch), @max(@as(usize, 1024), parallelism *| @as(usize, 512))))
        else
            1;
        // A serial batch contains one module. Keep its scratch and the
        // update writer for this chunk only, before renaming the next one.
        var serial = parent.ModuleScratch.init(allocator);
        defer serial.deinit();
        var update_imports: parent.UpdateImports = .{};
        defer update_imports.deinit(allocator);
        var batch_start: usize = 0;
        while (batch_start < sorted_mods.len) {
            const batch_end = @min(batch_start + emit_batch_size, sorted_mods.len);
            const batch_mods = sorted_mods[batch_start..batch_end];
            var single_result = [1]ChunkModuleEmitResult{.{}};
            const module_results: []ChunkModuleEmitResult = if (parallel_emit)
                try allocator.alloc(ChunkModuleEmitResult, batch_mods.len)
            else
                single_result[0..];
            // Joined bodies have already been copied into the chunk. Keep
            // only the unconsumed suffix for cleanup if a later join fails.
            var pending = module_results;
            defer {
                for (pending) |*result| result.deinit(allocator);
                if (parallel_emit) allocator.free(module_results);
            }
            const batch: ChunkBatch = .{
                .allocator = allocator,
                .sorted_mods = batch_mods,
                .graph = graph,
                .options = module_emit_options,
                .linker = linker,
                .entry_mod_idx = body_entry_idx,
                .used_names_by_modidx = used_names_by_modidx,
                .shaker = shaker,
                .with_sourcemap = chunk_sm != null,
                .initialized_namespaces = &initialized_namespaces,
                .literals_by_module = &literals_by_module,
                .results = module_results,
                .holder_reservations = &holder_reservations,
            };
            if (parallel_emit) {
                var total: usize = 0;
                for (module_results, batch_mods) |*result, index| {
                    result.* = .{ .weight = moduleWeight(graph, index) };
                    total += result.weight;
                }
                const emit_io = io.?;
                const remotes = if (linker) |l| l.staticRemoteCollector() else null;
                if (remotes) |c| try c.beginBatch(linker.?.allocator, graph.moduleCount());
                defer if (remotes) |c| c.endBatch();
                if (linker) |l| @constCast(l).freeze();
                defer if (linker) |l| @constCast(l).thaw();
                batch.dispatch(emit_io, total, parallelism);
                if (remotes) |c| {
                    for (batch_mods) |idx| try c.publish(linker.?.allocator, idx.toUsize());
                }
            } else {
                batch.emit(&serial, .{ .lo = 0, .hi = 1 }, true);
            }
            try prepareBatchJoin(allocator, &chunk_output, if (chunk_sm) |*sm| sm else null, module_results, options.minify_whitespace and batch_end == sorted_mods.len);

            for (batch_mods, 0..) |mod_idx, batch_pos| {
                const module_result = &pending[0];
                pending = pending[1..];
                defer module_result.deinit(allocator);

                const sorted_pos = batch_start + batch_pos;
                if (strictness == .from and strictness.from == sorted_pos) {
                    strict_function = .{ .arrow = !options.unsupported.arrow, .minify = options.minify_whitespace };
                    try strict_function.?.open(&chunk_output, allocator);
                    if (linker) |l| if (l.use_shared_ns_preamble) try l.appendSharedNamespacePreambleFiltered(&chunk_output, &strict_namespaces);
                }
                const mi = @backingInt(mod_idx);
                if (mi >= module_count) continue;
                const m = graph.getModule(mod_idx) orelse continue;

                const is_entry = if (entry_mod_idx) |ei| mi == ei else false;
                const emitted_code = module_result.code orelse continue;
                const published_code = try parent.allocPublishedTdz(allocator, linker, options, m, emitted_code);
                defer if (published_code) |text| allocator.free(text);
                const raw_code = published_code orelse emitted_code;
                if (module_result.native_self_import) {
                    if (physical_imports != null) return error.InvalidDefaultNameProducer;
                    var physical: PhysicalChunkImports = .{};
                    defer physical.deinit(allocator);
                    for (chunk.cross_chunk_imports.items) |dependency| try physical.record(allocator, dependency);
                    try physical.record(allocator, chunk.index);
                    physical_imports = try physical.order.toOwnedSlice(allocator);
                }
                const module_mappings = module_result.mappings;
                const module_names = module_result.names;

                // 동적 import 경로 리라이트: import('./page') → import('./page.js')
                const body = if (options.metafile) |r| r.body(m.index) else null;
                if (module_mappings != null or body != null) moved_mappings.reset(module_mappings orelse &.{});
                defer if (module_mappings != null or body != null) moved_mappings.reset(&.{});
                if (body) |b| moved_mappings.boundaries = b.marks();
                const rewritten_code = try rewriteDynamicImports(allocator, raw_code, m, graph, chunk_graph, options.public_path, options, reg_ids, linker, &compiler_snippets, if (module_mappings != null or body != null) &moved_mappings else null);
                defer if (rewritten_code) |code| allocator.free(code);
                const code = rewritten_code orelse raw_code;

                // entry 모듈(또는 preserve-modules의 단일 모듈)의 directive prologue 추출.
                // "use client"/"use server"는 청크 최상단으로 호이스팅되어야 RSC가 인식.
                const should_hoist = is_entry or options.preserve_modules;
                const stripped = if (should_hoist)
                    extractLeadingDirectives(code, &hoisted_directives, allocator) catch code
                else
                    code;

                if (emit_top_level_rbm and !rbm_calls_emitted and shouldInsertRunBeforeMainBefore(sorted_pos, rbm_insert_after_pos)) {
                    try appendRunBeforeMainCalls(&chunk_output, allocator, graph, options.run_before_main, options, if (linker) |l| &l.rename_table else null);
                    rbm_calls_emitted = true;
                }

                if (pending_cjs.len > 0)
                    try parent.appendEarlyCjsInitsBefore(&chunk_output, allocator, &pending_cjs, m, linker, options.minify_whitespace);
                try star_copies.writeBefore(&chunk_output, allocator, linker, m);

                const module_start: TextPosition = if (module_mappings == null)
                    .{}
                else if (pm_instantiation_owner != null)
                    (TextPosition{}).after(chunk_output.items[0..pm_definition_pos]).after(pm_definition_code.items)
                else
                    module_end.of(chunk_output.items);
                const definition_output = if (pm_instantiation_owner != null) &pm_definition_code else &chunk_output;
                if (!options.minify_whitespace) {
                    try definition_output.appendSlice(allocator, "//#region ");
                    try definition_output.appendSlice(allocator, std.fs.path.basename(m.path));
                    try definition_output.append(allocator, '\n');
                }

                // 모듈 매핑: codegen mapping + region/endregion fill 까지 dev.zig 가 처리.
                if ((chunk_sm != null and module_mappings != null) or body != null)
                    try moved_mappings.replaceStart(code, code.len - stripped.len, "");
                if (chunk_sm) |*sm| if (module_mappings != null) {
                    const marker_lines: u32 = if (options.minify_whitespace) 0 else 1;
                    // The worker measured the unchanged minified body. A
                    // rewrite or region markers invalidate that measurement.
                    const measured = marker_lines == 0 and pm_instantiation_owner == null and
                        published_code == null and rewritten_code == null and stripped.len == emitted_code.len;
                    if (measured) module_end.advance(stripped.len, module_result.extent);
                    try parent.addModuleMappings(.{
                        .sm = sm,
                        .module_id = parent.sourcemapSourcePath(m.path, options),
                        .source = m.ownSource(),
                        .borrow_source = !options.dev_mode and !options.sourcemap.lazy,
                        .maps = moved_mappings.items,
                        .codegen_line = measured and !moved_mappings.copied and module_result.body.codegen_line,
                        .module_names = module_names,
                        .name_scratch = &mapping_names,
                        .start = module_start,
                        .sources_content = options.sourcemap.sources_content,
                        .pre_lines = marker_lines,
                        .total_code_lines = if (measured) module_result.extent.line else @intCast(std.mem.count(u8, stripped, "\n")),
                        .post_lines = marker_lines,
                        .plugin_source_maps = m.plugin_source_maps,
                    });
                };

                if (pm_instantiation_owner) |owner| {
                    if (m.index != owner or !m.wrap_kind.isWrapped() or (pm_protocol_owner != null and m.wrap_kind != .esm)) return error.InvalidAsyncEntryExportOwner;
                    // Instantiation definitions precede recursive require;
                    // evaluation stays behind the registered initializer.
                    try pm_definition_code.appendSlice(allocator, stripped);
                } else try chunk_output.appendSlice(allocator, stripped);
                if (metafile) |file| if (m.runtime_helper_source == null) {
                    try file.recordModule(m.index, definition_output.items, definition_output.items.len - stripped.len, body);
                    if (pm_instantiation_owner != null)
                        file.prepend((TextPosition{}).after(chunk_output.items[0..pm_definition_pos]), 0);
                };
                if (!options.minify_whitespace) try definition_output.appendSlice(allocator, "//#endregion\n");

                // dev+split per-module HMR code 수집 (RFC_LAZY_DEV_MODULE_HMR PR-1).
                // 단일 번들(emitter.zig)과 *동일* 형식(wrapDevModuleCode)으로 모은다 — HMR
                // client 가 두 경로 산출을 구분 없이 eval. concat 용 region marker 는 제외하고
                // rewriteDynamicImports 거친 `code` 를 wrap. PR-1 은 수집(인프라)만 — 글로벌
                // 레지스트리 부트스트랩/클라이언트 적용은 후속 PR. sourcemap 은 후속(PR 범위 축소).
                if (collect_dev_codes) {
                    const mod_id = parent.makeModuleId(m.path, options.root_dir);
                    const imports = try update_imports.declare(allocator, linker, m, code, browser_worker_base, hmr_runtime_names);
                    defer allocator.free(imports);
                    const hmr_code = try parent.wrapDevModuleCode(allocator, code, mod_id, imports, options.sourcemap.enable, hmr_runtime_names);
                    errdefer allocator.free(hmr_code);
                    const id_dup = try allocator.dupe(u8, mod_id);
                    errdefer allocator.free(id_dup);
                    try chunk_dev_codes.append(allocator, .{ .id = id_dup, .code = hmr_code, .module = m.index, .passed_exports = try passed.seenBy(m) });
                }
            }
            batch_start = batch_end;
        }
        try star_copies.writeBefore(&chunk_output, allocator, linker, null);
        if (emit_top_level_rbm and !rbm_calls_emitted) {
            try appendRunBeforeMainCalls(&chunk_output, allocator, graph, options.run_before_main, options, if (linker) |l| &l.rename_table else null);
            rbm_calls_emitted = true;
        }

        // RSC 디렉티브 충돌 검증 (Next.js 스펙).
        // These warnings are printed at once, so they have to come in the order of the chunks.
        if (linker != null and linker.?.is_fork and hasRscDirectiveConflict(hoisted_directives.items)) return error.ChunksMustBeWrittenInOrder;
        warnRscDirectiveConflict(graph.runtime.diagnostics, hoisted_directives.items, chunk.rel_dir orelse "<chunk>");

        // dev_split (RFC_LAZY_DEV_MODULE_HMR PR-2): 청크의 hoisted wrapped 모듈 init 트리거.
        // production 은 모듈이 wrap 안 돼 청크 factory 실행 = 즉시 init 이지만, dev wrap-all 은
        // 모듈을 `init_X = __esm({...})` 로 lazy wrap. 청크 factory 가 init 을 안 부르면 아래
        // cross-chunk `exports.x = local` 이 init 전 값(undefined)을 스냅샷 → cross-chunk 소비자가
        // `const {x} = __zntc_require(...)` 로 undefined 캡처(const export = s/tag undefined 버그;
        // 함수는 hoisting 으로 정상이라 const 만 노출됐다, follow-up #A).
        // ⚠️ user-entry 청크의 *entry 모듈 자체* 는 제외 — 1015 블록 + bootstrap 이 init 하며
        // 그게 앱 실행 시점이라 여기서 당겨 실행하면 안 된다. hoisted **dep** 모듈만 선-init 해
        // const export 스냅샷을 채운다(entry 도 dep 를 import 해 hoist 시킨 경우 포함).
        // __esm memoize=중복 무해.
        if (dev_split_chunk) {
            for (sorted_mods) |mod_idx| {
                const mi = @backingInt(mod_idx);
                if (mi >= module_count) continue;
                // user-entry 청크: entry 모듈 자체는 skip(1015 블록/bootstrap 이 init).
                if (chunk_is_user_entry) {
                    if (entry_mod_idx) |ei| {
                        if (mi == ei) continue;
                    }
                }
                const m = graph.getModule(mod_idx) orelse continue;
                const tla = isTlaEsmModule(m);
                if (m.wrap_kind.isWrapped() and !tla) {
                    try parent.appendModuleCall(&chunk_output, allocator, m, if (linker) |l| &l.rename_table else null);
                }
            }
        }

        // (#4510) **CJS 모듈을 동적 import** 한 청크(`import('./x.cjs')` → dynamic entry 청크).
        // CJS 는 정적 export 가 없어 buildFinalExports 가 null 을 주고, codegen 도 `__commonJS`
        // wrapper 선언만 낸다 → 청크가 (a) 모듈 본문을 **실행조차 안 하고** (b) 아무것도 export
        // 하지 않아, `await import('./x.cjs')` 가 빈 namespace 를 준다.
        // require_X() 호출 자체가 모듈 본문 실행이라 (a)도 함께 해결된다(__commonJS memoize →
        // 다른 청크가 이미 실행했으면 캐시된 exports 재사용, 인스턴스 1개 유지).
        // user entry 청크는 대상 아님 — 그쪽은 bootstrap/`emitCjsEntryExports` 계약이 따로 있다.
        //
        // (#4522) 실어 보내는 값은 **namespace 통째**(`__toESM(require_x())`)여야 한다.
        // 예전엔 `default` 슬롯 하나(`__toESM(require_x()).default`)만 내보냈는데, CJS 의
        // named 멤버는 ESM `export` 문법으로 **정적으로 표현할 수 없어**(CJS 는 정적 export 가
        // 없다) 그대로 유실됐다 → `(await import('./x.cjs')).foo` 가 undefined.
        // 같은-청크 경로는 `import()` **호출 자체**를 `__toESM(require_x())` 표현식으로 치환해
        // namespace 가 통째로 살아남는다 — 그래서 같은 소스가 청킹에 따라 갈렸다.
        // 이제 두 경로가 **같은 값**을 만든다. 소비자는 `.default` 로 벗긴다
        // (`rewriteDynamicImports` 의 cross-chunk 분기 — 그쪽 주석 참조).
        // node/rolldown/rspack 모두 named 멤버를 노출한다(esbuild 만 예외).
        // (#4524) preserve-modules 의 **CJS 모듈 파일**: `require_X` 썽크를 export 한다.
        // CJS 는 정적 export 가 없어 파일 경계를 넘을 수단이 이 썽크뿐이다. 예전엔 아무것도
        // export 하지 않아 소비자가 썽크를 **렉시컬 참조**했고(다른 파일의 지역변수!)
        // `ReferenceError: require_X is not defined` 였다 — 정적 import 조차 못 썼다.
        //
        // interop 은 소비자가 자기 preamble(`var d = require_X()` / `__toESM(require_X())`)로
        // 이미 한다 — 이름만 건너오면 된다. splitting 처럼 provider 가 interop 값을 전역명으로
        // materialize 하는 건 **번들링 기법**이라, "모듈 하나 = 파일 하나, 자기 모양 유지" 인
        // preserve-modules 계약에 맞지 않는다. rolldown 도 썽크를 export 한다.
        //
        // `export default require_X();` 는 방출된 파일을 **단독으로** import 했을 때의 Node
        // CJS↔ESM 계약(default = module.exports)을 맞춘다(rolldown 동일).
        // 소비자(cross_chunk_imports 분기)의 조건과 **정확히 같아야** 한다 — provider 만
        // format 을 보고 있으면 `--format=cjs` 에서 소비자가 `const { require_X } =
        // require("./x.js")` 를 내는데 provider 는 아무것도 안 깔아 undefined 다.
        if (preserveModulesWrapperChunk(chunk, graph, options)) |em_idx| pm_wrap_export: {
            const em = graph.getModule(em_idx) orelse break :pm_wrap_export;
            // (#4528) ⚠️ 래퍼 심볼은 **canonical(미-mangle) 이름**으로 통일한다(rename_table 미사용).
            // `rename_table` 은 **청크별**이라 같은 심볼이 provider emit 시점과 consumer emit
            // 시점에 다른 이름으로 해석됐다 → `import{o}` vs `export{require_a}` 로 어긋나
            // `--minify` 빌드가 통째로 깨졌다. 게다가 청크 **본문**은 canonical 을 그대로 쓴다
            // (래퍼 선언은 emitter 가 직접 찍는다 — codegen 의 rename 대상이 아니다).
            // 그러니 canonical 하나로 맞추면 본문·provider·consumer 3자가 항상 일치한다.
            const names = try wrapperNamesFor(allocator, em, null);
            defer names.deinit(allocator);
            const min = options.minify_whitespace;

            // ⚠️ 래퍼를 **호출**하면 안 된다(`export default require_X();` 금지).
            // 그건 CJS 본문을 provider 파일 **평가 시점**에 실행시킨다:
            //  - CJS↔CJS 순환: `a.cjs` ⇄ `b.cjs` 에서 b.js 가 먼저 평가되며, 아직 미평가인
            //    a.js 의 `require_a`(hoisted `var`, undefined)를 호출 → TypeError.
            //    node 는 require 가 lazy 라 이 순환을 정상 처리한다.
            //  - 조건부 require(`if (x) require('./heavy')`)의 부수효과가 **무조건** 시작 시
            //    실행된다.
            // 래퍼 **선언만** 내보내면 호출 시점이 소비자에게 남아 node 의 lazy 의미가 보존된다.
            // (rolldown 은 `export default require_X();` 를 내지만 같은 순환 위험을 안는다.)
            // (#4528) **user entry** 는 그 파일이 곧 프로그램의 시작점이다 — wrap 된 CJS 는
            // 아무도 `require_X()` 를 부르지 않아 **본문이 아예 실행되지 않았다**(`console.log`
            // 조차 안 찍힘). entry 는 여기서 직접 호출한다. dep 청크는 여전히 lazy 다
            // (eager 호출은 CJS 순환을 죽인다 — 위 주석 참조).
            // ⚠️ preserve-modules 는 **모든 모듈이 자기 entry_point 청크**라 `chunk_is_user_entry`
            // 가 전부 참이다 — 그걸 쓰면 dep 까지 eager 호출해 CJS 순환이 다시 죽는다.
            // 진짜 진입점은 모듈의 `is_entry_point` 플래그다.
            // **user entry** 는 그 파일이 곧 프로그램의 시작점이다 — wrap 된 모듈은 아무도
            // 래퍼를 부르지 않아 **본문이 아예 실행되지 않았다**(`console.log` 조차 안 찍힘).
            // entry 만 여기서 직접 호출한다. dep 은 여전히 lazy 다(eager 호출은 순환을 죽인다).
            //
            // ⚠️ ESM-wrap entry 도 대상이다 — `.cjs` 만 보면 `init_X()` 가 아무 데서도 안 불려
            // 본문이 통째로 미실행이다(같은 결함의 절반만 고친 꼴).
            //
            // ⚠️ **순환에 낀 entry 를 제외하면 안 된다** — entry 가 순환에 끼는 건 흔하고
            // (`main.cjs` ⇄ `b.cjs`), 제외하면 진입점 본문이 아예 안 돈다(조용한 무동작).
            // 단일 entry 순환은 정상 동작한다: 상대(dep)는 eager 호출을 안 하므로 entry 본문이
            // 먼저 돌고 그 안에서 dep 썽크를 부른다 — node 와 같은 순서다.
            // **다중 entry 가 서로 순환**하면(rollup 식 "모든 파일이 entry") ESM 평가 순서상
            // 먼저 평가되는 쪽이 아직 미평가인 상대의 `var require_X`(=undefined)를 불러
            // TypeError 다 — node 는 require 가 dynamic 이라 되지만 ESM 출력으로는 흉내낼 수
            // 없다. 그건 별도 이슈로 남긴다(예전엔 본문이 아예 안 돌아 **조용히** 틀렸다).
            const pm_entry_call = em.is_entry_point and em.wrap_kind.isWrapped() and pm_protocol_owner == null and pm_sync_facade_owner == null;
            const pm_import_call = !em.is_entry_point and em.wrap_kind == .cjs and pm_protocol_owner == null and pm_sync_facade_owner == null and
                onlyPlainModulesImport(graph, em, shaker != null, options.format == .cjs);

            if (options.format == .cjs) {
                // Instantiate the exact source init/namespace transport before
                // recursive requires. Only the public facade evaluates it.
                const transport_output = if (pm_sync_facade_owner != null) &pm_definition_code else &chunk_output;
                for ([_]?[]const u8{ names.a, names.b }) |maybe| {
                    const n = maybe orelse continue;
                    try transport_output.appendSlice(allocator, "exports.");
                    try transport_output.appendSlice(allocator, n);
                    try transport_output.appendSlice(allocator, if (min) "=" else " = ");
                    try transport_output.appendSlice(allocator, n);
                    try transport_output.appendSlice(allocator, if (min) ";" else ";\n");
                }
                if (pm_entry_call) {
                    if (em.wrap_kind == .cjs) {
                        // 원본 `.cjs` 진입점과 같은 계약: 본문을 실행하고 그 exports 를 노출.
                        // ⚠️ `module.exports = …` 는 exports **객체를 교체**한다 — 바로 위에서 깐
                        // `exports.require_X` 가 사라져, 이 entry 를 import 하는 다른 파일의
                        // forwarding 썽크가 `undefined.apply` 로 죽는다. 교체 뒤에 **다시 붙인다**.
                        try chunk_output.appendSlice(allocator, if (min) "module.exports=" else "module.exports = ");
                        try chunk_output.appendSlice(allocator, names.a);
                        try chunk_output.appendSlice(allocator, if (min) "();" else "();\n");
                        try chunk_output.appendSlice(allocator, "if(module.exports&&(typeof module.exports==\"object\"||typeof module.exports==\"function\"))module.exports.");
                        try chunk_output.appendSlice(allocator, names.a);
                        try chunk_output.appendSlice(allocator, if (min) "=" else " = ");
                        try chunk_output.appendSlice(allocator, names.a);
                        try chunk_output.appendSlice(allocator, if (min) ";" else ";\n");
                    } else {
                        // ESM-wrap entry: 본문 실행만(exports 는 exports_X 가 들고 있다).
                        try chunk_output.appendSlice(allocator, names.a);
                        try chunk_output.appendSlice(allocator, if (min) "();" else "();\n");
                    }
                } else if (pm_import_call) try chunk_output.print(allocator, "{s}();{s}", .{ names.a, if (min) "" else "\n" });
            } else {
                try chunk_output.appendSlice(allocator, if (min) "export{" else "export { ");
                if (metafile) |file| {
                    try file.addExport(names.a);
                    if (names.b) |b| try file.addExport(b);
                }
                try chunk_output.appendSlice(allocator, names.a);
                if (names.b) |b| {
                    try chunk_output.appendSlice(allocator, if (min) "," else ", ");
                    try chunk_output.appendSlice(allocator, b);
                }
                try chunk_output.appendSlice(allocator, if (min) "};" else " };\n");
                if (pm_entry_call) {
                    if (em.wrap_kind == .cjs) {
                        // 본문 실행 + node CJS↔ESM 계약(default = module.exports).
                        try chunk_output.appendSlice(allocator, "export default ");
                        if (metafile) |file| try file.addExport("default");
                        try chunk_output.appendSlice(allocator, names.a);
                        try chunk_output.appendSlice(allocator, if (min) "();" else "();\n");
                    } else {
                        // ESM-wrap entry: 본문 실행만.
                        try chunk_output.appendSlice(allocator, names.a);
                        try chunk_output.appendSlice(allocator, if (min) "();" else "();\n");
                    }
                } else if (pm_import_call) try chunk_output.print(allocator, "{s}();{s}", .{ names.a, if (min) "" else "\n" });
            }
        }

        if (!options.preserve_modules) cjs_dyn_entry: {
            const info = switch (chunk.kind) {
                .entry_point => |i| i,
                .common, .manual => break :cjs_dyn_entry,
            };
            if (!info.is_dynamic) break :cjs_dyn_entry;
            const em = graph.getModule(info.module) orelse break :cjs_dyn_entry;
            if (em.wrap_kind != .cjs) break :cjs_dyn_entry;
            const l = linker orelse break :cjs_dyn_entry;
            // 진짜 `import()` 대상이면 **namespace 통째**(#4522), federation expose /
            // plugin emitFile 이면 기존 계약(`default` = module.exports 값) 그대로.
            const is_ns = dynamicCjsNamespaceEntry(chunk, graph, true, options.preserve_modules) != null;
            const member = if (is_ns) linker_mod.CJS_NS_EXPORT_NAME else "default";
            // Whoever wants the other kind makes it of this one, see `rewriteDynamicImports`.
            const interop = if (is_ns) l.importCallInterop(em) orelse .node else l.sharedCjsInterop(em, member) orelse .babel;
            const expr = try l.cjsInteropAccessExpr(allocator, em, member, interop);
            defer allocator.free(expr);
            const min = options.minify_whitespace;
            if (options.format == .esm) {
                try chunk_output.appendSlice(allocator, "export default ");
                if (metafile) |file| try file.addExport("default");
            } else {
                try chunk_output.appendSlice(allocator, if (min) "exports.default=" else "exports.default = ");
            }
            try chunk_output.appendSlice(allocator, expr);
            try chunk_output.appendSlice(allocator, if (min) ";" else ";\n");
        }

        // 크로스 청크 export: exports_to에 심볼이 있으면 export 문 생성.
        // 다른 청크가 이 청크에서 심볼을 가져가는 경우에만 출력.
        // preserve-modules에서는 모듈 자체의 export가 유지되므로 cross-chunk export 불필요.
        // linker가 심볼을 rename한 경우 export { local_name as export_name } 형태로 출력.
        // PR-3b-ii: lazy reg(IIFE/CJS) entry 청크는 소비자(동적 청크)가 시작 시 미파싱이라
        // exports_to 가 비어도 export-all 해야 하므로 별도로 진입한다.
        const lazy_reg_entry = graph.lazy_compilation and entry_mod_idx != null and (options.format == .cjs or reg_split);
        // Wrapped PM modules publish their complete public surface through
        // final_export_entries. Cross-chunk aliases may still require additional
        // export keys; remove only keys that the public writer already owns.
        const pm_wrapped_esm_provider = options.preserve_modules and blk: {
            const mi = preserveModulesWrapperChunk(chunk, graph, options) orelse break :blk false;
            const em = graph.getModule(mi) orelse break :blk false;
            break :blk em.wrap_kind == .esm;
        };
        if ((chunk.exports_to.count() > 0 or lazy_reg_entry) and
            (!options.preserve_modules or pm_wrapped_esm_provider))
        xchunk_exports: {
            // 결정론적 출력을 위해 이름을 정렬
            // exports_to is already a set. Its keys need ordering only.
            var export_names = try std.ArrayList([]const u8).initCapacity(allocator, chunk.exports_to.count());
            defer export_names.deinit(allocator);
            var eit = chunk.exports_to.keyIterator();
            while (eit.next()) |key| export_names.appendAssumeCapacity(key.*);
            std.mem.sort([]const u8, export_names.items, {}, types.stringLessThan);

            // cjs(P3-A pm / P3-B splitting): 청크가 .js 로 require 되므로
            // ESM `export {}` 를 emit 하면 Node 가 CJS 로 로드 → SyntaxError.
            //  - common/manual 청크(entry 모듈 없음): emitCjsEntryExports 가
            //    안 도므로 cross-chunk 노출 수단이 이 경로뿐 → `exports.x=local;`.
            //  - entry/dynamic 청크(entry_mod_idx != null): entry 모듈 exports
            //    를 emitCjsEntryExports 가 이미 `exports.x`(default/__esModule
            //    interop 포함)로 깔며, cross-chunk 소비자도 그 동일 객체를
            //    require 로 읽음 → 여기서 또 emit 하면 이중정의·module.exports=
            //    재대입 손상·re-export local 미바인딩(ReferenceError). 따라서
            //    **emit 생략**(emitCjsEntryExports 에 일임)이 정확.
            //  - IIFE(reg_split): factory 가 `exports`/`module`/`require`
            //    파라미터를 주므로 CJS 와 동일 모델. entry/dynamic 청크는
            //    emitCjsEntryExports(emitter 가 iife_split_factory 시 CJS 경로로
            //    라우팅 — Edit 9)가 factory-bound exports 를 깔고, common/manual
            //    은 이 경로가 cross-chunk `exports.x=local;`. → cjs 와 동일하게
            //    entry 청크는 break(이중정의·module.exports= 손상 방지).
            const reg_fmt = options.format == .cjs or reg_split;
            // (#4528) ⚠️ preserve-modules 의 **wrap 된 ESM provider** 는 예외다.
            // 이 break 의 전제("entry 모듈 export 는 emitCjsEntryExports 가 이미 깐다")가
            // 거짓이다 — wrap 된 모듈은 export 가 `__export(exports_X, …)` 로 들어가고
            // emitCjsEntryExports 를 타지 않는다. break 하면 `exports.tag` 가 어디서도 안 나와
            // 소비자가 `TypeError: tag is not a function`.
            if (reg_fmt and entry_mod_idx != null and !pm_wrapped_esm_provider) {
                // PR-3b-ii: lazy 면 entry 청크가 hoisted 모듈 export 를 local name 으로 전부
                // 노출(export-all) — on-demand 동적 청크가 시작 시 미파싱 seed 라 어떤 export 를
                // 참조할지 몰라도 찾게 + demand-driven 이 아니라 결정론(seed force-parse 무관).
                // 그 외(eager)는 기존대로 break(emitCjsEntryExports 에 일임).
                if (graph.lazy_compilation) {
                    try emitLazyEntryExportAll(allocator, &chunk_output, graph, linker, sorted_mods, entry_mod_idx.?, module_count, options.minify_whitespace);
                    // dev_split(wrap-all) 동적 청크: entry 모듈이 __esm 래핑이라 emitCjsEntryExports
                    // 를 안 타 entry export 가 청크 exports 에 없다 → `import('./route')` 가 받는
                    // `__zntc_require` 결과에 entry export(render) 누락(#4079 e2e 회귀). entry 만
                    // exported_name 키로 추가. user-entry 는 bootstrap(__zntc_require 결과 미소비)라 제외.
                    if (dev_split_chunk and !chunk_is_user_entry) {
                        try emitWrappedDynamicEntryExports(allocator, &chunk_output, graph, linker, entry_mod_idx.?, options.minify_whitespace);
                    }
                }
                break :xchunk_exports;
            }
            const cjs_x = reg_fmt;

            // 버그 B (#3321 후속): ESM entry/dynamic 청크는 codegen 이 entry
            // 모듈의 소스 `export { ... }`(=그 모듈이 노출하는 모든 export 이름,
            // re-export 포함 — cross-chunk 바인딩으로 로컬화됨)를 //#region 안에
            // 이미 emit 한다. 이 xchunk 블록이 그중 한 이름이라도 또 내면
            // `Duplicate export` SyntaxError (cjs/iife 는 위 break 로 회피, ESM
            // 은 게이트 없음). → ESM 일 때 entry 모듈이 export 하는 이름(kind
            // 무관: .local·.re_export 모두 codegen 이 냄)을 xchunk 에서 제거.
            // entry 모듈 export 가 아닌 cross-chunk 심볼(예: 호이스팅된 다른
            // 모듈 심볼)만 남겨 합집합을 정확히 1회 emit. 전부 제거 시 블록 생략.
            // cross-chunk 소비자는 codegen 이 낸 동일 `export {}` 로 바인딩.
            if (!cjs_x or pm_wrapped_esm_provider) {
                if (entry_mod_idx) |ei| {
                    if (graph.getModule(ModuleIndex.fromUsize(@intCast(ei)))) |em| if (!em.wrap_kind.isWrapped() or (em.wrap_kind == .esm and body_entry_idx != null)) {
                        var public_owned: std.ArrayListUnmanaged([]const u8) = .empty;
                        defer {
                            if (linker) |l| {
                                for (public_owned.items) |text| l.allocator.free(text);
                                public_owned.deinit(l.allocator);
                            }
                        }
                        const public_entries = if (options.preserve_modules and em.wrap_kind == .esm)
                            if (linker) |l| try l.buildFinalExports(true, @intCast(ei), em.export_bindings, &public_owned) else null
                        else
                            null;
                        defer if (public_entries) |entries| if (linker) |l| l.allocator.free(entries);
                        // The module public writer and this cross-chunk
                        // exclusion must agree on the exact final-entry role.
                        // An asynchronous module publishes its public names through
                        // the readiness promise. Its own `exports` only carries
                        // what other chunks read, so nothing is a duplicate there.
                        const owns_public = !cjs_x or if (pm_protocol_owner != null) false else if (public_entries) |entries|
                            try @import("entry_exports.zig").needsCjsEntryDescriptors(allocator, entries, options.output_exports)
                        else
                            false;
                        if (owns_public) {
                            var key_arena = std.heap.ArenaAllocator.init(allocator);
                            defer key_arena.deinit();
                            var public_keys: std.StringHashMapUnmanaged(void) = .empty;
                            defer public_keys.deinit(allocator);
                            for (em.export_bindings) |binding| {
                                const key = try @import("../symbol/public_export_key.zig").fromSyntax(key_arena.allocator(), binding.exported_name);
                                try public_keys.put(allocator, key.text, {});
                            }
                            if (public_entries) |entries| for (entries) |entry| {
                                const key = try @import("../symbol/public_export_key.zig").fromSyntax(key_arena.allocator(), entry.exported);
                                try public_keys.put(allocator, key.text, {});
                            };
                            var w: usize = 0;
                            for (export_names.items) |nm| {
                                const emitted_key = if (pm_wrapped_esm_provider)
                                    if (linker) |l| l.getCrossChunkGlobalName(@intCast(ei), nm) orelse nm else nm
                                else
                                    nm;
                                const key = try @import("../symbol/public_export_key.zig").fromSyntax(allocator, emitted_key);
                                defer key.deinit(allocator);
                                if (!public_keys.contains(key.text)) {
                                    export_names.items[w] = nm;
                                    w += 1;
                                }
                            }
                            export_names.shrinkRetainingCapacity(w);
                        }
                    };
                }
                if (export_names.items.len == 0) break :xchunk_exports;
            }

            // A CJS member edge names a runtime property. Materialize each
            // requested owner/property before publishing its chunk export.
            var cjs_interop_globals: std.StringHashMapUnmanaged(void) = .empty;
            defer cjs_interop_globals.deinit(allocator);
            if (linker) |l| {
                for (export_names.items) |name| {
                    for (provider_edges) |edge| {
                        if (!std.mem.eql(u8, edge.name, name)) continue;
                        const provider = try checkedChunkProvider(l, chunk_graph, chunk, edge);
                        if (provider.role != .cjs_member) continue;
                        const global = try crossChunkPublicName(l, edge, options.preserve_modules);
                        if (cjs_interop_globals.contains(global)) continue;
                        try writeCjsInteropMaterialize(allocator, &chunk_output, l, provider.owner, name, global, options.minify_whitespace);
                        try cjs_interop_globals.put(allocator, global, {});
                    }
                }
            }

            if (!cjs_x) {
                if (!options.minify_whitespace) {
                    try chunk_output.appendSlice(allocator, "export { ");
                } else {
                    try chunk_output.appendSlice(allocator, "export{");
                }
            }
            for (export_names.items, 0..) |name, ni| {
                var emitted_any = false;
                if (linker) |l| {
                    var first_in_group = true;
                    for (provider_edges) |edge| {
                        if (!std.mem.eql(u8, edge.name, name)) continue;
                        const provider = try checkedChunkProvider(l, chunk_graph, chunk, edge);
                        const global = try crossChunkPublicName(l, edge, options.preserve_modules);
                        const local = if (provider.role == .cjs_member)
                            if (cjs_interop_globals.contains(global)) global else return error.MissingCrossChunkMaterialization
                        else
                            (try provider.localName(l)) orelse return error.InvalidCrossChunkExport;
                        if (cjs_x) {
                            const live_split = !options.preserve_modules and !graph.lazy_compilation and !split_needs_readiness and
                                try changesLater(provider);
                            try appendCjsExportBinding(allocator, &chunk_output, global, null, local, pm_wrapped_esm_provider or live_split, options.minify_whitespace);
                            if (split_needs_readiness) try split_bridge_entries.append(allocator, .{ .local = local, .exported = global });
                        } else {
                            if (!first_in_group) try chunk_output.appendSlice(allocator, if (options.minify_whitespace) "," else ", ");
                            try chunk_output.appendSlice(allocator, local);
                            if (!std.mem.eql(u8, local, global)) {
                                try chunk_output.appendSlice(allocator, " as ");
                                try chunk_output.appendSlice(allocator, global);
                            }
                        }
                        first_in_group = false;
                        emitted_any = true;
                    }
                }
                if (!emitted_any) {
                    if (linker != null) return error.MissingCrossChunkProvider;
                    const local_name = name; // Explicit graphless emitter API.
                    if (cjs_x) {
                        try appendCjsExportBinding(allocator, &chunk_output, name, null, local_name, pm_wrapped_esm_provider, options.minify_whitespace);
                    } else {
                        try chunk_output.appendSlice(allocator, local_name);
                        if (!std.mem.eql(u8, local_name, name)) {
                            try chunk_output.appendSlice(allocator, " as ");
                            try chunk_output.appendSlice(allocator, name);
                        }
                    }
                }
                // esm: 다음 export 명으로 trailing comma(cjs 는 statement 라 불필요).
                if (!cjs_x and ni + 1 < export_names.items.len) {
                    try chunk_output.appendSlice(allocator, if (options.minify_whitespace) "," else ", ");
                }
            }
            if (!cjs_x) {
                if (!options.minify_whitespace) {
                    try chunk_output.appendSlice(allocator, " };\n");
                } else {
                    try chunk_output.appendSlice(allocator, "};");
                }
            }
        }

        for (publications.items) |publication| {
            const binding = publication.binding;
            const id = binding.symbol;
            const local = try binding.name(if (linker) |l| &l.rename_table else null);
            const public = publication.public_name;
            if (split_needs_readiness) try split_bridge_entries.append(allocator, .{ .local = local, .exported = public });
            if (initialized_namespaces.contains(id)) continue;
            if (wrapper_mode == .esm) {
                if (std.mem.eql(u8, local, public)) {
                    try chunk_output.print(allocator, "export {{ {s} }};\n", .{local});
                } else {
                    try chunk_output.print(allocator, "export {{ {s} as {s} }};\n", .{ local, public });
                }
            } else {
                try chunk_output.print(allocator, "exports.{s}={s};\n", .{ public, local });
            }
        }

        if (split_needs_readiness) {
            const l = linker orelse return error.MissingTlaReadinessHelper;
            const helper = try readinessHelperExpression(allocator, graph, chunk_graph, chunk, options, l, reg_ids);
            defer allocator.free(helper);
            var waits: std.ArrayList(u8) = .empty;
            defer waits.deinit(allocator);
            try waits.appendSlice(allocator, helper);
            try waits.appendSlice(allocator, "([");
            const module_contexts = split_emit_options.deferred_module_exports orelse return error.MissingAsyncEntryExportContext;
            // Instantiate all exact module namespaces before evaluation. This
            // makes a recursive edge refer to an owned state, never a guessed
            // Promise/public property on a user object.
            for (sorted_mods) |mod_idx| {
                const context = &module_contexts[mod_idx.toU32()];
                if (!context.internal_module) continue;
                const namespace = context.namespace_name orelse return error.MissingAsyncEntryExportValue;
                try chunk_output.print(allocator, "{s}.register({s},{s});\n", .{ helper, namespace, namespace });
            }
            for (sorted_mods) |mod_idx| {
                const context = &module_contexts[mod_idx.toU32()];
                if (!context.internal_module) continue;
                const provider = graph.getModule(mod_idx) orelse return error.InvalidTlaReadinessOwner;
                const namespace = context.namespace_name orelse return error.MissingAsyncEntryExportValue;
                const initialize = context.init_name orelse return error.MissingAsyncEntryExportValue;
                try chunk_output.print(allocator, "{s}.publish({s},null,{s},[", .{ helper, namespace, initialize });
                var dependency_count: usize = 0;
                var seen_dependencies: std.AutoHashMapUnmanaged(u32, void) = .empty;
                defer seen_dependencies.deinit(allocator);
                for (provider.import_records) |record| {
                    if (record.resolved.isNone() or record.kind == .dynamic_import) continue;
                    const dependency_index = record.resolved.toU32();
                    if (dependency_index >= module_contexts.len) return error.InvalidTlaReadinessOwner;
                    const dependency = &module_contexts[dependency_index];
                    if (!dependency.internal_module or std.mem.indexOfScalar(ModuleIndex, chunk.modules.items, record.resolved) == null) continue;
                    const inserted = try seen_dependencies.getOrPut(allocator, dependency_index);
                    if (inserted.found_existing) continue;
                    if (dependency_count != 0) try chunk_output.append(allocator, ',');
                    const dependency_namespace = dependency.namespace_name orelse return error.MissingAsyncEntryExportValue;
                    try chunk_output.print(allocator, "{s}.state({s})", .{ helper, dependency_namespace });
                    dependency_count += 1;
                }
                // Internal readiness resolves void. Returning its namespace here
                // would assimilate a callable public `then` too early.
                try chunk_output.appendSlice(allocator, "],function(){},false);\n");
            }
            var wait_count: usize = 0;
            for (sorted_mods) |mod_idx| {
                const context = &module_contexts[mod_idx.toU32()];
                if (!context.internal_module) continue;
                if (wait_count != 0) try waits.appendSlice(allocator, ",");
                const namespace = context.namespace_name orelse return error.MissingAsyncEntryExportValue;
                try waits.print(allocator, "{s}.state({s}).ready", .{ helper, namespace });
                wait_count += 1;
            }
            try waits.appendSlice(allocator, "])");
            const public_context: ?*parent.DeferredAsyncEntryExports = if (entry_mod_idx) |index|
                if (module_contexts[index].internal_module) &module_contexts[index] else &split_deferred_exports
            else
                null;
            const needs_ready_marker = if (public_context != null and public_context.?.value != null)
                public_context.?.needs_ready_marker
            else
                try @import("entry_exports.zig").readyNamespaceNeedsMarker(allocator, split_bridge_entries.items, true, .named);
            if (needs_ready_marker and !chunk_interop_emitted) {
                const provider = graph.interop_ast_provider orelse return error.MissingAsyncEntryMarkerIdentity;
                if (!provider.active) return error.InteropAstProviderNotActivated;
                // This provider is emitted into each consuming chunk, not imported
                // from an unrelated output chunk. Its exact selected SID names are
                // the same names used by the finalized ready-value renderer.
                _ = try l.esmInteropRuntimeHelperName(.def_prop);
                try @import("runtime/runtime_interop_ast.zig").emit(&chunk_output, allocator, graph, l, options);
                chunk_interop_emitted = true;
            }
            // Preserve the actual host export carrier in the existing private
            // protocol. Public default/namespace values never acquire transport
            // keys, while wrapper consumers retain their exact original carrier.
            try chunk_output.print(allocator, "{s}.register(exports,exports);\n", .{helper});
            if (split_async_import_depth != 0) try chunk_output.appendSlice(allocator, "return ");
            try chunk_output.print(allocator, "{s}.publish(exports,module,function(){{return ", .{helper});
            try chunk_output.appendSlice(allocator, waits.items);
            try chunk_output.appendSlice(allocator, ";},[],function() {\n");
            if (if (public_context) |context| context.value else null) |value| {
                try chunk_output.appendSlice(allocator, value);
            } else {
                const value = try @import("entry_exports.zig").emitReadyEntryExports(allocator, split_bridge_entries.items, null, true, .named, false, try parent.readyEntryMarkerName(allocator, split_bridge_entries.items, true, .named, l));
                defer allocator.free(value);
                try chunk_output.appendSlice(allocator, value);
            }
            try chunk_output.print(allocator, "}},{s});\n", .{if (split_assign_host) "true" else "false"});
            for (0..split_async_import_depth) |_| try chunk_output.appendSlice(allocator, "});\n");
        }

        // Wrapped entry 모듈은 factory body 안에서 명시적으로 호출해야 본문이 실행된다.
        // scope-hoist(.none) entry 는 인라인 실행되지만, require.context/CJS-interop 등으로
        // wrap 된 entry 는 `var require_X=__commonJS(...)`/`var init_X=__esm(...)` 정의만 되고
        // 호출 안 돼 본문 미실행이었다(issue #4039 / verifier BUG2). bootstrap 의
        // `__zntc_require("entry-chunk")` 는 factory 를 1회 실행하므로 여기서 wrapped entry
        // init 을 호출하면 정확히 1회 실행(__commonJS/__esm 가 memoize).
        if (reg_split and chunk_is_user_entry and !split_needs_readiness) {
            if (entry_mod_idx) |ei| {
                if (graph.getModule(@fromBackingInt(@intCast(ei)))) |em| {
                    // TLA(.esm + top-level await) entry 는 appendModuleCall 이 `await init_X()`
                    // 를 내는데, reg_split 청크 factory 는 비-async `function(...)` 이라 top-level
                    // await = SyntaxError. TLA+reg_split entry 는 이 PR 이전에도 미실행이었으므로
                    // 여기서 제외(회귀 없음 — 무효 JS 생성 방지). 비-TLA wrapped entry 만 호출.
                    const tla_entry = isTlaEsmModule(em);
                    if (publicCjsEntry(graph, chunk, options) == em.index) {
                        try chunk_output.appendSlice(allocator, parent.cjsEntryExport(options));
                        if (metafile) |file| if (options.format == .esm) try file.addExport("default");
                    }
                    if (em.wrap_kind.isWrapped() and !tla_entry)
                        try appendEntryCall(&chunk_output, allocator, graph, chunk_graph, em, options, linker);
                }
            }
        }

        if (strict_function) |function| try function.close(&chunk_output, allocator);

        // IIFE splitting: self-register factory 닫기 + (entry) bootstrap.
        // prefix `(function(g){<INSTALL>({"id":function(exports,module,require){`
        // 의 짝: factory fn `}` + 객체 `}` + register 호출 `)` + `;` + wrapper
        // fn `}` + wrapper 호출 `)` + GLOBAL + `;`.
        if (reg_split) {
            const min = options.minify_whitespace;
            // reg_split outro: factory IIFE 안 마지막 — register install 호출 후, IIFE close 전.
            // "}});" = fn close + 객체 close + register call close, 그 다음 outro, 마지막 ")" = IIFE close.
            try chunk_output.appendSlice(allocator, if (min) "}});" else "\n}});");
            if (options.outro_js) |outro| {
                try chunk_output.append(allocator, '\n');
                try chunk_output.appendSlice(allocator, outro);
                try chunk_output.append(allocator, '\n');
            }
            try chunk_output.appendSlice(allocator, "})");
            try chunk_output.appendSlice(allocator, rt.ZNTC_IIFE_GLOBAL);
            try chunk_output.appendSlice(allocator, if (min) ";" else ";\n");
            if (chunk_is_user_entry) {
                // entry 모듈은 정적 dep 들 뒤에 평가 → bootstrap 으로 실행 개시.
                // ⚠ federation_emit.bootstrapSpan(P1-3)이 아래 두 형태(`return
                // globalThis.__zntc_require("` / `[var <gn> [ ]=[ ]]globalThis.
                // __zntc_require("`)에 강결합 — 변경 시 동반 수정 필요.
                const umd_amd = options.format == .umd or options.format == .amd;
                if (umd_amd) {
                    // UMD/AMD: factory() 반환값 = entry exports. 보편 wrapper 가
                    // module.exports/define/root.X 로 노출(global_name 도 wrapper
                    // 가 처리 — 별도 var 금지). `return` 은 Edit 3 의 prologue
                    // 함수 안이라 합법.
                    try chunk_output.appendSlice(allocator, "return globalThis.__zntc_require(\"");
                } else {
                    // iife: global_name 지정 시 결과를 전역 var 로 노출(기존).
                    if (options.global_name) |gn| {
                        try chunk_output.appendSlice(allocator, "var ");
                        try chunk_output.appendSlice(allocator, gn);
                        try chunk_output.appendSlice(allocator, if (min) "=" else " = ");
                    }
                    try chunk_output.appendSlice(allocator, "globalThis.__zntc_require(\"");
                }
                try chunk_output.appendSlice(allocator, reg_ids[ci]);
                try chunk_output.appendSlice(allocator, if (min) "\");" else "\");\n");
            }
        }

        // (#4537) 표준 splitting(비-reg_split·비-preserve-modules)의 wrapped **user entry**
        // 는 본문을 실행할 호출이 없다. 단일번들은 맨 끝에서 require_X()/init_X() 로 entry 를
        // 실행하는데(emitter.zig:1093, appendGuardedModuleCall), splitting 은 그 호출이 세
        // 경로의 게이트에 전부 걸려 어디서도 안 나온다: dev_split_chunk(reg_split 한정, 게다가
        // entry 자신은 skip)·preserveModulesWrapperChunk(preserve-modules 한정)·reg_split(1559,
        // iife/umd/amd 의 bootstrap). 그래서 `var require_X=__commonJS(...)` 선언만 남고 호출이
        // 없어 entry 본문이 통째로 미실행이었다(#4537). 단일번들과 대칭으로 여기서 호출한다.
        // reg_split=1559, preserve-modules=pm_entry_call 이 각자 담당하므로 제외(이중호출 방지).
        // (__commonJS/__esm memoize 라 설령 중복돼도 본문은 1회지만, 이중 호출문 자체를 막는다.)
        //
        // 게이트는 `chunk_is_user_entry`(비-dynamic `.entry_point`). (#4553) user entry 는 항상 자기
        // entry_point 청크에 있다(manualChunks 로도 relocate 안 됨 — chunk.zig 가 manual 청크에서 user
        // entry 제외) → `.manual`/`.common` 은 user entry 를 담지 않으므로 여기서 볼 필요가 없다.
        // 청크 내 `is_entry_point` 모듈을 스캔해 호출한다 — user entry 이면서 동시에 plugin `emitFile`
        // 된 both-case(같은 non-dynamic entry_point 청크에 공존)도 정확히 1회 호출. dynamic-import
        // 대상은 `is_entry_point=false`(build_flow)라 자동 제외. reg_split(bootstrap)·preserve-modules
        // (pm_entry_call)는 각자 담당하므로 게이트 제외.
        if (!reg_split and !options.preserve_modules and chunk_is_user_entry and !split_needs_readiness) {
            for (sorted_mods) |mod_idx| {
                const em = graph.getModule(mod_idx) orelse continue;
                if (!em.is_entry_point) continue; // user/emitted entry (dynamic-import 대상은 false)
                // CJS-format 청크의 TLA(.esm+top-level await) entry 는 top-level await 가 불가하므로
                // 제외(reg_split TLA 제외와 동일 근거). ESM-format 은 합법이라 appendModuleCall 이
                // `await init_X()` 로 처리한다.
                const tla_cjs = options.format == .cjs and isTlaEsmModule(em);
                if (em.wrap_kind.isWrapped() and !tla_cjs) {
                    // 단일번들과 동일하게 `appendGuardedModuleCall` — entry_error_guard(RN/Metro)
                    // 활성 시 `__zntc_guarded(require_X)` 로 wrap, 아니면 appendModuleCall 과 동등.
                    if (publicCjsEntry(graph, chunk, options) == em.index) {
                        try chunk_output.appendSlice(allocator, parent.cjsEntryExport(options));
                        if (metafile) |file| if (options.format == .esm) try file.addExport("default");
                    }
                    try appendEntryCall(&chunk_output, allocator, graph, chunk_graph, em, options, linker);
                }
            }
        }

        if (pm_sync_facade_owner != null)
            try chunk_output.insertSlice(allocator, pm_definition_pos, pm_definition_code.items);
        if (pm_protocol_owner != null) {
            const helper_expr = pm_readiness orelse return error.MissingTlaReadinessHelper;
            const namespace = pm_deferred_exports.namespace_name orelse return error.MissingAsyncEntryExportValue;
            const init_name = pm_deferred_exports.init_name orelse return error.MissingAsyncEntryExportValue;
            const value = pm_deferred_exports.value orelse return error.MissingAsyncEntryExportValue;
            try pm_definition_code.print(allocator, "{s}.register(exports,{s});\n", .{ helper_expr, namespace });
            try chunk_output.insertSlice(allocator, pm_definition_pos, pm_definition_code.items);
            try chunk_output.print(allocator, "{s}.publish(exports,module,{s},[", .{ helper_expr, init_name });
            for (pm_dependency_states.items, 0..) |state, index| {
                if (index != 0) try chunk_output.append(allocator, ',');
                try chunk_output.appendSlice(allocator, state);
            }
            try chunk_output.appendSlice(allocator, "],function(){\n");
            try chunk_output.appendSlice(allocator, value);
            try chunk_output.print(allocator, "}},{s});\n", .{if (options.output_exports == .none) "false" else "true"});
        } else if (pm_async_import_depth > 0) {
            const value = pm_deferred_exports.value orelse return error.MissingAsyncEntryExportValue;
            try chunk_output.appendSlice(allocator, value);
            for (0..pm_async_import_depth) |_| try chunk_output.appendSlice(allocator, "});\n");
        }

        // UMD/AMD(PR4): entry 청크 보편 wrapper 닫기(Edit 3 prologue 의 짝).
        // 비-entry/iife 는 prologue 없으므로 epilogue 도 없음(불균형 금지).
        if (reg_split and chunk_is_user_entry and
            (options.format == .umd or options.format == .amd))
            try format_wrapper.emitFormatEpilogue(&chunk_output, allocator, options.format, &.{});

        // Plugin: renderChunk 훅 — 청크 완성 후, footer 전.
        // chunk_name 은 *실제 filename 의 stem* 과 동기 — preserve_modules /
        // explicit_file_name 시 filename 과 drift 되면 plugin (visualizer 등) 이
        // chunk_name 으로 path 복원 시 mismatch.
        if (options.plugins.len > 0) {
            const runner = plugin_mod.PluginRunner.init(options.plugins);
            var rc_stem_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer rc_stem_buf.deinit(allocator);
            const rc_chunk_name: []const u8 = blk: {
                if (chunk.explicit_file_name) |efn| {
                    // explicit fileName 의 stem (실제 ext 제외). efn 의 ext 가
                    // options.out_extension_js 와 다를 수 있으므로
                    // `std.fs.path.extension` 으로 실제 ext 추출.
                    const efn_ext = std.fs.path.extension(efn);
                    const stem_part = efn[0 .. efn.len - efn_ext.len];
                    try rc_stem_buf.appendSlice(allocator, stem_part);
                    break :blk rc_stem_buf.items;
                }
                if (options.preserve_modules and chunk.rel_dir != null) {
                    // preserve-modules: computePreserveModulesPath 결과의 stem.
                    const pm_path = try computePreserveModulesPath(allocator, chunk.rel_dir.?, ext);
                    defer allocator.free(pm_path);
                    const pm_ext = std.fs.path.extension(pm_path);
                    const stem_part = pm_path[0 .. pm_path.len - pm_ext.len];
                    try rc_stem_buf.appendSlice(allocator, stem_part);
                    break :blk rc_stem_buf.items;
                }
                try chunkPlaceholderStem(chunk, &rc_stem_buf, allocator, options);
                break :blk rc_stem_buf.items;
            };
            var own_ctx: plugin_mod.HookContext = .{};
            defer own_ctx.deinit();
            if (try runner.runRenderChunk(chunk_output.items, rc_chunk_name, allocator, options.hook_ctx orelse &own_ctx)) |result| {
                if (metafile) |file| file.render(chunk_output.items, result);
                chunk_output.clearRetainingCapacity();
                try chunk_output.appendSlice(allocator, result);
                allocator.free(result);
            }
        }

        // outro: reg_split 면 위 factory IIFE 안에서 이미 emit — 여기선 skip.
        if (!reg_split) {
            if (options.outro_js) |outro| {
                try chunk_output.appendSlice(allocator, outro);
                try chunk_output.append(allocator, '\n');
            }
        }

        // 출력 파일명 생성
        const filename = if (chunk.explicit_file_name) |efn|
            // plugin emitFile fileName (#1880 PR7-2d): verbatim — 패턴/hash placeholder/ext 우회.
            // efn 은 확장자를 포함한 최종 경로(Rollup 동형). content-hash 치환 대상 placeholder 가
            // 없으므로 resolveContentHashes 의 path 치환은 no-op.
            try allocator.dupe(u8, efn)
        else if (options.preserve_modules and chunk.rel_dir != null)
            // preserve-modules: 원본 경로에서 root를 제거한 상대 경로 사용
            try computePreserveModulesPath(allocator, chunk.rel_dir.?, ext)
        else blk: {
            // 일반 code splitting: "{stem}{ext}" (placeholder hash 포함, 나중에 치환)
            var stem_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer stem_buf.deinit(allocator);
            try chunkPlaceholderStem(chunk, &stem_buf, allocator, options);
            break :blk try std.fmt.allocPrint(allocator, "{s}{s}", .{ stem_buf.items, ext });
        };
        errdefer allocator.free(filename);

        var text_arena = std.heap.ArenaAllocator.init(allocator);
        defer text_arena.deinit();
        if (hoisted_directives.items.len > 0) {
            _ = try parent.applyTextOptions(text_arena.allocator(), allocator, graph, options, &hoisted_directives, 0);
            try chunk_output.insertSlice(allocator, directive_start, hoisted_directives.items);
            if (metafile) |file| file.prepend((TextPosition{}).after(hoisted_directives.items), 0);
            body_start += hoisted_directives.items.len;
            if (chunk_sm) |*sm| {
                const lines: u32 = @intCast(std.mem.count(u8, hoisted_directives.items, "\n"));
                for (sm.mappings.items) |*mapping| mapping.generated_line += lines;
            }
        }
        if (try parent.applyTextOptions(text_arena.allocator(), allocator, graph, options, &chunk_output, body_start)) |rewritten| {
            if (metafile) |file| file.rewrite(rewritten.edits);
            if (chunk_sm) |*sm| rewritten.edits.moveAll(&sm.mappings);
        }

        const legal_mode = options.legal_comments.resolveDefault(options.dev_mode);
        var legal = legal_comments.List.init(allocator);
        defer legal.deinit();
        // Collect moduleIds in execution order during the same graph walk.
        // The output must remain valid after the graph is destroyed.
        var paths = try std.ArrayList([]const u8).initCapacity(allocator, sorted_mods.len);
        defer paths.deinit(allocator);
        for (sorted_mods) |mod_idx| {
            const m = graph.getModule(mod_idx) orelse continue;
            paths.appendAssumeCapacity(m.path);
            if (legal_mode != .none and legal_mode != .@"inline") try legal.addModule(m);
        }
        const legal_text = try legal.finish(allocator, &chunk_output, legal_mode);
        errdefer if (legal_text) |text| allocator.free(text);
        if (legal_text != null and legal_mode == .linked) try legal_comments.appendLink(allocator, &chunk_output, filename);

        // footer 삽입 (각 청크 출력 뒤)
        if (options.footer_js) |footer| {
            try chunk_output.appendSlice(allocator, footer);
            try chunk_output.append(allocator, '\n');
        }

        const module_ids = try paths.toOwnedSlice(allocator);
        errdefer allocator.free(module_ids);
        const module_id_storage = try OutputFile.packModuleIds(allocator, module_ids);
        errdefer allocator.free(module_id_storage);
        // Source edges populate exports_to. Compiler-artifact imports also
        // consume raw PM helper exports without adding Source import edges.
        const export_names = blk: {
            var names: std.ArrayList([]const u8) = .empty;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(allocator);
            errdefer {
                for (names.items) |n| allocator.free(n);
                names.deinit(allocator);
            }
            // The names that stand in the file. An entry keeps its public ones.
            for (chunk.exports_to_bindings.items) |sym| {
                const public = options.preserve_modules or entryChunkExportsPublicName(graph, chunk, sym.name, options);
                const shared = if (public) null else if (linker) |l| l.getCrossChunkGlobalName(sym.canonical_module, sym.name) else null;
                try appendOwnedUniqueExportName(allocator, &names, &seen, shared orelse sym.name);
            }
            if (options.preserve_modules and options.format == .cjs) if (linker) |l| {
                for (sorted_mods) |mod_idx| {
                    const provider = graph.getModule(mod_idx) orelse continue;
                    if (provider.wrap_kind != .none or
                        !try @import("runtime_helpers.zig").pmInternalNamedProvider(graph, provider)) continue;
                    // This is the same final public ledger used by the PM CJS
                    // writer after its internal helper policy selects named ABI.
                    var owned: std.ArrayListUnmanaged([]const u8) = .empty;
                    defer {
                        for (owned.items) |value| l.allocator.free(value);
                        owned.deinit(l.allocator);
                    }
                    const entries = (try l.buildFinalExports(true, provider.index.toU32(), provider.export_bindings, &owned)) orelse continue;
                    defer l.allocator.free(entries);
                    for (entries) |entry| {
                        const keys = @import("../symbol/public_export_key.zig");
                        const key = if (entry.public_key_literal) |literal|
                            try keys.fromLiteralSyntax(allocator, literal)
                        else
                            try keys.fromSyntax(allocator, entry.exported);
                        defer key.deinit(allocator);
                        try appendOwnedUniqueExportName(allocator, &names, &seen, key.text);
                    }
                }
            };
            for (publications.items) |publication|
                try appendOwnedUniqueExportName(allocator, &names, &seen, publication.public_name);
            // hashmap 순회는 비결정 — 출력 결정성 위해 사전순 정렬 (line 654 와 일관).
            std.mem.sort([]const u8, names.items, {}, types.stringLessThan);
            break :blk try names.toOwnedSlice(allocator);
        };
        errdefer {
            for (export_names) |name| allocator.free(name);
            allocator.free(export_names);
        }

        // sourcemap builder 를 heap 으로 보관. JSON generate 와 mode 분기
        // (eager / lazy / inline_) 는 모두 finalizeChunkSourceMaps 가 hash 치환
        // 후 단일 처리 — sourcemap "file" 필드가 placeholder 없이 정확 (#2661).
        var chunk_sourcemap_builder: ?*SourceMap.SourceMapBuilder = null;
        if (chunk_sm) |*sm| {
            chunk_sourcemap_builder = try sm.moveToHeap(allocator);
            chunk_sm_moved = true;
        }
        errdefer if (chunk_sourcemap_builder) |b| b.destroy(allocator);

        // sourceMappingURL 주석 (linked 만): placeholder filename 으로 부착해
        // resolveContentHashes 가 final hash 로 치환. external 은 부착 안 함.
        // inline_ 는 finalizeChunkSourceMaps 에서 base64 embed 와 함께 처리
        // (base64 안 placeholder 가 못 치환되는 이슈 회피).
        if (options.sourcemap.enable and options.sourcemap.mode == .linked) {
            try SourceMap.appendSourceMappingURLComment(&chunk_output, allocator, .{
                .mode = .linked,
                .output_filename = std.fs.path.basename(filename),
            }, null);
        }

        const dev_codes_slice: ?[]const types.ModuleDevCode = if (collect_dev_codes and chunk_dev_codes.items.len > 0)
            try chunk_dev_codes.toOwnedSlice(allocator)
        else
            null;

        const snippets = try compiler_snippets.toOwnedSlice(allocator);
        errdefer {
            for (snippets) |program| program.destroy();
            allocator.free(snippets);
        }
        return .{ .physical_imports = physical_imports, .file = .{
            .path = filename,
            .metafile_index = if (metafile) |file| file.index else null,
            .compiler_output_snippets = snippets,
            .contents = try chunk_output.toOwnedSlice(allocator),
            .module_ids = module_ids,
            .module_id_storage = module_id_storage,
            .exports = export_names,
            .sourcemap_builder = chunk_sourcemap_builder,
            .module_dev_codes = dev_codes_slice,
            .legal_text = legal_text,
        } };
    }
};

fn findLastRunBeforeMainPosition(sorted_mods: []const ModuleIndex, closure: *const std.DynamicBitSet) ?usize {
    var last: ?usize = null;
    for (sorted_mods, 0..) |mod_idx, i| {
        const module_idx = mod_idx.toUsize();
        if (module_idx < closure.capacity() and closure.isSet(module_idx)) last = i;
    }
    return last;
}

fn appendOwnedUniqueExportName(
    allocator: std.mem.Allocator,
    names: *std.ArrayList([]const u8),
    seen: *std.StringHashMapUnmanaged(void),
    name: []const u8,
) !void {
    // Most entry chunks publish few names. Index larger sets by the owned
    // bytes, since decoded keys may be freed immediately after this call.
    const indexed = names.items.len >= 16;
    if (indexed) {
        if (seen.count() == 0) {
            try seen.ensureTotalCapacity(allocator, 16);
            for (names.items) |key| seen.putAssumeCapacityNoClobber(key, {});
        }
        if (seen.contains(name)) return;
    } else if (containsName(names.items, name)) return;
    const owned = try allocator.dupe(u8, name);
    errdefer allocator.free(owned);
    try names.ensureUnusedCapacity(allocator, 1);
    if (indexed) try seen.putNoClobber(allocator, owned, {});
    names.appendAssumeCapacity(owned);
}

test "PM helper export metadata owns decoded names through allocation failures" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var names: std.ArrayList([]const u8) = .empty;
            defer {
                for (names.items) |name| allocator.free(name);
                names.deinit(allocator);
            }
            var source_name = "__generator".*;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(allocator);
            try appendOwnedUniqueExportName(allocator, &names, &seen, &source_name);
            source_name[0] = 'x';
            try appendOwnedUniqueExportName(allocator, &names, &seen, "__generator");
            try appendOwnedUniqueExportName(allocator, &names, &seen, "__tdz");
            try std.testing.expectEqual(@as(usize, 2), names.items.len);
            try std.testing.expectEqualStrings("__generator", names.items[0]);
            try std.testing.expectEqualStrings("__tdz", names.items[1]);
            for ("abcdefghijklmnopqrst") |letter| try appendOwnedUniqueExportName(allocator, &names, &seen, &.{letter});
            try appendOwnedUniqueExportName(allocator, &names, &seen, "__generator");
            try appendOwnedUniqueExportName(allocator, &names, &seen, "t");
            try std.testing.expectEqual(22, names.items.len);
            try std.testing.expectEqualStrings("t", names.items[21]);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |existing| {
        if (std.mem.eql(u8, existing, name)) return true;
    }
    return false;
}

/// 모듈 코드 선두에서 directive prologue (`"use strict"`, `"use client"`,
/// `"use server"` 등 string literal expression statement)를 추출한다.
///
/// 추출된 디렉티브는 `out`에 누적 (각 디렉티브 + ";\n"). 반환값은 디렉티브를
/// 제거한 나머지 코드 (input slice의 일부, 별도 할당 없음).
///
/// 규칙: 공백·줄바꿈·라인 주석(`//`)·블록 주석(`/* */`)을 건너뛰고, "..." 또는
/// '...' 형태의 string literal이 expression statement로 등장하는 동안 반복.
/// 건너뛴 주석은 뒤따르는 디렉티브와 함께 `out`으로 간다.
/// 첫 비-디렉티브 토큰을 만나면 중단.
pub fn extractLeadingDirectives(
    code: []const u8,
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
) ![]const u8 {
    var i: usize = 0;
    var last_directive_end: usize = 0;

    while (i < code.len) {
        // 공백 및 주석 스킵
        const ws_end = skipWhitespaceAndComments(code, i);
        const comments = std.mem.trim(u8, code[i..ws_end], " \t\r\n");
        i = ws_end;
        if (i >= code.len) break;

        const c = code[i];
        if (c != '"' and c != '\'') break;

        // 문자열 리터럴 끝 찾기 (이스케이프 처리)
        const quote = c;
        var j = i + 1;
        var terminated = false;
        while (j < code.len) : (j += 1) {
            const cj = code[j];
            if (cj == '\\') {
                j += 1;
                continue;
            }
            if (cj == quote) {
                terminated = true;
                break;
            }
            if (cj == '\n') break; // 미종료 문자열 — 중단
        }
        if (!terminated) break;

        const literal_start = i;
        const literal_end = j + 1; // closing quote 포함

        // 다음 토큰이 `;` 또는 줄바꿈이어야 expression statement
        var k = literal_end;
        while (k < code.len and (code[k] == ' ' or code[k] == '\t')) : (k += 1) {}
        if ((k >= code.len or code[k] == ';' or code[k] == '\n' or code[k] == '\r') and comments.len > 0) {
            try out.appendSlice(allocator, comments);
            try out.append(allocator, '\n');
        }
        if (k >= code.len) {
            // EOF — directive로 인정
            try out.appendSlice(allocator, code[literal_start..literal_end]);
            try out.appendSlice(allocator, ";\n");
            last_directive_end = code.len;
            i = code.len;
            break;
        }

        const after = code[k];
        if (after == ';') {
            try out.appendSlice(allocator, code[literal_start..literal_end]);
            try out.appendSlice(allocator, ";\n");
            i = k + 1;
            last_directive_end = i;
        } else if (after == '\n' or after == '\r') {
            try out.appendSlice(allocator, code[literal_start..literal_end]);
            try out.appendSlice(allocator, ";\n");
            i = k;
            last_directive_end = i;
        } else {
            // 문자열 다음에 다른 토큰 — directive 아님
            break;
        }
    }

    return code[last_directive_end..];
}

/// The entry module whose `#!` line starts the file of `chunk`. With a public
/// facade that file is the facade, and the chunk only holds the implementation.
fn hashbangOwner(graph: *const ModuleGraph, chunk: *const Chunk, facades: []const PublicEntryFacade) ?*const Module {
    const info = switch (chunk.kind) {
        .entry_point => |info| info,
        .common, .manual => return null,
    };
    if (info.is_dynamic) return null;
    for (facades) |facade| if (facade.chunk_index == chunk.index) return null;
    const module = graph.getModule(info.module) orelse return null;
    return if (module.is_entry_point) module else null;
}

/// RSC 디렉티브 리터럴 상수 (single/double quote 양쪽).
const USE_CLIENT_DQ = "\"use client\"";
const USE_CLIENT_SQ = "'use client'";
const USE_SERVER_DQ = "\"use server\"";
const USE_SERVER_SQ = "'use server'";
const USE_CACHE_DQ = "\"use cache\"";
const USE_CACHE_SQ = "'use cache'";

fn containsDirective(hoisted: []const u8, dq: []const u8, sq: []const u8) bool {
    return std.mem.indexOf(u8, hoisted, dq) != null or std.mem.indexOf(u8, hoisted, sq) != null;
}

fn hasRscDirectiveConflict(hoisted: []const u8) bool {
    return containsDirective(hoisted, USE_CLIENT_DQ, USE_CLIENT_SQ) and
        (containsDirective(hoisted, USE_SERVER_DQ, USE_SERVER_SQ) or containsDirective(hoisted, USE_CACHE_DQ, USE_CACHE_SQ));
}

/// `hoisted` 안에 RSC 디렉티브 충돌이 있으면 진단 포트로 경고를 전달.
/// Next.js 스펙: `'use client'` + `'use server'`/`'use cache'` 같은 파일 공존 불가.
pub fn warnRscDirectiveConflict(diagnostics: @import("../../ports/runtime.zig").Diagnostics, hoisted: []const u8, where: []const u8) void {
    if (hoisted.len == 0) return;
    const has_client = containsDirective(hoisted, USE_CLIENT_DQ, USE_CLIENT_SQ);
    if (!has_client) return;
    const has_server = containsDirective(hoisted, USE_SERVER_DQ, USE_SERVER_SQ);
    const has_cache = containsDirective(hoisted, USE_CACHE_DQ, USE_CACHE_SQ);

    if (has_server) {
        diagnostics.emit(
            .raw,
            "[zntc] warning: RSC directive conflict — 'use client' and 'use server' coexist in the same file/chunk ({s}). React/Next.js runtime will reject this.\n",
            .{where},
        );
    }
    if (has_cache) {
        diagnostics.emit(
            .raw,
            "[zntc] warning: RSC directive conflict — 'use client' and 'use cache' coexist in the same file/chunk ({s}). Next.js runtime will reject this.\n",
            .{where},
        );
    }
}

fn skipWhitespaceAndComments(code: []const u8, start: usize) usize {
    var i = start;
    while (i < code.len) {
        const c = code[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            i += 1;
            continue;
        }
        if (i + 1 < code.len and c == '/') {
            const c2 = code[i + 1];
            if (c2 == '/') {
                // line comment
                i += 2;
                while (i < code.len and code[i] != '\n') : (i += 1) {}
                continue;
            }
            if (c2 == '*') {
                // block comment
                i += 2;
                while (i + 1 < code.len and !(code[i] == '*' and code[i + 1] == '/')) : (i += 1) {}
                if (i + 1 < code.len) i += 2;
                continue;
            }
        }
        break;
    }
    return i;
}

/// 동적 import 경로를 청크 파일명으로 리라이트한다.
///
/// code splitting 시 `import('./page')` → `import('./page.js')` 변환.
/// 모듈의 import_records에서 dynamic_import 레코드를 찾아,
/// resolve된 대상 모듈이 속한 청크의 파일명으로 specifier를 교체한다.
///
/// 내용이 바뀌지 않으면 null 을 반환해 입력 슬라이스를 빌린다. 리라이트한 결과만 소유하며
/// caller 가 free 해야 한다.
fn rewriteDynamicImports(
    allocator: std.mem.Allocator,
    code: []const u8,
    module: *const Module,
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    public_path: []const u8,
    emit_options: *const EmitOptions,
    reg_ids: []const []const u8,
    linker: ?*const Linker,
    compiler_snippets: *std.ArrayListUnmanaged(*@import("compiler_output_program.zig").Program),
    /// The mappings of `code`. They follow each rewrite.
    moved: ?*text_moves.MovedMappings,
) !?[]const u8 {
    // 경로 정보나 출력 버퍼를 준비하기 전에 리라이트 대상부터 확인한다. 동적 import 가
    // 없거나 모두 이 청크에 없는 대상이면 호출자는 원본 코드를 그대로 쓸 수 있다.
    var has_dynamic = false;
    for (module.import_records) |rec| {
        if (rec.pm_namespace_projection != null) continue;
        // #4616: external 동적 import 는 `resolved == .none` 이라 아래 판정에 안 걸린다.
        // `--external-alias` 대상이면 지정자를 바꿔야 하므로 여기서도 켠다.
        if (rec.kind == .dynamic_import and rec.resolved == .none and rec.external_specifier != null) {
            has_dynamic = true;
            break;
        }
        if (rec.kind == .dynamic_import and rec.resolved != .none) {
            const target_chunk = chunk_graph.getModuleChunk(rec.resolved);
            if (target_chunk != .none) {
                has_dynamic = true;
                break;
            }
        }
    }
    if (!has_dynamic) {
        return null;
    }

    // PR B-4b-1 blocker #1: importer(현재 module 의) chunk dir 정보 캐싱 —
    // 동적 import 결과 path 를 importer chunk dir 기준 relative 로 계산할 때
    // 사용. [dir] 토큰 비활성 시 src_dir="" 이라 결과는 평면 `./stem.ext`.
    // stem_buf 는 ArrayList — loop 안에서 reuse 로 단일 alloc amortize.
    var stem_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer stem_buf.deinit(allocator);

    const src_chunk_idx = chunk_graph.getModuleChunk(module.index);
    // src_dir 는 importer chunk *stem* (pattern + baked-in slash 포함) 의
    // dirname. name_dir 만 보면 baked-in dir 를 못 보고 import path 가
    // importer 위치 기준 잘못 계산됨.
    var importer_stem_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer importer_stem_buf.deinit(allocator);
    const src_chunk_dir: []const u8 = if (src_chunk_idx.isNone())
        ""
    else blk: {
        try appendChunkOutputPath(chunk_graph.getChunk(src_chunk_idx), &importer_stem_buf, allocator, emit_options);
        break :blk std.fs.path.dirname(importer_stem_buf.items) orelse "";
    };

    // 리라이트 수행: 각 dynamic import specifier를 청크 파일명으로 교체.
    // import_records를 순회하면서 코드 내의 specifier 문자열을 찾아 교체한다.
    // codegen이 specifier를 원본 그대로 출력하므로 정확한 문자열 매칭이 가능.
    var result = try allocator.dupe(u8, code);
    errdefer allocator.free(result);

    const source_chunk_idx = chunk_graph.getModuleChunk(module.index);
    // `rewriteImportCallAppendSuffix` changes every call with the specifier. A second record for the
    // same one must not add the suffix again: a preserved file keeps its path.
    var suffixed: std.StringHashMapUnmanaged(void) = .empty;
    defer suffixed.deinit(allocator);

    for (module.import_records) |rec| {
        if (rec.pm_namespace_projection != null) continue;
        if (rec.kind != .dynamic_import or suffixed.contains(rec.specifier)) continue;
        if (rec.resolved == .none) {
            // external: 청크가 없으므로 호출 전체를 바꾸지 않고 **지정자 문자열만** 바꾼다.
            // 안 하면 정적 import 는 새 이름, 동적 import 는 옛 이름이 나가 한 번들에 두
            // 철자가 섞인다 (#4616).
            if (rec.external_specifier) |ext_name| {
                if (try rewriteImportCallSpecifier(allocator, result, rec.specifier, ext_name, moved)) |nr| {
                    allocator.free(result);
                    result = nr;
                }
            }
            continue;
        }

        const target_chunk_idx = chunk_graph.getModuleChunk(rec.resolved);
        if (target_chunk_idx == .none) continue;

        const same_chunk = source_chunk_idx != .none and target_chunk_idx == source_chunk_idx;

        // same-chunk: 대상이 이 청크에 병합됨(manualChunks/auto/inline) → 별도
        // 청크 파일이 없다. raw `import("./x")` 를 그대로 두면 런타임에
        // ERR_MODULE_NOT_FOUND (`./x` 파일 부재) — inline_dynamic_imports 여부와
        // 무관하게 *항상* 깨지므로 항상 재작성한다(기존 `inline_dynamic_imports`
        // 게이트는 manualChunks 병합 시 same-chunk 동적 import 를 깨뜨리는
        // 잠재 버그였음). 대상 wrap_kind 별:
        //  .esm → Promise.resolve().then(()=>(init(),exports))
        //  .cjs → Promise.resolve().then(()=>require_x())
        //  .none(스코프 호이스팅) → 대상의 `.local` export 만 namespace 객체로
        //    스냅샷(esbuild 동일 — 같은 청크 동적 import 는 값 복사, live-binding
        //    아님). re-export 계열(.re_export/.star/.namespace)은 제외: 그 심볼은
        //    이 청크에 로컬 식별자로 바인딩됐다는 보장이 없어(타 청크 binding 을
        //    cross-chunk import 배선으로 참조) 객체에 넣으면 ReferenceError. 키가
        //    JS 식별자가 아니면(ES2022 string export) quote.
        // The chunk of a file that has none of its own has the namespace.
        const shared_namespace: ?[]const u8 = if (linker) |l| shared: {
            const home = chunk_graph.getChunk(target_chunk_idx);
            const target_mod = graph.getModule(rec.resolved) orelse break :shared null;
            if (target_mod.wrap_kind != .none or !l.readsNamespaceObject(rec.resolved.toU32(), rec.resolved.toU32())) break :shared null;
            if (!same_chunk and home.kind != .common and !try @import("../linking/star_sources.zig").importReadsObject(l, home, target_mod)) break :shared null;
            const reference = l.sharedNamespaceOutputRef(rec.resolved) orelse break :shared null;
            break :shared l.sharedNamespaceEmittedName(reference);
        } else null;

        if (same_chunk) {
            const target_mod = graph.getModule(rec.resolved) orelse continue;
            const tmi: u32 = rec.resolved.toU32();
            const replacement_expr = if (shared_namespace) |name| try thenOf(allocator, name, !emit_options.unsupported.arrow) else switch (target_mod.wrap_kind) {
                .esm => try dynamicEsmNamespaceExpr(allocator, graph, target_mod, if (linker) |l| &l.rename_table else null, !emit_options.unsupported.arrow),
                .cjs => blk: {
                    // (#4510) `import('./x.cjs')` 의 결과는 **module namespace** 라 `default` 가
                    // 있어야 한다(Node 의 CJS↔ESM 계약: default = module.exports). raw `require_x()`
                    // 를 그대로 주면 `m.default` 가 undefined. `__toESM` 은 default 를 달아 주고
                    // 멤버도 복사하므로 static import 와 같은 값 해석이 된다.
                    break :blk try dynamicCjsNamespaceExpr(allocator, linker, module, target_mod, !emit_options.unsupported.arrow);
                },
                .none => blk: {
                    // namespace 객체 합성: { <exported>: <청크-로컬 이름>, ... }
                    // 청크-로컬 이름은 linker.getCanonicalForExport(kind-aware,
                    // .local 은 symbol-ref→safeIdentifierName) 로 해석.
                    var ns: std.ArrayList(u8) = .empty;
                    errdefer ns.deinit(allocator);
                    try ns.appendSlice(allocator, "Promise.resolve().then(()=>({");
                    var n: usize = 0;
                    for (target_mod.export_bindings) |eb| {
                        if (eb.kind != .local) continue; // re-export 계열 제외(상단 주석)
                        const exported = eb.exported_name;
                        const local = (if (linker) |l|
                            l.getCanonicalForExport(eb, tmi)
                        else
                            target_mod.exportBindingLocalName(eb)) orelse return error.InvalidCrossChunkExport;
                        if (n > 0) try ns.append(allocator, ',');
                        if (isAsciiJsIdent(exported)) {
                            try ns.appendSlice(allocator, exported);
                        } else {
                            // ES2022 string export 등 비식별자 → quote(객체 키로
                            // 항상 합법). parent.appendJsStringLiteral 재사용.
                            try parent.appendJsStringLiteral(allocator, &ns, exported);
                        }
                        try ns.append(allocator, ':');
                        try ns.appendSlice(allocator, local);
                        n += 1;
                    }
                    try ns.appendSlice(allocator, "}))");
                    break :blk try ns.toOwnedSlice(allocator);
                },
            };
            defer allocator.free(replacement_expr);

            const new_result_opt = try rewriteImportCallToWrapper(allocator, result, rec.specifier, replacement_expr, moved);
            if (new_result_opt) |new_result| {
                allocator.free(result);
                result = new_result;
            }
            continue;
        }

        const target_chunk = chunk_graph.getChunk(target_chunk_idx);

        // 청크 파일명 생성: public_path가 있으면 "{public_path}{stem}{ext}", 없으면
        // importer chunk dir 기준 상대 경로(`computeRelativePath`).
        // PR7-2d: 명시 fileName chunk 는 verbatim(패턴/hash 우회) — public_path 만 prefix.
        // PR B-4b-1 blocker #1: dynamic import 도 [dir] 토큰 활성화 시 dep_stem
        // 이 dir 포함 — importer chunk dir 기준 relative 계산.
        try appendChunkOutputPath(target_chunk, &stem_buf, allocator, emit_options);
        const replacement = if (public_path.len > 0)
            try std.fmt.allocPrint(allocator, "{s}{s}", .{ public_path, stem_buf.items })
        else
            // dynamic import 도 importer chunk dir 기준 상대 경로 — pattern
            // baked-in slash (`'static/[name]'`) 케이스에서 runtime resolve 정합.
            try computeRelativePath(allocator, src_chunk_dir, stem_buf.items, "");
        defer allocator.free(replacement);

        // 데이터 파일은 스크립트로 나가므로 `with: { type: "json" }` 을 붙여 부르면 실패한다.
        const from_data = if (graph.getModule(rec.resolved)) |m| !m.module_type.isJavaScriptLike() else false;
        if (from_data) {
            const bare = try std.fmt.allocPrint(allocator, "import(\"{s}\")", .{rec.specifier});
            defer allocator.free(bare);
            if (try rewriteImportCallToWrapper(allocator, result, rec.specifier, bare, moved)) |new_result| {
                allocator.free(result);
                result = new_result;
            }
        }

        // (#4522) 대상이 **CJS 인 dynamic entry 청크**면 그 청크는 namespace 를 `default`
        // 슬롯에 통째로 실어 보낸다(위 `cjs_dyn_entry` 참조 — CJS 의 named 멤버는 ESM
        // export 문법으로 정적 표현이 불가능해서 그 방법밖에 없다). 소비자는 한 겹 벗겨야
        // 진짜 namespace 를 얻는다. 조건은 provider 쪽 emit 조건과 **정확히 같아야** 한다.
        const cjs_dyn_unwrap = blk: {
            const mi = dynamicCjsNamespaceEntry(
                target_chunk,
                graph,
                linker != null,
                emit_options.preserve_modules,
            ) orelse break :blk false;
            // 그 청크가 **이 대상 모듈**의 dynamic entry 일 때만. (CJS 가 남의 dynamic entry
            // 청크에 병합돼 들어온 경우엔 provider 가 그 모듈용 namespace 를 안 낸다.)
            break :blk mi == rec.resolved;
        };
        const member = if (shared_namespace) |name| try std.fmt.allocPrint(allocator, ".{s}", .{name}) else null;
        defer if (member) |text| allocator.free(text);
        // The chunk has the namespace that Node makes, because its readers do not agree. For the others the
        // default of that, `module.exports`, becomes a namespace of the other kind.
        const converts = cjs_dyn_unwrap and convertsCjsNamespace(linker.?, module, graph.getModule(rec.resolved).?);
        const unwrap: []const u8 = member orelse if (converts) ".default.default" else if (cjs_dyn_unwrap) ".default" else "";
        const only_default = member == null and exportsOnlyDefault(allocator, graph, target_chunk, emit_options);
        const conversion = if (converts) try std.fmt.allocPrint(allocator, "{s}(", .{try linker.?.esmInteropRuntimeHelperName(.to_esm)}) else null;
        defer if (conversion) |text| allocator.free(text);
        const open: []const u8 = conversion orelse if (only_default) "({default:" else "";
        const close: []const u8 = if (converts) ")" else if (only_default) "})" else "";
        const run_wrapped = try runWrappedTarget(allocator, graph, target_chunk, rec.resolved, emit_options);
        defer if (run_wrapped) |text| allocator.free(text);

        // cjs+splitting(P3-B): 네이티브 import() 가 없으므로 호출 전체를
        //   Promise.resolve().then(()=>require("./chunk.js"))
        // 로 재작성(RFC §4.3, 디리스크 스파이크 검증). 대상 청크는 dynamic
        // entry 라 emitCjsEntryExports 가 exports.x 를 깔아둠 → require() 결과가
        // 곧 namespace. require 캐시가 재호출 시 상태 보존(스파이크 count 검증).
        // ESM 은 specifier 만 청크 파일명으로 치환(네이티브 import() 유지).
        // iife+splitting(P3-B PR3): 네이티브 import() 없음 →
        //   __zntc_load_chunk("<stem><ext>").then(function(){return __zntc_require("<id>")})
        // 청크파일은 bare(접두 ./ 없음) — 로더가 __zntc_public_path 접두.
        // 대상 청크는 dynamic entry → id = entry 모듈 안정 모듈 ID. require
        // 캐시가 상태 보존(스파이크 검증). RFC §4.3 + PR3 결정(<script>).
        const reg_split = emit_options.format.isWrappedFormat() and !emit_options.preserve_modules;
        if (reg_split) {
            const target_id = reg_ids[@backingInt(target_chunk_idx)]; // borrow
            const wrapper = try std.fmt.allocPrint(allocator, "__zntc_load_chunk(\"{s}\").then(function(){{return {s}__zntc_require(\"{s}\"){s}{s}}}){s}", .{ stem_buf.items, open, target_id, unwrap, close, run_wrapped orelse "" });
            defer allocator.free(wrapper);
            if (try rewriteImportCallToWrapper(allocator, result, rec.specifier, wrapper, moved)) |new_result| {
                allocator.free(result);
                result = new_result;
            }
            continue;
        }

        if (emit_options.format == .cjs and emit_options.preserve_modules) pm_dynamic_esm: {
            const target = graph.getModule(rec.resolved) orelse return error.InvalidDynamicNamespaceOwner;
            if (target.wrap_kind != .esm) break :pm_dynamic_esm;
            if (src_chunk_idx.isNone()) return error.InvalidDynamicNamespaceOwner;
            // A with/attributes boundary retains the original native import
            // and its option evaluation. Its projector has its own analyzed
            // local scope and no foreign lexical reads in the user's scope.
            const l = linker orelse return error.MissingTlaReadinessHelper;
            const provider = try parent.checkedReadinessAllProvider(graph, l);
            const helper_chunk = chunk_graph.getModuleChunk(provider.module.index);
            const projection_target_chunk = chunk_graph.getModuleChunk(target.index);
            if (helper_chunk.isNone() or projection_target_chunk.isNone()) return error.InvalidDynamicNamespaceOwner;
            var importer_file: std.ArrayListUnmanaged(u8) = .empty;
            defer importer_file.deinit(allocator);
            var helper_file: std.ArrayListUnmanaged(u8) = .empty;
            defer helper_file.deinit(allocator);
            var target_file: std.ArrayListUnmanaged(u8) = .empty;
            defer target_file.deinit(allocator);
            try appendChunkOutputPath(chunk_graph.getChunk(src_chunk_idx), &importer_file, allocator, emit_options);
            try appendChunkOutputPath(chunk_graph.getChunk(helper_chunk), &helper_file, allocator, emit_options);
            try appendChunkOutputPath(chunk_graph.getChunk(projection_target_chunk), &target_file, allocator, emit_options);
            const helper_relative = try computeRelativePath(allocator, std.fs.path.dirname(importer_file.items) orelse "", helper_file.items, "");
            defer allocator.free(helper_relative);
            const target_relative = try computeRelativePath(allocator, std.fs.path.dirname(helper_file.items) orelse "", target_file.items, "");
            defer allocator.free(target_relative);
            const quoted_helper = try quoteChunkPath(allocator, helper_relative);
            defer allocator.free(quoted_helper);
            const quoted_target = try quoteChunkPath(allocator, target_relative);
            defer allocator.free(quoted_target);
            const helper_key = try std.json.Stringify.valueAlloc(allocator, provider.binding.exported_name, .{});
            defer allocator.free(helper_key);
            const init_key = try std.json.Stringify.valueAlloc(allocator, try target.esmWrapperName(try target.esmInitSymbol(), null), .{});
            defer allocator.free(init_key);
            const namespace_key = try std.json.Stringify.valueAlloc(allocator, try target.esmWrapperName(try target.esmNamespaceSymbol(), null), .{});
            defer allocator.free(namespace_key);
            const source = try std.fmt.allocPrint(allocator, "module.exports=function(){{return import(\"\").then(function(namespace){{return namespace.default[{s}].importNamespace(\"\",{s},{s},{s});}});}};", .{ helper_key, init_key, namespace_key, if (target.in_async_cone) "true" else "false" });
            defer allocator.free(source);
            const program = try @import("compiler_output_program.zig").Program.create(allocator, source);
            var owned = false;
            defer if (!owned) program.destroy();
            var helper_path_node: ?NodeIndex = null;
            var provider_path_node: ?NodeIndex = null;
            for (program.ast.nodes.items) |node| {
                if (node.tag == .import_expression) {
                    if (helper_path_node != null) return error.InvalidCompilerOutputProgram;
                    helper_path_node = node.data.binary.left;
                }
                if (node.tag != .call_expression) continue;
                const callee = program.ast.getNode(program.ast.readExtraNode(node.data.extra, 0));
                if (callee.tag != .static_member_expression) continue;
                const property = program.ast.getNode(program.ast.readExtraNode(callee.data.extra, 1));
                if (!std.mem.eql(u8, program.ast.identifierNameText(property), "importNamespace")) continue;
                if (provider_path_node != null or program.ast.readExtra(node.data.extra, 2) != 4) return error.InvalidCompilerOutputProgram;
                provider_path_node = @fromBackingInt(program.ast.extra_data.items[program.ast.readExtra(node.data.extra, 1)]);
            }
            try program.bindLiteral(.native_helper_path, helper_path_node orelse return error.InvalidCompilerOutputProgram, quoted_helper);
            try program.bindLiteral(.provider_path, provider_path_node orelse return error.InvalidCompilerOutputProgram, quoted_target);
            const callback = try program.emitValue(allocator);
            defer allocator.free(callback);
            const suffix = try std.fmt.allocPrint(allocator, ".then({s})", .{callback});
            defer allocator.free(suffix);
            const updated = (try rewriteImportCallAppendSuffix(allocator, result, rec.specifier, replacement, suffix, moved)) orelse return error.InvalidDynamicNamespaceCallsite;
            compiler_snippets.append(allocator, program) catch |err| {
                allocator.free(updated);
                return err;
            };
            owned = true;
            allocator.free(result);
            result = updated;
            try suffixed.put(allocator, rec.specifier, {});
            continue;
        }

        // Node puts all of `exports` into `default` when `import()` opens a CommonJS file. `require()` gives
        // the object with the names of the module. A file with nothing but a default exports the value itself.
        const pm_require = emit_options.format == .cjs and emit_options.preserve_modules and pm_plain: {
            const target = graph.getModule(rec.resolved) orelse break :pm_plain false;
            if (target.wrap_kind != .none or firstAsyncChunkModule(target_chunk, graph) != null) break :pm_plain false;
            const value_only = emit_options.output_exports == .auto or emit_options.output_exports == .default_;
            break :pm_plain !value_only or !cjsDepDefaultOnly(allocator, graph, target_chunk);
        };
        if (emit_options.format == .cjs and (pm_require or !emit_options.preserve_modules)) {
            const inner_req = try std.fmt.allocPrint(allocator, "{s}require(\"{s}\"){s}{s}", .{ open, replacement, unwrap, close });
            defer allocator.free(inner_req);
            const loaded = try thenOf(allocator, inner_req, !emit_options.unsupported.arrow);
            defer allocator.free(loaded);
            const wrapper = try std.mem.concat(allocator, u8, &.{ loaded, run_wrapped orelse "" });
            defer allocator.free(wrapper);
            const rewritten = try rewriteImportCallToWrapper(allocator, result, rec.specifier, wrapper, moved);
            if (rewritten) |new_result| {
                allocator.free(result);
                result = new_result;
            }
            // A call with options that are computed keeps `import()`, and needs the path at least.
            if (rewritten != null or !emit_options.preserve_modules) continue;
        }

        // (#4524) preserve-modules: 대상 파일은 `export default require_X()` 로 **raw
        // module.exports** 를 낸다(모듈 자기 모양 유지 — `import d from './legacy.js'` 가
        // module.exports 여야 하므로 namespace 를 실을 수 없다). 그래서 namespace 합성은
        // **소비자**가 한다: `import(...).then((m)=>__toESM(m.default))` (rolldown 동일).
        if (emit_options.preserve_modules) pm_dyn_cjs: {
            const tm = graph.getModule(rec.resolved) orelse break :pm_dyn_cjs;
            if (tm.wrap_kind != .cjs) break :pm_dyn_cjs;
            const toesm = if (linker) |l|
                try l.esmInteropRuntimeHelperName(.to_esm)
            else
                rt_names.helperName("__toESM", emit_options.minify_whitespace);
            // provider 는 래퍼 **선언만** export 한다(호출 금지 — 순환/조건부 require 보호).
            // 그래서 소비자가 썽크를 호출해 namespace 를 만든다: `__toESM(m.require_X())`.
            const thunk = try tm.allocRequireName(allocator, if (linker) |l| &l.rename_table else null);
            defer allocator.free(thunk);
            // Native import() always provides default = raw module.exports,
            // including objects carrying an authored __esModule property.
            const suffix = try std.fmt.allocPrint(allocator, ".then((m)=>{s}(m.{s}(),1))", .{ toesm, thunk });
            defer allocator.free(suffix);
            if (try rewriteImportCallAppendSuffix(
                allocator,
                result,
                rec.specifier,
                replacement,
                suffix,
                moved,
            )) |new_result| {
                allocator.free(result);
                result = new_result;
                try suffixed.put(allocator, rec.specifier, {});
                continue;
            }
            // 폴백: suffix 를 못 붙였으면 최소한 specifier 는 고친다(아래 공통 경로).
        }

        // ESM: 네이티브 import() 유지 — specifier 만 청크 파일명으로 교체.
        // 단 CJS dynamic entry 청크면 namespace 를 한 겹 벗겨야 한다(#4522).
        // ⚠️ 여기서 `rewriteImportCallToWrapper`(첫 indexOf 1회 + 계산하는 attributes 미지원)를 쓰면
        // 문자열 리터럴 선행 occurrence / import attributes 에서 **specifier 가 통째로
        // 미치환** 되어 ERR_MODULE_NOT_FOUND 다(#4295 회귀). specifier 교체는 아래 기존
        // positional-walk 경로와 **같은 규칙**으로 하고 suffix 만 덧붙인다.
        // 뒤에 붙는 함수의 인자는 import() 와 함께 계산되므로 스크립트와 시트를 동시에 받는다.
        var after: std.ArrayList(u8) = .empty;
        defer after.deinit(allocator);
        if (run_wrapped) |text| {
            try after.appendSlice(allocator, text);
        } else if (unwrap.len > 0) {
            try after.appendSlice(allocator, if (emit_options.unsupported.arrow) ".then(function(m){return " else ".then((m)=>");
            if (converts) try after.appendSlice(allocator, open);
            try after.append(allocator, 'm');
            try after.appendSlice(allocator, unwrap);
            if (converts) try after.appendSlice(allocator, close);
            try after.appendSlice(allocator, if (emit_options.unsupported.arrow) "})" else ")");
        }
        if (emit_options.chunk_css_sheets) |sheets| {
            // 부르는 청크는 실행 중이니 그 청크의 시트는 이미 있고, 새 시트보다 먼저다.
            const loaded: []const []const u8 = if (src_chunk_idx.isNone()) &.{} else sheets[@backingInt(src_chunk_idx)];
            var missing: std.ArrayListUnmanaged([]const u8) = .empty;
            defer missing.deinit(allocator);
            for (sheets[@backingInt(target_chunk_idx)]) |sheet|
                if (!hasSheet(loaded, sheet)) try missing.append(allocator, sheet);
            if (missing.items.len > 0) {
                try after.appendSlice(allocator, ".then(");
                try appendCssCall(allocator, &after, missing.items, src_chunk_dir, public_path);
                try after.append(allocator, ')');
            }
        }
        if (after.items.len > 0) {
            if (try rewriteImportCallAppendSuffix(
                allocator,
                result,
                rec.specifier,
                replacement,
                after.items,
                moved,
            )) |new_result| {
                allocator.free(result);
                result = new_result;
                try suffixed.put(allocator, rec.specifier, {});
                continue;
            }
            // 폴백: suffix 를 못 붙였으면 최소한 specifier 는 고친다(아래 공통 경로).
        }

        // 실행 중에 정하는 옵션은 원본 데이터 파일에 대한 것일 수 있어 그 호출은 그대로 둔다.
        if (from_data) {
            const call = try std.fmt.allocPrint(allocator, "import(\"{s}\")", .{replacement});
            defer allocator.free(call);
            if (try rewriteImportCallToWrapper(allocator, result, rec.specifier, call, moved)) |new_result| {
                allocator.free(result);
                result = new_result;
            }
            continue;
        }

        // 실제 `import("specifier")` 호출 안의 specifier 만 교체 (prefix 충돌/문자열 리터럴 회피).
        if (try rewriteImportSpecifier(allocator, result, rec.specifier, replacement, moved)) |new_result| {
            allocator.free(result);
            result = new_result;
        }
    }

    return result;
}

/// The CommonJS module whose value a user entry chunk hands out. A guarded call has no value.
fn publicCjsEntry(graph: *const ModuleGraph, chunk: *const Chunk, options: *const EmitOptions) ?ModuleIndex {
    const info = switch (chunk.kind) {
        .entry_point => |info| info,
        .common, .manual => return null,
    };
    if (info.is_dynamic or options.preserve_modules or options.dev_mode or options.output_exports == .none) return null;
    const module = graph.getModule(info.module) orelse return null;
    if (module.wrap_kind != .cjs or module.shouldGuard(options.entry_error_guard)) return null;
    return module.index;
}

/// Runs a wrapped entry in its own chunk, in the guard if there is one.
fn appendEntryCall(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    chunk_graph: *const ChunkGraph,
    entry: *const Module,
    options: *const EmitOptions,
    linker: ?*const Linker,
) !void {
    const guard_calls = @import("runtime/runtime_entry_guard_calls.zig");
    const invocation = guard_calls.find(graph, entry.index) orelse
        return parent.appendGuardedModuleCall(out, allocator, entry, options, if (linker) |l| &l.rename_table else null);
    try guard_calls.validatePlacement(graph, chunk_graph, invocation);
    try guard_calls.validate(graph, invocation);
    const artifact = graph.getModule(invocation.module_index) orelse return error.InvalidGuardInvocation;
    const code = try parent.emitModule(allocator, artifact, options, linker, false, null, null, null, null, null, null, null, null) orelse return error.InvalidGuardInvocation;
    defer allocator.free(code);
    try out.appendSlice(allocator, code);
}

/// 래퍼로 감싼 ES 모듈의 청크는 불러오기만 해서는 본문이 실행되지 않는다. `require()` 가 나중에 실행할 수도
/// 있어서다. `import()` 뒤에 붙여 본문을 실행하고 `require()` 와 같은 namespace 를 넘기는 `.then(…)`.
fn runWrappedTarget(
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    chunk: *const Chunk,
    index: ModuleIndex,
    options: *const EmitOptions,
) !?[]const u8 {
    const target = graph.getModule(index) orelse return null;
    if (!wrapper_edge.runsOnImportCall(target)) return null;
    // 개발 서버의 청크는 불러올 때 모듈을 모두 실행한다.
    const mode = wrapper_edge.Mode.select(options.format, options.preserve_modules, options.dev_mode and graph.lazy_compilation);
    if (mode == .dev_registry) return null;
    // ES 모듈이 아닌 청크에 top-level await 가 있으면 `exports` 는 readiness 규약을 따른다.
    if (options.format != .esm and firstAsyncChunkModule(chunk, graph) != null) return null;
    const init = try (try wrapper_edge.Binding.capture(target, .esm_init)).name(null);
    const namespace = try (try wrapper_edge.Binding.capture(target, .esm_namespace)).name(null);
    return if (options.unsupported.arrow)
        try std.fmt.allocPrint(allocator, ".then(function(m){{return m.{s}(),m.{s}}})", .{ init, namespace })
    else
        try std.fmt.allocPrint(allocator, ".then((m)=>(m.{s}(),m.{s}))", .{ init, namespace });
}

/// `import()` 대체식을 만든다: `Promise.resolve().then(<cb>)`.
/// arrow 를 모르는 타겟(`--target=es5`)에선 function expression 으로 쓴다 — 헬퍼 상수와
/// 래퍼를 ES5 로 바꿔도 이 재작성이 arrow 를 내면 번들이 여전히 파싱 불가다 (#4630).
fn thenOf(allocator: std.mem.Allocator, expr: []const u8, arrow: bool) ![]const u8 {
    return if (arrow)
        std.fmt.allocPrint(allocator, "Promise.resolve().then(()=>{s})", .{expr})
    else
        std.fmt.allocPrint(allocator, "Promise.resolve().then(function(){{return {s}}})", .{expr});
}

/// 같은 번들/청크 안에 인라인된 **ESM 모듈의 동적 import** 를 대체할 표현식. 대상의 초기화가
/// promise 를 돌려주면(top-level await) 끝난 뒤에 namespace 를 넘긴다.
fn dynamicEsmNamespaceExpr(
    allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    target_mod: *const Module,
    rename_tbl: ?*const RenameTable,
    arrow: bool,
) ![]const u8 {
    const init_name = try target_mod.allocInitName(allocator, rename_tbl);
    defer allocator.free(init_name);
    const exports_name = try target_mod.allocExportsName(allocator, rename_tbl);
    defer allocator.free(exports_name);
    const evaluated = if (!target_mod.initReturnsPromise(&graph.transform_options_base))
        try std.fmt.allocPrint(allocator, "({s}(),{s})", .{ init_name, exports_name })
    else if (arrow)
        try std.fmt.allocPrint(allocator, "{s}().then(()=>{s})", .{ init_name, exports_name })
    else
        try std.fmt.allocPrint(allocator, "{s}().then(function(){{return {s}}})", .{ init_name, exports_name });
    defer allocator.free(evaluated);
    return thenOf(allocator, evaluated, arrow);
}

/// (#4510) 같은 번들/청크 안에 인라인된 **CJS 모듈의 동적 import** 를 대체할 표현식.
/// `Promise.resolve().then(()=>__toESM(require_x()))` — `import()` 는 module namespace 를
/// resolve 하므로 `default`(= module.exports, Node 의 CJS↔ESM 계약)가 있어야 한다. raw
/// `require_x()` 는 `m.default` 가 undefined 다(#4510-3).
/// interop 인자(node `, 1` vs babel)와 minify 시 헬퍼 축약명(`$tE`)은 static import 경로와
/// 같은 소스(`Linker.cjsInteropAccessExpr`)를 써야 두 경로의 값 해석이 어긋나지 않는다.
/// linker 가 없으면(단위 테스트) 기존 raw require 형태로 폴백.
fn dynamicCjsNamespaceExpr(
    allocator: std.mem.Allocator,
    linker: ?*const Linker,
    /// The file with the call.
    module: *const Module,
    target_mod: *const Module,
    arrow: bool,
) ![]const u8 {
    if (linker) |l| {
        const interop = @import("../linking/metadata.zig").cjsInteropMode(l, module);
        const ns_expr = try l.cjsInteropAccessExpr(allocator, target_mod, linker_mod.CJS_NS_EXPORT_NAME, interop);
        defer allocator.free(ns_expr);
        return thenOf(allocator, ns_expr, arrow);
    }
    const require_name = try target_mod.allocRequireName(allocator, null);
    defer allocator.free(require_name);
    const call = try std.fmt.allocPrint(allocator, "{s}()", .{require_name});
    defer allocator.free(call);
    return thenOf(allocator, call, arrow);
}

/// The same for a dev bundle: the target is looked up when the call runs. The code of an update
/// sees no variable of the bundle, and an update may replace the target or bring it along.
/// Null for a module without a wrapper.
fn registryNamespaceExpr(allocator: std.mem.Allocator, linker: *const Linker, module: *const Module, target: *const Module, arrow: bool) !?[]const u8 {
    const modules = (try linker.hmrRuntimeInternalNames()).modules;
    const entry = try std.fmt.allocPrint(allocator, "{s}[\"{s}\"]", .{ modules, target.dev_id });
    defer allocator.free(entry);
    switch (target.wrap_kind) {
        .none => return null,
        .cjs => {
            const suffix = if (@import("../linking/metadata.zig").cjsInteropMode(linker, module) == .node) ", 1" else "";
            const namespace = try std.fmt.allocPrint(allocator, "{s}({s}.fn(){s})", .{ try linker.esmInteropRuntimeHelperName(.to_esm), entry, suffix });
            defer allocator.free(namespace);
            return try thenOf(allocator, namespace, arrow);
        },
        .esm => {
            // An edit can add a top-level await, so the result of `fn` always counts.
            const evaluated = try std.fmt.allocPrint(allocator, "{s}.fn()", .{entry});
            defer allocator.free(evaluated);
            const done = try thenOf(allocator, evaluated, arrow);
            defer allocator.free(done);
            return if (arrow)
                try std.fmt.allocPrint(allocator, "{s}.then(()=>{s}.exports)", .{ done, entry })
            else
                try std.fmt.allocPrint(allocator, "{s}.then(function(){{return {s}.exports}})", .{ done, entry });
        },
    }
}

/// `import("specifier")` 호출 전체를 미리 만들어진 expression 으로 교체.
/// 매칭 실패 시 null. codegen 출력 형태 (`import("./x")`) 만 처리한다. 문자열만 적은 import
/// attributes 는 호출과 함께 사라지고, 실행 중에 계산하는 옵션이 붙은 호출은 바꾸지 않는다.
/// Single-file output 용 dynamic import 재작성 (chunk_graph 없음 가정).
/// `emit` (라인 258) 가 사용하는 single-file path 는 chunk 분리 없이 모든 모듈을
/// 한 파일에 합치므로 *동일 bundle = same_chunk* 라는 단순 가정만 필요. dynamic
/// target 이 `wrap_kind = .esm` 으로 promote 됐으면 `Promise.resolve().then(...)`
/// 패턴으로 호출 재작성. React Native/Hermes 는 raw `import()` 문법 자체를 파싱하지
/// 못하므로 unresolved/external literal import 도 parse-safe rejection 으로 낮춘다.
/// 브라우저/Node 계열은 target 이 미 promote 면 그대로 둬 외부 sibling 파일 fallback
/// 가능성을 유지한다.
pub fn rewriteDynamicImportsSingleFile(
    allocator: std.mem.Allocator,
    code: []const u8,
    module: *const Module,
    graph: *const ModuleGraph,
    lower_unresolved_dynamic_imports: bool,
    linker: ?*const Linker,
    arrow: bool,
    /// The mappings of `code`. They follow each rewrite.
    moved: ?*text_moves.MovedMappings,
) ![]const u8 {
    const rename_tbl: ?*const RenameTable = if (linker) |l| &l.rename_table else null;
    if (module.import_records.len == 0) return try allocator.dupe(u8, code);
    if (!graph.inline_dynamic_imports) return try allocator.dupe(u8, code);

    var has_dynamic = false;
    for (module.import_records) |rec| {
        if (rec.kind != .dynamic_import or rec.callsite_lowered) continue;
        // #4616: external alias 대상도 켠다 — `resolved == .none` 이라 아래 조건에 안 걸린다.
        if (rec.resolved != .none or lower_unresolved_dynamic_imports or rec.external_specifier != null) {
            has_dynamic = true;
            break;
        }
    }
    if (!has_dynamic) return try allocator.dupe(u8, code);

    var result = try allocator.dupe(u8, code);
    errdefer allocator.free(result);

    for (module.import_records) |rec| {
        if (rec.kind != .dynamic_import or rec.callsite_lowered) continue;
        if (rec.resolved == .none) {
            // #4616: external alias — 호출 전체가 아니라 지정자 문자열만 바꾼다.
            if (rec.external_specifier) |ext_name| {
                if (try rewriteImportCallSpecifier(allocator, result, rec.specifier, ext_name, moved)) |nr| {
                    allocator.free(result);
                    result = nr;
                }
                continue;
            }
            if (!lower_unresolved_dynamic_imports) continue;

            // RN 릴리즈 번들은 Hermes가 전체 파일을 먼저 파싱한다. 실제로 실행되지
            // 않는 fallback callback 안의 `import()` 도 문법 에러가 되므로, Metro처럼
            // 런타임 실패 표현으로 낮춰 파서 통과를 보장한다.
            const replacement_expr = "Promise.reject(new Error(\"Dynamic import is not available in this React Native bundle\"))";
            const new_result_opt = try rewriteImportCallToWrapper(allocator, result, rec.specifier, replacement_expr, moved);
            if (new_result_opt) |new_result| {
                allocator.free(result);
                result = new_result;
            }
            continue;
        }

        const target_mod = graph.getModule(rec.resolved) orelse continue;
        const registry = if (linker) |l| if (l.useDevModuleRegistry()) l else null else null;
        const replacement_expr = if (registry) |l| try registryNamespaceExpr(allocator, l, module, target_mod, arrow) orelse continue else switch (target_mod.wrap_kind) {
            .esm => try dynamicEsmNamespaceExpr(allocator, graph, target_mod, rename_tbl, arrow),
            // (#4510) CJS 동적 import 의 namespace 는 `__toESM(require_x())` — 위 chunk 경로와 동일.
            .cjs => try dynamicCjsNamespaceExpr(allocator, linker, module, target_mod, arrow),
            .none => continue,
        };
        defer allocator.free(replacement_expr);

        const new_result_opt = try rewriteImportCallToWrapper(allocator, result, rec.specifier, replacement_expr, moved);
        if (new_result_opt) |new_result| {
            allocator.free(result);
            result = new_result;
        }
    }

    return result;
}

/// Whether `module` makes a namespace of its own from what the chunk of `target` hands out for `import()`.
pub fn convertsCjsNamespace(linker: *const Linker, module: *const Module, target: *const Module) bool {
    return linker.importCallInterop(target) == null and @import("../linking/metadata.zig").cjsInteropMode(linker, module) == .babel;
}

/// (#4522) 이 청크가 **동적 CJS entry** 라서 `default` 슬롯에 namespace 를 통째로 싣는가.
/// 그렇다면 그 모듈 인덱스를 돌려준다.
///
/// provider emit(`cjs_dyn_entry`) / consumer unwrap(`rewriteDynamicImports`) / `__toESM` 헬퍼
/// 주입(runtime_helpers) — **세 곳이 반드시 같은 술어**를 봐야 한다. 어긋나면:
///   - provider 만 켜짐 → 소비자가 안 벗겨 값이 한 겹 더 감싸진다.
///   - consumer 만 켜짐 → export 가 없는데 `.default` 를 벗겨 **undefined** → TypeError.
/// 실제로 `linker == null`(scopeHoist=false) 에서 provider 는 bail 하는데 consumer 는 안 봐서
/// 후자가 났다. 그래서 복붙을 없애고 여기 한 곳으로 모은다.
pub fn dynamicCjsNamespaceEntry(
    chunk: *const Chunk,
    graph: *const ModuleGraph,
    has_linker: bool,
    preserve_modules: bool,
) ?ModuleIndex {
    if (preserve_modules) return null;
    if (!has_linker) return null; // provider 가 `linker orelse break` 로 bail 하는 조건
    const info = switch (chunk.kind) {
        .entry_point => |i| i,
        .common, .manual => return null,
    };
    if (!info.is_dynamic) return null;
    // (#4522) federation expose / plugin emitFile 청크도 dynamic entry 모양이지만 그 소비자는
    // zntc 가 아니라 **container factory / 사용자 코드**다. `default` 슬롯 의미를 바꾸면
    // (module.exports 값 → namespace) 그쪽이 조용히 깨진다 → 진짜 `import()` 대상만.
    if (!info.is_import_call) return null;
    const em = graph.getModule(info.module) orelse return null;
    if (em.wrap_kind != .cjs) return null;
    return info.module;
}

/// (#4524) preserve-modules 에서 이 청크가 **wrap 된 모듈 파일**이라 래퍼 심볼을 export
/// 해야 하는가. 그렇다면 그 모듈 인덱스를 돌려준다.
///
/// **루트커즈**: wrap 된 모듈(CJS `__commonJS` / ESM `__esm`)은 본문이 클로저 안이라 파일
/// top-level 에 남는 게 **래퍼 심볼뿐**이다 — CJS 는 `require_X`, ESM-wrap 은 `init_X` /
/// `exports_X`. preserve-modules 는 그걸 export 하지 않아서 소비자가 **다른 파일의 지역변수**
/// 를 렉시컬 참조했다:
///
///     import "./b.js";                                   // side-effect 만
///     const b = (init_b(), __toCommonJS(exports_b));     // ← b.js 의 지역변수!
///
/// → `ReferenceError: init_b is not defined`. 정적 import 조차 못 썼다.
///
/// provider(export emit) 와 consumer(named import emit) 가 **반드시 같은 술어**를 봐야 한다.
/// 어긋나면 소비자가 존재하지 않는 이름을 import 한다 — 실제로 provider 에만 `format == .esm`
/// 조건이 있어 `--format=cjs` 에서 `require_X is not a function` 이 났다.
pub fn preserveModulesWrapperChunk(
    chunk: *const Chunk,
    graph: *const ModuleGraph,
    options: *const EmitOptions,
) ?ModuleIndex {
    if (!options.preserve_modules) return null;
    // 래퍼 심볼을 실어 나를 수 있는 형식만. iife/umd/amd + preserve-modules 는 청크 경계
    // 결합 수단이 없어 대상이 아니다.
    if (options.format != .esm and options.format != .cjs) return null;
    const info = switch (chunk.kind) {
        .entry_point => |i| i,
        .common, .manual => return null,
    };
    const em = graph.getModule(info.module) orelse return null;
    if (!em.wrap_kind.isWrapped()) return null;
    return info.module;
}

/// (#4528) cjs 청크의 cross-chunk export 한 줄.
///
/// 보통은 `exports.<public> = <local>;` — **값 스냅샷**이다. 그런데 preserve-modules 의
/// **ESM-wrap provider** 는 그 값(`const`/`let`/`class`)이 `__esm` 클로저(=`init_X()`) 안에서
/// **늦게 대입**되므로, 파일 top-level 에서 스냅샷하면 **undefined** 가 나간다
/// (함수 선언만 hoisting 으로 우연히 살아남아 버그가 가려진다).
/// → **getter** 로 노출해 읽는 시점에 평가되게 한다(live). 선-init 은 답이 아니다 —
/// ESM-wrap 끼리 순환하면 아직 미평가인 상대의 `init_X`(undefined)를 부르게 된다.
fn appendCjsExportBinding(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    public: []const u8,
    public_key_literal: ?[]const u8,
    local: []const u8,
    live: bool,
    min: bool,
) !void {
    if (!live) {
        if (public_key_literal) |syntax| {
            const keys = @import("../symbol/public_export_key.zig");
            const key = try keys.fromLiteralSyntax(allocator, syntax);
            defer key.deinit(allocator);
            try out.appendSlice(allocator, "exports");
            try keys.appendMember(allocator, out, key);
        } else {
            try out.appendSlice(allocator, "exports.");
            try out.appendSlice(allocator, public);
        }
        try out.appendSlice(allocator, if (min) "=" else " = ");
        try out.appendSlice(allocator, local);
        try out.appendSlice(allocator, if (min) ";" else ";\n");
        return;
    }
    try out.appendSlice(allocator, "Object.defineProperty(exports,\"");
    try out.appendSlice(allocator, public);
    try out.appendSlice(allocator, if (min) "\",{get:function(){return " else "\", { get: function() { return ");
    try out.appendSlice(allocator, local);
    try out.appendSlice(allocator, if (min) "},enumerable:true});" else "; }, enumerable: true });\n");
}

/// (#4524) 위 청크가 export/import 해야 할 **래퍼 심볼 이름들**. caller 가 free.
const WrapperNames = struct {
    a: []const u8,
    b: ?[]const u8 = null,

    fn deinit(self: WrapperNames, allocator: std.mem.Allocator) void {
        allocator.free(self.a);
        if (self.b) |x| allocator.free(x);
    }
};

fn wrapperNamesFor(
    allocator: std.mem.Allocator,
    em: *const Module,
    linker: ?*const Linker,
) !WrapperNames {
    const rt_tbl = if (linker) |l| &l.rename_table else null;
    return switch (em.wrap_kind) {
        .cjs => .{ .a = try em.allocRequireName(allocator, rt_tbl) },
        .esm => .{
            .a = try em.allocInitName(allocator, rt_tbl),
            .b = try em.allocExportsName(allocator, rt_tbl),
        },
        .none => unreachable, // preserveModulesWrapperChunk 가 걸러냄
    };
}

/// (#4522) `import("<spec>")` 호출의 specifier 를 바꾸고 **호출 뒤에** suffix 를 덧붙인다
/// (`import("./c.js").then((m)=>m.default)`).
///
/// `rewriteImportSpecifier` 와 **같은 positional walk** 를 쓴다 — 문자열 리터럴 안의 substring
/// 이나 prefix 충돌(`./x` vs `./xyz`)을 오재작성하지 않고 **모든 occurrence** 를 처리한다.
/// 호출 끝은 괄호 균형으로 찾으므로 import attributes(`import("./x", { with: {…} })`)도
/// 안전하다.
///
/// ⚠️ `rewriteImportCallToWrapper` 를 쓰면 안 된다 — 첫 `indexOf` 1회만 보고(문자열 리터럴이
/// 앞에 있으면 그걸 잡고 실패) 실행 중에 계산하는 attributes 도 의도적으로 미지원이라, 둘 다 **specifier 미치환
/// → ERR_MODULE_NOT_FOUND** 다(#4295 가 고쳤던 바로 그 miscompile).
///
/// 호출 끝을 못 찾으면 null — caller 는 기존 specifier-only 경로로 폴백한다.
fn rewriteImportCallAppendSuffix(
    allocator: std.mem.Allocator,
    code: []const u8,
    specifier: []const u8,
    replacement: []const u8,
    suffix: []const u8,
    moved: ?*text_moves.MovedMappings,
) !?[]u8 {
    if (specifier.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    var any = false;
    while (i < code.len) {
        const rel = std.mem.indexOf(u8, code[i..], specifier) orelse break;
        const pos = i + rel;
        const close: ?usize = blk: {
            const c = importSpecifierCloseAt(code, pos, specifier.len) orelse break :blk null;
            break :blk if (code[c] == ')' or code[c] == ',') c else null;
        };
        if (close) |c| {
            const call_end = importCallEndFrom(code, c) orelse {
                if (moved) |maps| maps.edits.clear();
                out.deinit(allocator);
                return null; // 균형 파괴 — 폴백
            };
            if (moved) |maps| {
                try maps.replace(code, pos, specifier.len, replacement);
                try maps.replace(code, call_end + 1, 0, suffix);
            }
            try out.appendSlice(allocator, code[i..pos]);
            try out.appendSlice(allocator, replacement);
            try out.appendSlice(allocator, code[pos + specifier.len .. call_end + 1]);
            try out.appendSlice(allocator, suffix);
            i = call_end + 1;
            any = true;
        } else {
            // import 호출이 아닌 occurrence — 첫 글자만 흘려보내고 다음 후보부터 재검색.
            try out.appendSlice(allocator, code[i .. pos + 1]);
            i = pos + 1;
        }
    }
    if (!any) {
        out.deinit(allocator);
        return null;
    }
    if (moved) |maps| try maps.apply();
    try out.appendSlice(allocator, code[i..]);
    return try out.toOwnedSlice(allocator);
}

/// `import(` 를 닫는 `)` 의 인덱스. `from` 은 specifier 닫는 quote **다음** 바이트(= 이미
/// `import(` 안이므로 depth 1 에서 시작). 문자열 리터럴 안의 괄호는 건너뛴다.
fn importCallEndFrom(code: []const u8, from: usize) ?usize {
    var depth: usize = 1;
    var j = from;
    while (j < code.len) : (j += 1) {
        switch (code[j]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return j;
            },
            '"', '\'', '`' => {
                const q = code[j];
                j += 1;
                while (j < code.len) : (j += 1) {
                    if (code[j] == '\\') {
                        j += 1;
                        continue;
                    }
                    if (code[j] == q) break;
                }
            },
            else => {},
        }
    }
    return null;
}

fn rewriteImportCallToWrapper(
    allocator: std.mem.Allocator,
    code: []const u8,
    specifier: []const u8,
    replacement: []const u8,
    moved: ?*text_moves.MovedMappings,
) !?[]u8 {
    if (specifier.len == 0) return null;
    var output: std.ArrayListUnmanaged(u8) = .empty;
    errdefer output.deinit(allocator);
    var copied: usize = 0;
    var scan: usize = 0;
    var changed = false;
    while (std.mem.indexOfPos(u8, code, scan, specifier)) |position| {
        scan = position + specifier.len;
        const span = importCallSpanAt(code, position, specifier.len) orelse continue;
        if (span.call_start < copied) continue;
        if (moved) |maps| try maps.replace(code, span.call_start, span.call_end - span.call_start, replacement);
        try output.appendSlice(allocator, code[copied..span.call_start]);
        try output.appendSlice(allocator, replacement);
        copied = span.call_end;
        scan = span.call_end;
        changed = true;
    }
    if (!changed) return null;
    if (moved) |maps| try maps.apply();
    try output.appendSlice(allocator, code[copied..]);
    return try output.toOwnedSlice(allocator);
}

/// `import("K")` 의 **지정자 문자열만** `V` 로 바꾼다 (#4616 external alias).
///
/// `rewriteImportCallToWrapper` 와 달리 호출 전체를 치환하지 않는다 — external 은 청크가 없어
/// 바꿀 표현식이 없고 지정자만 갈아끼우면 된다.
///
/// ⚠️ 모든 등장을 훑되 **치환 결과 뒤에서 이어 찾는다.** 새 이름이 옛 이름을 부분 문자열로
/// 포함하면(`crypto` → `crypto-browserify`) 방금 쓴 자리를 다시 찾아 무한 반복이 된다.
fn rewriteImportCallSpecifier(
    allocator: std.mem.Allocator,
    code: []const u8,
    specifier: []const u8,
    new_spec: []const u8,
    moved: ?*text_moves.MovedMappings,
) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var scan: usize = 0;
    var hit = false;
    while (scan < code.len) {
        const rel = std.mem.indexOf(u8, code[scan..], specifier) orelse break;
        const pos = scan + rel;
        if (importSpecifierCloseAt(code, pos, specifier.len) != null) {
            if (moved) |maps| try maps.replace(code, pos, specifier.len, new_spec);
            try out.appendSlice(allocator, code[scan..pos]);
            try out.appendSlice(allocator, new_spec);
            scan = pos + specifier.len;
            hit = true;
        } else {
            try out.appendSlice(allocator, code[scan .. pos + specifier.len]);
            scan = pos + specifier.len;
        }
    }
    if (!hit) {
        out.deinit(allocator);
        return null;
    }
    if (moved) |maps| try maps.apply();
    try out.appendSlice(allocator, code[scan..]);
    return try out.toOwnedSlice(allocator);
}

const ImportCallSpan = struct { call_start: usize, call_end: usize };

/// `code` 의 `pos` 에서 길이 `spec_len` 인 토큰이 `import("…"`/`import('…'` 형태로 열리고
/// 닫는 quote 까지 맞는지 검증. 맞으면 *닫는 quote 다음* 바이트 인덱스(= specifier 끝 다음
/// 다음)를 반환, 아니면 null. opener+quote 경계로 prefix 충돌(`./x` vs `./xyz`)·문자열 리터럴
/// 내 substring 을 배제한다. 닫는 quote 다음 토큰(`)` 인자1개 vs `,` import attributes)은 caller
/// 가 용도에 맞게 판정한다(반환 인덱스는 항상 `< code.len` 이라 caller 의 `code[close]` 안전).
fn importSpecifierCloseAt(code: []const u8, pos: usize, spec_len: usize) ?usize {
    const opener_len = "import(\"".len;
    if (pos < opener_len) return null;
    const opener = code[pos - opener_len .. pos];
    if (!std.mem.eql(u8, opener, "import(\"") and !std.mem.eql(u8, opener, "import('")) return null;
    const quote = code[pos - 1];
    const after = pos + spec_len;
    if (after + 1 >= code.len) return null;
    if (code[after] != quote) return null;
    return after + 1;
}

/// `code` 의 `pos` 에서 길이 `spec_len` 인 토큰이 실제 `import("…")`/`import('…')` *호출 1개*
/// 안인지 검증. 맞으면 호출 전체 span(`call_start..call_end`, 닫는 `)` 포함), 아니면 null.
/// 호출 전체를 다른 식으로 치환하는 wrapper 가 사용하므로, 실행 중에 계산하는 옵션이 붙은
/// 호출은 null 이다(지우면 그 계산도 사라진다).
fn importCallSpanAt(code: []const u8, pos: usize, spec_len: usize) ?ImportCallSpan {
    const close = importSpecifierCloseAt(code, pos, spec_len) orelse return null;
    const end = importCallEndFrom(code, close) orelse return null;
    if (end != close and !isLiteralImportOptions(code[close..end])) return null;
    return .{ .call_start = pos - "import(\"".len, .call_end = end + 1 };
}

/// `, { with: { type: "json" } }` 처럼 문자열만 적은 옵션인가.
fn isLiteralImportOptions(text: []const u8) bool {
    const options = std.mem.trimStart(u8, text, ", \t\r\n");
    if (options.len == 0 or options[0] != '{') return false;
    var i: usize = 0;
    while (i < options.len) : (i += 1) switch (options[i]) {
        '{', '}', ':', ',', ' ', '\t', '\r', '\n' => {},
        '"', '\'' => i = std.mem.indexOfScalarPos(u8, options, i + 1, options[i]) orelse return false,
        'a'...'z', 'A'...'Z', '_', '$' => {
            // 이름은 속성 이름으로만 허용한다. 값 자리의 이름은 실행해야 알 수 있다.
            while (i < options.len and (std.ascii.isAlphanumeric(options[i]) or options[i] == '_' or options[i] == '$')) i += 1;
            if (i == options.len or options[i] != ':') return false;
        },
        else => return false,
    };
    return true;
}

/// `import("<specifier>")` / `import('<specifier>')` 호출 안의 specifier 텍스트만 replacement
/// 로 교체한다. opener(`import("`/`import('`) + 닫는 quote 경계를 확인하므로 prefix 충돌
/// (`./x` vs `./xyz`)·문자열 리터럴 내 substring 을 오재작성하지 않고, 모든 occurrence 를
/// positional walk 로 처리한다. 매칭 없으면 null. (bare indexOf substring 교체의 #4295 수정)
///
/// import attributes(`import("./x", { with: {…} })`)는 닫는 quote 뒤가 `,` 라 `)` 만 허용하면
/// specifier 가 미교체로 남아 split 청크 파일명을 못 가리키는 miscompile(ESM splitting + 동적
/// import 가 내부 청크로 분리될 때)이 된다. codegen `emitImportExpr`(calls.zig)가 quote 직후
/// 공백 없이 `,` 를 찍으므로 닫는 quote 다음으로 `)` 또는 `,` 를 허용 — specifier *텍스트만*
/// 바꾸는 경로라 attributes 인자는 그대로 보존되어 안전하다(호출 전체를 치환하는
/// `rewriteImportCallToWrapper` 와 달리 정확한 `call_end` 가 불필요). prefix 충돌 방어는
/// `importSpecifierCloseAt` 의 닫는 quote 일치 체크가 담당하므로 `,` 허용해도 무방하다.
fn rewriteImportSpecifier(
    allocator: std.mem.Allocator,
    code: []const u8,
    specifier: []const u8,
    replacement: []const u8,
    moved: ?*text_moves.MovedMappings,
) !?[]u8 {
    if (specifier.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    var any = false;
    while (i < code.len) {
        const rel = std.mem.indexOf(u8, code[i..], specifier) orelse break;
        const pos = i + rel;
        const is_call = if (importSpecifierCloseAt(code, pos, specifier.len)) |close|
            code[close] == ')' or code[close] == ','
        else
            false;
        if (is_call) {
            if (moved) |maps| try maps.replace(code, pos, specifier.len, replacement);
            try out.appendSlice(allocator, code[i..pos]);
            try out.appendSlice(allocator, replacement);
            i = pos + specifier.len;
            any = true;
        } else {
            // import 호출이 아닌 occurrence — 첫 글자만 흘려보내 다음 후보부터 재검색.
            try out.appendSlice(allocator, code[i .. pos + 1]);
            i = pos + 1;
        }
    }
    if (!any) {
        out.deinit(allocator);
        return null;
    }
    if (moved) |maps| try maps.apply();
    try out.appendSlice(allocator, code[i..]);
    return try out.toOwnedSlice(allocator);
}

/// `--line-limit`, once the names in the chunks are final.
fn limitLines(allocator: std.mem.Allocator, outputs: []OutputFile, limit: u32, report: ?*@import("metafile.zig").Report) !void {
    for (outputs) |*out| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        try text.appendSlice(allocator, out.contents);
        var breaks: std.ArrayList(line_wrap.WrapBreak) = .empty;
        defer breaks.deinit(allocator);
        try line_wrap.wrapLineLimit(&text, allocator, limit, &breaks);
        if (breaks.items.len == 0) continue;
        if (out.sourcemap_builder) |builder| line_wrap.adjustMappingsForLineWraps(builder, breaks.items);
        if (report) |r| if (r.get(out.metafile_index)) |file| file.wrap(breaks.items);
        const contents = try text.toOwnedSlice(allocator);
        allocator.free(out.contents);
        out.contents = contents;
    }
}

// Content hashes, source positions and output order are final now. Each job
// owns exactly one builder and its output file. Bound concurrency because
// every active job temporarily holds both its mappings and its JSON.
const MapJobs = struct {
    next: std.atomic.Value(usize) = .init(0),
    largest: usize = 0,
    files: []OutputFile,
    options: SourceMap.SourceMapOptions,
    allocator: std.mem.Allocator,

    fn run(self: *MapJobs, failure: *?anyerror) void {
        while (true) {
            const position = self.next.fetchAdd(1, .monotonic);
            if (position >= self.files.len) return;
            // Start the largest first without moving files or mappings.
            const index = if (position == 0) self.largest else if (position == self.largest) 0 else position;
            finalizeChunkSourceMaps(self.allocator, self.files[index..][0..1], self.options) catch |err| {
                failure.* = err;
                return;
            };
        }
    }
};

fn finalizeChunkSourceMapsWithIo(
    io: ?std.Io,
    parallelism: usize,
    allocator: std.mem.Allocator,
    files: []OutputFile,
    options: SourceMap.SourceMapOptions,
) !void {
    // Lazy maps have no JSON work. Inline maps need another full-size
    // buffer for base64, so keep their working sets sequential as well.
    if (io == null or parallelism < 2 or files.len < 2 or options.lazy or options.mode == .inline_)
        return finalizeChunkSourceMaps(allocator, files, options);
    var jobs: MapJobs = .{ .files = files, .options = options, .allocator = allocator };
    var largest: usize = 0;
    var total: usize = 0;
    for (files, 0..) |*file, i| {
        const builder = file.sourcemap_builder orelse continue;
        const count = builder.mappings.items.len;
        if (count > largest) {
            jobs.largest = i;
            largest = count;
        }
        total += count;
    }
    // Avoid a dispatch when the other workers have very little to do.
    if (total - largest < 4096) return finalizeChunkSourceMaps(allocator, files, options);
    var failures: [4]?anyerror = @splat(null);
    const workers = failures[0..@min(parallelism, files.len, failures.len)];
    var group: std.Io.Group = .init;
    for (workers) |*failure| group.async(io.?, MapJobs.run, .{ &jobs, failure });
    // All workers have run on return, including on cancellation. The caller
    // owns both completed maps and unfinished builders on any failure.
    group.await(io.?) catch {};
    for (workers) |failure| if (failure) |err| return err;
}

/// hash 치환 후 chunk 별 sourcemap 마무리. chunk loop 는 모든 chunk 의
/// builder 를 그대로 보관만 하고 mode 결정 (eager / lazy / inline_) 은 본
/// 함수에 단일화:
/// - lazy + (linked|external): builder 그대로 sourcemap_builder 유지 (caller 가
///   호출 시점에 generateJSON)
/// - eager + (linked|external): finishJSON(out.path, null) → sourcemap, builder destroy
/// - inline_: lazy 옵션 무시하고 항상 eager — finishJSON(out.path, null) →
///   base64 + contents 끝에 embed, sourcemap=null, builder destroy. base64 가
///   contents 안에 들어가야 하므로 emit 단계 JSON 이 필수.
///
/// `out.path` 가 hash 치환 완료 상태라 sourcemap "file" 필드에 정확한
/// final filename 이 들어가고, placeholder 치환 full-scan 불필요 (#2661).
fn finalizeChunkSourceMaps(
    allocator: std.mem.Allocator,
    outputs: []OutputFile,
    sm_options: SourceMap.SourceMapOptions,
) !void {
    for (outputs) |*out| {
        const builder = out.sourcemap_builder orelse continue;

        // A chunk and its map get the same id, made from the code, as in a single bundle.
        var debug_id: [36]u8 = undefined;
        if (sm_options.debug_ids) {
            SourceMap.generateUuidV4(&debug_id, out.contents);
            builder.setDebugId(&debug_id);
        }

        // inline_ 는 항상 eager 강제 (base64 가 contents 안에 들어가야 하므로
        // emit 단계 JSON 필요).
        const effective_lazy = sm_options.lazy and sm_options.mode != .inline_;
        if (effective_lazy) {
            if (sm_options.debug_ids) try appendDebugId(allocator, out, &debug_id);
            continue;
        }

        const json = try builder.finishJSON(out.path, null);
        // builder 는 이제 사용 끝 — destroy.
        builder.destroy(allocator);
        out.sourcemap_builder = null;

        switch (sm_options.mode) {
            .linked, .external => {
                // linked 의 sourceMappingURL 주석은 chunk loop 에서 contents 에
                // 부착됨. external 은 주석 없음. 둘 다 sourcemap JSON 만 보관.
                out.sourcemap = json;
            },
            .inline_ => {
                // The helper consumes the JSON on success. Keep the old
                // contents valid until the new buffer has been detached.
                var inline_json: ?[]const u8 = json;
                errdefer if (inline_json) |bytes| allocator.free(bytes);
                var buf: std.ArrayList(u8) = .empty;
                errdefer buf.deinit(allocator);
                try buf.appendSlice(allocator, out.contents);
                try SourceMap.appendSourceMappingURLComment(&buf, allocator, .{
                    .mode = .inline_,
                    .inline_json = json,
                }, &inline_json);
                const contents = try buf.toOwnedSlice(allocator);
                allocator.free(out.contents);
                out.contents = contents;
                out.sourcemap = null;
            },
        }
        if (sm_options.debug_ids) try appendDebugId(allocator, out, &debug_id);
    }
}

test "chunk source map finalization preserves serial JSON, debug IDs and file order" {
    const a = std.testing.allocator;
    var files: [6]OutputFile = undefined;
    var count: usize = 0;
    defer for (files[0..count]) |*file| file.deinit(a);
    for (&files, 0..) |*file, i| {
        file.* = .{ .path = try std.fmt.allocPrint(a, "part-{d}.js", .{i % 3}), .contents = "" };
        count += 1;
        file.contents = try a.dupe(u8, file.path);
        const builder = try a.create(SourceMap.SourceMapBuilder);
        builder.* = .init(a);
        file.sourcemap_builder = builder;
        _ = try builder.addSource("part.ts");
        try builder.addBorrowedSourceContent("console.log('hello');");
        const name = try builder.addName("value");
        for (0..2048 + i % 3) |line| try builder.addMapping(.{
            .generated_line = @intCast(line * 2),
            .generated_column = 1,
            .original_line = @intCast(line),
            .original_column = 0,
            .name_index = name,
        });
    }
    const options = SourceMap.SourceMapOptions{ .enable = true, .debug_ids = true };
    try finalizeChunkSourceMaps(a, files[0..3], options);
    try finalizeChunkSourceMapsWithIo(std.testing.io, 3, a, files[3..], options);
    for (files[0..3], files[3..]) |serial, parallel| {
        try std.testing.expect(parallel.sourcemap_builder == null);
        try std.testing.expectEqualStrings(serial.path, parallel.path);
        try std.testing.expectEqualStrings(serial.contents, parallel.contents);
        try std.testing.expectEqualStrings(serial.sourcemap.?, parallel.sourcemap.?);
    }
}

test "inline chunk map cleanup on allocation failure" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var files = [_]OutputFile{.{ .path = try allocator.dupe(u8, "chunk.js"), .contents = "" }};
            defer files[0].deinit(allocator);
            files[0].contents = try allocator.dupe(u8, "f();\n");
            const builder = try allocator.create(SourceMap.SourceMapBuilder);
            builder.* = SourceMap.SourceMapBuilder.init(allocator);
            files[0].sourcemap_builder = builder;
            _ = try builder.addSource("file.js");
            try builder.addBorrowedSourceContent("f();");
            try builder.addMapping(.{ .generated_line = 0, .generated_column = 0, .original_line = 0, .original_column = 0 });
            try finalizeChunkSourceMaps(allocator, &files, .{ .enable = true, .mode = .inline_ });
            try std.testing.expect(files[0].sourcemap_builder == null and files[0].sourcemap == null);
            try std.testing.expect(std.mem.startsWith(u8, files[0].contents, "f();\n//# sourceMappingURL=data:application/json;base64,"));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

/// The comment comes after the one that names the map.
fn appendDebugId(allocator: std.mem.Allocator, out: *OutputFile, id: []const u8) !void {
    const contents = try std.mem.concat(allocator, u8, &.{ out.contents, "//# debugId=", id, "\n" });
    allocator.free(out.contents);
    out.contents = contents;
}

const PlaceholderInfo = struct {
    placeholder: [HASH_PLACEHOLDER_PREFIX.len + PLACEHOLDER_HASH_LEN]u8,
    real_hash: [HASH_PLACEHOLDER_LEN]u8,
};

fn dupePaths(allocator: std.mem.Allocator, paths: []const []const u8) ![]const []const u8 {
    const copies = try allocator.alloc([]const u8, paths.len);
    var done: usize = 0;
    errdefer {
        for (copies[0..done]) |copy| allocator.free(copy);
        allocator.free(copies);
    }
    for (paths) |path| {
        copies[done] = try allocator.dupe(u8, path);
        done += 1;
    }
    return copies;
}

/// content hash 계산 + placeholder 치환 (2패스).
/// 모든 청크의 출력이 완성된 후 호출.
/// 각 청크의 placeholder hash를 content hash로 교체한다.
fn resolveContentHashes(
    allocator: std.mem.Allocator,
    outputs: []OutputFile,
    sorted_indices: []const usize,
    chunk_graph: *const ChunkGraph,
    restrict_to_chunk: ?usize,
    physical_imports: *const PhysicalImportsByChunk,
    sheets: ?[]const []const []const u8,
    graph: *const ModuleGraph,
    entry_name_salt: ?u64,
    host: ?HostTransform,
    report: ?*@import("metafile.zig").Report,
) !void {
    if (outputs.len == 0) return;
    var edits: text_moves.TextEdits = .{};
    defer edits.deinit(allocator);

    // 1단계: 각 청크의 placeholder hash와 content hash를 계산.
    // emitChunks 가 `chunk.modules.items.len == 0` 청크(mergeSmallChunks /
    // manualChunks 흡수 후 빈 entry chunk 등)를 skip 하므로 sorted_indices
    // 와 outputs 는 1:1 이 아니다. *비어있지 않은* 청크만 outputs 순서대로
    // 매칭해야 path 의 placeholder 가 올바른 chunk index hash 로 빌드되어
    // 치환된다.
    var infos = try allocator.alloc(PlaceholderInfo, outputs.len);
    defer allocator.free(infos);

    var chunks_to_outputs = try allocator.alloc(usize, outputs.len);
    defer allocator.free(chunks_to_outputs);
    var out_idx: usize = 0;
    for (sorted_indices) |ci| {
        if (out_idx >= outputs.len) break;
        const chunk = &chunk_graph.chunks.items[ci];
        // emit 루프와 *동일* predicate(공유 헬퍼) — outputs↔sorted_indices 정렬 유지.
        if (chunkRestrictSkip(chunk, ci, restrict_to_chunk)) continue;

        // Static remote bindings are discovered while emitting module bodies.
        // Even the last lazy chunk can add a binding needed before the entry
        // starts. Finalize all host rewrites here, before freezing file hashes.
        if (host) |transform| {
            const entry = switch (chunk.kind) {
                .entry_point => |info| !info.is_dynamic,
                .common, .manual => false,
            };
            const file = &outputs[out_idx];
            edits.clear();
            if (try transform.rewrite(transform.context, allocator, file.contents, if (entry) .entry_chunk else .chunk, &edits)) |rewritten| {
                allocator.free(file.contents);
                file.contents = rewritten;
                if (report) |r| if (r.get(file.metafile_index)) |meta| meta.rewrite(edits);
                if (file.sourcemap_builder) |sm| edits.moveAll(&sm.mappings);
            }
        }
        buildPlaceholder(chunk, &infos[out_idx].placeholder);
        chunks_to_outputs[out_idx] = ci;
        out_idx += 1;
    }

    // Collect physical hash locations while computing each file's hash.
    // The source map and metafile both use the original byte positions.
    {
        var slots: std.ArrayList(HashSlot) = .empty;
        defer slots.deinit(allocator);
        const ranges = try allocator.alloc(HashSlot.Range, outputs.len);
        defer allocator.free(ranges);
        const known = infos[0..out_idx];
        try nameByReachable(allocator, outputs, known, chunks_to_outputs[0..out_idx], chunk_graph, graph, sheets, entry_name_salt, &slots, ranges);
        var start: usize = 0;
        for (outputs, ranges) |*out, range| {
            if (start != range.body_end) {
                edits.clear();
                try writeHashes(allocator, &out.contents, slots.items[start..range.body_end], known, if (out.sourcemap_builder != null or out.metafile_index != null) &edits else null);
                if (report) |r| if (r.get(out.metafile_index)) |file| file.rewrite(edits);
                if (out.sourcemap_builder) |sm| adjustHashMappings(sm, edits);
            }
            try writeHashes(allocator, &out.path, slots.items[range.body_end..range.path_end], known, null);
            start = range.path_end;
        }
    }

    // 3단계: imports 메타 채우기 (rolldown `chunk.imports` 호환).
    // path 가 content-hash 까지 확정된 이후에 각 chunk 의 cross_chunk_imports 를
    // 최종 filename 배열로 변환. 1단계의 `chunks_to_outputs` (out_idx → chunk_idx)
    // 를 역매핑해 빈 청크 skip 과 일관된 매핑을 유지한다.
    var chunk_to_out = try allocator.alloc(?usize, chunk_graph.chunks.items.len);
    defer allocator.free(chunk_to_out);
    @memset(chunk_to_out, null);
    for (chunks_to_outputs[0..out_idx], 0..) |ci, oi| {
        chunk_to_out[ci] = oi;
    }

    for (chunks_to_outputs[0..out_idx], 0..) |ci, oi| {
        const chunk = &chunk_graph.chunks.items[ci];
        if (sheets) |lists| if (chunk.kind == .entry_point and lists[ci].len > 0) {
            outputs[oi].stylesheets = try dupePaths(allocator, lists[ci]);
        };
        // Environment chunks explicitly record emitted require sites. Other
        // writers keep the existing graph-edge metadata convention unchanged.
        const imports = physical_imports.get(ci) orelse chunk.cross_chunk_imports.items;
        if (imports.len == 0) continue;

        var imps = try std.ArrayList([]const u8).initCapacity(allocator, imports.len);
        errdefer {
            for (imps.items) |p| allocator.free(p);
            imps.deinit(allocator);
        }
        for (imports) |dep_ci| {
            const dep_out = chunk_to_out[@backingInt(dep_ci)] orelse continue;
            imps.appendAssumeCapacity(try allocator.dupe(u8, outputs[dep_out].path));
        }
        outputs[oi].imports = try imps.toOwnedSlice(allocator);
    }
}

/// 최종 content hash 길이 (8자리 hex) — 출력 파일명에 들어가는 hash.
const HASH_PLACEHOLDER_LEN = 8;
/// **중간** placeholder 의 hash 부분 길이 (16자리 hex = full u64 chunkIndexHash). 출력 전 content
/// hash 로 치환되므로 사용자에게 안 보인다. content hash(8)보다 넓게 둬 chunkIndexHash 를 u32 로
/// 절단하지 않는다 — 절단 시 두 청크가 low-32 충돌하면 같은 placeholder 가 돼 cross-chunk import
/// 가 잘못 치환(silent mislink)됐다(#4353).
const PLACEHOLDER_HASH_LEN = 16;
/// placeholder 구분 문자열. 최종 출력에서 content hash로 치환된다.
/// 다른 코드에서 절대 등장하지 않을 문자열을 사용.
const HASH_PLACEHOLDER_PREFIX = "\x00ZH";

/// 청크의 인덱스 해시로 placeholder 바이트를 생성한다.
/// chunkPlaceholderStem과 resolveContentHashes에서 공용.
fn buildPlaceholder(chunk: *const Chunk, ph: *[HASH_PLACEHOLDER_PREFIX.len + PLACEHOLDER_HASH_LEN]u8) void {
    @memcpy(ph[0..HASH_PLACEHOLDER_PREFIX.len], HASH_PLACEHOLDER_PREFIX);
    const idx_hash = chunkIndexHash(chunk);
    // full u64 를 16-hex 로 — u32 절단 시 low-32 충돌로 placeholder 가 겹쳐 오치환됐다(#4353).
    _ = std.fmt.bufPrint(ph[HASH_PLACEHOLDER_PREFIX.len..], "{x:0>16}", .{idx_hash}) catch unreachable;
}

/// ASCII JS 식별자 여부(보수적: 비-ASCII 는 false → 호출부가 quote, 객체
/// 키로 항상 합법이라 안전). 빈 문자열 false.
fn isAsciiJsIdent(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s, 0..) |c, i| {
        const ok = (c == '_' or c == '$' or
            (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
            (i > 0 and c >= '0' and c <= '9'));
        if (!ok) return false;
    }
    return true;
}

/// IIFE splitting 의 청크 레지스트리 키(allocator 소유).
/// - entry/dynamic 청크: entry 모듈의 안정 모듈 ID(module_id, relative-path).
///   동적 import 재작성·소비자가 같은 ID 로 `__zntc_require` 한다.
/// - common/manual 청크: 단일 boundary 모듈이 없음 → 청크 placeholder stem
///   (결정적, 청크=레지스트리 단위; 소비자는 named destructure). stem 안의
///   hash placeholder 는 resolveContentHashes 가 self-register 키·소비자
///   `__zntc_require` 인자 양쪽을 같은 최종 해시로 치환 → 일관.
fn chunkRegistryId(
    allocator: std.mem.Allocator,
    chunk: *const Chunk,
    graph: *const ModuleGraph,
    id_root: ?[]const u8,
    options: *const EmitOptions,
) ![]const u8 {
    switch (chunk.kind) {
        .entry_point => |info| {
            if (graph.getModule(info.module)) |m|
                return module_id.moduleId(allocator, m.path, id_root);
        },
        .common, .manual => {},
    }
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(allocator);
    try chunkPlaceholderStem(chunk, &buf, allocator, options);
    return allocator.dupe(u8, buf.items);
}

/// 청크의 placeholder stem을 caller 가 소유한 `out` ArrayList 에 채운다 (확장자 없음).
/// cross-chunk import 등 content가 아직 없는 시점에서 사용.
/// 최종 출력 시 placeholder를 content hash로 치환한다.
///
/// **PR B-4b-1: stack buf → ArrayList** — caller 가 loop 안에서 `out` 을 reuse
/// 하면 단일 alloc amortize, capacity 자동 grow 로 deep monorepo 경로 truncate
/// 0. 결과는 `out.items` 로 caller 가 슬라이스 참조 (out 가 살아있는 동안 유효).
///
/// **현재 정책 (PR B-4a)**: `[dir]` 토큰을 `chunk.name_dir` 로 채운다(PR B-1
/// 의 sanitize 거친 안전한 entry-relative dir; null/`""` 면 빈 dir 분기로
/// leading-slash skip). default 패턴엔 `[dir]` 가 없어 사용자 영향 0 — 사용자가
/// 명시적으로 `[dir]` 토큰을 entry_names/chunk_names 에 넣었을 때만 활성화.
/// (`chunk.rel_dir` 은 preserve-modules 의 *절대 경로+파일명+ext* misnomer 라
/// 사용 금지 — `chunk.name_dir` 은 PR B-1 이 도입한 분리된 안전 필드.)
/// 청크를 출력(outputs)에서 제외하는지 단일 판정. emit 루프와 resolveContentHashes 가
/// *동일* 하게 호출해야 outputs↔sorted_indices 매핑이 어긋나지 않는다(placeholder 치환
/// 누락 방지).
///   - `restrict_to_chunk`(PR-3b-i) 가 있으면 그 인덱스 청크 *하나만* 남기고 전부 skip.
///     지정 청크는 lazy seed 라도 force-emit(on-demand 로 파싱된 단일청크) — 비어있을
///     때만 skip.
///   - 없으면 비워진 청크(mergeSmallChunks/manualChunks 흡수) + PR-3a-ii lazy seed
///     (미파싱, on-demand)를 제외.
/// A route may be parsed only after the browser has received the entry. The
/// entry therefore publishes all its dependencies' local exports. Re-exports
/// have no local storage, except namespace objects handled by their own owner.
fn lazyEntryExportAllHasLocalBinding(kind: ExportBinding.Kind) bool {
    return kind != .re_export_star and kind != .re_export;
}

fn emitLazyEntryExportAll(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    graph: *const ModuleGraph,
    linker: ?*Linker,
    sorted_mods: []const ModuleIndex,
    entry_mod_idx: usize,
    module_count: usize,
    minify_whitespace: bool,
) !void {
    const l = linker orelse return;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    var seen_namespace_owners: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen_namespace_owners.deinit(allocator);
    const Publication = struct {
        key: []const u8,
        local: []const u8,
        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return types.stringLessThan({}, a.key, b.key);
        }
    };
    var locals: std.ArrayListUnmanaged(Publication) = .empty;
    defer locals.deinit(allocator);
    for (sorted_mods) |mod_idx| {
        const mi = @backingInt(mod_idx);
        if (mi >= module_count or mi == entry_mod_idx) continue;
        const m = graph.getModule(mod_idx) orelse continue;
        for (m.export_bindings) |eb| {
            if (eb.kind == .re_export_star) continue;
            // A namespace re-export has no source local binding. Its exact owner is the
            // resolved target module's generated shared namespace object. In lazy mode that
            // object is the provider key consumed by the dynamic chunk; forwarding the
            // re-export spelling here (`exports.api = api`) refers to a local that does not
            // exist and loses owner identity when several modules export `api`.
            if (chunk_mod.nsReExportTarget(graph, mod_idx, eb.exported_name)) |target| {
                const target_index = target.toU32();
                _ = try l.ensureSharedNsVar(target);
                const output_ref = l.sharedNamespaceOutputRef(target) orelse return error.SharedNamespaceOwnerMissing;
                if (l.getSharedNamespaceGlobalName(output_ref)) |global_name| {
                    const owner_seen = try seen_namespace_owners.getOrPut(allocator, target_index);
                    if (owner_seen.found_existing) continue;
                    const key_seen = try seen.getOrPut(allocator, global_name);
                    if (key_seen.found_existing) continue;
                    try locals.append(allocator, .{ .key = global_name, .local = global_name });
                    continue;
                }

                // If this namespace is local to the current chunk, no cross-chunk generated
                // name exists. Read the export from its module namespace getter instead of
                // naming the non-existent `export * as` local.
                const gop = try seen.getOrPut(allocator, eb.exported_name);
                if (gop.found_existing) continue;
                const namespace_exports = try m.allocExportsName(allocator, &l.rename_table);
                defer allocator.free(namespace_exports);
                try out.appendSlice(allocator, "exports.");
                try out.appendSlice(allocator, eb.exported_name);
                try out.appendSlice(allocator, if (minify_whitespace) "=" else " = ");
                try out.appendSlice(allocator, namespace_exports);
                try out.appendSlice(allocator, ".");
                try out.appendSlice(allocator, eb.exported_name);
                try out.appendSlice(allocator, if (minify_whitespace) ";" else ";\n");
                continue;
            }
            if (eb.kind == .re_export_namespace) continue;
            // Ordinary named re-exports do not define a local in this module. Their canonical
            // source owner is visited separately, so only local bindings reach the fallback.
            if (!lazyEntryExportAllHasLocalBinding(eb.kind)) continue;
            // 노출 키 = ExportBinding의 exact local identity. Name lookup은 anonymous
            // default facade와 같은 이름의 source binding을 혼동할 수 있다.
            const local = l.getCanonicalForExport(eb, @intCast(mi)) orelse return error.InvalidCrossChunkExport;
            if (local.len == 0) continue;
            const key = if (m.exportBindingSemanticIndex(eb)) |sid|
                l.lazy_entry_keys.get(SymbolID.make(mod_idx, sid)) orelse local
            else
                local;
            const gop = try seen.getOrPut(allocator, key);
            if (gop.found_existing) continue;
            try locals.append(allocator, .{ .key = key, .local = local });
        }
    }
    std.mem.sort(Publication, locals.items, {}, Publication.lessThan); // 결정론
    for (locals.items) |item| {
        try out.appendSlice(allocator, "exports.");
        try out.appendSlice(allocator, item.key);
        try out.appendSlice(allocator, if (minify_whitespace) "=" else " = ");
        try out.appendSlice(allocator, item.local);
        try out.appendSlice(allocator, if (minify_whitespace) ";" else ";\n");
    }
}

test "lazy entry export-all includes only bindings owned by the current module" {
    try std.testing.expect(lazyEntryExportAllHasLocalBinding(.local));
    try std.testing.expect(!lazyEntryExportAllHasLocalBinding(.re_export));
    try std.testing.expect(!lazyEntryExportAllHasLocalBinding(.re_export_star));
    try std.testing.expect(lazyEntryExportAllHasLocalBinding(.re_export_namespace));
}

/// dev_split(wrap-all) 동적 청크의 entry 모듈(=`import()` 타겟) export 를 청크 `exports` 에
/// **exported_name 키**로 노출한다. RFC_LAZY_DEV_MODULE_HMR PR-2 wrap-all 이후, 동적 청크의
/// entry 모듈이 `__esm` 래핑되어 emitModule 의 emitCjsEntryExports 경로(emitter.zig:2136, CJS/
/// iife_split factory 한정)를 안 탄다 → `__zntc_require("<chunk>")`(= `import('./route')` 결과)
/// 에 entry export(예: `render`)가 없어 `m.render is not a function` (#4079 e2e 회귀). emitLazy-
/// EntryExportAll 은 entry 를 *제외*(소비자가 local-name 으로 참조하는 hoisted dep 용)하므로 여기서
/// entry 만 별도로, 소비자 `import().x` 가 쓰는 exported_name 키로 깐다.
///
/// 값은 entry 모듈의 **네임스페이스 객체(`exports_<entry>`) getter** 로 가져온다 — `__export`
/// getter 가 local·`export { x } from`(re_export)·`export * as ns`(re_export_namespace)·
/// `export * from`(re_export_star)을 모두 chunk-로컬로 정확 해석하므로, exported_name 키로
/// `exports.<name> = <ns>.<name>` 만 깔면 된다. (예전엔 `.local` 만 + local-name 으로 깔아
/// re-export forwarding 동적 route 의 export 가 누락됐다.)
///
/// 이름 집합은 `collectExportsRecursive`(entry 의 effective export = local·re_export·
/// re_export_namespace + `export * from` 의 재귀 전개)로 열거 — `__export` 가 깐 getter 와
/// 동일 집합이라 모두 닿는다. 예전엔 export_bindings 만 돌며 re_export_star 를 skip 해
/// `export * from` 의 star 이름이 동적 청크 exports 에서 누락됐다(#2).
///
/// 전제: entry 가 **ESM 래핑**(`wrap_kind == .esm`, `var exports_<entry>` 선언)이라는 것.
/// dev_split 은 `exports_kind.isEsm()` 모듈을 전부 .esm 으로 강제(graph/finalize.zig:124)하므로
/// **정적 export 를 가진 web dev_split entry 는 항상 .esm** = `exports_<entry>` 보장. 정적
/// export 가 없는 순수 CJS 는 아래 early-return(`export_bindings.len == 0`)로 빠진다. (RN 의
/// mixed-module .cjs 동적 entry 만 이 전제 밖 — pre-existing 한계로 별도 추적, 본 함수 범위 외.)
fn emitWrappedDynamicEntryExports(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    graph: *const ModuleGraph,
    linker: ?*Linker,
    entry_mod_idx: usize,
    minify_whitespace: bool,
) !void {
    const l = linker orelse return;
    const m = graph.getModule(ModuleIndex.fromUsize(entry_mod_idx)) orelse return;
    if (m.export_bindings.len == 0) return;
    // entry 모듈의 네임스페이스 객체(`exports_<entry>`) — `__export` 가 깐 getter 가 local/
    // re-export/namespace-re-export 를 모두 chunk-로컬로 정확 해석. init 트리거가 위에서 entry
    // 포함 모든 모듈 init 을 돌려 네임스페이스를 채운 뒤라 스냅샷 값 정확.
    const ns = try m.allocExportsName(allocator, &l.rename_table);
    defer allocator.free(ns);
    // entry 의 effective export 를 collectExportsRecursive 로 전부 열거 — local·
    // `export {x} from`(re_export)·`export * as ns`(re_export_namespace) + `export * from`
    // (re_export_star) 의 재귀 전개 이름까지 포함. `__export(exports_<entry>, {...})` 가 깐
    // getter 와 동일 집합이라 `exports.<name> = <ns>.<name>` 가 항상 닿는다. 예전엔
    // export_bindings 만 돌며 re_export_star 를 skip 해 `export * from` 의 star 이름이
    // 동적 청크 exports 에서 누락됐다(#2: `import('./route').<star_name>`=undefined).
    var exps: std.ArrayList(Linker.NsExportPair) = .empty;
    var seen_e: std.StringHashMapUnmanaged(void) = .empty;
    var visited_e: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer {
        for (exps.items) |e| if (e.owned) l.allocator.free(e.local);
        exps.deinit(l.allocator);
        seen_e.deinit(l.allocator);
        visited_e.deinit(l.allocator);
    }
    try l.collectExportsRecursive(&exps, &seen_e, &visited_e, ModuleIndex.fromUsize(entry_mod_idx), 0);
    for (exps.items) |pair| {
        if (pair.exported.len == 0) continue;
        // exports.<name> = <ns>.<name> — 네임스페이스 getter 가 local/re-export/star 정확 해석.
        // (스냅샷: 가변 바인딩이 init 후 재할당돼도 갱신 안 됨 — 라우트엔 사실상 함수/const 라 무관.)
        try out.appendSlice(allocator, "exports.");
        try out.appendSlice(allocator, pair.exported);
        try out.appendSlice(allocator, if (minify_whitespace) "=" else " = ");
        try out.appendSlice(allocator, ns);
        try out.appendSlice(allocator, ".");
        try out.appendSlice(allocator, pair.exported);
        try out.appendSlice(allocator, if (minify_whitespace) ";" else ";\n");
    }
}

fn chunkStrictness(allocator: std.mem.Allocator, graph: *const ModuleGraph, indices: []const ModuleIndex, format: types.Format, has_scripts: bool) !strict_output.Plan {
    if (format == .esm) return .none;
    var modules: std.ArrayListUnmanaged(*const Module) = .empty;
    defer modules.deinit(allocator);
    for (indices) |index| try modules.append(allocator, graph.getModule(index) orelse return .none);
    return strict_output.plan(allocator, modules.items, format, has_scripts);
}

fn chunkRestrictSkip(chunk: *const Chunk, ci: usize, restrict_to_chunk: ?usize) bool {
    if (restrict_to_chunk) |r| {
        if (ci != r) return true;
        return chunk.modules.items.len == 0;
    }
    return chunk.modules.items.len == 0 or chunk.is_lazy_seed;
}

/// Filename authority shared by physical output and importer location. A PM
/// facade's implementation uses an allocated chunk path, not its source path.
fn appendChunkOutputPath(chunk: *const Chunk, out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, options: *const EmitOptions) !void {
    out.clearRetainingCapacity();
    if (chunk.explicit_file_name) |path| return out.appendSlice(allocator, path);
    if (options.preserve_modules and chunk.rel_dir != null) {
        const path = try computePreserveModulesPath(allocator, chunk.rel_dir.?, options.out_extension_js orelse ".js");
        defer allocator.free(path);
        return out.appendSlice(allocator, path);
    }
    try chunkPlaceholderStem(chunk, out, allocator, options);
    try out.appendSlice(allocator, options.out_extension_js orelse ".js");
}

fn chunkPlaceholderStem(
    chunk: *const Chunk,
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    options: *const EmitOptions,
) !void {
    // Rollup parity — 청크 종류별 패턴 적용:
    // - *static* entry (사용자 `entryPoints` 로 명시): entry_names + name_dir
    // - *dynamic* entry (`import()` 로 생성된 entry chunk, `is_dynamic=true`):
    //   chunk_names + dir 강제 "" (Rollup `chunkFileNames`)
    // - manualChunks / common: chunk_names + dir 강제 ""
    const is_static_entry = switch (chunk.kind) {
        .entry_point => |ep| !ep.is_dynamic,
        else => false,
    };
    const base_name = chunk.name orelse "chunk";
    const pattern = if (is_static_entry) options.entry_names else options.chunk_names;
    // static entry 만 name_dir 사용 — dynamic/manual/common 은 entry-relative
    // dir 의미 약함 + Rollup `chunkFileNames` 도 dir 토큰 미사용.
    const dir = if (is_static_entry) (chunk.name_dir orelse "") else "";

    // PR-3a-ii / #4079: lazy 빌드의 동적 import 타겟 청크는 `[hash]` 를 경로 기반 안정 hash 로
    // 치환한다(content-hash placeholder \x00ZH prefix 가 없어 resolveContentHashes 가 건드리지
    // 않음 → 안정 이름). lazy seed(미파싱)는 content-hash 불가라 필수고, force-parse 된 동적 타겟
    // (본문 있음·emit 됨)도 같은 path-hash 를 써 entry 의 __zntc_load_chunk URL 이 lazy↔force-parse
    // 전환에 불변(#4079). `use_lazy_path_name` = is_lazy_seed ∪ (lazy 빌드 동적 타겟).
    if (chunk.use_lazy_path_name) {
        var path_hash: [HASH_PLACEHOLDER_LEN]u8 = undefined;
        _ = std.fmt.bufPrint(&path_hash, "{x:0>8}", .{@as(u32, @truncate(chunk.lazy_path_hash))}) catch unreachable;
        try applyNamingPatternWithDir(out, allocator, pattern, base_name, &path_hash, dir);
    } else {
        var hash_buf: [HASH_PLACEHOLDER_PREFIX.len + PLACEHOLDER_HASH_LEN]u8 = undefined;
        buildPlaceholder(chunk, &hash_buf);
        try applyNamingPatternWithDir(out, allocator, pattern, base_name, &hash_buf, dir);
    }
    if (is_static_entry) return;
    // Other files refer to this one by its name, and in an address these mean something else.
    for (out.items) |*c| switch (c.*) {
        '#', '%', '?' => c.* = '_',
        else => {},
    };
}

/// 모듈 인덱스 기반 해시 (placeholder 식별자용, content hash 아님).
fn chunkIndexHash(chunk: *const Chunk) u64 {
    var hasher = std.hash.Wyhash.init(0);
    var sort_buf: [256]u32 = undefined;
    const mod_count = @min(chunk.modules.items.len, 256);
    for (chunk.modules.items[0..mod_count], sort_buf[0..mod_count]) |mod_idx, *sb| {
        sb.* = @backingInt(mod_idx);
    }
    std.mem.sort(u32, sort_buf[0..mod_count], {}, std.sort.asc(u32));
    for (sort_buf[0..mod_count]) |idx| {
        hasher.update(std.mem.asBytes(&idx));
    }
    return hasher.final();
}

/// 다른 파일을 가리키지 않는 파일의 content hash. 8자리 hex.
pub fn contentHash(content: []const u8, buf: *[HASH_PLACEHOLDER_LEN]u8) void {
    formatHash(hashWithoutNames(content), buf);
}

fn formatHash(hash: u64, buf: *[HASH_PLACEHOLDER_LEN]u8) void {
    _ = std.fmt.bufPrint(buf, "{x:0>8}", .{@as(u32, @truncate(hash))}) catch unreachable;
}

const PLACEHOLDER_LEN = HASH_PLACEHOLDER_PREFIX.len + PLACEHOLDER_HASH_LEN;

/// 다른 청크의 이름(placeholder)을 뺀 나머지 글자의 해시. 이름은 `chunk_hashes` 가 따로 넣는다.
fn hashWithoutNames(content: []const u8) u64 {
    var scan: HashScan = .{ .text = content };
    while (scan.next()) |_| {}
    return scan.finish();
}

/// The same scan feeds the hash and records the offsets needed after all
/// hashes are final. An unknown complete slot is still left out of the hash.
const HashScan = struct {
    text: []const u8,
    start: usize = 0,
    hash: std.hash.Wyhash = .init(0),

    fn next(self: *HashScan) ?usize {
        const at = std.mem.indexOfPos(u8, self.text, self.start, HASH_PLACEHOLDER_PREFIX) orelse return null;
        if (self.text.len - at < PLACEHOLDER_LEN) return null;
        if (at > self.start) self.hash.update(self.text[self.start..at]);
        self.start = at + PLACEHOLDER_LEN;
        return at;
    }

    fn finish(self: *HashScan) u64 {
        if (self.start < self.text.len) self.hash.update(self.text[self.start..]);
        return self.hash.final();
    }
};

const HashSlot = struct {
    at: usize,
    target: u32,

    const Range = struct { body_end: usize, path_end: usize };
    // Preserve both original lookups in case two chunks have the same
    // placeholder. The dependency map used the last, the writer the first.
    const Targets = std.AutoHashMapUnmanaged([PLACEHOLDER_LEN]u8, struct { first: u32, last: u32 });
};

fn isUserEntry(chunk: *const Chunk) bool {
    return switch (chunk.kind) {
        .entry_point => |info| !info.is_dynamic,
        .common, .manual => false,
    };
}

/// 코드가 모두 사라지고 시트만 남은 청크들은 내용이 같다. 그럴 때만 시트의 이름을 더해 서로 다른 파일로 만든다.
/// 언제나 더하면 시트만 바뀌어도 스크립트의 이름이 바뀐다.
fn separateEmptyChunks(
    allocator: std.mem.Allocator,
    own: []u64,
    chunks: []const usize,
    sheets: []const []const []const u8,
) !void {
    var count: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer count.deinit(allocator);
    for (own) |hash| {
        const entry = try count.getOrPutValue(allocator, hash, 0);
        entry.value_ptr.* += 1;
    }
    for (own, chunks) |*hash, ci| {
        if (count.get(hash.*).? == 1) continue;
        for (sheets[ci]) |sheet| hash.* = std.hash.Wyhash.hash(hash.*, sheet);
    }
}

/// 각 파일의 최종 해시를 정한다. 파일 안에 이름이 나오는 청크가 바뀌면 그 파일의 내용도 바뀌므로, 거기서
/// 닿을 수 있는 모든 청크가 해시에 들어간다.
fn nameByReachable(
    allocator: std.mem.Allocator,
    outputs: []const OutputFile,
    infos: []PlaceholderInfo,
    chunks: []const usize,
    chunk_graph: *const ChunkGraph,
    graph: *const ModuleGraph,
    sheets: ?[]const []const []const u8,
    entry_name_salt: ?u64,
    slots: *std.ArrayList(HashSlot),
    ranges: []HashSlot.Range,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var by_name: HashSlot.Targets = .empty;
    try by_name.ensureTotalCapacity(a, @intCast(infos.len));
    for (infos, 0..) |info, i| {
        const entry = by_name.getOrPutAssumeCapacity(info.placeholder);
        if (!entry.found_existing) entry.value_ptr.first = @intCast(i);
        entry.value_ptr.last = @intCast(i);
    }

    // federation container 는 이름이 정해진 뒤에 진입 파일에 붙고, 거기에 expose 청크의 이름이 들어간다.
    var exposed: std.ArrayListUnmanaged(u32) = .empty;
    for (chunks, 0..) |ci, i| switch (chunk_graph.chunks.items[ci].kind) {
        .entry_point => |info| if (graph.getModule(info.module)) |module| {
            if (module.is_federation_expose) try exposed.append(a, @intCast(i));
        },
        .common, .manual => {},
    };

    const own = try a.alloc(u64, chunks.len);
    const refs = try a.alloc([]const u32, chunks.len);
    for (outputs, ranges, 0..) |file, *range, i| {
        const entry = i < chunks.len and isUserEntry(&chunk_graph.chunks.items[chunks[i]]);
        var named: std.ArrayListUnmanaged(u32) = .empty;
        // Federation contributes dependencies, without placeholders in the body.
        if (entry) try named.appendSlice(a, exposed.items);
        var scan: HashScan = .{ .text = file.contents };
        while (scan.next()) |at| {
            const target = by_name.get(file.contents[at..][0..PLACEHOLDER_LEN].*) orelse continue;
            try named.append(a, target.last);
            try slots.append(allocator, .{ .at = at, .target = target.first });
        }
        if (i < chunks.len) {
            refs[i] = named.items;
            own[i] = scan.finish();
            if (entry) if (entry_name_salt) |salt| {
                own[i] = std.hash.Wyhash.hash(salt, std.mem.asBytes(&own[i]));
            };
        }
        range.body_end = slots.items.len;

        // A name pattern can use [hash] more than once. These slots do not
        // participate in the dependency graph or the hash of the file.
        var start: usize = 0;
        while (std.mem.indexOfPos(u8, file.path, start, HASH_PLACEHOLDER_PREFIX)) |at| {
            if (file.path.len - at < PLACEHOLDER_LEN) break;
            start = at + PLACEHOLDER_LEN;
            const target = by_name.get(file.path[at..][0..PLACEHOLDER_LEN].*) orelse continue;
            try slots.append(allocator, .{ .at = at, .target = target.first });
        }
        range.path_end = slots.items.len;
    }
    if (sheets) |lists| try separateEmptyChunks(allocator, own, chunks, lists);
    const hashes = try @import("chunk_hashes.zig").combine(a, own, refs);
    for (hashes, infos) |hash, *info| formatHash(hash, &info.real_hash);
}

/// Both strings in an OutputFile are owned. Each replacement is shorter
/// than its slot, so the write cursor always stays behind unread bytes.
fn writeHashes(allocator: std.mem.Allocator, owned: *[]const u8, slots: []const HashSlot, infos: []const PlaceholderInfo, edits: ?*text_moves.TextEdits) !void {
    if (slots.len == 0) return;
    if (edits) |list| for (slots) |slot| {
        try list.replace(allocator, owned.*, slot.at, PLACEHOLDER_LEN, &infos[slot.target].real_hash);
    };

    const text = @constCast(owned.*);
    var read: usize = 0;
    var written: usize = 0;
    for (slots) |slot| {
        const kept = text[read..slot.at];
        if (written != read) @memmove(text[written..][0..kept.len], kept);
        written += kept.len;
        @memcpy(text[written..][0..HASH_PLACEHOLDER_LEN], &infos[slot.target].real_hash);
        written += HASH_PLACEHOLDER_LEN;
        read = slot.at + PLACEHOLDER_LEN;
    }
    @memmove(text[written..][0 .. text.len - read], text[read..]);
    // Preserve the allocation length on failure for the output owner's cleanup.
    owned.* = try allocator.realloc(text, written + (text.len - read));
}

/// Hash substitutions shorten a single line without moving any later lines.
/// Between two slots the column adjustment is constant, even for a minified
/// line with hundreds of thousands of points. Only touch that one field.
fn adjustHashMappings(sm: *SourceMap.SourceMapBuilder, edits: text_moves.TextEdits) void {
    const slots = edits.items.items;
    const points = sm.mappings.items;
    if (slots.len == 0 or points.len == 0) return;
    // Dense edits cost more to locate with binary searches than a linear pass.
    if (!sm.is_sorted or slots.len > points.len / 64) return edits.moveAll(&sm.mappings);
    if (atOrBeforeHash(slots[0].start, points[points.len - 1])) return;

    // The start of a slot survives. A mapping strictly inside a placeholder
    // needs deletion. Check before touching any point so the general edit
    // path always gets the original coordinates, including duplicate ones.
    for (slots) |slot| {
        std.debug.assert(slot.start.line == slot.end.line and slot.end.line == slot.new_end.line);
        const after = std.sort.partitionPoint(SourceMap.Mapping, points, slot.start, atOrBeforeHash);
        if (after == points.len) break;
        if (points[after].generated_line == slot.end.line and points[after].generated_column < slot.end.column)
            return edits.moveAll(&sm.mappings);
    }

    var remaining = points;
    for (slots, 0..) |slot, i| {
        remaining = remaining[std.sort.partitionPoint(SourceMap.Mapping, remaining, slot.start, atOrBeforeHash)..];
        if (remaining.len == 0) break;
        if (remaining[0].generated_line != slot.start.line) continue;
        // Include the start of the next slot. Its column still has the
        // preceding adjustment, and all later searches use untouched points.
        const through = if (i + 1 < slots.len and slots[i + 1].start.line == slot.start.line)
            slots[i + 1].start
        else
            TextPosition{ .line = slot.start.line, .column = std.math.maxInt(u32) };
        const end = std.sort.partitionPoint(SourceMap.Mapping, remaining, through, atOrBeforeHash);
        const shift = slot.end.column - slot.new_end.column;
        for (remaining[0..end]) |*point| point.generated_column -= shift;
        remaining = remaining[end..];
    }
}

fn atOrBeforeHash(pos: TextPosition, point: SourceMap.Mapping) bool {
    if (point.generated_line != pos.line) return point.generated_line < pos.line;
    return point.generated_column <= pos.column;
}

test "chunk hash shifts match general edits across sparse slots, empty lines and repeated coordinates" {
    const a = std.testing.allocator;
    const slot = HASH_PLACEHOLDER_PREFIX ++ "0123456789abcdef";
    const text = "😀" ++ slot ++ slot ++ "가" ++ slot ++ "ok\n\n" ++ slot ++ "ok\n\nx\n" ++ slot;
    var edits: text_moves.TextEdits = .{};
    defer edits.deinit(a);
    while (std.mem.indexOfPos(u8, text, edits.offset, slot)) |at| {
        try edits.replace(a, text, at, slot.len, "00abcdef");
    }

    // The first character takes two UTF-16 units. The second slot starts
    // exactly at the end of the first. The last slot has no mappings.
    const positions = [_]TextPosition{
        .{},                                    .{ .column = 2 },                .{ .column = 2 + slot.len },
        .{ .column = 2 + 2 * slot.len },        .{ .column = 3 + 2 * slot.len }, .{ .column = 3 + 3 * slot.len },
        .{ .column = 5 + 3 * slot.len },        .{ .line = 2 },                  .{ .line = 2, .column = slot.len },
        .{ .line = 2, .column = slot.len + 1 }, .{ .line = 4 },
    };
    const Case = enum { ordered, interior, unordered, trailer, dense };
    for (std.enums.values(Case)) |case| {
        var sm = SourceMap.SourceMapBuilder.init(a);
        defer sm.deinit();
        var reference = SourceMap.SourceMapBuilder.init(a);
        defer reference.deinit();
        for ([_]*SourceMap.SourceMapBuilder{ &sm, &reference }) |builder| {
            _ = try builder.addSource("input.js");
            _ = try builder.addName("beforeRename");
        }

        const repeats: usize = if (case == .dense) 1 else 32;
        for (positions, 0..) |position, i| {
            var pos = position;
            if (case == .trailer or (case == .unordered and pos.line == 4)) pos = .{};
            if (case == .interior and pos.line == 2 and pos.column == 0) pos.column = 1;
            for (0..repeats) |j| {
                const point = SourceMap.Mapping{
                    .generated_line = pos.line,
                    .generated_column = pos.column,
                    .original_line = @intCast(i),
                    .original_column = @intCast(j),
                    .name_index = if (j % 2 == 0) 0 else SourceMap.Mapping.no_name,
                };
                try sm.addMapping(point);
                try reference.addMapping(point);
            }
        }
        try std.testing.expectEqual(case != .unordered, sm.is_sorted);
        edits.moveAll(&reference.mappings);
        adjustHashMappings(&sm, edits);
        try std.testing.expectEqualSlices(SourceMap.Mapping, reference.mappings.items, sm.mappings.items);
        try std.testing.expectEqualStrings(try reference.generateJSON("entry.js"), try sm.generateJSON("entry.js"));
    }
}

test "chunk hash slots preserve repeated imports, unknown markers and source columns" {
    const a = std.testing.allocator;
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    var chunks = try ChunkGraph.init(a, 2);
    defer chunks.deinit();
    for (0..2) |i| {
        const index = try chunks.addChunk(Chunk.init(.none, .common, .{ .entries = &.{} }));
        try chunks.getChunkMut(index).addModule(a, ModuleIndex.fromUsize(i));
    }
    var slot: [PLACEHOLDER_LEN]u8 = undefined;
    buildPlaceholder(&chunks.chunks.items[1], &slot);
    const unknown = HASH_PLACEHOLDER_PREFIX ++ "unknown_slot_xxx";
    const tail = "z" ++ unknown ++ HASH_PLACEHOLDER_PREFIX;
    var files = [_]OutputFile{ .{ .path = "", .contents = "" }, .{ .path = "", .contents = "" } };
    defer for (files) |file| file.deinit(a);
    files[0].contents = try std.mem.concat(a, u8, &.{ "가", &slot, ".", &slot, tail });
    files[0].path = try a.dupe(u8, "entry.js");
    files[1].contents = try a.dupe(u8, "leaf");
    files[1].path = try std.mem.concat(a, u8, &.{ &slot, "-", &slot });
    const unchanged_body = files[1].contents.ptr;
    const unchanged_path = files[0].path.ptr;

    const builder = try a.create(SourceMap.SourceMapBuilder);
    builder.* = SourceMap.SourceMapBuilder.init(a);
    files[0].sourcemap_builder = builder;
    _ = try builder.addSource("input.js");
    try builder.addMapping(.{ .generated_line = 0, .generated_column = 2 + PLACEHOLDER_LEN * 2, .original_line = 0, .original_column = 0 });
    const physical: PhysicalImportsByChunk = .empty;
    try resolveContentHashes(a, &files, &.{ 0, 1 }, &chunks, null, &physical, null, &graph, null, null, null);

    var hash: [HASH_PLACEHOLDER_LEN]u8 = undefined;
    contentHash("leaf", &hash);
    const expected = try std.mem.concat(a, u8, &.{ "가", &hash, ".", &hash, tail });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, files[0].contents);
    const expected_path = try std.mem.concat(a, u8, &.{ &hash, "-", &hash });
    defer a.free(expected_path);
    try std.testing.expectEqualStrings(expected_path, files[1].path);
    try std.testing.expectEqual(2 + HASH_PLACEHOLDER_LEN * 2, builder.mappings.items[0].generated_column);
    try std.testing.expect(files[0].path.ptr == unchanged_path and files[1].contents.ptr == unchanged_body);
}

test "chunk hash slots keep the original allocation owned when shrinking fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    const a = failing.allocator();
    const slot = HASH_PLACEHOLDER_PREFIX ++ "0123456789abcdef";
    var text: []const u8 = try a.dupe(u8, slot ++ "suffix");
    defer a.free(text);
    try std.testing.expectError(error.OutOfMemory, writeHashes(a, &text, &.{.{ .at = 0, .target = 0 }}, &.{.{ .placeholder = slot.*, .real_hash = "89abcdef".* }}, null));
    try std.testing.expectEqual(slot.len + "suffix".len, text.len);
}

/// naming pattern을 적용한다.
/// [name] → base_name, [hash] → hash_str 로 치환. caller 가 소유한 `out`
/// ArrayList 에 결과를 append (clearRetainingCapacity 로 시작 — caller 가
/// loop 안에서 reuse 가능, 단일 alloc amortize).
/// [dir] 토큰을 지원하려면 `applyNamingPatternWithDir` 를 사용한다 — 이
/// 4-arg 변형은 dir = "" 로 위임하므로 패턴에 [dir] 가 있어도 빈 dir 정리
/// 규칙(leading-slash 제거)이 동일 적용된다.
///
/// **PR B-4b-1: stack buf → ArrayList 전환** (`[]u8` slice 시그니처는 deep
/// monorepo 경로 시 silent truncate 위험). capacity 자동 grow 로 100% 안전 +
/// caller reuse 로 단일 alloc amortize → typical 빌드 영향 0.
pub fn applyNamingPattern(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    pattern: []const u8,
    name: []const u8,
    hash_str: []const u8,
) !void {
    return applyNamingPatternWithDir(out, allocator, pattern, name, hash_str, "");
}

/// `applyNamingPattern` 의 [dir] 토큰 지원 변형.
/// [name] → name, [hash] → hash_str, [dir] → dir 로 치환.
/// dir 안 Windows 백슬래시는 URL 구분자 `/` 로 정규화한다.
///
/// **빈 dir 정리 규칙** — esbuild 와 동일 의미:
/// [dir] 가 빈 문자열로 치환될 때, 토큰 *바로 다음* 문자가 `/` 면 그
/// 슬래시도 함께 skip 한다. 단일 entry 가 cwd 루트에 있거나(entry_dir
/// 미설정) 패턴이 `dist/[dir]/[name]` 같이 중간에 [dir] 가 있을 때
/// leading/double-slash 가 생기지 않도록.
///
/// caller 가 `out` 소유 — 매 호출 `clearRetainingCapacity()` 로 시작.
/// 결과는 `out.items` 로 caller 가 슬라이스 참조 (out 가 살아있는 동안 유효).
pub fn applyNamingPatternWithDir(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    pattern: []const u8,
    name: []const u8,
    hash_str: []const u8,
    dir: []const u8,
) !void {
    out.clearRetainingCapacity();
    var i: usize = 0;
    while (i < pattern.len) {
        if (i + "[name]".len <= pattern.len and std.mem.eql(u8, pattern[i..][0.."[name]".len], "[name]")) {
            try out.appendSlice(allocator, name);
            i += "[name]".len;
        } else if (i + "[hash]".len <= pattern.len and std.mem.eql(u8, pattern[i..][0.."[hash]".len], "[hash]")) {
            try out.appendSlice(allocator, hash_str);
            i += "[hash]".len;
        } else if (i + "[dir]".len <= pattern.len and std.mem.eql(u8, pattern[i..][0.."[dir]".len], "[dir]")) {
            if (dir.len > 0) {
                try out.ensureUnusedCapacity(allocator, dir.len);
                for (dir) |c| {
                    out.appendAssumeCapacity(if (c == '\\') '/' else c);
                }
                i += "[dir]".len;
            } else {
                // 빈 dir — 토큰만 skip + 인접한 '/' 도 함께 skip (esbuild parity).
                i += "[dir]".len;
                if (i < pattern.len and pattern[i] == '/') i += 1;
            }
        } else {
            try out.append(allocator, pattern[i]);
            i += 1;
        }
    }
}

/// used_names 사전 계산 결과.
pub const UsedNamesEntry = struct {
    names: []const []const u8,
    all_used: bool, // true이면 emitModule에 null 전달 (모든 export 사용)
};

/// Reverse edges grouped by provider. Each entry needs just one spelling:
/// the imported name, or the outward name of a namespace re-export.
const ExportUses = struct {
    const Kind = enum { import_binding_named, import_binding_other, re_export, re_export_star, re_export_namespace };
    const Entry = struct {
        name: []const u8,
        importer_module_index: u32,
        kind: Kind,
        live: bool = true,
        opaque_consumer: bool = false,
    };

    offsets: []usize,
    entries: []Entry,

    fn init(allocator: std.mem.Allocator, io: ?std.Io, graph: *const ModuleGraph, s: *const Reachability) !ExportUses {
        return build(allocator, io, graph, s, null);
    }

    // A split ESM build only reads lists for selected fallback providers.
    // Re-exports must still see named namespace consumers anywhere, including
    // in other chunks and even when the corresponding import is dead.
    const Role = enum { skip, provider, namespace };

    fn forSplit(allocator: std.mem.Allocator, io: ?std.Io, graph: *const ModuleGraph, s: *const Reachability, split: UsedNamesOrder.Split) !ExportUses {
        const roles = try allocator.alloc(Role, graph.moduleCount());
        defer allocator.free(roles);
        var modules = graph.modulesIterator();
        for (roles, 0..) |*role, i| {
            const m = modules.next() orelse return init(allocator, io, graph, s);
            if (m.index != ModuleIndex.fromUsize(i)) return init(allocator, io, graph, s);
            const ci = split.chunks.getModuleChunk(m.index);
            if ((!split.for_emit or needsFallback(m)) and !ci.isNone() and
                !chunkRestrictSkip(split.chunks.getChunk(ci), @backingInt(ci), split.only))
            {
                role.* = .provider;
                continue;
            }
            role.* = .skip;
            for (m.export_bindings) |*eb| if (eb.kind == .re_export_namespace) {
                role.* = .namespace;
                break;
            };
        }
        return build(allocator, io, graph, s, roles);
    }

    fn needsFallback(m: *const Module) bool {
        return m.semantic == null or m.wrap_kind == .cjs;
    }

    /// What one file reads of others, in the order of its bindings. The threads of the build look at
    /// the files, and the lists are put together by what they read.
    const Scan = struct {
        const Row = struct { target: u32, entry: Entry };

        allocator: std.mem.Allocator,
        graph: *const ModuleGraph,
        reachability: *const Reachability,
        roles: ?[]const Role,
        /// By importing module.
        rows: []std.ArrayListUnmanaged(Row),
        failed: module_workers.FirstError(std.mem.Allocator.Error) = .{},

        fn step(self: *Scan, index: usize) void {
            self.rows[index] = .empty;
            const importer = self.graph.getModule(ModuleIndex.fromUsize(index)) orelse return;
            self.read(importer, &self.rows[index]) catch |err| self.failed.set(index, err);
        }

        fn targetOf(self: *const Scan, importer: *const Module, record: ?u32) ?u32 {
            const index = record orelse return null;
            if (index >= importer.import_records.len) return null;
            const target = importer.import_records[index].resolved;
            return if (target.isNone() or target.toUsize() >= self.graph.moduleCount()) null else target.toU32();
        }

        fn read(self: *const Scan, importer: *const Module, rows: *std.ArrayListUnmanaged(Row)) !void {
            for (importer.export_bindings) |*eb| {
                if (!eb.kind.isReExportAll() and eb.kind != .re_export) continue;
                const target = self.targetOf(importer, eb.import_record_index) orelse continue;
                if (self.roles) |r| if (r[target] != .provider) continue;
                try rows.append(self.allocator, .{ .target = target, .entry = .{
                    .importer_module_index = importer.index.toU32(),
                    .name = if (eb.kind == .re_export_namespace) eb.exported_name else importer.exportBindingLocalName(eb.*),
                    .kind = switch (eb.kind) {
                        .re_export_star => .re_export_star,
                        .re_export_namespace => .re_export_namespace,
                        else => .re_export,
                    },
                } });
            }
            for (importer.import_bindings) |*ib| {
                const target = self.targetOf(importer, ib.import_record_index) orelse continue;
                const role = if (self.roles) |r| r[target] else Role.provider;
                if (role == .skip or (role == .namespace and (ib.kind != .named or ib.usedNames() != null))) continue;
                try rows.append(self.allocator, .{ .target = target, .entry = .{
                    .importer_module_index = importer.index.toU32(),
                    .name = ib.imported_name,
                    .kind = if (ib.kind == .named) .import_binding_named else .import_binding_other,
                    .live = role == .provider and self.reachability.isImportBindingLive(importer, ib.*),
                    .opaque_consumer = ib.kind == .named and ib.usedNames() == null,
                } });
            }
        }
    };

    fn build(allocator: std.mem.Allocator, io: ?std.Io, graph: *const ModuleGraph, s: *const Reachability, roles: ?[]const Role) !ExportUses {
        const offsets = try allocator.alloc(usize, graph.moduleCount() + 1);
        errdefer allocator.free(offsets);
        @memset(offsets, 0);
        var scan: Scan = .{
            .allocator = allocator,
            .graph = graph,
            .reachability = s,
            .roles = roles,
            .rows = try allocator.alloc(std.ArrayListUnmanaged(Scan.Row), graph.moduleCount()),
        };
        defer allocator.free(scan.rows);
        const parallelism = graph.runtime.parallelism(graph.max_threads);
        module_workers.forEach(if (parallelism < 2) null else io, parallelism, scan.rows.len, &scan, Scan.step);
        defer for (scan.rows) |*rows| rows.deinit(allocator);
        try scan.failed.check();

        // Count into the next slot. Filling advances each start to its end,
        // leaving adjacent offsets, in the original binding order.
        for (scan.rows) |rows| for (rows.items) |row| {
            offsets[row.target + 1] += 1;
        };
        var total: usize = 0;
        for (offsets[1..]) |*count| {
            const size = count.*;
            count.* = total;
            total += size;
        }
        const entries = try allocator.alloc(Entry, total);
        for (scan.rows) |rows| for (rows.items) |row| {
            const cursor = &offsets[row.target + 1];
            entries[cursor.*] = row.entry;
            cursor.* += 1;
        };
        return .{ .offsets = offsets, .entries = entries };
    }

    fn deinit(self: ExportUses, allocator: std.mem.Allocator) void {
        allocator.free(self.entries);
        allocator.free(self.offsets);
    }

    fn of(self: ExportUses, module: u32) []const Entry {
        if (module >= self.offsets.len - 1) return &.{};
        return self.entries[self.offsets[module]..self.offsets[module + 1]];
    }

    /// Linker.isReExportNsConsumer checks the resolved target, named kind
    /// and imported name. Only the first is implicit in this slice. A dead
    /// import with an opaque use still counts, as in the graph-wide check.
    fn hasOpaqueConsumer(self: ExportUses, reexporter: u32, name: []const u8) bool {
        for (self.of(reexporter)) |use| {
            if (use.opaque_consumer and std.mem.eql(u8, use.name, name)) return true;
        }
        return false;
    }
};

const UsedNamesOrder = union(enum) {
    sorted: []*const Module,
    split: Split,

    const Split = struct { chunks: *const ChunkGraph, only: ?usize, for_emit: bool = false };
};

/// Single-file emission consumes names in module order.
pub fn computeAllUsedNames(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    sorted: []*const Module,
    graph: *const ModuleGraph,
    shaker: ?*const Reachability,
) ![]UsedNamesEntry {
    return collectUsedNames(allocator, io, .{ .sorted = sorted }, graph, shaker);
}

/// Split emission indexes the result directly by ModuleIndex. Importers
/// still come from the entire graph, even for a single requested chunk.
fn collectUsedNames(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    order: UsedNamesOrder,
    graph: *const ModuleGraph,
    shaker: ?*const Reachability,
) ![]UsedNamesEntry {
    if (shaker) |view| try view.validateOwner(graph);
    const count = switch (order) {
        .sorted => |sorted| sorted.len,
        .split => graph.moduleCount(),
    };
    // emitModuleWithHolderReservations uses statement reachability directly for
    // semantic ESM. Only CJS, semantic-less fallbacks and native async bodies
    // can consume these names. Single-file cache keys still need the full list.
    const fallbacks_only = order == .split and order.split.for_emit and shaker != null and graph.native_async_module_members.count() == 0;
    var list: []UsedNamesEntry = if (fallbacks_only) &.{} else try allocator.alloc(UsedNamesEntry, count);
    errdefer allocator.free(list);
    @memset(list, .{ .names = &.{}, .all_used = true });
    const s = shaker orelse return list;
    var reverse: ?ExportUses = null;
    defer if (reverse) |uses| uses.deinit(allocator);

    const helper_modules = @import("../../../runtime_helper_modules.zig");
    for (0..count) |idx| {
        const m = switch (order) {
            .sorted => |sorted| sorted[idx],
            .split => |split| blk: {
                const id = ModuleIndex.fromUsize(idx);
                const ci = split.chunks.getModuleChunk(id);
                if (ci.isNone() or chunkRestrictSkip(split.chunks.getChunk(ci), @backingInt(ci), split.only)) continue;
                break :blk graph.getModule(id) orelse continue;
            },
        };
        if (fallbacks_only and !ExportUses.needsFallback(m)) continue;
        const mod_idx = m.index.toU32();
        // #1961: ZNTC runtime helper virtual module 은 모든 export 가 항상 used.
        // tree_shaker 의 export-use 추적이 transformer 가 추가한 import_binding 을
        // 인식 못 하면 helper 정의가 statement_shaker 에 의해 dead 로 elide → 런타임
        // ReferenceError. helper module 은 작아서 over-include 안전.
        if (helper_modules.isVirtualId(m.path)) continue;
        // ALL_EXPORTS_SENTINEL 마킹이 있고 BFS reachable_stmts가 없으면 모든 export 사용
        if (s.isExportUsed(mod_idx, ALL_EXPORTS_SENTINEL) and s.getModuleStmtInfos(mod_idx) == null) continue;
        if (list.len == 0) {
            list = try allocator.alloc(UsedNamesEntry, count);
            @memset(list, .{ .names = &.{}, .all_used = true });
        }
        if (reverse == null) reverse = if (order == .split and (fallbacks_only or !order.split.for_emit))
            try ExportUses.forSplit(allocator, io, graph, s, order.split)
        else
            try ExportUses.init(allocator, io, graph, s);
        const uses = reverse.?;

        var names_buf: std.ArrayListUnmanaged([]const u8) = .empty;
        var all_used = false;

        const rev_entries = uses.of(mod_idx);

        for (m.export_bindings) |eb| {
            if (eb.kind.isReExportAll()) continue;
            if (!s.isExportUsed(mod_idx, eb.exported_name)) continue;

            // A local export name and its statement owner both depend on the
            // exact source carrier. If that proof is stale, emit the module
            // conservatively instead of deriving a replacement name from a
            // same-number SID.
            const needs_local_identity = eb.kind == .local or eb.symbol.semanticIndex() != null;
            const output_symbol = if (needs_local_identity)
                (m.exportBindingLocalNodeSemanticIndex(eb) orelse {
                    all_used = true;
                    break;
                })
            else
                null;

            // 크로스-모듈 BFS 도달성
            if (s.getModuleStmtInfos(mod_idx)) |ts_infos| {
                if (output_symbol) |sym_idx| {
                    if (ts_infos.declaredStmtBySymbol(sym_idx)) |stmt_idx| {
                        if (!s.isStmtReachable(mod_idx, stmt_idx)) continue;
                    }
                }
            }

            // StmtInfo 도달성: 모든 importer에서 이 export의 import가 dead이면 제외
            // 역방향 맵으로 O(relevant_bindings) 탐색
            if (eb.kind == .local and m.importers.items.len > 0) {
                const is_dead = is_dead: {
                    var found_any = false;
                    for (rev_entries) |re| {
                        switch (re.kind) {
                            // 모듈 전체를 re-export → dead 아님
                            .re_export_star, .re_export_namespace => break :is_dead false,
                            // re_export: imported_name이 이 export의 exported_name과 같으면 dead 아님
                            .re_export => {
                                if (std.mem.eql(u8, re.name, eb.exported_name))
                                    break :is_dead false;
                            },
                            // import_binding: imported_name이 이 export의 exported_name과 매칭
                            .import_binding_named, .import_binding_other => {
                                if (!std.mem.eql(u8, re.name, eb.exported_name)) continue;
                                found_any = true;
                                if (re.live)
                                    break :is_dead false;
                            },
                        }
                    }
                    break :is_dead found_any;
                };
                if (is_dead) continue;
            }

            const eb_local = m.exportBindingLocalName(eb);
            names_buf.append(allocator, eb_local) catch {
                all_used = true;
                break;
            };
            if (!std.mem.eql(u8, eb.exported_name, eb_local)) {
                names_buf.append(allocator, eb.exported_name) catch {
                    all_used = true;
                    break;
                };
            }
        }

        if (!all_used) {
            // cross-module: importer의 named binding도 포함 (역방향 맵 활용)
            for (rev_entries) |re| {
                if (all_used) break;
                switch (re.kind) {
                    .re_export_star => {},
                    .re_export_namespace => {
                        // #1603 Phase 1b: 모든 소비자가 precise member 접근(namespace_used_properties
                        // 설정됨)이면 subset은 이미 line 957 루프에서 `isExportUsed` 기준으로 반영됨.
                        // 하나라도 opaque(null)이면 source 모듈 전체 export fallback.
                        if (uses.hasOpaqueConsumer(re.importer_module_index, re.name)) {
                            all_used = true;
                        }
                    },
                    .re_export => {},
                    .import_binding_named => {
                        if (!re.live) continue;
                        names_buf.append(allocator, re.name) catch {
                            all_used = true;
                            break;
                        };
                    },
                    .import_binding_other => {},
                }
            }
        }

        // A CJS wrapper reached through a re-export may have no named uses
        // (#4120). Keep its body. With named uses, retain normal property DCE.
        if (all_used or (order == .split and m.wrap_kind == .cjs and names_buf.items.len == 0)) {
            names_buf.deinit(allocator);
            continue;
        }
        const names = names_buf.toOwnedSlice(allocator) catch {
            names_buf.deinit(allocator);
            continue; // As with append failure above, keep every export.
        };
        list[idx] = .{ .names = names, .all_used = false };
    }

    return list;
}

fn expectOutputNamesFailClosed(
    allocator: std.mem.Allocator,
    sorted: []*const Module,
    graph: *const ModuleGraph,
    shaker: *const Reachability,
    module_slot: usize,
) !void {
    const used_names = try computeAllUsedNames(allocator, null, sorted, graph, shaker);
    defer {
        for (used_names) |entry| if (!entry.all_used) allocator.free(entry.names);
        allocator.free(used_names);
    }
    try std.testing.expect(used_names[module_slot].all_used);
    try std.testing.expectEqual(@as(usize, 0), used_names[module_slot].names.len);
}

test "used output export names distinguish same-spelled namespace re-exports across chunks" {
    const a = std.testing.allocator;
    const helper = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helper.writeFile(tmp.dir, "one.mjs", "export const kept = 1, spare = 2;");
    try helper.writeFile(tmp.dir, "two.mjs", "export const kept = 3, spare = 4;");
    try helper.writeFile(tmp.dir, "left.mjs", "export * as M from './one.mjs';");
    try helper.writeFile(tmp.dir, "right.mjs", "export * as M from './two.mjs';");
    try helper.writeFile(tmp.dir, "entry.mjs",
        \\import { M as left } from './left.mjs';
        \\import { M as right } from './right.mjs';
        \\console.log(left.kept, right);
    );
    const path = try helper.absPath(&tmp, "entry.mjs");
    defer a.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = helper.inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{path});
    var linker = Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    linker.populateImportSymbols();
    linker.populateNamespaceAccesses();
    var shaker = try @import("../tree_shaking/tree_shaker.zig").TreeShaker.init(a, &graph, linker.analysisLinks());
    defer shaker.deinit();
    try shaker.analyze(&.{path});
    const view = try shaker.reachability(&graph);
    try std.testing.checkAllAllocationFailures(a, struct {
        fn check(allocator: std.mem.Allocator, g: *const ModuleGraph, s: *const Reachability) !void {
            const uses = try ExportUses.init(allocator, null, g, s);
            defer uses.deinit(allocator);
        }
    }.check, .{ &graph, &view });
    const uses = try ExportUses.init(a, null, &graph, &view);
    defer uses.deinit(a);
    var chunks = try ChunkGraph.init(a, graph.moduleCount());
    defer chunks.deinit();
    const ci = try chunks.addChunk(Chunk.init(.none, .common, .{ .entries = &.{} }));
    var sources: [2]ModuleIndex = .{ .none, .none };
    for ([_][]const u8{ "one.mjs", "two.mjs" }, 0..) |name, i| {
        const source_path = try helper.absPath(&tmp, name);
        defer a.free(source_path);
        const source = graph.findModuleByPath(source_path) orelse return error.MissingSource;
        sources[i] = source.index;
        try chunks.getChunkMut(ci).addModule(a, source.index);
        chunks.assignModuleToChunk(source.index, ci);
        const edges = uses.of(source.index.toU32());
        try std.testing.expectEqual(1, edges.len);
        try std.testing.expectEqualStrings("M", edges[0].name);
        try std.testing.expectEqual(i == 1, uses.hasOpaqueConsumer(edges[0].importer_module_index, "M"));
    }
    // The importers aren't being emitted, yet the selected chunk needs their uses.
    const limited = try ExportUses.forSplit(a, null, &graph, &view, .{ .chunks = &chunks, .only = @backingInt(ci) });
    defer limited.deinit(a);
    try std.testing.expect(limited.entries.len < uses.entries.len);
    for (sources, 0..) |source, i| {
        const edge = limited.of(source.toU32())[0];
        try std.testing.expectEqualStrings("M", edge.name);
        try std.testing.expectEqual(i == 1, limited.hasOpaqueConsumer(edge.importer_module_index, edge.name));
    }
    const names = try collectUsedNames(a, null, .{ .split = .{ .chunks = &chunks, .only = @backingInt(ci) } }, &graph, &view);
    defer {
        for (names) |entry| a.free(entry.names);
        a.free(names);
    }
    try std.testing.expect(!names[sources[0].toUsize()].all_used);
    try std.testing.expect(names[sources[1].toUsize()].all_used);
    const emit = try collectUsedNames(std.testing.failing_allocator, null, .{ .split = .{ .chunks = &chunks, .only = @backingInt(ci), .for_emit = true } }, &graph, &view);
    try std.testing.expectEqual(0, emit.len);
}

test "used output export names survive ten stale export SID carriers" {
    const test_helpers = @import("../../tests/test_helpers.zig");
    const resolve_cache_mod = @import("../dependency/resolve_cache.zig");
    const SymbolRef = @import("../symbol/symbol.zig").SymbolRef;
    const cases = [_]struct {
        provider: []const u8,
        export_name: []const u8,
        local_name: []const u8,
        import_name: []const u8,
    }{
        .{ .provider = "export const live = 1;\nconst decoy = 2;", .export_name = "live", .local_name = "live", .import_name = "live" },
        .{ .provider = "const live = 1;\nexport { live };\nconst decoy = 2;", .export_name = "live", .local_name = "live", .import_name = "live" },
        .{ .provider = "const live = 1;\nexport { live as publicLive };\nconst decoy = 2;", .export_name = "publicLive", .local_name = "live", .import_name = "publicLive" },
        .{ .provider = "export let live = 1;\nlet decoy = 2;", .export_name = "live", .local_name = "live", .import_name = "live" },
        .{ .provider = "export var live = 1;\nvar decoy = 2;", .export_name = "live", .local_name = "live", .import_name = "live" },
        .{ .provider = "export function live() { return 1; }\nfunction decoy() { return 2; }", .export_name = "live", .local_name = "live", .import_name = "live" },
        .{ .provider = "function live() { return 1; }\nexport { live as publicLive };\nfunction decoy() { return 2; }", .export_name = "publicLive", .local_name = "live", .import_name = "publicLive" },
        .{ .provider = "export class Live {}\nclass decoy {}", .export_name = "Live", .local_name = "Live", .import_name = "Live" },
        .{ .provider = "class Live {}\nexport { Live as PublicLive };\nclass decoy {}", .export_name = "PublicLive", .local_name = "Live", .import_name = "PublicLive" },
        .{ .provider = "const source = 1;\nexport { source as live };\nconst decoy = 2;", .export_name = "live", .local_name = "source", .import_name = "live" },
    };

    for (cases, 0..) |case, case_index| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const entry_source = try std.fmt.allocPrint(
            std.testing.allocator,
            "import {{ {s} as used }} from './provider.mjs'; import './foreign.mjs'; console.log(used);",
            .{case.import_name},
        );
        defer std.testing.allocator.free(entry_source);
        try test_helpers.writeFile(tmp.dir, "entry.mjs", entry_source);
        try test_helpers.writeFile(tmp.dir, "provider.mjs", case.provider);
        try test_helpers.writeFile(tmp.dir, "foreign.mjs", case.provider);

        const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(dir_path);
        const entry_path = try std.fs.path.resolve(std.testing.allocator, &.{ dir_path, "entry.mjs" });
        defer std.testing.allocator.free(entry_path);

        var cache = resolve_cache_mod.ResolveCache.init(std.testing.allocator, .{
            .inputs = @import("../../tests/test_helpers.zig").inputs,
        });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        try graph.build(std.testing.io, &.{entry_path});
        for (0..graph.moduleCount()) |module_index| {
            const module = graph.moduleAtMut(ModuleIndex.fromUsize(module_index)) orelse continue;
            if (std.mem.endsWith(u8, module.path, "provider.mjs") or
                std.mem.endsWith(u8, module.path, "foreign.mjs")) module.side_effects = false;
        }

        var linker = Linker.init(std.testing.allocator, &graph, .esm);
        defer linker.deinit();
        try linker.link();
        linker.populateImportSymbols();
        linker.populateNamespaceAccesses();
        var shaker = try @import("../tree_shaking/tree_shaker.zig").TreeShaker.init(std.testing.allocator, &graph, linker.analysisLinks());
        defer shaker.deinit();
        try shaker.analyze(&.{entry_path});
        const view = try shaker.reachability(&graph);

        const provider_index: u32 = blk: {
            for (0..graph.moduleCount()) |module_index| {
                const module = graph.getModule(ModuleIndex.fromUsize(module_index)) orelse continue;
                if (std.mem.endsWith(u8, module.path, "provider.mjs")) break :blk @intCast(module_index);
            }
            return error.MissingProvider;
        };
        const foreign_index: u32 = blk: {
            for (0..graph.moduleCount()) |module_index| {
                const module = graph.getModule(ModuleIndex.fromUsize(module_index)) orelse continue;
                if (std.mem.endsWith(u8, module.path, "foreign.mjs")) break :blk @intCast(module_index);
            }
            return error.MissingForeignModule;
        };
        const provider = graph.moduleAtMut(ModuleIndex.fromUsize(provider_index)) orelse return error.MissingProvider;
        const foreign = graph.getModule(ModuleIndex.fromUsize(foreign_index)) orelse return error.MissingForeignModule;
        const binding = @constCast(provider.findExportBinding(case.export_name) orelse return error.MissingExportBinding);
        const semantic = if (provider.semantic) |*value| value else return error.MissingProviderSemantic;
        const live_symbol = provider.exportBindingSemanticIndex(binding.*) orelse return error.MissingLiveExportSymbol;
        const decoy_symbol = semantic.scope_maps[0].get("decoy") orelse return error.MissingDecoySymbol;
        const foreign_decoy_symbol = foreign.semantic.?.scope_maps[0].get("decoy") orelse return error.MissingForeignDecoySymbol;
        const infos = shaker.getModuleStmtInfos(provider_index) orelse return error.MissingProviderStmtInfos;
        const decoy_stmt = infos.declaredStmtBySymbol(@intCast(decoy_symbol)) orelse return error.MissingDecoyStatement;
        try std.testing.expect(!shaker.isStmtReachable(provider_index, decoy_stmt));
        try std.testing.expectEqual(@as(?u32, live_symbol), provider.exportBindingLocalNodeSemanticIndex(binding.*));
        const original_symbol = binding.symbol;
        const original_anchor = binding.local_symbol_node;
        const original_kind = binding.kind;
        const original_symbol_ids = semantic.symbol_ids;
        defer {
            binding.symbol = original_symbol;
            binding.local_symbol_node = original_anchor;
            binding.kind = original_kind;
            semantic.symbol_ids = original_symbol_ids;
        }

        const sorted = try std.testing.allocator.alloc(*const Module, graph.moduleCount());
        defer std.testing.allocator.free(sorted);
        var provider_slot: ?usize = null;
        for (0..graph.moduleCount()) |module_index| {
            const current = graph.getModule(ModuleIndex.fromUsize(module_index)) orelse return error.MissingModule;
            sorted[module_index] = current;
            if (current == provider) provider_slot = module_index;
        }
        const slot = provider_slot orelse return error.MissingProviderSlot;
        {
            const baseline = try computeAllUsedNames(std.testing.allocator, null, sorted, &graph, &view);
            defer {
                for (baseline) |entry| if (!entry.all_used) std.testing.allocator.free(entry.names);
                std.testing.allocator.free(baseline);
            }
            try std.testing.expect(!baseline[slot].all_used);
            var found_local_name = false;
            for (baseline[slot].names) |name| {
                if (std.mem.eql(u8, name, case.local_name)) found_local_name = true;
            }
            try std.testing.expect(found_local_name);
        }

        // A valid same-module SID is still the wrong export owner. The scanner's
        // exact local node must stop this stale carrier from hiding a used name.
        binding.symbol = SymbolRef.makeSemantic(provider.index, decoy_symbol);
        try std.testing.expectEqual(@as(?u32, null), provider.exportBindingLocalNodeSemanticIndex(binding.*));
        try expectOutputNamesFailClosed(std.testing.allocator, sorted, &graph, &view, slot);

        // Equal scalar SIDs from another module must fail the module-owner check.
        binding.symbol = SymbolRef.makeSemantic(foreign.index, live_symbol);
        try std.testing.expectEqual(@as(?u32, null), provider.exportBindingLocalNodeSemanticIndex(binding.*));
        try expectOutputNamesFailClosed(std.testing.allocator, sorted, &graph, &view, slot);

        // A foreign decoy also cannot seed this module's statement reachability.
        binding.symbol = SymbolRef.makeSemantic(foreign.index, foreign_decoy_symbol);
        try std.testing.expectEqual(@as(?u32, null), provider.exportBindingLocalNodeSemanticIndex(binding.*));
        try expectOutputNamesFailClosed(std.testing.allocator, sorted, &graph, &view, slot);

        // A mismatched local AST anchor must not authorize the otherwise valid
        // export SymbolRef either.
        binding.symbol = original_symbol;
        var decoy_binding_node: ?u32 = null;
        for (semantic.symbol_ids, 0..) |maybe_symbol, raw| {
            if (maybe_symbol != @as(?u32, @intCast(decoy_symbol)) or raw >= provider.ast.?.nodes.items.len) continue;
            if (provider.ast.?.nodes.items[raw].tag == .binding_identifier) {
                decoy_binding_node = @intCast(raw);
                break;
            }
        }
        binding.local_symbol_node = @fromBackingInt(decoy_binding_node orelse return error.MissingDecoyBindingNode);
        try std.testing.expectEqual(@as(?u32, null), provider.exportBindingLocalNodeSemanticIndex(binding.*));
        try expectOutputNamesFailClosed(std.testing.allocator, sorted, &graph, &view, slot);

        binding.local_symbol_node = null;
        try std.testing.expectEqual(@as(?u32, null), provider.exportBindingLocalNodeSemanticIndex(binding.*));
        try expectOutputNamesFailClosed(std.testing.allocator, sorted, &graph, &view, slot);

        binding.local_symbol_node = @as(NodeIndex, .none);
        try std.testing.expectEqual(@as(?u32, null), provider.exportBindingLocalNodeSemanticIndex(binding.*));
        try expectOutputNamesFailClosed(std.testing.allocator, sorted, &graph, &view, slot);

        const ast = if (provider.ast) |*value| value else return error.MissingProviderAst;
        const extended_symbol_ids = try std.testing.allocator.alloc(?u32, original_symbol_ids.len + 1);
        defer std.testing.allocator.free(extended_symbol_ids);
        @memcpy(extended_symbol_ids[0..original_symbol_ids.len], original_symbol_ids);
        extended_symbol_ids[original_symbol_ids.len] = null;
        semantic.symbol_ids = extended_symbol_ids;
        binding.local_symbol_node = @fromBackingInt(@intCast(@as(u32, @intCast(ast.nodes.items.len))));
        try std.testing.expectEqual(@as(?u32, null), provider.exportBindingLocalNodeSemanticIndex(binding.*));
        try expectOutputNamesFailClosed(std.testing.allocator, sorted, &graph, &view, slot);
        semantic.symbol_ids = original_symbol_ids;

        binding.local_symbol_node = original_anchor;
        binding.symbol = .invalid;
        try std.testing.expectEqual(@as(?u32, null), provider.exportBindingLocalNodeSemanticIndex(binding.*));
        try expectOutputNamesFailClosed(std.testing.allocator, sorted, &graph, &view, slot);

        binding.symbol = original_symbol;
        const anchor_raw = @backingInt(original_anchor orelse return error.MissingLiveExportAnchor);
        semantic.symbol_ids = original_symbol_ids[0..anchor_raw];
        try std.testing.expectEqual(@as(?u32, null), provider.exportBindingLocalNodeSemanticIndex(binding.*));
        try expectOutputNamesFailClosed(std.testing.allocator, sorted, &graph, &view, slot);
        semantic.symbol_ids = original_symbol_ids;

        var non_identifier: ?NodeIndex = null;
        for (ast.nodes.items, 0..) |node, raw| {
            if (node.tag == .program) {
                non_identifier = @fromBackingInt(@intCast(raw));
                break;
            }
        }
        const non_identifier_node = non_identifier orelse return error.MissingProgramNode;
        const non_identifier_raw = @backingInt(non_identifier_node);
        const mutable_symbol_ids = @constCast(semantic.symbol_ids);
        const previous_non_identifier_sid = mutable_symbol_ids[non_identifier_raw];
        mutable_symbol_ids[non_identifier_raw] = live_symbol;
        binding.local_symbol_node = non_identifier_node;
        try std.testing.expectEqual(@as(?u32, null), provider.exportBindingLocalNodeSemanticIndex(binding.*));
        try expectOutputNamesFailClosed(std.testing.allocator, sorted, &graph, &view, slot);
        mutable_symbol_ids[non_identifier_raw] = previous_non_identifier_sid;
        binding.local_symbol_node = original_anchor;

        // A semantic carrier remains identity-sensitive even if surrounding
        // metadata has classified its export path as a re-export.
        binding.symbol = SymbolRef.makeSemantic(provider.index, decoy_symbol);
        binding.kind = .re_export;
        try std.testing.expectEqual(@as(?u32, null), provider.exportBindingLocalNodeSemanticIndex(binding.*));
        try expectOutputNamesFailClosed(std.testing.allocator, sorted, &graph, &view, slot);
        binding.kind = original_kind;
        binding.symbol = original_symbol;
        binding.local_symbol_node = original_anchor;

        const used_names = try computeAllUsedNames(std.testing.allocator, null, sorted, &graph, &view);
        defer {
            for (used_names) |entry| if (!entry.all_used) std.testing.allocator.free(entry.names);
            std.testing.allocator.free(used_names);
        }
        const entry = used_names[slot];
        try std.testing.expect(!entry.all_used);
        var restored_local_name = false;
        for (entry.names) |name| {
            if (std.mem.eql(u8, name, case.local_name)) restored_local_name = true;
        }
        try std.testing.expect(restored_local_name);
        std.debug.print("used output export hostile case {d}: preserved {s} after stale SID {d}\n", .{ case_index + 1, case.local_name, decoy_symbol });
    }
}

test "hoistable function export rejects a same-module decoy SID" {
    const helper = @import("../../tests/test_helpers.zig");
    const resolve_cache_mod = @import("../dependency/resolve_cache.zig");
    const SymbolRef = @import("../symbol/symbol.zig").SymbolRef;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helper.writeFile(tmp.dir, "provider.mjs", "export const live = 1; export function legitimate() {} function decoy() {}");

    const path = try helper.absPath(&tmp, "provider.mjs");
    defer std.testing.allocator.free(path);
    var cache = resolve_cache_mod.ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{path});
    var linker = Linker.init(std.testing.allocator, &graph, .cjs);
    defer linker.deinit();
    try linker.link();

    const module = graph.getModule(ModuleIndex.fromUsize(0)) orelse return error.MissingProvider;
    const binding = @constCast(module.findExportBinding("live") orelse return error.MissingLiveExport);
    const legitimate_binding = module.findExportBinding("legitimate") orelse return error.MissingLegitimateExport;
    const semantic = module.semantic orelse return error.MissingProviderSemantic;
    const decoy_sid = semantic.scope_maps[0].get("decoy") orelse return error.MissingDecoySID;
    try std.testing.expect(exportBindingIsHoistableFn(module, legitimate_binding.*));
    try std.testing.expect(!exportBindingIsHoistableFn(module, binding.*));

    // A valid function SID in this module is still the wrong source binding.
    binding.symbol = SymbolRef.makeSemantic(module.index, decoy_sid);
    try std.testing.expect(!exportBindingIsHoistableFn(module, binding.*));
}

// ============================================================
// preserve-modules 경로 유틸리티
// ============================================================

/// 보존된 파일의 이름. `source_path` 는 출력 폴더 안의 경로이고 원본의 확장자를 가진다 (`Chunk.rel_dir`).
fn computePreserveModulesPath(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    out_ext: []const u8,
) ![]const u8 {
    // `x.json` 과 `x.js` 가 같은 파일을 쓰지 않도록 JSON 은 원래 확장자를 남긴다 (`x.json.js`).
    const source_ext = std.fs.path.extension(source_path);
    const dropped = if (std.mem.eql(u8, source_ext, ".json")) 0 else source_ext.len;
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ source_path[0 .. source_path.len - dropped], out_ext });
}

/// src_dir에서 dep_path로의 상대 경로를 계산한다.
/// 두 경로 모두 root 기준의 상대 경로여야 한다.
fn computeRelativePath(
    allocator: std.mem.Allocator,
    src_dir: []const u8,
    dep_path_no_ext: []const u8,
    ext: []const u8,
) ![]const u8 {
    // 공통 prefix 찾기 — segment 경계 (`/`) 까지만 매칭. mid-segment 매치는 제외.
    var common_len: usize = 0;
    var matched_full: usize = 0;
    const min_len = @min(src_dir.len, dep_path_no_ext.len);
    for (0..min_len) |i| {
        if (src_dir[i] != dep_path_no_ext[i]) break;
        matched_full = i + 1;
        if (src_dir[i] == '/') common_len = i + 1;
    }
    // src_dir 가 dep_path 의 진짜 prefix 일 때만 segment 매치 (matched_full 로 byte
    // 일치 보장). 길이만 보면 `src_dir="static"`, `dep="chunks/..."` 같이 무관한
    // path 도 prefix 로 잘못 인식해 dep_remaining 손실.
    if (matched_full == src_dir.len and (dep_path_no_ext.len == src_dir.len or
        (dep_path_no_ext.len > src_dir.len and dep_path_no_ext[src_dir.len] == '/')))
    {
        common_len = src_dir.len;
        if (dep_path_no_ext.len > src_dir.len) common_len += 1; // '/' 건너뛰기
    }

    // src_dir에서 common 이후의 깊이
    const src_remaining = if (common_len <= src_dir.len) src_dir[common_len..] else "";
    var depth: usize = 0;
    if (src_remaining.len > 0) {
        depth = 1;
        for (src_remaining) |c| {
            if (c == '/') depth += 1;
        }
    }

    const dep_remaining = if (common_len <= dep_path_no_ext.len) dep_path_no_ext[common_len..] else dep_path_no_ext;

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);

    if (depth == 0) {
        try result.appendSlice(allocator, "./");
    } else {
        for (0..depth) |_| {
            try result.appendSlice(allocator, "../");
        }
    }
    try result.appendSlice(allocator, dep_remaining);
    try result.appendSlice(allocator, ext);

    return result.toOwnedSlice(allocator);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn testExtract(input: []const u8, expected_directives: []const u8, expected_rest: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const rest = try extractLeadingDirectives(input, &out, testing.allocator);
    try testing.expectEqualStrings(expected_directives, out.items);
    try testing.expectEqualStrings(expected_rest, rest);
}

test "extractLeadingDirectives: 단일 use client" {
    try testExtract(
        "\"use client\";\nimport x from 'y';\n",
        "\"use client\";\n",
        "\nimport x from 'y';\n",
    );
}

test "extractLeadingDirectives: use strict + use client" {
    try testExtract(
        "\"use strict\";\n\"use client\";\nfoo();\n",
        "\"use strict\";\n\"use client\";\n",
        "\nfoo();\n",
    );
}

test "extractLeadingDirectives: single quote 'use server'" {
    try testExtract(
        "'use server'\nexport async function f(){}\n",
        "'use server';\n",
        "\nexport async function f(){}\n",
    );
}

test "extractLeadingDirectives: 디렉티브 없음" {
    try testExtract(
        "import x from 'y';\n",
        "",
        "import x from 'y';\n",
    );
}

test "extractLeadingDirectives: 라인 주석 후 디렉티브" {
    try testExtract(
        "// banner\n\"use client\";\nfoo();\n",
        "// banner\n\"use client\";\n",
        "\nfoo();\n",
    );
}

test "extractLeadingDirectives: 블록 주석 후 디렉티브" {
    try testExtract(
        "/** copyright */\n\"use client\";\nfoo();\n",
        "/** copyright */\n\"use client\";\n",
        "\nfoo();\n",
    );
}

test "extractLeadingDirectives: 첫 비-string 만나면 중단" {
    try testExtract(
        "\"use client\";\n\"random\";\nimport x;\n",
        "\"use client\";\n\"random\";\n",
        "\nimport x;\n",
    );
}

test "extractLeadingDirectives: 문자열 다음에 + 연산자면 디렉티브 아님" {
    try testExtract(
        "\"foo\" + \"bar\";\n",
        "",
        "\"foo\" + \"bar\";\n",
    );
}

test "extractLeadingDirectives: 이스케이프된 quote 처리" {
    try testExtract(
        "\"use \\\"x\\\" client\";\nfoo();\n",
        "\"use \\\"x\\\" client\";\n",
        "\nfoo();\n",
    );
}

test "extractLeadingDirectives: 빈 입력" {
    try testExtract("", "", "");
}

test "extractLeadingDirectives: 공백만" {
    try testExtract("   \n\t\n", "", "   \n\t\n");
}

test "extractLeadingDirectives: 주석만 (디렉티브 없음)" {
    try testExtract("// just a comment\n/* block */\n", "", "// just a comment\n/* block */\n");
}

test "extractLeadingDirectives: CRLF 줄바꿈" {
    try testExtract(
        "\"use client\";\r\nfoo();\r\n",
        "\"use client\";\n",
        "\r\nfoo();\r\n",
    );
}

test "extractLeadingDirectives: 디렉티브 + 같은 줄에 코드 (semicolon으로 분리)" {
    try testExtract(
        "\"use client\"; foo();\n",
        "\"use client\";\n",
        " foo();\n",
    );
}

test "extractLeadingDirectives: 라인 주석 + 블록 주석 + 디렉티브" {
    try testExtract(
        "// line\n/* block */\n\"use server\";\n",
        "// line\n/* block */\n\"use server\";\n",
        "\n",
    );
}

test "extractLeadingDirectives: 두 디렉티브 사이 주석" {
    try testExtract(
        "\"use strict\";\n// between\n\"use client\";\nfoo();\n",
        "\"use strict\";\n// between\n\"use client\";\n",
        "\nfoo();\n",
    );
}

test "extractLeadingDirectives: 중첩 블록 주석은 미지원이어도 단순 블록은 OK" {
    try testExtract(
        "/* a */\n/* b */ \"use client\";\nfoo();\n",
        "/* a */\n/* b */\n\"use client\";\n",
        "\nfoo();\n",
    );
}

test "extractLeadingDirectives: 미종료 문자열 — 중단" {
    try testExtract(
        "\"unterminated\nfoo();\n",
        "",
        "\"unterminated\nfoo();\n",
    );
}

test "extractLeadingDirectives: var 선언 → 즉시 중단" {
    try testExtract(
        "var x = 1;\n\"use client\";\n",
        "",
        "var x = 1;\n\"use client\";\n",
    );
}

test "extractLeadingDirectives: 디렉티브 후 EOF" {
    try testExtract(
        "\"use client\"",
        "\"use client\";\n",
        "",
    );
}

test "extractLeadingDirectives: tab/space 들여쓰기된 디렉티브 (스펙상 prologue)" {
    try testExtract(
        "  \"use client\";\nfoo();\n",
        "\"use client\";\n",
        "\nfoo();\n",
    );
}

test "appendCssLinkPrologue: classic scripts cannot contain import.meta" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try appendCssLinkPrologue(std.testing.allocator, &buf, "css/route#a.css", false);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "querySelectorAll") == null);
    try std.testing.expect(std.mem.startsWith(u8, buf.items, "if(typeof document!==\"undefined\"){"));
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "(globalThis.__zntc_public_path||\"\")+\"css/route%23a.css\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "import.meta") == null);
}

test "appendCssCall: next to the calling chunk, or below the public path" {
    const sheets = [_][]const u8{ "css/shared.css", "pages/a#b.css" };
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "", "", "__zntc_css([\"./css/shared.css\",\"./pages/a%23b.css\"],import.meta.url)" },
        .{ "pages", "", "__zntc_css([\"../css/shared.css\",\"./a%23b.css\"],import.meta.url)" },
        .{ "pages", "https://cdn.test/x/", "__zntc_css([\"https://cdn.test/x/css/shared.css\",\"https://cdn.test/x/pages/a%23b.css\"],import.meta.url)" },
    };
    for (cases) |case| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(std.testing.allocator);
        try appendCssCall(std.testing.allocator, &buf, &sheets, case[0], case[1]);
        try std.testing.expectEqualStrings(case[2], buf.items);
    }
}

test "rewriteImportSpecifier: prefix 충돌·문자열 리터럴·다중 occurrence (#4295)" {
    const a = std.testing.allocator;

    // prefix 충돌: "./x" 가 "./xyz" 의 prefix — import("./xyz") 는 보존돼야 한다.
    {
        const r = (try rewriteImportSpecifier(a, "import(\"./x\");import(\"./xyz\");", "./x", "./X", null)).?;
        defer a.free(r);
        try std.testing.expectEqualStrings("import(\"./X\");import(\"./xyz\");", r);
    }
    // 문자열 리터럴 내 specifier 는 건드리지 않고 실제 import 만 교체.
    {
        const r = (try rewriteImportSpecifier(a, "const s=\"./x here\";import(\"./x\");", "./x", "./X", null)).?;
        defer a.free(r);
        try std.testing.expectEqualStrings("const s=\"./x here\";import(\"./X\");", r);
    }
    // 다중 occurrence 모두 교체.
    {
        const r = (try rewriteImportSpecifier(a, "import(\"./x\");import(\"./x\");", "./x", "./X", null)).?;
        defer a.free(r);
        try std.testing.expectEqualStrings("import(\"./X\");import(\"./X\");", r);
    }
    // single-quote opener.
    {
        const r = (try rewriteImportSpecifier(a, "import('./x')", "./x", "./X", null)).?;
        defer a.free(r);
        try std.testing.expectEqualStrings("import('./X')", r);
    }
    // 실제 import 호출이 없으면 null.
    {
        try std.testing.expect((try rewriteImportSpecifier(a, "const s=\"./x\";", "./x", "./X", null)) == null);
    }
}

test "rewriteImportSpecifier: import attributes specifier 교체 + 인자 보존" {
    const a = std.testing.allocator;

    // codegen 비-minify: 닫는 quote 뒤가 `,` — specifier 만 바꾸고 attributes 인자 보존.
    {
        const r = (try rewriteImportSpecifier(a, "import(\"./x\", { with: { type: \"json\" } })", "./x", "./X", null)).?;
        defer a.free(r);
        try std.testing.expectEqualStrings("import(\"./X\", { with: { type: \"json\" } })", r);
    }
    // codegen minify(공백 없음) + single quote.
    {
        const r = (try rewriteImportSpecifier(a, "import('./x',{with:{type:'json'}})", "./x", "./X", null)).?;
        defer a.free(r);
        try std.testing.expectEqualStrings("import('./X',{with:{type:'json'}})", r);
    }
    // attributes object 안에 specifier 텍스트가 또 있어도(문자열 리터럴) 진짜 호출만 교체.
    {
        const r = (try rewriteImportSpecifier(a, "import(\"./x\", { with: { src: \"./x\" } })", "./x", "./X", null)).?;
        defer a.free(r);
        try std.testing.expectEqualStrings("import(\"./X\", { with: { src: \"./x\" } })", r);
    }
    // attributes 가 있어도 prefix 충돌은 닫는 quote 불일치로 skip(null).
    {
        try std.testing.expect((try rewriteImportSpecifier(a, "import(\"./xyz\", { with: {} })", "./x", "./X", null)) == null);
    }
}

test "import() 전체를 바꿀 때 문자열만 적은 옵션은 버리고 계산하는 옵션은 남긴다" {
    const a = std.testing.allocator;
    const literal = [_][]const u8{
        "import(\"./x\")",
        "import(\"./x\", { with: { type: \"json\" } })",
        "import('./x',{with:{'type':'json',a_1:\")\"}})",
        "import(\"./x\", {\n\twith: {}\n})",
    };
    for (literal) |call| {
        const code = try std.fmt.allocPrint(a, "f({s}).y", .{call});
        defer a.free(code);
        const actual = (try rewriteImportCallToWrapper(a, code, "./x", "X", null)).?;
        defer a.free(actual);
        try std.testing.expectEqualStrings("f(X).y", actual);
    }
    const computed = [_][]const u8{
        "import(\"./x\", options)",
        "import(\"./x\", { with: attributes })",
        "import(\"./x\", { with: { type } })",
        "import(\"./x\", { with: read() })",
        "import(\"./x\", { ...options })",
        "import(\"./x\", { get with() { return {} } })",
    };
    for (computed) |code| try std.testing.expect(try rewriteImportCallToWrapper(a, code, "./x", "X", null) == null);
}

test "preserved output paths agree for virtual providers and nested source modules" {
    const cases = [_][3][]const u8{
        .{ "src/entry.mjs", "runtime-split-entry-guard", "../runtime-split-entry-guard.js" },
        .{ "entry.mjs", "value.mjs", "./value.js" },
        .{ "src/entry.mjs", "lib/value.mjs", "../lib/value.js" },
        .{ "runtime-helper", "lib/value.mjs", "./lib/value.js" },
        .{ "src/entry.mjs", "lib/value.json", "../lib/value.json.js" },
    };
    for (cases) |case| {
        const source = try computePreserveModulesPath(std.testing.allocator, case[0], ".js");
        defer std.testing.allocator.free(source);
        const dependency = try computePreserveModulesPath(std.testing.allocator, case[1], ".js");
        defer std.testing.allocator.free(dependency);
        const actual = try computeRelativePath(std.testing.allocator, std.fs.path.dirname(source) orelse "", dependency, "");
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(case[2], actual);
    }
}

test "PM consumer local lifetime snapshots fixed lazy and minted lexical names only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var natural: std.StringHashMapUnmanaged(void) = .empty;
    var aliases: std.ArrayList([]const u8) = .empty;
    const borrowed = try a.dupe(u8, "t");
    const symbol: chunk_mod.CrossChunkSym = .{ .canonical_module = 1, .name = "default" };
    try std.testing.expectEqualStrings("t", try deconflictedConsumerLocal(null, symbol, borrowed, true, null, a, &used, &natural, &aliases));
    try std.testing.expect(used.contains("t"));
    try std.testing.expectEqualStrings("lazy_local", try deconflictedConsumerLocal(null, symbol, "lazy_local", true, null, a, &used, &natural, &aliases));
    try std.testing.expect(used.contains("lazy_local"));
    try natural.put(a, "t$2", {});
    try std.testing.expectEqualStrings("t$3", try deconflictedConsumerLocal(null, symbol, borrowed, false, null, a, &used, &natural, &aliases));
    // Live namespace metadata may own this expression string, but it is not
    // an emitted lexical declaration and must not enter the reservation set.
    try aliases.append(a, try a.dupe(u8, "ns.live"));
    var occupied: std.ArrayList([]const u8) = .empty;
    try snapshotConsumerLocals(a, &used, &occupied);
    try std.testing.expectEqual(@as(usize, 3), occupied.items.len);
    var found_original = false;
    for (occupied.items) |name| {
        try std.testing.expect(!std.mem.eql(u8, name, "ns.live"));
        try std.testing.expect(!std.mem.eql(u8, name, "t$2"));
        if (std.mem.eql(u8, name, "t")) {
            found_original = true;
            try std.testing.expect(name.ptr != borrowed.ptr);
        }
    }
    try std.testing.expect(found_original);
    used.clearRetainingCapacity();
    natural.clearRetainingCapacity();
    // Model the observed provider canonical-storage poison without reading
    // freed memory. The independent owned snapshot must keep the original t.
    @memset(borrowed, 0xaa);
    var original_survived = false;
    for (occupied.items) |name| if (std.mem.eql(u8, name, "t")) {
        original_survived = true;
    };
    try std.testing.expect(original_survived);
}

test "PM plain import alias actual source SID selector metadata and body tuple" {
    const helper = @import("../../tests/test_helpers.zig");
    const fixture = @import("../../tests/scenarios/plain_import_alias_fixtures.zig").candidates[0];
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helper.writeFile(tmp.dir, "entry.mjs", fixture.entry);
    try helper.writeFile(tmp.dir, "dep.mjs", fixture.dep);
    try helper.writeFile(tmp.dir, "lazy.mjs", fixture.lazy.?);
    const entry_path = try helper.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry_path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    graph.preserve_modules = true;
    try graph.build(std.testing.io, &.{entry_path});
    var linker = Linker.init(std.testing.allocator, &graph, .cjs);
    defer linker.deinit();
    try linker.link();
    try linker.finalize(.{ .compute_renames = true, .compute_mangling = false });
    var cg = try chunk_mod.generatePreserveModulesChunks(std.testing.allocator, &graph, &.{entry_path}, null, null);
    defer cg.deinit();
    linker.module_to_chunk = cg.module_to_chunk;
    defer linker.module_to_chunk = null;
    var entry_module: ?*const Module = null;
    var modules = graph.modulesIterator();
    while (modules.next()) |module| if (std.mem.eql(u8, module.path, entry_path)) {
        entry_module = module;
        break;
    };
    const module = entry_module orelse return error.MissingAliasEntry;
    const ast = if (module.ast) |*value| value else return error.MissingAliasAst;
    const sem = module.semantic orelse return error.MissingAliasSemantic;
    var import_binding: ?linker_mod.ImportBinding = null;
    for (module.import_bindings) |binding| if (binding.kind == .default) {
        try std.testing.expect(import_binding == null);
        import_binding = binding;
    };
    const binding = import_binding orelse return error.MissingAliasImport;
    const anchor = binding.local_symbol_node orelse return error.MissingAliasAnchor;
    try std.testing.expect(binding.local_symbol.moduleIndex() == module.index);
    const sid = binding.local_symbol.semanticIndex() orelse return error.MissingAliasSymbol;
    try std.testing.expectEqual(@as(?u32, sid), sem.symbol_ids[@backingInt(anchor)]);
    try std.testing.expect(sem.symbols.items[sid].kind == .import_binding);
    var callee: NodeIndex = .none;
    for (ast.nodes.items) |node| {
        if (node.tag != .new_expression) continue;
        const candidate = ast.readExtraNode(node.data.extra, 0);
        if (candidate.isNone() or @backingInt(candidate) >= sem.symbol_ids.len or sem.symbol_ids[@backingInt(candidate)] != sid) continue;
        try std.testing.expect(callee.isNone());
        callee = candidate;
    }
    try std.testing.expect(!callee.isNone());
    const resolved = linker.getResolvedBinding(module.index.toU32(), binding.local_span) orelse return error.MissingAliasResolved;
    const sym = chunk_mod.CrossChunkSym{ .canonical_module = resolved.canonical.module_index.toU32(), .name = resolved.canonical.export_name, .provider = try @import("../chunk/cross_chunk_export.zig").Provider.capture(&linker, resolved.canonical.module_index.toU32(), resolved.canonical.export_name, .ordinary_export) };
    const actual_binding = try crossChunkBindingName(&linker, sym);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var natural: std.StringHashMapUnmanaged(void) = .empty;
    var aliases: std.ArrayList([]const u8) = .empty;
    const selected = try deconflictedConsumerLocal(&linker, sym, actual_binding, linker.getCrossChunkGlobalName(sym.canonical_module, sym.name) != null, module.index.toU32(), a, &used, &natural, &aliases);
    const published = linker.getConsumerImportLocal(sym.canonical_module, sym.name) orelse return error.MissingAliasPublishedLocal;
    try std.testing.expectEqualStrings(selected, published);
    try std.testing.expect(linker.getConsumerImportTarget(sym.canonical_module, sym.name).?.role == .binding);
    try std.testing.expect(std.unicode.utf8ValidateSlice(selected));
    var metadata = try linker.buildMetadataForAst(ast, module.index.toU32(), true, null, .cjs, true);
    defer metadata.deinit();
    var codegen = Codegen.initWithOptions(std.testing.allocator, ast, .{ .module_format = .cjs, .linking_metadata = &metadata, .semantic_symbols = sem.symbols.items });
    defer codegen.deinit();
    try codegen.emitExpr(callee, .lowest, .{});
    std.debug.print("PM plain import alias tuple module={d} bindingNode={d} sourceSID={d} sourceKind={s} sourceScope={d} calleeNode={d} calleeSID={?d} provider={d} export={s} selected={s} selectedFirstByte={d} validUTF8={any} legacyASCIIStart={any} metadata={s} body={s}\n", .{ module.index.toU32(), @backingInt(anchor), sid, @tagName(sem.symbols.items[sid].kind), @backingInt(sem.symbols.items[sid].scope_id), @backingInt(callee), codegen.sourceSymbolId(callee), sym.canonical_module, sym.name, selected, selected[0], std.unicode.utf8ValidateSlice(selected), selected[0] >= 0x21 and selected[0] < 0x80, metadata.renames.get(sid) orelse "<none>", codegen.buf.items });
    for (sem.references) |reference| if (@backingInt(reference.symbol_id) == sid) std.debug.print("PM plain import alias source-row node={d} declaration={d} scope={d} flags={d}\n", .{ @backingInt(reference.node_index), @backingInt(reference.declaration_node_index), @backingInt(reference.scope_id), @as(u8, @bitCast(reference.flags)) });
    try std.testing.expectEqualStrings(selected, codegen.buf.items);
    // Exercise the metadata consumer, not only the lexical helper. The same
    // current source anchor/SID/read survives every malformed owned target.
    for ([_][]const u8{ "\xAA", "name.member", "class", "\\u0063lass" }) |invalid| {
        try linker.putConsumerImportLocal(sym.canonical_module, sym.name, invalid);
        var rejected = try linker.buildMetadataForAst(ast, module.index.toU32(), true, null, .cjs, true);
        defer rejected.deinit();
        try std.testing.expect(!rejected.renames.contains(sid));
        try std.testing.expectEqual(@as(?u32, sid), rejected.symbol_ids[@backingInt(callee)]);
        try std.testing.expectEqual(@as(?u32, sid), sem.symbol_ids[@backingInt(anchor)]);
        try linker.putConsumerImportLocal(sym.canonical_module, sym.name, selected);
        var restored = try linker.buildMetadataForAst(ast, module.index.toU32(), true, null, .cjs, true);
        defer restored.deinit();
        try std.testing.expectEqualStrings(selected, restored.renames.get(sid) orelse return error.MissingRestoredAliasRename);
    }
    std.debug.print("PM plain import alias actual-metadata-invalid-targets=4 restored=4 sameSID={d}\n", .{sid});
}

test "PM plain import alias member StringValue literal backslash retains key" {
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var linker = Linker.init(std.testing.allocator, &graph, .cjs);
    defer linker.deinit();
    // This is the StringValue containing a literal backslash, not the raw
    // spelling of an identifier escape. The competing decoded key is 9.
    try linker.putConsumerImportMember(0, "value", "holder", "\\u0061");
    const target = linker.getConsumerImportTarget(0, "value") orelse return error.MissingMemberTarget;
    try std.testing.expect(target.role == .namespace_member_expression);
    const script = try std.fmt.allocPrint(std.testing.allocator, "const holder={{\"\\\\u0061\":7,a:9}};console.log({s});", .{target.text});
    defer std.testing.allocator.free(script);
    const actual = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", script } });
    defer std.testing.allocator.free(actual.stdout);
    defer std.testing.allocator.free(actual.stderr);
    try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
    std.debug.print("PM plain import alias property StringValue literal-backslash expression={s} expected=7 actual={s}", .{ target.text, actual.stdout });
    try std.testing.expectEqualStrings("7\n", actual.stdout);
}

test "PM plain import alias property origins preserve StringValue keys" {
    const Case = struct { spelling: []const u8, origin: ConsumerPropertyOrigin, value: []const u8 };
    const cases = [_]Case{
        .{ .spelling = "\\u0061", .origin = .binding_spelling, .value = "a" },
        .{ .spelling = "\"\\u0061\"", .origin = .module_export_name, .value = "a" },
        .{ .spelling = "\"\\\\u0061\"", .origin = .module_export_name, .value = "\\u0061" },
        .{ .spelling = "\"\\\"quoted\\\"\"", .origin = .module_export_name, .value = "\"quoted\"" },
        .{ .spelling = "\"한글\"", .origin = .module_export_name, .value = "한글" },
        .{ .spelling = "한글", .origin = .module_export_name, .value = "한글" },
        .{ .spelling = "\\u{10400}", .origin = .binding_spelling, .value = "𐐀" },
        .{ .spelling = "\"\"", .origin = .module_export_name, .value = "" },
        .{ .spelling = "\"😀\"", .origin = .module_export_name, .value = "😀" },
        .{ .spelling = "\"a-b\"", .origin = .module_export_name, .value = "a-b" },
    };
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var linker = Linker.init(std.testing.allocator, &graph, .cjs);
    defer linker.deinit();
    for (cases) |case| {
        const value = try consumerImportPropertyValue(std.testing.allocator, case.spelling, case.origin);
        defer if (value.ptr != case.spelling.ptr) std.testing.allocator.free(value);
        try std.testing.expectEqualStrings(case.value, value);
        try linker.putConsumerImportMember(0, "value", "holder", value);
        const target = linker.getConsumerImportTarget(0, "value") orelse return error.MissingMemberTarget;
        try std.testing.expect(target.role == .namespace_member_expression);
        const key = try std.json.Stringify.valueAlloc(std.testing.allocator, case.value, .{});
        defer std.testing.allocator.free(key);
        const script = try std.fmt.allocPrint(std.testing.allocator, "const holder={{}};holder[{s}]=7;console.log({s});", .{ key, target.text });
        defer std.testing.allocator.free(script);
        const actual = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", script } });
        defer std.testing.allocator.free(actual.stdout);
        defer std.testing.allocator.free(actual.stderr);
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("7\n", actual.stdout);
    }
    std.debug.print("PM plain import alias property-origin-controls=10 native=10\n", .{});
}

test "PM plain import alias lexical validation rejects malformed names without expression inference" {
    const names = @import("../linking/identifier_name.zig");
    for ([_][]const u8{ "plain$1", "이름", "é", "𐐀", "a\u{0301}", "a\u{200c}", "a\u{200d}", "\\u0061", "a\\u0030", "\\u{10400}" }) |valid| {
        try std.testing.expect(try names.isBindingName(std.testing.allocator, valid, Linker.isReservedName));
    }
    for ([_][]const u8{ "", "\x00", "\xAA", "\xEC\x9D", "\xC0\xAF", "\xED\xA0\x80", "9name", "name.member", "name()", "name space", "bad-name", "😀", "\u{0301}name", "\\uD800", "\\u{110000}", "class", "\\u0063lass" }) |invalid| {
        try std.testing.expect(!try names.isBindingName(std.testing.allocator, invalid, Linker.isReservedName));
    }
}

test "PM plain import alias owned target roles reject invalid member inputs atomically" {
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var linker = Linker.init(std.testing.allocator, &graph, .cjs);
    defer linker.deinit();
    const original = try std.testing.allocator.dupe(u8, "owned");
    defer std.testing.allocator.free(original);
    try linker.putConsumerImportLocal(0, "value", original);
    const target = linker.getConsumerImportTarget(0, "value") orelse return error.MissingImportTarget;
    try std.testing.expect(target.role == .binding);
    try std.testing.expect(target.text.ptr != original.ptr);
    @memset(original, 0xaa);
    try std.testing.expectEqualStrings("owned", target.text);
    for ([_][]const u8{ "", "\xAA", "holder.field", "class", "\\u0063lass" }) |invalid| {
        try std.testing.expectError(error.InvalidConsumerImportMember, linker.putConsumerImportMember(0, "value", invalid, "key"));
        const restored = linker.getConsumerImportTarget(0, "value") orelse return error.MissingImportTarget;
        try std.testing.expect(restored.role == .binding and restored.text.ptr == target.text.ptr);
        try std.testing.expectEqualStrings("owned", restored.text);
    }
    try std.testing.expectError(error.InvalidConsumerImportMember, linker.putConsumerImportMember(0, "value", "holder", "\xAA"));
    try std.testing.expectEqualStrings("owned", linker.getConsumerImportLocal(0, "value").?);
    try linker.putConsumerImportMember(0, "value", "holder", "값");
    try std.testing.expect(linker.getConsumerImportTarget(0, "value").?.role == .namespace_member_expression);
    try std.testing.expectEqualStrings("holder.값", linker.getConsumerImportLocal(0, "value").?);
}
test "PM barrel import target actual source canonical selected export tuple" {
    const helper = @import("../../tests/test_helpers.zig");
    const fixture = @import("../../tests/scenarios/plain_import_alias_fixtures.zig").candidates[7];
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helper.writeFile(tmp.dir, "entry.mjs", fixture.entry);
    try helper.writeFile(tmp.dir, "dep.mjs", fixture.dep);
    try helper.writeFile(tmp.dir, "barrel.mjs", fixture.barrel.?);
    const path = try helper.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    graph.preserve_modules = true;
    try graph.build(std.testing.io, &.{path});
    var linker = Linker.init(std.testing.allocator, &graph, .cjs);
    defer linker.deinit();
    try linker.link();
    try linker.finalize(.{ .compute_renames = true, .compute_mangling = true });
    var cg = try chunk_mod.generatePreserveModulesChunks(std.testing.allocator, &graph, &.{path}, null, null);
    defer cg.deinit();
    linker.module_to_chunk = cg.module_to_chunk;
    defer linker.module_to_chunk = null;
    var entry: ?*const Module = null;
    var it = graph.modulesIterator();
    while (it.next()) |m| if (std.mem.eql(u8, m.path, path)) {
        entry = m;
        break;
    };
    const em = entry orelse return error.MissingBarrelEntry;
    try std.testing.expectEqual(@as(usize, 1), em.import_bindings.len);
    const source = em.import_bindings[0];
    const sid = source.local_symbol.semanticIndex() orelse return error.MissingBarrelSourceSID;
    const physical = em.import_records[source.import_record_index].resolved;
    const barrel = graph.getModule(physical) orelse return error.MissingPhysicalBarrel;
    const canonical = linker.resolveExportChain(physical, source.imported_name, 0) orelse return error.MissingBarrelCanonical;
    const provider = graph.getModule(canonical.module_index) orelse return error.MissingBarrelProvider;
    const eb = provider.findExportBinding(canonical.export_name) orelse return error.MissingBarrelProviderBinding;
    const provider_sid = provider.exportBindingSemanticIndex(eb.*) orelse return error.MissingBarrelProviderSID;
    const sym = chunk_mod.CrossChunkSym{ .canonical_module = canonical.module_index.toU32(), .name = canonical.export_name, .provider = try @import("../chunk/cross_chunk_export.zig").Provider.capture(&linker, canonical.module_index.toU32(), canonical.export_name, .ordinary_export) };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var natural: std.StringHashMapUnmanaged(void) = .empty;
    var aliases: std.ArrayList([]const u8) = .empty;
    const selected = try std.testing.allocator.dupe(u8, try deconflictedConsumerLocal(&linker, sym, try crossChunkBindingName(&linker, sym), linker.getCrossChunkGlobalName(sym.canonical_module, sym.name) != null, barrel.index.toU32(), a, &used, &natural, &aliases));
    defer std.testing.allocator.free(selected);
    const target = linker.getConsumerImportTarget(sym.canonical_module, sym.name) orelse return error.MissingBarrelSelected;
    var occupied: std.ArrayList([]const u8) = .empty;
    defer {
        for (occupied.items) |name| std.testing.allocator.free(name);
        occupied.deinit(std.testing.allocator);
    }
    try snapshotConsumerLocals(std.testing.allocator, &used, &occupied);
    used.clearRetainingCapacity();
    natural.clearRetainingCapacity();
    try linker.computeRenamesForModules(&.{barrel.index}, occupied.items);
    var owned: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (owned.items) |s| std.testing.allocator.free(s);
        owned.deinit(std.testing.allocator);
    }
    const entries = (try linker.buildFinalExports(true, barrel.index.toU32(), barrel.export_bindings, &owned)) orelse return error.MissingBarrelFinalExports;
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    std.debug.print("PM barrel record kind={s} symbolTag={s} symbolModule={d} localCheckedSID={?d} localAnchor={?d} recordIndex={?d} providerTag={s} providerModule={d}\n", .{ @tagName(barrel.export_bindings[0].kind), @tagName(std.meta.activeTag(barrel.export_bindings[0].symbol)), barrel.export_bindings[0].symbol.moduleIndex().toU32(), barrel.exportBindingSemanticIndex(barrel.export_bindings[0]), if (barrel.export_bindings[0].local_symbol_node) |n| @as(?u32, @backingInt(n)) else null, barrel.export_bindings[0].import_record_index, @tagName(std.meta.activeTag(eb.symbol)), eb.symbol.moduleIndex().toU32() });
    const output = try @import("entry_exports.zig").emitCjsEntryExports(std.testing.allocator, entries, .auto, null, "__defProp", false);
    defer std.testing.allocator.free(output);
    std.debug.print("PM barrel tuple sourceModule={d} sourceSID={d} sourceAnchor={?d} physical={d}/{s} canonical={d}/{s} providerSID={d} barrelSourceImports={d} barrelExportSID={?d} selected={s} role={s} finalLocal={s} output={s}\n", .{ em.index.toU32(), sid, if (source.local_symbol_node) |n| @as(?u32, @backingInt(n)) else null, physical.toU32(), source.imported_name, canonical.module_index.toU32(), canonical.export_name, provider_sid, barrel.import_bindings.len, barrel.export_bindings[0].symbol.semanticIndex(), selected, @tagName(target.role), entries[0].local, output });
    try std.testing.expectEqualStrings(selected, entries[0].local);
    const valid_handle = linker.ordinaryCanonicalImportTarget(canonical) orelse return error.MissingBarrelOrdinaryHandle;
    const valid_pair = Linker.NsExportPair{ .exported = "default", .local = "unused-fallback", .canonical_import = valid_handle };
    try std.testing.expectEqualStrings(selected, (try linker.selectedFinalImportLocal(barrel.index.toU32(), valid_pair)).?);
    var foreign_graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer foreign_graph.deinit();
    foreign_graph.preserve_modules = true;
    try foreign_graph.build(std.testing.io, &.{path});
    var foreign_linker = Linker.init(std.testing.allocator, &foreign_graph, .cjs);
    defer foreign_linker.deinit();
    try foreign_linker.link();
    try foreign_linker.finalize(.{ .compute_renames = true, .compute_mangling = true });
    const foreign_handle = foreign_linker.ordinaryCanonicalImportTarget(canonical) orelse return error.MissingForeignOrdinaryHandle;
    try std.testing.expect(@import("../symbol/symbol.zig").SymbolRef.eql(foreign_handle.provider_symbol, valid_handle.provider_symbol));
    var foreign_pair = valid_pair;
    foreign_pair.canonical_import = foreign_handle;
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), foreign_pair));
    var corrupt = valid_pair;
    corrupt.canonical_import.?.provider_symbol = source.local_symbol;
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), corrupt));
    corrupt = valid_pair;
    corrupt.canonical_import.?.canonical.module_index = barrel.index;
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), corrupt));
    corrupt = valid_pair;
    corrupt.canonical_import.?.canonical.export_name = "missing";
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), corrupt));
    corrupt = valid_pair;
    corrupt.canonical_import.?.canonical.synthetic_member = "member";
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), corrupt));
    // A default that lowering made has no such proof. The name in the other file is no variable here.
    corrupt = valid_pair;
    corrupt.canonical_import = null;
    try std.testing.expectEqualStrings(selected, (try linker.selectedFinalImportLocal(barrel.index.toU32(), corrupt)).?);
    corrupt = valid_pair;
    corrupt.canonical_import.?.provider_symbol = .invalid;
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), corrupt));
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(provider.index.toU32(), valid_pair));
    corrupt = valid_pair;
    corrupt.exported = "missing";
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), corrupt));
    try linker.putConsumerImportMember(sym.canonical_module, sym.name, "holder", "read");
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), valid_pair));
    try linker.putConsumerImportRequireMember(sym.canonical_module, sym.name, "readProvider", "default", "holder");
    try std.testing.expectEqualStrings("(0,(holder||readProvider())[\"default\"])", (try linker.selectedFinalImportLocal(barrel.index.toU32(), valid_pair)).?);
    try linker.putConsumerImportRequireDefault(sym.canonical_module, sym.name, "readDefault");
    try std.testing.expectEqualStrings("readDefault()", (try linker.selectedFinalImportLocal(barrel.index.toU32(), valid_pair)).?);
    try linker.putConsumerImportLocal(sym.canonical_module, sym.name, "invalid.member");
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), valid_pair));
    try linker.putConsumerImportLocal(sym.canonical_module, sym.name, selected);
    corrupt = valid_pair;
    corrupt.owned = true;
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), corrupt));
    corrupt = valid_pair;
    corrupt.cjs_interop = canonical;
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), corrupt));
    corrupt = valid_pair;
    corrupt.ns_target_mod = canonical.module_index.toU32();
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), corrupt));
    // The typed role remains authoritative even if its current text is a
    // valid lexical name. Grammar validation alone cannot replace it.
    const stored = linker.consumer_import_local.getPtr(sym.canonical_module).?.getPtr(sym.name).?;
    stored.role = .namespace_member_expression;
    try std.testing.expectEqual(@as(?[]const u8, null), try linker.selectedFinalImportLocal(barrel.index.toU32(), valid_pair));
    stored.role = .binding;
    try std.testing.expectEqualStrings(selected, (try linker.selectedFinalImportLocal(barrel.index.toU32(), valid_pair)).?);
    std.debug.print("PM barrel target hostile=14 restored=1 sourceSID={d} providerSID={d}\n", .{ sid, provider_sid });
}

test "PM barrel import target normalized reexport preserves source record provider roles" {
    const helper = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helper.writeFile(tmp.dir, "entry.mjs", "import Value,{Other}from'./dep.mjs';export{Value as default};export const own=3;");
    try helper.writeFile(tmp.dir, "dep.mjs", "export default class Provider{};export class Other{}");
    const path = try helper.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    graph.preserve_modules = true;
    try graph.build(std.testing.io, &.{path});
    var linker = Linker.init(std.testing.allocator, &graph, .cjs);
    defer linker.deinit();
    try linker.link();
    try linker.finalize(.{ .compute_renames = true, .compute_mangling = false });
    var it = graph.modulesIterator();
    var entry: ?*const Module = null;
    while (it.next()) |m| if (std.mem.eql(u8, m.path, path)) {
        entry = m;
        break;
    };
    const m = entry orelse return error.MissingLocalBarrel;
    const actual = m.findExportBinding("default") orelse return error.MissingLocalBarrelExport;
    std.debug.print("PM local setup kind={s} tag={s} module={d} sid={?d} node={?d} imports={d} sourceKind={s}\n", .{ @tagName(actual.kind), @tagName(std.meta.activeTag(actual.symbol)), actual.symbol.moduleIndex().toU32(), m.exportBindingSemanticIndex(actual.*), if (actual.local_symbol_node) |n| @as(?u32, @backingInt(n)) else null, m.import_bindings.len, if (m.exportBindingSemanticIndex(actual.*)) |id| @tagName(m.semantic.?.symbols.items[id].kind) else "none" });
    for (m.import_bindings) |ib| std.debug.print("PM local import tag={s} module={d} sid={?d} node={?d}\n", .{ @tagName(std.meta.activeTag(ib.local_symbol)), ib.local_symbol.moduleIndex().toU32(), ib.local_symbol.semanticIndex(), if (ib.local_symbol_node) |n| @as(?u32, @backingInt(n)) else null });
    try std.testing.expect(actual.kind == .re_export);
    // This normalized record is a redirect, not a second source declaration.
    // Its source export leaf retains the actual import SID; the output role
    // below must be carried by the canonical provider's independently owned SID.
    try std.testing.expect(actual.symbol == .alias);
    try std.testing.expect(actual.symbol.moduleIndex() == m.index);
    try std.testing.expectEqual(@as(?u32, null), m.exportBindingSemanticIndex(actual.*));
    const source_export_leaf = actual.local_symbol_node orelse return error.MissingBarrelSourceLeaf;
    const record_sid = m.semantic.?.symbol_ids[@backingInt(source_export_leaf)] orelse return error.MissingBarrelSourceSID;
    try std.testing.expect(m.semantic.?.symbols.items[record_sid].kind == .import_binding);
    try std.testing.expectEqual(@as(usize, 2), m.import_bindings.len);
    for (m.import_bindings) |binding| {
        const source_sid = binding.local_symbol.semanticIndex() orelse return error.MissingBarrelImportSID;
        try std.testing.expect(binding.local_symbol.moduleIndex() == m.index);
        try std.testing.expect(m.semantic.?.symbols.items[source_sid].kind == .import_binding);
        const source_anchor = binding.local_symbol_node orelse return error.MissingBarrelImportAnchor;
        try std.testing.expectEqual(@as(?u32, source_sid), m.semantic.?.symbol_ids[@backingInt(source_anchor)]);
    }
    var pairs: std.ArrayList(Linker.NsExportPair) = .empty;
    defer {
        for (pairs.items) |pair| if (pair.owned) std.testing.allocator.free(pair.local);
        pairs.deinit(std.testing.allocator);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(std.testing.allocator);
    var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer visited.deinit(std.testing.allocator);
    try linker.collectExportsRecursive(&pairs, &seen, &visited, m.index, 0);
    var forwarded = false;
    var local_unchanged = false;
    for (pairs.items) |pair| {
        if (std.mem.eql(u8, pair.exported, "default")) {
            const handle = pair.canonical_import orelse return error.MissingNormalizedBarrelHandle;
            try std.testing.expect(!pair.owned and pair.cjs_interop == null and pair.ns_target_mod == null);
            try std.testing.expect(handle.provider_symbol.moduleIndex() != m.index);
            try std.testing.expect(handle.provider_symbol.semanticIndex() != null);
            try std.testing.expect(@import("../symbol/symbol.zig").SymbolRef.eql(handle.provider_symbol, pair.binding_symbol));
            forwarded = true;
        }
        if (std.mem.eql(u8, pair.exported, "own")) {
            try std.testing.expect(pair.canonical_import == null);
            try std.testing.expect(@import("../symbol/symbol.zig").SymbolRef.eql(pair.binding_symbol, m.findExportBinding("own").?.symbol));
            local_unchanged = true;
        }
    }
    try std.testing.expect(forwarded and local_unchanged);
    const source_import = m.import_bindings[0];
    try std.testing.expectEqual(source_import.local_symbol.semanticIndex(), @as(?u32, record_sid));
    // Execute the unchanged normalized barrel through its actual namespace and
    // default import consumers. Textual export shape is not the value oracle.
    try helper.writeFile(tmp.dir, "probe.mjs", "import Value,{own}from'./entry.mjs';import * as ns from'./entry.mjs';const d=Object.getOwnPropertyDescriptor(ns,'default');console.log(JSON.stringify([typeof Value,Value===ns.default,own,d.enumerable,typeof d.get==='function'||d.value===Value]));");
    const native_path = try helper.absPath(&tmp, "probe.mjs");
    defer std.testing.allocator.free(native_path);
    const native = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", native_path } });
    defer std.testing.allocator.free(native.stdout);
    defer std.testing.allocator.free(native.stderr);
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    try std.testing.expectEqualStrings("[\"function\",true,3,true,true]\n", native.stdout);
    for ([_]bool{ false, true }) |minify| {
        var bundled = try helper.bundleEntry(std.testing.allocator, &tmp, "probe.mjs", .{ .platform = .node, .minify_identifiers = minify });
        defer bundled.deinit();
        try std.testing.expect(!bundled.result.hasErrors());
        try helper.writeFile(tmp.dir, "actual.cjs", bundled.code());
        const output_path = try helper.absPath(&tmp, "actual.cjs");
        defer std.testing.allocator.free(output_path);
        const execution = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", output_path } });
        defer std.testing.allocator.free(execution.stdout);
        defer std.testing.allocator.free(execution.stderr);
        if (execution.term != .exited or execution.term.exited != 0) std.debug.print("PM normalized runtime min={any}: {s}\n{s}\n", .{ minify, execution.stderr, bundled.code() });
        try std.testing.expect(execution.term == .exited and execution.term.exited == 0);
        try std.testing.expectEqualStrings(native.stdout, execution.stdout);
    }
    std.debug.print("PM barrel source imports=2 normalized-records=1 ordinary-provider=1 local-unchanged=1 native=1 writer=2\n", .{});
}

test "PM barrel import target excludes synthetic default namespace and CJS storage" {
    const helper = @import("../../tests/test_helpers.zig");
    const sources = [_]struct { source: []const u8, extension: []const u8, key: []const u8, ordinary: bool }{
        .{ .source = "export default function Named(){return 7}", .extension = "mjs", .key = "default", .ordinary = true },
        .{ .source = "export default function(){return 7}", .extension = "mjs", .key = "default", .ordinary = false },
        .{ .source = "const value=()=>7;export default value;", .extension = "mjs", .key = "default", .ordinary = false },
        .{ .source = "export*as ns from'./dep.mjs';", .extension = "mjs", .key = "ns", .ordinary = false },
        .{ .source = "module.exports=function(){return 7}", .extension = "cjs", .key = "default", .ordinary = false },
    };
    for (sources) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const filename = try std.fmt.allocPrint(std.testing.allocator, "entry.{s}", .{case.extension});
        defer std.testing.allocator.free(filename);
        try helper.writeFile(tmp.dir, filename, case.source);
        try helper.writeFile(tmp.dir, "dep.mjs", "export const read=7;");
        const path = try helper.absPath(&tmp, filename);
        defer std.testing.allocator.free(path);
        var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
            .inputs = @import("../../tests/test_helpers.zig").inputs,
        });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        try graph.build(std.testing.io, &.{path});
        var linker = Linker.init(std.testing.allocator, &graph, .cjs);
        defer linker.deinit();
        try linker.link();
        var it = graph.modulesIterator();
        var entry: ?*const Module = null;
        while (it.next()) |m| if (std.mem.eql(u8, m.path, path)) {
            entry = m;
            break;
        };
        const m = entry orelse return error.MissingBarrelStorageControl;
        const actual = linker.ordinaryCanonicalImportTarget(.{ .module_index = m.index, .export_name = case.key });
        try std.testing.expectEqual(case.ordinary, actual != null);
    }
    std.debug.print("PM barrel ordinary storage controls=5 syntheticDefaultNamespaceCJSExcluded=true\n", .{});
}

test "quoted ordinary cross chunk CJS writer preserves literal key role" {
    const cases = [_]struct { syntax: []const u8, expected: []const u8 }{
        .{ .syntax = "\"\\\\u0061\"", .expected = "exports[\"\\\\u0061\"] = known;\n" },
        .{ .syntax = "\"\\\"key\\\"\"", .expected = "exports[\"\\\"key\\\"\"] = known;\n" },
        .{ .syntax = "\"한글\"", .expected = "exports.한글 = known;\n" },
    };
    for (cases) |case| {
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(std.testing.allocator);
        try appendCjsExportBinding(std.testing.allocator, &output, case.syntax, case.syntax, "known", false, false);
        try std.testing.expectEqualStrings(case.expected, output.items);
    }
}

test "quoted ordinary consumer preserves no rename and rejects invalid override without name fallback" {
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "dep.mjs", "const value=7;export{value as \"한글\"};");
    const path = try helpers.absPath(&tmp, "dep.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{path});
    const module = graph.modules.at(0);
    const binding = module.export_bindings[0];
    var linker = Linker.init(std.testing.allocator, &graph, .cjs);
    defer linker.deinit();
    const symbol = chunk_mod.CrossChunkSym{ .canonical_module = module.index.toU32(), .name = binding.exported_name, .provider = try @import("../chunk/cross_chunk_export.zig").Provider.capture(&linker, module.index.toU32(), binding.exported_name, .ordinary_export) };
    try std.testing.expectEqualStrings("value", try crossChunkBindingName(&linker, symbol));
    const known = SymbolID.make(module.index, module.exportBindingSemanticIndex(binding).?);
    try linker.rename_table.put(std.testing.allocator, known, "\"not a binding\"");
    try std.testing.expectError(error.InvalidQuotedExportCanonical, crossChunkBindingName(&linker, symbol));
    try linker.rename_table.put(std.testing.allocator, known, "known_local");
    try std.testing.expectEqualStrings("known_local", try crossChunkBindingName(&linker, symbol));
}

test "cross chunk provider refuses unexported lexical names" {
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "provider.mjs", "const privateValue=41;export{privateValue as publicValue};");
    const path = try helpers.absPath(&tmp, "provider.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{path});
    const module = graph.modules.at(0);
    const binding = module.export_bindings[0];
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    const known = SymbolID.make(module.index, module.exportBindingSemanticIndex(binding).?);
    try linker.rename_table.put(std.testing.allocator, known, "actual_private");
    const selected = try cross_export.Provider.capture(&linker, module.index.toU32(), "publicValue", .ordinary_export);
    try std.testing.expectEqualStrings("actual_private", (try selected.localName(&linker)).?);
    // A public export key selects its carrier. An unrelated lexical spelling
    // must never discover the private declaration through a scope-name lookup.
    try std.testing.expectError(error.InvalidCrossChunkExport, cross_export.Provider.capture(&linker, module.index.toU32(), "privateValue", .ordinary_export));
}

test "cross chunk provider refuses a foreign graph with matching scalar IDs" {
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "provider.mjs", "export const value=7;");
    const path = try helpers.absPath(&tmp, "provider.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var foreign = ModuleGraph.init(std.testing.allocator, &cache);
    defer foreign.deinit();
    try graph.build(std.testing.io, &.{path});
    try foreign.build(std.testing.io, &.{path});
    const module = graph.modules.at(0);
    const other = foreign.modules.at(0);
    const binding = module.export_bindings[0];
    try std.testing.expect(module != other);
    try std.testing.expect(module.index == other.index);
    try std.testing.expect(binding.symbol.eql(other.export_bindings[0].symbol));
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    const known = SymbolID.make(module.index, module.exportBindingSemanticIndex(binding).?);
    try linker.rename_table.put(std.testing.allocator, known, "actual_owner");
    var selected = try cross_export.Provider.capture(&linker, module.index.toU32(), "value", .ordinary_export);
    try std.testing.expectEqualStrings("actual_owner", (try selected.localName(&linker)).?);
    var foreign_linker = Linker.init(std.testing.allocator, &foreign, .esm);
    defer foreign_linker.deinit();
    selected = try cross_export.Provider.capture(&foreign_linker, other.index.toU32(), "value", .ordinary_export);
    try std.testing.expectError(error.InvalidCrossChunkExport, selected.localName(&linker));
}

test "cross chunk provider preserves the original export specifier authority" {
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "provider.mjs", "const first=7,second=9;export{first as one,second as two};");
    const path = try helpers.absPath(&tmp, "provider.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{path});
    const module = graph.modules.at(0);
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    const one = @constCast(module.findExportBinding("one").?);
    const two = module.findExportBinding("two").?;
    const saved = one.*;
    defer one.* = saved;
    const selected = try cross_export.Provider.capture(&linker, module.index.toU32(), "one", .ordinary_export);
    try std.testing.expectEqualStrings("first", (try selected.localName(&linker)).?);
    one.local_symbol_node = two.local_symbol_node;
    one.symbol = two.symbol;
    try std.testing.expectError(error.InvalidCrossChunkExport, selected.localName(&linker));
    try std.testing.expectError(error.InvalidCrossChunkExport, cross_export.Provider.capture(&linker, module.index.toU32(), "one", .ordinary_export));
    one.source_specifier_node = two.source_specifier_node;
    try std.testing.expectError(error.InvalidCrossChunkExport, selected.localName(&linker));
    try std.testing.expectError(error.InvalidCrossChunkExport, cross_export.Provider.capture(&linker, module.index.toU32(), "one", .ordinary_export));
}

test "cross chunk namespace projection selects the actual import SID and source record" {
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "import*as other from'./other.mjs';import*as selected from'./selected.mjs';export{selected as ns};console.log(other.value);");
    try helpers.writeFile(tmp.dir, "other.mjs", "export const value=99;");
    try helpers.writeFile(tmp.dir, "selected.mjs", "export const value=7;");
    const path = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{path});
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    var it = graph.modulesIterator();
    var entry: ?*const Module = null;
    while (it.next()) |m| if (std.mem.eql(u8, m.path, path)) {
        entry = m;
        break;
    };
    const m = @constCast(entry orelse return error.MissingNamespaceProjectionControl);
    linker.populateImportSymbols();
    try std.testing.expectEqual(@as(usize, 2), m.import_bindings.len);
    const first = &m.import_bindings[0];
    const selected = &m.import_bindings[1];
    const target = m.import_records[selected.import_record_index].resolved;
    try std.testing.expect(!target.isNone());
    try std.testing.expectEqual(target, chunk_mod.nsReExportTarget(&graph, m.index, "ns").?);
    const provider = try cross_export.Provider.capture(&linker, m.index.toU32(), "ns", .ordinary_export);
    try provider.validate(&linker);
    const first_name = first.local_name;
    defer first.local_name = first_name;
    first.local_name = selected.local_name;
    try std.testing.expectEqual(target, chunk_mod.nsReExportTarget(&graph, m.index, "ns").?);
    const selected_record = selected.import_record_index;
    defer selected.import_record_index = selected_record;
    selected.import_record_index = first.import_record_index;
    try std.testing.expectEqual(@as(?ModuleIndex, null), chunk_mod.nsReExportTarget(&graph, m.index, "ns"));
    try std.testing.expectError(error.InvalidCrossChunkExport, cross_export.Provider.capture(&linker, m.index.toU32(), "ns", .ordinary_export));
}

test "cross chunk provider retains source birth authority through later edits" {
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "provider.mjs", "const first=7,second=99;export{first as value,second as other};");
    const path = try helpers.absPath(&tmp, "provider.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{path});
    const m = graph.modules.at(0);
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    const binding = @constCast(m.findExportBinding("value").?);
    const selected = try cross_export.Provider.capture(&linker, m.index.toU32(), "value", .ordinary_export);
    try std.testing.expectEqualStrings("first", (try selected.localName(&linker)).?);
    var copied_binding = binding.*;
    var forged = selected;
    forged.role.semantic.binding = &copied_binding;
    try std.testing.expectError(error.InvalidCrossChunkExport, forged.localName(&linker));
    const sem = &m.semantic.?;
    const owner_token = sem.owner_token;
    sem.owner_token = .unassigned;
    try std.testing.expectError(error.InvalidCrossChunkExport, selected.localName(&linker));
    sem.owner_token = owner_token;
    const spelling = binding.local_name;
    binding.local_name = "unrelated";
    try std.testing.expectError(error.InvalidCrossChunkExport, selected.localName(&linker));
    binding.local_name = spelling;
    const sid = binding.symbol.semanticIndex().?;
    const symbol = sem.symbols.items[sid];
    sem.symbols.items[sid].decl_flags.is_exported = !symbol.decl_flags.is_exported;
    try std.testing.expectError(error.InvalidCrossChunkExport, selected.localName(&linker));
    sem.symbols.items[sid] = symbol;
    const anchor = @backingInt(binding.local_symbol_node.?);
    const attached = sem.symbol_ids[anchor];
    @constCast(sem.symbol_ids)[anchor] = null;
    try std.testing.expectError(error.InvalidCrossChunkExport, selected.localName(&linker));
    @constCast(sem.symbol_ids)[anchor] = attached;
    // Ref/write counts may legitimately change; the same source binding stays
    // authoritative and its canonical output name remains identity-selected.
    sem.symbols.items[sid].reference_count += 1;
    sem.symbols.items[sid].write_count += 1;
    try std.testing.expectEqualStrings("first", (try selected.localName(&linker)).?);
    sem.symbols.items[sid] = symbol;
    const id = SymbolID.make(m.index, sid);
    try linker.rename_table.put(std.testing.allocator, id, "valid_output");
    try std.testing.expectEqualStrings("valid_output", (try selected.localName(&linker)).?);
    for ([_][]const u8{ "not a binding", "return" }) |invalid| {
        try linker.rename_table.put(std.testing.allocator, id, invalid);
        try std.testing.expectError(error.InvalidCrossChunkLocalName, selected.localName(&linker));
    }
}

test "cross chunk default snapshots cannot claim a lowered named declaration reference" {
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "provider.mjs", "let value=()=>7;export default value;");
    const path = try helpers.absPath(&tmp, "provider.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{path});
    const module = graph.modules.at(0);
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    const binding = @constCast(module.findExportBinding("default").?);
    const original = binding.*;
    defer binding.* = original;
    const selected = try cross_export.Provider.capture(&linker, module.index.toU32(), "default", .ordinary_export);
    try selected.validate(&linker);
    const wrapper = module.ast.?.getNode(binding.source_export_node.?);
    const operand = wrapper.data.unary.operand;
    const sid = module.semantic.?.symbol_ids[@backingInt(operand)].?;
    try std.testing.expect(sid != binding.symbol.semanticIndex().?);
    binding.symbol = @import("../symbol/symbol.zig").SymbolRef.makeSemantic(module.index, sid);
    binding.local_symbol_node = operand;
    binding.has_default_export_facade = false;
    try std.testing.expectError(error.InvalidCrossChunkExport, cross_export.Provider.capture(&linker, module.index.toU32(), "default", .ordinary_export));
}
test "shared namespace output consumer selects final alias by known output reference" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "provider.mjs", "export const a=3;export const b=7;");
    const path = try helpers.absPath(&tmp, "provider.mjs");
    defer a.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{path});
    var linker = Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    const module = graph.getModule(graph.path_to_module.get(path).?).?;
    const initial = try linker.ensureSharedNsVar(module.index);
    const reference = linker.sharedNamespaceOutputRef(module.index).?;
    const provider = try @import("../chunk/cross_chunk_export.zig").Provider.capture(&linker, module.index.toU32(), initial, .{ .shared_namespace = reference });
    const edge: chunk_mod.CrossChunkSym = .{ .canonical_module = module.index.toU32(), .name = initial, .provider = provider, .namespace_output = reference };
    try std.testing.expect(try linker.assignSharedNamespaceGlobalName(reference, "chosen_namespace_alias"));
    try std.testing.expect(linker.getCrossChunkGlobalName(module.index.toU32(), initial) == null);
    try std.testing.expectEqualStrings("chosen_namespace_alias", try crossChunkBindingName(&linker, edge));
    linker.clearCrossChunkGlobalNames();
    try std.testing.expectEqualStrings(initial, try crossChunkBindingName(&linker, edge));
    var detached = edge;
    detached.namespace_output = null;
    try std.testing.expectError(error.InvalidCrossChunkExport, crossChunkBindingName(&linker, detached));
    var missing = edge;
    missing.provider = null;
    try std.testing.expectError(error.MissingCrossChunkProvider, crossChunkBindingName(&linker, missing));
}

const PurityRedirect = enum { none, imported_name, resolved_source };

fn checkAliasedPurity(source: []const u8, expected_pure: bool, missing_import_sid: bool, redirect: PurityRedirect) !void {
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const entry_source = if (redirect == .resolved_source)
        "import{visible}from'./provider.mjs';import'./safe.mjs';const decoy=0;visible();"
    else
        "import{visible}from'./provider.mjs';const decoy=0;visible();";
    try helpers.writeFile(tmp.dir, "entry.mjs", entry_source);
    try helpers.writeFile(tmp.dir, "provider.mjs", source);
    if (redirect == .resolved_source) {
        try helpers.writeFile(tmp.dir, "safe.mjs", "/* @__NO_SIDE_EFFECTS__ */ function visible(){return 7}export{visible};");
    }
    const path = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{path});
    var linker = Linker.init(std.testing.allocator, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    linker.populateImportSymbols();
    var it = graph.modulesIterator();
    var entry: ?*const Module = null;
    while (it.next()) |m| if (std.mem.eql(u8, m.path, path)) {
        entry = m;
        break;
    };
    const m = @constCast(entry orelse return error.MissingPurityControl);
    const ast = &m.ast.?;
    const sem = &m.semantic.?;
    var saved_local: ?@import("../symbol/symbol.zig").SymbolRef = null;
    if (missing_import_sid) {
        const binding = for (m.import_bindings) |*candidate| {
            if (std.mem.eql(u8, candidate.local_name, "visible")) break candidate;
        } else return error.MissingPurityImportBinding;
        const exact_local = try m.checkedImportBindingSourceSymbol(binding.*);
        const local_sid = exact_local.semanticIndex() orelse return error.MissingPurityImportSymbol;
        const decoy_sid = sem.scope_maps[0].get("decoy") orelse return error.MissingPurityDecoy;
        try std.testing.expect(local_sid != decoy_sid);
        saved_local = binding.local_symbol;
        binding.local_symbol = .invalid;
        try @constCast(sem.scope_maps)[0].put(m.parse_arena.?.allocator(), "visible", decoy_sid);
    }
    if (redirect == .imported_name) {
        const binding = for (m.import_bindings) |*candidate| {
            if (std.mem.eql(u8, candidate.local_name, "visible")) break candidate;
        } else return error.MissingPurityImportBinding;
        if (binding.import_record_index >= m.import_records.len) return error.MissingPurityImportRecord;
        const source_module = linker.graph.getModule(m.import_records[binding.import_record_index].resolved) orelse return error.MissingPuritySource;
        const sibling = source_module.findExportBinding("safeSibling") orelse return error.MissingPuritySiblingExport;
        binding.imported_name = "safeSibling";
        binding.symbol = sibling.symbol;
    }
    if (redirect == .resolved_source) {
        const binding = for (m.import_bindings) |*candidate| {
            if (std.mem.eql(u8, candidate.local_name, "visible")) break candidate;
        } else return error.MissingPurityImportBinding;
        const safe_path = try helpers.absPath(&tmp, "safe.mjs");
        defer std.testing.allocator.free(safe_path);
        var modules = graph.modulesIterator();
        const safe = while (modules.next()) |candidate| {
            if (std.mem.eql(u8, candidate.path, safe_path)) break candidate;
        } else return error.MissingPuritySafeSource;
        if (binding.import_record_index >= m.import_records.len) return error.MissingPurityImportRecord;
        if (!binding.symbol.isValid()) return error.MissingPuritySourceSymbol;
        m.import_records[binding.import_record_index].resolved = safe.index;
    }
    var call_count: usize = 0;
    for (ast.nodes.items) |node| if (node.tag == .call_expression) {
        try std.testing.expect(ast.extra_data.items[node.data.extra + 3] & @import("../../../parser/ast.zig").CallFlags.is_pure == 0);
        call_count += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), call_count);
    std.testing.allocator.free(try @import("../tree_shaking/cross_module_purity.zig").mark(&linker, &graph, m, ast, sem.symbol_ids, std.testing.allocator));
    for (ast.nodes.items) |node| if (node.tag == .call_expression) {
        try std.testing.expectEqual(expected_pure, ast.extra_data.items[node.data.extra + 3] & @import("../../../parser/ast.zig").CallFlags.is_pure != 0);
    };
    if (missing_import_sid) {
        const binding = for (m.import_bindings) |*candidate| {
            if (std.mem.eql(u8, candidate.local_name, "visible")) break candidate;
        } else return error.MissingPurityImportBinding;
        try std.testing.expect(!binding.local_symbol.isValid());
        binding.local_symbol = saved_local.?;
    }
}

test "cross module purity cannot borrow a sibling binding through an export key" {
    try checkAliasedPurity("/* @__NO_SIDE_EFFECTS__ */ function visible(){}function actual(){console.log('side')}export{actual as visible};", false, false, .none);
}

test "cross module purity follows the actual aliased export binding" {
    try checkAliasedPurity("function visible(){console.log('side')}/* @__NO_SIDE_EFFECTS__ */ function actual(){return 7}export{actual as visible};", true, false, .none);
}

test "cross module purity uses the exact source anchor when the cached import SID is missing" {
    try checkAliasedPurity("function visible(){console.log('side')}/* @__NO_SIDE_EFFECTS__ */ function actual(){return 7}export{actual as visible};", true, true, .none);
}

test "cross module purity rejects a source-property redirect even when its cached foreign SID is poisoned" {
    try checkAliasedPurity("function visible(){console.log('side')}/* @__NO_SIDE_EFFECTS__ */ function safeSibling(){return 7}export{visible,safeSibling};", false, false, .imported_name);
}

test "cross module purity rejects a resolved-source redirect to a pure sibling module" {
    try checkAliasedPurity("function visible(){console.log('side')}export{visible};", false, false, .resolved_source);
}

test "PM ordinary import target rejects a replaced source export carrier" {
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "provider.mjs", "const first=7,second=99;export{first as value,second as other};");
    const path = try helpers.absPath(&tmp, "provider.mjs");
    defer std.testing.allocator.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{path});
    const module = graph.modules.at(0);
    var linker = Linker.init(std.testing.allocator, &graph, .cjs);
    defer linker.deinit();
    const canonical = @import("../linking/linker.zig").SymbolRef{ .module_index = module.index, .export_name = "value" };
    try std.testing.expect(linker.ordinaryCanonicalImportTarget(canonical) != null);
    const selected = @constCast(module.findExportBinding("value").?);
    const other = module.findExportBinding("other").?;
    const original = selected.*;
    defer selected.* = original;
    selected.symbol = other.symbol;
    selected.local_symbol_node = other.local_symbol_node;
    try std.testing.expect(linker.ordinaryCanonicalImportTarget(canonical) == null);
}

test "public entry default-only PM facade preserves scalar and internal namespace ownership" {
    const Bundler = @import("../../composition.zig").Bundler;
    const helpers = @import("../../tests/test_helpers.zig");
    const compat = @import("../../../transformer/compat.zig");
    const providers = [_][]const u8{
        "globalThis.facadeRuns=(globalThis.facadeRuns||0)+1;export default 42;",
        "globalThis.facadeRuns=(globalThis.facadeRuns||0)+1;export default null;",
        "globalThis.facadeRuns=(globalThis.facadeRuns||0)+1;export default Object.freeze(function read(){return 42});",
        "await Promise.resolve();globalThis.facadeRuns=(globalThis.facadeRuns||0)+1;export default 42;",
        "import './consumer.mjs';globalThis.facadeRuns=(globalThis.facadeRuns||0)+1;export default function read(){return 42};",
        "await Promise.resolve();globalThis.facadeRuns=(globalThis.facadeRuns||0)+1;export default 42;",
    };
    for (providers, 0..) |source, scenario| for ([_]compat.ESTarget{ .es5, .esnext }) |target| for ([_]bool{ false, true }) |minify| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "nested/provider.mjs", source);
        try helpers.writeFile(tmp.dir, "nested/consumer.mjs", if (scenario == 5)
            "export default async function load(){const namespace=await import('./provider.mjs');return [Object.keys(namespace).sort(),namespace.default]};"
        else
            "import value from './provider.mjs';export default function read(){return typeof value==='function'?value():value};");
        const provider = try helpers.absPath(&tmp, "nested/provider.mjs");
        defer std.testing.allocator.free(provider);
        const consumer = try helpers.absPath(&tmp, "nested/consumer.mjs");
        defer std.testing.allocator.free(consumer);
        const root = try helpers.absPath(&tmp, ".");
        defer std.testing.allocator.free(root);
        const provider_uri = try std.json.Stringify.valueAlloc(a, try std.fmt.allocPrint(a, "file://{s}", .{provider}), .{});
        const consumer_uri = try std.json.Stringify.valueAlloc(a, try std.fmt.allocPrint(a, "file://{s}", .{consumer}), .{});
        const observe = "console.log(JSON.stringify({kind:value===null?'null':typeof value,value:typeof value==='function'?value():value,frozen:typeof value==='function'?Object.isFrozen(value):null,consumer:await read(),runs:globalThis.facadeRuns}));";
        const native_script = try std.fmt.allocPrint(a, "const read=(await import({s})).default;const value=(await import({s})).default;{s}", .{ consumer_uri, provider_uri, observe });
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", native_script } });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        var bundler = Bundler.init(std.testing.allocator, .{
            .entry_points = &.{ consumer, provider },
            .platform = .react_native,
            .format = .cjs,
            .preserve_modules = true,
            .code_splitting = true,
            .preserve_modules_root = root,
            .unsupported = compat.fromESTarget(target),
            // Prove actual requested masks; the RN preset otherwise replaces
            // unsupported with the Hermes version-matrix feature mask.
            .rn_version_matrix = compat.fromESTarget(target),
            .minify_identifiers = minify,
            .minify_syntax = minify,
            .minify_whitespace = minify,
            .metafile = true,
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        var public_count: usize = 0;
        var provider_bodies: usize = 0;
        var consumer_bodies: usize = 0;
        for (result.outputs orelse return error.TestUnexpectedResult) |file| {
            try helpers.writeFile(tmp.dir, file.path, file.contents);
            if (file.public_entry_facade) |facade| {
                public_count += 1;
                try std.testing.expect(!facade.module_index.isNone());
                try std.testing.expect(!facade.implementation_chunk.isNone());
                try std.testing.expectEqual(@as(usize, 0), file.module_ids.len);
                try std.testing.expectEqual(@as(usize, 1), file.imports.len);
                try std.testing.expect(!std.mem.eql(u8, file.path, file.imports[0]));
            }
            for (file.module_ids) |id| {
                if (std.mem.eql(u8, id, provider)) provider_bodies += 1;
                if (std.mem.eql(u8, id, consumer)) consumer_bodies += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 2), public_count);
        try std.testing.expectEqual(@as(usize, 1), provider_bodies);
        try std.testing.expectEqual(@as(usize, 1), consumer_bodies);
        const metafile = result.metafile_json orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, metafile, "\"entryPoint\"") != null);
        const provider_output = try helpers.absPath(&tmp, "nested/provider.js");
        defer std.testing.allocator.free(provider_output);
        const consumer_output = try helpers.absPath(&tmp, "nested/consumer.js");
        defer std.testing.allocator.free(consumer_output);
        const quoted_provider = try std.json.Stringify.valueAlloc(a, provider_output, .{});
        const quoted_consumer = try std.json.Stringify.valueAlloc(a, consumer_output, .{});
        const actual_script = try std.fmt.allocPrint(a, "(async function(){{const read=await require({s});const value=await require({s});{s}}})().catch(function(error){{console.error(error);process.exitCode=1}});", .{ quoted_consumer, quoted_provider, observe });
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", actual_script } });
        if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, actual.stdout, native.stdout)) {
            std.debug.print("public default facade scenario={} target={s} minify={} native={s} actual={s} stderr={s}\n", .{ scenario, @tagName(target), minify, native.stdout, actual.stdout, actual.stderr });
            for (result.outputs.?) |file| std.debug.print("public default facade output {s}:\n{s}\n", .{ file.path, file.contents });
        }
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("", actual.stderr);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
    };
}

// Test-only inspection of the complete raw output program. Its dead lexical
// annotations intentionally make it a multi-statement program, unlike the
// single host-value expression accepted by Program.hostExportValue/emitValue.
const RawFacadeProgramCheck = struct {
    const Program = @import("compiler_output_program.zig").Program;
    const Kind = @import("../../../lexer/token.zig").Kind;

    fn node(program: *const Program, index: NodeIndex, tag: ast_mod.Node.Tag) !ast_mod.Node {
        try std.testing.expect(!index.isNone() and @backingInt(index) < program.ast.nodes.items.len);
        const value = program.ast.getNode(index);
        try std.testing.expectEqual(tag, value.tag);
        return value;
    }
    fn unparen(program: *const Program, index: NodeIndex) NodeIndex {
        var current = index;
        while (program.ast.getNode(current).tag == .parenthesized_expression)
            current = program.ast.getNode(current).data.unary.operand;
        return current;
    }
    fn zero(program: *const Program, index: NodeIndex) !void {
        const value = try node(program, index, .numeric_literal);
        try std.testing.expectEqualStrings("0", program.ast.getText(value.span));
    }
    fn global(program: *const Program, index: NodeIndex, name: []const u8) !void {
        const value = try node(program, index, .identifier_reference);
        try std.testing.expectEqualStrings(name, program.ast.identifierNameText(value));
        try std.testing.expect(@backingInt(index) < program.analysis.symbol_ids.items.len);
        try std.testing.expect(program.analysis.symbol_ids.items[@backingInt(index)] == null);
    }
    fn member(program: *const Program, index: NodeIndex, computed: bool) ![2]NodeIndex {
        const value = try node(program, index, if (computed) .computed_member_expression else .static_member_expression);
        try std.testing.expect(program.ast.hasExtra(value.data.extra, 2));
        try std.testing.expectEqual(@as(u32, 0), program.ast.readExtra(value.data.extra, 2));
        return .{ program.ast.readExtraNode(value.data.extra, 0), program.ast.readExtraNode(value.data.extra, 1) };
    }
    fn host(program: *const Program, index: NodeIndex) !void {
        const parts = try member(program, index, false);
        try global(program, parts[0], "module");
        const key = try node(program, parts[1], .identifier_reference);
        try std.testing.expectEqualStrings("exports", program.ast.identifierNameText(key));
    }
    fn string(program: *const Program, allocator: std.mem.Allocator, index: NodeIndex, expected: []const u8) !void {
        _ = try node(program, index, .string_literal);
        const value = (try program.ast.staticKeyName(allocator, index)) orelse return error.TestUnexpectedResult;
        defer allocator.free(value);
        try std.testing.expectEqualStrings(expected, value);
    }
    fn assignment(program: *const Program, index: NodeIndex) !ast_mod.Node {
        const value = try node(program, unparen(program, index), .assignment_expression);
        try std.testing.expectEqual(@as(u32, @backingInt(Kind.eq)), value.data.binary.flags);
        return value;
    }
    fn requireCall(program: *const Program, allocator: std.mem.Allocator, index: NodeIndex, expected: []const u8) !void {
        const call = try node(program, index, .call_expression);
        try std.testing.expect(program.ast.hasExtra(call.data.extra, 3));
        try std.testing.expectEqual(@as(u32, 0), program.ast.readExtra(call.data.extra, 3));
        try global(program, program.ast.readExtraNode(call.data.extra, 0), "require");
        try std.testing.expectEqual(@as(u32, 1), program.ast.readExtra(call.data.extra, 2));
        const start = program.ast.readExtra(call.data.extra, 1);
        try std.testing.expect(start < program.ast.extra_data.items.len);
        try string(program, allocator, @fromBackingInt(program.ast.extra_data.items[start]), expected);
    }
    fn run(program: *const Program, allocator: std.mem.Allocator, facade: PublicEntryFacade, raw: RawFacadeKeys) !void {
        try program.validate();
        const root = try node(program, program.root, .program);
        try std.testing.expectEqual(@as(usize, 1) + raw.public_keys.len + raw.external_reexports.len, @as(usize, root.data.list.len));
        var statements = program.ast.iterateExtraList(root.data.list);
        const first = try node(program, statements.next() orelse return error.TestUnexpectedResult, .expression_statement);
        const exported = try assignment(program, first.data.unary.operand);
        try host(program, exported.data.binary.left);
        const invoke = try node(program, exported.data.binary.right, .call_expression);
        try std.testing.expect(program.ast.hasExtra(invoke.data.extra, 3));
        try std.testing.expectEqual(@as(u32, 0), program.ast.readExtra(invoke.data.extra, 2));
        try std.testing.expectEqual(@as(u32, 0), program.ast.readExtra(invoke.data.extra, 3));
        const callee = try node(program, unparen(program, program.ast.readExtraNode(invoke.data.extra, 0)), .sequence_expression);
        try std.testing.expectEqual(@as(u32, 2), callee.data.list.len);
        var sequence = program.ast.iterateExtraList(callee.data.list);
        try zero(program, sequence.next() orelse return error.TestUnexpectedResult);
        const thunk = try member(program, sequence.next() orelse return error.TestUnexpectedResult, true);
        const relative = try computeRelativePath(allocator, std.fs.path.dirname(facade.public_path) orelse "", facade.implementation_path, "");
        defer allocator.free(relative);
        try requireCall(program, allocator, thunk[0], relative);
        try string(program, allocator, thunk[1], facade.init_key);
        for (0..raw.public_keys.len + raw.external_reexports.len) |index| {
            const statement = try node(program, statements.next() orelse return error.TestUnexpectedResult, .expression_statement);
            const dead = try node(program, statement.data.unary.operand, .logical_expression);
            try std.testing.expectEqual(@as(u32, @backingInt(Kind.amp2)), dead.data.binary.flags);
            try zero(program, dead.data.binary.left);
            const value = try assignment(program, dead.data.binary.right);
            if (index < raw.public_keys.len) {
                const property = try member(program, value.data.binary.left, true);
                try host(program, property[0]);
                try string(program, allocator, property[1], raw.public_keys[index]);
                try zero(program, value.data.binary.right);
            } else {
                try host(program, value.data.binary.left);
                try requireCall(program, allocator, value.data.binary.right, raw.external_reexports[index - raw.public_keys.len]);
            }
        }
        try std.testing.expect(statements.next() == null);
    }
};

fn checkPublicFacadeOutputAllocation(allocator: std.mem.Allocator, facade: PublicEntryFacade, owner: *const Module) !void {
    const output = try makePublicEntryFacadeOutput(allocator, facade, owner, facade.implementation_path, null);
    defer output.deinit(allocator);
    try std.testing.expectEqualStrings(facade.public_path, output.path);
    try std.testing.expectEqualStrings(owner.path, output.public_entry_facade.?.source_path);
    try std.testing.expectEqual(facade.module_index, output.public_entry_facade.?.module_index);
    try std.testing.expectEqual(facade.chunk_index, output.public_entry_facade.?.implementation_chunk);
    try std.testing.expectEqual(@as(usize, 0), output.module_ids.len);
    try std.testing.expectEqualStrings(facade.implementation_path, output.imports[0]);
    const raw_keys: []const []const u8 = switch (facade.projection) {
        .esm_default => &.{},
        .cjs_result => |raw| raw.public_keys,
    };
    try std.testing.expectEqual(raw_keys.len + 1, output.exports.len);
    try std.testing.expectEqualStrings("default", output.exports[0]);
    for (raw_keys, output.exports[1..]) |source_key, output_key| try std.testing.expectEqualStrings(source_key, output_key);
    const program = output.compiler_output_program orelse return error.MissingCompilerOutputProgram;
    switch (facade.projection) {
        .esm_default => {
            const value = try program.hostExportValue();
            try std.testing.expect(program.ast.getNode(value).tag == .call_expression);
        },
        .cjs_result => |raw| try RawFacadeProgramCheck.run(program, allocator, facade, raw),
    }
    const parameter_count: usize = switch (facade.projection) {
        .esm_default => 1,
        .cjs_result => 0,
    };
    try std.testing.expectEqual(parameter_count, program.locals.len);
    try std.testing.expectEqual(parameter_count, program.functions.len);
}

test "public entry facade owner rejects foreign roles and frees every artifact allocation" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "export default 42;");
    try helpers.writeFile(tmp.dir, "foreign.mjs", "export default 42;");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer a.free(entry);
    const foreign_path = try helpers.absPath(&tmp, "foreign.mjs");
    defer a.free(foreign_path);
    const entries = [_][]const u8{ entry, foreign_path };
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    // Use the real wrap-all and wrapper-symbol birth producers, never attach
    // guessed SymbolIds to a fabricated namespace/initializer.
    graph.dev_mode = true;
    try graph.build(std.testing.io, &entries);
    var linker = Linker.init(a, &graph, .cjs);
    defer linker.deinit();
    try linker.link();
    var chunks = try chunk_mod.generatePreserveModulesChunks(a, &graph, &entries, null, null);
    defer chunks.deinit();
    const owner = graph.findModuleByPath(entry) orelse return error.TestUnexpectedResult;
    const foreign = graph.findModuleByPath(foreign_path) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(WrapKind.esm, owner.wrap_kind);
    const init_identity = try owner.esmInitSymbol();
    const namespace_identity = try owner.esmNamespaceSymbol();
    const facade: PublicEntryFacade = .{
        .module_index = owner.index,
        .chunk_index = chunks.getModuleChunk(owner.index),
        .owner_token = owner.semantic.?.owner_token,
        .init_identity = init_identity,
        .projection = .{ .esm_default = .{
            .namespace_identity = namespace_identity,
            .namespace_key = try a.dupe(u8, try owner.esmWrapperName(namespace_identity, null)),
            .awaited = owner.in_async_cone,
        } },
        .init_key = try a.dupe(u8, try owner.esmWrapperName(init_identity, null)),
        .public_path = try a.dupe(u8, "nested/entry.js"),
        .implementation_path = try a.dupe(u8, "chunks/entry-body.js"),
    };
    defer facade.deinit(a);
    try std.testing.expect((try facade.checkedOwner(&graph, &chunks)) == owner);
    var poison = facade;
    poison.module_index = foreign.index;
    try std.testing.expectError(error.InvalidPublicEntryFacadeOwner, poison.checkedOwner(&graph, &chunks));
    poison = facade;
    poison.chunk_index = chunks.getModuleChunk(foreign.index);
    try std.testing.expectError(error.InvalidPublicEntryFacadeOwner, poison.checkedOwner(&graph, &chunks));
    poison = facade;
    poison.owner_token = foreign.semantic.?.owner_token;
    try std.testing.expectError(error.InvalidPublicEntryFacadeOwner, poison.checkedOwner(&graph, &chunks));
    poison = facade;
    poison.init_identity = namespace_identity;
    try std.testing.expectError(error.InvalidPublicEntryFacadeOwner, poison.checkedOwner(&graph, &chunks));
    poison = facade;
    poison.projection.esm_default.namespace_identity = init_identity;
    try std.testing.expectError(error.InvalidPublicEntryFacadeOwner, poison.checkedOwner(&graph, &chunks));
    poison = facade;
    poison.projection.esm_default.namespace_key = "foreign_namespace";
    try std.testing.expectError(error.InvalidPublicEntryFacadeOwner, poison.checkedOwner(&graph, &chunks));
    poison = facade;
    poison.projection.esm_default.awaited = !facade.isAwaited();
    try std.testing.expectError(error.InvalidPublicEntryFacadeOwner, poison.checkedOwner(&graph, &chunks));
    try checkPublicFacadeOutputAllocation(a, facade, owner);
    try std.testing.checkAllAllocationFailures(a, checkPublicFacadeOutputAllocation, .{ facade, owner });
    try std.testing.expect((try facade.checkedOwner(&graph, &chunks)) == owner);
}

test "public entry facade rejects implementation and public filename collisions" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    for ([_]bool{ false, true }) |public_collision| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "import './provider.mjs';globalThis.entryEffects=1;export default 42;");
        try helpers.writeFile(tmp.dir, "provider.mjs", "globalThis.providerEffects=1;export default 43;");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer a.free(entry);
        const provider = try helpers.absPath(&tmp, "provider.mjs");
        defer a.free(provider);
        const entries = [_][]const u8{ entry, provider };
        var bundler = @import("../../composition.zig").Bundler.init(a, .{
            .entry_points = &entries,
            .platform = .react_native,
            .format = .cjs,
            .preserve_modules = true,
            .code_splitting = true,
            .preserve_modules_root = std.fs.path.dirname(entry),
            .chunk_names = if (public_collision) "[name]" else "collision",
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(a);
        try std.testing.expect(result.hasErrors());
        for (result.getDiagnostics()) |diagnostic| {
            if (diagnostic.code != .output_path_collision) continue;
            try std.testing.expectEqualStrings("Add [hash] to --chunk-names.", diagnostic.suggestion.?);
            break;
        } else return error.MissingCollisionDiagnostic;
    }
}

test "public entry facade owns one cyclic bootstrap in either public entry order" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    const compat = @import("../../../transformer/compat.zig");
    for ([_]bool{ false, true }) |reverse| for ([_]bool{ false, true }) |minify| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "provider.mjs", "import './consumer.mjs';(globalThis.__zntcFacadeEvents4746||(globalThis.__zntcFacadeEvents4746=[])).push('provider');export default function readProvider(){return 42};");
        try helpers.writeFile(tmp.dir, "consumer.mjs", "import readProvider from './provider.mjs';(globalThis.__zntcFacadeEvents4746||(globalThis.__zntcFacadeEvents4746=[])).push('consumer');export default function readConsumer(){return readProvider()};");
        const provider = try helpers.absPath(&tmp, "provider.mjs");
        defer a.free(provider);
        const consumer = try helpers.absPath(&tmp, "consumer.mjs");
        defer a.free(consumer);
        const entries = if (reverse) [_][]const u8{ provider, consumer } else [_][]const u8{ consumer, provider };
        var native_code: std.ArrayListUnmanaged(u8) = .empty;
        var actual_code: std.ArrayListUnmanaged(u8) = .empty;
        try actual_code.appendSlice(scratch, "(async function(){");
        for (entries) |entry| {
            const name = if (std.mem.eql(u8, entry, provider)) "provider" else "consumer";
            const uri = try std.json.Stringify.valueAlloc(scratch, try std.fmt.allocPrint(scratch, "file://{s}", .{entry}), .{});
            try native_code.print(scratch, "const {s}=(await import({s})).default;", .{ name, uri });
            const output_path = try std.fmt.allocPrint(scratch, "{s}/{s}.js", .{ std.fs.path.dirname(entry).?, name });
            const quoted = try std.json.Stringify.valueAlloc(scratch, output_path, .{});
            try actual_code.print(scratch, "const {s}=await require({s});", .{ name, quoted });
        }
        const observe = "console.log(JSON.stringify([provider(),consumer(),globalThis.__zntcFacadeEvents4746]));";
        try native_code.appendSlice(scratch, observe);
        try actual_code.appendSlice(scratch, observe);
        try actual_code.appendSlice(scratch, "})().catch(function(error){console.error(error);process.exitCode=1});");
        const native = try std.process.run(scratch, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", native_code.items } });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        var bundler = @import("../../composition.zig").Bundler.init(a, .{
            .entry_points = &entries,
            .platform = .react_native,
            .format = .cjs,
            .preserve_modules = true,
            .code_splitting = true,
            .preserve_modules_root = std.fs.path.dirname(provider),
            .unsupported = compat.fromESTarget(.es5),
            .rn_version_matrix = compat.fromESTarget(.es5),
            .minify_identifiers = minify,
            .minify_syntax = minify,
            .minify_whitespace = minify,
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(a);
        try std.testing.expect(!result.hasErrors());
        for (result.outputs.?) |output| try helpers.writeFile(tmp.dir, output.path, output.contents);
        const actual = try std.process.run(scratch, std.testing.io, .{ .argv = &.{ "node", "-e", actual_code.items } });
        if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout))
            std.debug.print("public facade cycle reverse={} minify={} native={s} actual={s} stderr={s}\n", .{ reverse, minify, native.stdout, actual.stdout, actual.stderr });
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("", actual.stderr);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
    };
}

test "public entry facade guards a throwing initializer exactly once" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    const compat = @import("../../../transformer/compat.zig");
    for ([_]bool{ false, true }) |minify| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "export default 42;globalThis.effects=(globalThis.effects||0)+1;throw Error('expected entry failure');");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer a.free(entry);
        var bundler = @import("../../composition.zig").Bundler.init(a, .{
            .entry_points = &.{entry},
            .platform = .react_native,
            .format = .cjs,
            .preserve_modules = true,
            .code_splitting = true,
            .preserve_modules_root = std.fs.path.dirname(entry),
            .entry_error_guard = true,
            .unsupported = compat.fromESTarget(.es5),
            .rn_version_matrix = compat.fromESTarget(.es5),
            .minify_identifiers = minify,
            .minify_syntax = minify,
            .minify_whitespace = minify,
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(a);
        try std.testing.expect(!result.hasErrors());
        for (result.outputs.?) |output| try helpers.writeFile(tmp.dir, output.path, output.contents);
        const output_path = try helpers.absPath(&tmp, "entry.js");
        defer a.free(output_path);
        const quoted = try std.json.Stringify.valueAlloc(scratch, output_path, .{});
        const script = try std.fmt.allocPrint(scratch, "let reports=0;globalThis.ErrorUtils={{reportFatalError(error){{if(error.message!=='expected entry failure')throw error;reports++}}}};const first=require({s});const second=require({s});console.log(JSON.stringify([first,second,globalThis.effects,reports]));", .{ quoted, quoted });
        const actual = try std.process.run(scratch, std.testing.io, .{ .argv = &.{ "node", "-e", script } });
        if (actual.term != .exited or actual.term.exited != 0)
            std.debug.print("public facade guarded minify={} stderr={s}\n", .{ minify, actual.stderr });
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("", actual.stderr);
        try std.testing.expectEqualStrings("[42,42,1,1]\n", actual.stdout);
    }
}

test "public entry PM dynamic ESM selects exact namespace while raw CJS keeps its contract" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    const compat = @import("../../../transformer/compat.zig");
    for (0..6) |scenario| for ([_]bool{ false, true }) |minify| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const raw_cjs = scenario == 3;
        const provider_name = if (raw_cjs) "provider.cjs" else "provider.mjs";
        try helpers.writeFile(tmp.dir, provider_name, switch (scenario) {
            1 => "export const then=7;export default 42;",
            3 => "module.exports=42;",
            4 => "await Promise.resolve();throw Error('expected dependency');export default 42;",
            else => "export default 42;",
        });
        const source = try std.fmt.allocPrint(scratch, "{s}export default function load({s}){{return import('./{s}').then(function(namespace){{return {s};}})}};", .{
            if (scenario == 2) "const Promise={get tag(){globalThis.shadowReads=(globalThis.shadowReads||0)+1;return 7},resolve(){throw Error('used source Promise')}};" else "",
            if (scenario == 5) "require,module,Promise,__tlaReadyAll,__tlaNamespaceState,a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p,q,r,s,t,u,v,w,x,y,z" else "",
            provider_name,
            if (scenario == 5) "[namespace.default,[require,module,Promise,__tlaReadyAll,__tlaNamespaceState,a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p,q,r,s,t,u,v,w,x,y,z].reduce(function(sum,value){return sum+value},0)]" else if (raw_cjs) "[typeof namespace.default,namespace.default]" else if (scenario == 2) "[Object.keys(namespace).sort(),namespace.default,Promise.tag]" else "[Object.keys(namespace).sort(),namespace.default]",
        });
        try helpers.writeFile(tmp.dir, "consumer.mjs", source);
        const provider = try helpers.absPath(&tmp, provider_name);
        defer a.free(provider);
        const consumer = try helpers.absPath(&tmp, "consumer.mjs");
        defer a.free(consumer);
        const uri = try std.json.Stringify.valueAlloc(scratch, try std.fmt.allocPrint(scratch, "file://{s}", .{consumer}), .{});
        const observe = "let syncThrow=false,pending;try{pending=load.apply(null,Array(31).fill(7))}catch(error){syncThrow=true;pending=Promise.reject(error)}const value=await pending.then(function(result){return ['ok',result]},function(error){return ['error',error.message]});console.log(JSON.stringify([syncThrow,value,globalThis.shadowReads||0]));";
        const native_script = try std.fmt.allocPrint(scratch, "const load=(await import({s})).default;{s}", .{ uri, observe });
        const native = try std.process.run(scratch, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", native_script } });
        if (native.term != .exited or native.term.exited != 0) std.debug.print("dynamic native scenario={} stderr={s}\n", .{ scenario, native.stderr });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        const entries = [_][]const u8{ consumer, provider };
        var bundler = @import("../../composition.zig").Bundler.init(a, .{
            .entry_points = if (raw_cjs) entries[0..1] else &entries,
            .platform = .react_native,
            .format = .cjs,
            .preserve_modules = true,
            .code_splitting = true,
            .preserve_modules_root = std.fs.path.dirname(consumer),
            .unsupported = compat.fromESTarget(.es5),
            .rn_version_matrix = compat.fromESTarget(.es5),
            .minify_identifiers = minify,
            .minify_syntax = minify,
            .minify_whitespace = minify,
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(a);
        try std.testing.expect(!result.hasErrors());
        for (result.outputs.?) |output| try helpers.writeFile(tmp.dir, output.path, output.contents);
        const output_path = try helpers.absPath(&tmp, "consumer.js");
        defer a.free(output_path);
        const quoted = try std.json.Stringify.valueAlloc(scratch, output_path, .{});
        const actual_script = try std.fmt.allocPrint(scratch, "(async function(){{const load=await require({s});{s}}})().catch(function(error){{console.error(error);process.exitCode=1}});", .{ quoted, observe });
        const actual = try std.process.run(scratch, std.testing.io, .{ .argv = &.{ "node", "-e", actual_script } });
        if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout)) {
            std.debug.print("PM dynamic namespace scenario={} minify={} native={s} actual={s} stderr={s}\n", .{ scenario, minify, native.stdout, actual.stdout, actual.stderr });
            for (result.outputs.?) |output| std.debug.print("PM dynamic output {s}:\n{s}\n", .{ output.path, output.contents });
        }
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("", actual.stderr);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
    };
}

test "public entry PM native with and import attributes preserve their exact boundary" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    const cases = [_]struct { filename: []const u8, source: []const u8 }{
        .{ .filename = "consumer.cjs", .source = "module.exports=function load(){with({require:7,module:7,Promise:7,__tlaReadyAll:7,__tlaNamespaceState:7}){return import('./provider.mjs').then(function(namespace){return namespace.default})}};" },
        .{ .filename = "consumer.mjs", .source = "export default function load(require){const options={get with(){globalThis.optionReads=(globalThis.optionReads||0)+1;return {}}};return import('./provider.mjs',options).then(namespace=>[namespace.default,globalThis.optionReads,require])}" },
        .{ .filename = "consumer.mjs", .source = "export default function load(require){const options={get with(){globalThis.optionReads=(globalThis.optionReads||0)+1;return {type:'json'}}};return import('./provider.mjs',options).then(()=>['unexpected'],error=>[error.code,globalThis.optionReads,require])}" },
        .{ .filename = "consumer.mjs", .source = "export default function load(){const options={get with(){globalThis.optionReads=(globalThis.optionReads||0)+1;return {type:'json'}}};return import('./data.json',options).then(namespace=>[namespace.default.answer,globalThis.optionReads])}" },
    };
    for (cases, 0..) |case, index| for ([_]bool{ false, true }) |minify| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "provider.mjs", "export default 42;");
        if (index == 3) try helpers.writeFile(tmp.dir, "data.json", "{\"answer\":42}");
        try helpers.writeFile(tmp.dir, case.filename, case.source);
        const entry = try helpers.absPath(&tmp, case.filename);
        defer a.free(entry);
        const uri = try std.json.Stringify.valueAlloc(scratch, try std.fmt.allocPrint(scratch, "file://{s}", .{entry}), .{});
        const native_script = try std.fmt.allocPrint(scratch, "const load=(await import({s})).default;console.log(JSON.stringify(await load(7)));", .{uri});
        const native = try std.process.run(scratch, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", native_script } });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        var bundler = @import("../../composition.zig").Bundler.init(a, .{
            .entry_points = &.{entry},
            .platform = .react_native,
            .rn_version_matrix = @import("../../../transformer/compat.zig").fromESTarget(.esnext),
            .entry_error_guard = false,
            .format = .cjs,
            .preserve_modules = true,
            .code_splitting = true,
            .preserve_modules_root = std.fs.path.dirname(entry),
            .minify_identifiers = minify,
            .minify_syntax = minify,
            .minify_whitespace = minify,
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(a);
        try std.testing.expect(!result.hasErrors());
        var snippets: usize = 0;
        for (result.outputs.?) |output| {
            try helpers.writeFile(tmp.dir, output.path, output.contents);
            for (output.compiler_output_snippets) |program| {
                try program.validate();
                try std.testing.expectEqual(@as(usize, 1), program.locals.len);
                try std.testing.expectEqual(@as(usize, 2), program.functions.len);
                snippets += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, if (index == 3) 0 else 1), snippets);
        const output_path = try helpers.absPath(&tmp, "consumer.js");
        defer a.free(output_path);
        const quoted = try std.json.Stringify.valueAlloc(scratch, output_path, .{});
        const script = try std.fmt.allocPrint(scratch, "(async()=>console.log(JSON.stringify(await require({s})(7))))().catch(error=>{{console.error(error);process.exitCode=1}});", .{quoted});
        const actual = try std.process.run(scratch, std.testing.io, .{ .argv = &.{ "node", "-e", script } });
        if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout)) {
            std.debug.print("PM native boundary index={} minify={} native={s} actual={s} stderr={s}\n", .{ index, minify, native.stdout, actual.stdout, actual.stderr });
            for (result.outputs.?) |output| std.debug.print("PM native boundary output {s}:\n{s}\n", .{ output.path, output.contents });
        }
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
        try std.testing.expectEqualStrings("", actual.stderr);
    };
}

test "public entry raw CJS facade preserves source values lexical keys and internal transport across all modes" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    const compat = @import("../../../transformer/compat.zig");
    const OutputExports = @import("../types.zig").OutputExports;
    const sources = [_][]const u8{
        "globalThis.__rawProviderEvaluations4746=(globalThis.__rawProviderEvaluations4746||0)+1;module.exports=42;",
        "globalThis.__rawProviderEvaluations4746=(globalThis.__rawProviderEvaluations4746||0)+1;module.exports=null;",
        "globalThis.__rawProviderEvaluations4746=(globalThis.__rawProviderEvaluations4746||0)+1;module.exports=Object.freeze(function answer(){return 42});",
        "globalThis.__rawProviderEvaluations4746=(globalThis.__rawProviderEvaluations4746||0)+1;exports.answer=42;exports.update=function(){exports.answer=43};",
        "globalThis.__rawProviderEvaluations4746=(globalThis.__rawProviderEvaluations4746||0)+1;Object.defineProperty(exports,'answer',{value:42,enumerable:true,configurable:false});",
        "globalThis.__rawProviderEvaluations4746=(globalThis.__rawProviderEvaluations4746||0)+1;var answer=42;Object.defineProperty(exports,'answer',{get:function(){return answer},enumerable:true});exports.update=function(){answer=43};",
        "globalThis.__rawProviderEvaluations4746=(globalThis.__rawProviderEvaluations4746||0)+1;Object.defineProperty(exports,'__proto__',{value:42,enumerable:true});Object.defineProperty(exports,'__esModule',{value:7,enumerable:true});exports.answer=42;",
        "globalThis.__rawProviderEvaluations4746=(globalThis.__rawProviderEvaluations4746||0)+1;module.exports={answer:42,[\"__proto__\"]:42,__esModule:7};",
        "globalThis.__rawProviderEvaluations4746=(globalThis.__rawProviderEvaluations4746||0)+1;module.exports=Object.freeze({answer:42});",
        "globalThis.__rawProviderEvaluations4746=(globalThis.__rawProviderEvaluations4746||0)+1;module.exports=Object.freeze([40,2]);",
    };
    const consumer_source = "module.exports=function load(){return import('./provider.cjs').then(function(namespace){const value=namespace.default;return [typeof value,value===null,typeof value==='function'?value():value&&value.answer===42?42:value,globalThis.__rawProviderEvaluations4746]})};";
    const observer = "import{createRequire}from'node:module';import{pathToFileURL}from'node:url';const require=createRequire(import.meta.url);function describe(value){const boxed=Object(value);return {type:typeof value,isNull:value===null,frozen:Object.isFrozen(value),call:typeof value==='function'?value():null,keys:Object.keys(boxed).sort(),arrayValues:Array.isArray(value)?Array.from(value):null,answer:boxed.answer===undefined?null:boxed.answer,protoOwn:Object.hasOwn(boxed,'__proto__'),protoValue:Object.hasOwn(boxed,'__proto__')?boxed.__proto__:null,markerOwn:Object.hasOwn(boxed,'__esModule'),markerValue:Object.hasOwn(boxed,'__esModule')?boxed.__esModule:null}};const value=require(process.argv[2]);const namespace=await import(pathToFileURL(process.argv[2]).href);const before=describe(value);if(typeof value?.update==='function')value.update();const after=describe(value);const load=require(process.argv[3]);const dynamic=await load();console.log(JSON.stringify({before,after,namespaceKeys:Object.keys(namespace).sort(),namespaceAnswer:namespace.answer??null,same:namespace.default===value,effects:globalThis.__rawProviderEvaluations4746,dynamic}));";
    for (sources, 0..) |source, scenario| for ([_]OutputExports{ .auto, .named, .default_, .none }) |mode| for ([_]bool{ false, true }) |minify| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "provider.cjs", source);
        try helpers.writeFile(tmp.dir, "consumer.cjs", consumer_source);
        try helpers.writeFile(tmp.dir, "observe.mjs", observer);
        const provider = try helpers.absPath(&tmp, "provider.cjs");
        defer a.free(provider);
        const consumer = try helpers.absPath(&tmp, "consumer.cjs");
        defer a.free(consumer);
        const observer_path = try helpers.absPath(&tmp, "observe.mjs");
        defer a.free(observer_path);
        const root = try helpers.absPath(&tmp, ".");
        defer a.free(root);
        const native = try std.process.run(scratch, std.testing.io, .{ .argv = &.{ "node", observer_path, provider, consumer } });
        if (native.term != .exited or native.term.exited != 0) std.debug.print("raw facade source scenario={} stderr={s}\n", .{ scenario, native.stderr });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        var bundler = @import("../../composition.zig").Bundler.init(a, .{
            .entry_points = &.{ consumer, provider },
            .platform = .react_native,
            .format = .cjs,
            .output_exports = mode,
            .preserve_modules = true,
            .code_splitting = true,
            .preserve_modules_root = root,
            .unsupported = compat.fromESTarget(.esnext),
            .rn_version_matrix = compat.fromESTarget(.esnext),
            .entry_error_guard = false,
            .minify_identifiers = minify,
            .minify_syntax = minify,
            .minify_whitespace = minify,
            .metafile = true,
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(a);
        try std.testing.expect(!result.hasErrors());
        var public_artifacts: usize = 0;
        var provider_bodies: usize = 0;
        for (result.outputs orelse return error.TestUnexpectedResult) |output| {
            try helpers.writeFile(tmp.dir, output.path, output.contents);
            if (output.public_entry_facade) |proof| {
                try std.testing.expect(output.module_ids.len == 0);
                try std.testing.expect(output.compiler_output_program != null);
                if (std.mem.eql(u8, proof.source_path, provider) or std.mem.eql(u8, proof.source_path, consumer)) public_artifacts += 1;
            }
            for (output.module_ids) |id| if (std.mem.eql(u8, id, provider)) {
                provider_bodies += 1;
            };
        }
        try std.testing.expectEqual(@as(usize, 2), public_artifacts);
        try std.testing.expectEqual(@as(usize, 1), provider_bodies);
        const actual_provider = try helpers.absPath(&tmp, "provider.js");
        defer a.free(actual_provider);
        const actual_consumer = try helpers.absPath(&tmp, "consumer.js");
        defer a.free(actual_consumer);
        const actual = try std.process.run(scratch, std.testing.io, .{ .argv = &.{ "node", observer_path, actual_provider, actual_consumer } });
        if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout)) {
            std.debug.print("raw facade scenario={} mode={s} minify={} native={s} actual={s} stderr={s}\n", .{ scenario, @tagName(mode), minify, native.stdout, actual.stdout, actual.stderr });
            for (result.outputs.?) |output| std.debug.print("raw facade output {s}:\n{s}\n", .{ output.path, output.contents });
        }
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("", actual.stderr);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
    };
}

test "public entry raw CJS facade validates its actual wrapper owner and projection before allocation" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.cjs", "exports.answer=42;Object.defineProperty(exports,'__proto__',{value:7,enumerable:true});");
    try helpers.writeFile(tmp.dir, "foreign.cjs", "exports.answer=99;");
    const entry = try helpers.absPath(&tmp, "entry.cjs");
    defer a.free(entry);
    const foreign_path = try helpers.absPath(&tmp, "foreign.cjs");
    defer a.free(foreign_path);
    const entries = [_][]const u8{ entry, foreign_path };
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    graph.dev_mode = true;
    graph.preserve_modules = true;
    try graph.build(std.testing.io, &entries);
    var linker = Linker.init(a, &graph, .cjs);
    defer linker.deinit();
    try linker.link();
    var chunks = try chunk_mod.generatePreserveModulesChunks(a, &graph, &entries, null, null);
    defer chunks.deinit();
    const owner = graph.findModuleByPath(entry) orelse return error.TestUnexpectedResult;
    const foreign = graph.findModuleByPath(foreign_path) orelse return error.TestUnexpectedResult;
    const require_id = owner.require_symbol orelse return error.TestUnexpectedResult;
    const facade: PublicEntryFacade = .{
        .module_index = owner.index,
        .chunk_index = chunks.getModuleChunk(owner.index),
        .owner_token = owner.semantic.?.owner_token,
        .init_identity = SymbolID.make(owner.index, @backingInt(require_id)),
        .init_key = try a.dupe(u8, owner.getRequireName(null) orelse return error.TestUnexpectedResult),
        .public_path = try a.dupe(u8, "entry.js"),
        .implementation_path = try a.dupe(u8, "chunks/entry-body.js"),
        .projection = .{ .cjs_result = try collectRawFacadeKeys(a, &graph, owner.index) },
    };
    defer facade.deinit(a);
    try std.testing.expect((try facade.checkedOwner(&graph, &chunks)) == owner);
    try std.testing.expectEqual(@as(usize, 2), facade.projection.cjs_result.public_keys.len);
    var poison = facade;
    poison.init_identity = SymbolID.make(foreign.index, @backingInt(foreign.require_symbol.?));
    try std.testing.expectError(error.InvalidPublicEntryFacadeOwner, poison.checkedOwner(&graph, &chunks));
    poison = facade;
    poison.init_key = foreign.getRequireName(null).?;
    try std.testing.expectError(error.InvalidPublicEntryFacadeOwner, poison.checkedOwner(&graph, &chunks));
    poison = facade;
    poison.owner_token = foreign.semantic.?.owner_token;
    try std.testing.expectError(error.InvalidPublicEntryFacadeOwner, poison.checkedOwner(&graph, &chunks));
    poison = facade;
    poison.projection.cjs_result.public_keys = &.{"unrelated"};
    try std.testing.expectError(error.InvalidPublicEntryFacadeOwner, poison.checkedOwner(&graph, &chunks));
    poison = facade;
    poison.projection.cjs_result.external_reexports = &.{"node:fs"};
    try std.testing.expectError(error.InvalidPublicEntryFacadeOwner, poison.checkedOwner(&graph, &chunks));
    try checkPublicFacadeOutputAllocation(a, facade, owner);
    try std.testing.checkAllAllocationFailures(a, checkPublicFacadeOutputAllocation, .{ facade, owner });
    try std.testing.expect((try facade.checkedOwner(&graph, &chunks)) == owner);
}

test "public entry raw CJS facade retains cycle ordering and direct throw retry ownership" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    const compat = @import("../../../transformer/compat.zig");
    for ([_]bool{ false, true }) |throwing| for ([_]bool{ false, true }) |minify| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "provider.cjs", if (throwing)
            "globalThis.rawRuns=(globalThis.rawRuns||0)+1;throw Error('expected raw throw');"
        else
            "exports.before=40;const peer=require('./consumer.cjs');exports.answer=peer.read()+2;");
        try helpers.writeFile(tmp.dir, "consumer.cjs", if (throwing)
            "module.exports=7;"
        else
            "const provider=require('./provider.cjs');exports.read=function(){return provider.before};");
        const provider = try helpers.absPath(&tmp, "provider.cjs");
        defer a.free(provider);
        const consumer = try helpers.absPath(&tmp, "consumer.cjs");
        defer a.free(consumer);
        const root = try helpers.absPath(&tmp, ".");
        defer a.free(root);
        const quoted_source = try std.json.Stringify.valueAlloc(scratch, provider, .{});
        const observe = if (throwing)
            "globalThis.ErrorUtils={reportFatalError(){globalThis.swallowed=(globalThis.swallowed||0)+1}};let failures=[];for(let count=0;count<2;count++){try{require(PATH)}catch(error){failures.push(error.message)}}console.log(JSON.stringify([failures,globalThis.rawRuns,globalThis.swallowed||0]));"
        else
            "console.log(JSON.stringify(require(PATH).answer));";
        const source_script = try std.mem.replaceOwned(u8, scratch, observe, "PATH", quoted_source);
        const native = try std.process.run(scratch, std.testing.io, .{ .argv = &.{ "node", "-e", source_script } });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        var bundler = @import("../../composition.zig").Bundler.init(a, .{
            .entry_points = &.{ provider, consumer },
            .platform = .react_native,
            .format = .cjs,
            .preserve_modules = true,
            .code_splitting = true,
            .preserve_modules_root = root,
            .unsupported = compat.fromESTarget(.es5),
            .rn_version_matrix = compat.fromESTarget(.es5),
            .entry_error_guard = true,
            .minify_identifiers = minify,
            .minify_syntax = minify,
            .minify_whitespace = minify,
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(a);
        try std.testing.expect(!result.hasErrors());
        for (result.outputs orelse return error.TestUnexpectedResult) |output| try helpers.writeFile(tmp.dir, output.path, output.contents);
        const target = try helpers.absPath(&tmp, "provider.js");
        defer a.free(target);
        const quoted_target = try std.json.Stringify.valueAlloc(scratch, target, .{});
        const actual_script = try std.mem.replaceOwned(u8, scratch, observe, "PATH", quoted_target);
        const actual = try std.process.run(scratch, std.testing.io, .{ .argv = &.{ "node", "-e", actual_script } });
        if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout)) {
            std.debug.print("raw CJS bootstrap throwing={} minify={} native={s} actual={s} stderr={s}\n", .{ throwing, minify, native.stdout, actual.stdout, actual.stderr });
            for (result.outputs.?) |output| std.debug.print("raw CJS bootstrap output {s}:\n{s}\n", .{ output.path, output.contents });
        }
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
    };
}
