//! Runtime helper emission policy for bundle and chunk outputs.

const std = @import("std");
const rt = @import("runtime/runtime_helpers.zig");
const Module = @import("../graph/module.zig").Module;
const ModuleIndex = @import("../types.zig").ModuleIndex;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const Chunk = @import("../chunk/chunk.zig").Chunk;
const linker_mod = @import("../linking/linker.zig");
const Linker = linker_mod.Linker;
const rt_names = @import("../../../runtime_helper_names.zig");
const RuntimeHelpers = @import("../../../transformer/runtime_helper_bits.zig").RuntimeHelpers;
const parent = @import("emitter.zig");
const chunks = @import("chunks.zig");
const EmitOptions = parent.EmitOptions;

/// The initial candidate is disconnected. Only included live use-sites add
/// dependency edges and exact declaration seeds after ordinary tree-shaking.
/// Candidate-only demand from actual async provider export records. Final
/// output demand is checked again against FinalExportEntries at the writer.
pub fn asyncReadyMarkerCandidate(graph: *const ModuleGraph, module: *const Module) !bool {
    if (!graph.transform_options_base.tla_entry_exports_awaited) return false;
    if (!module.uses_top_level_await and !module.in_async_cone and module.tla_iife_stmt == null) return false;
    var has_default = false;
    for (module.export_bindings) |binding| {
        const keys = @import("../symbol/public_export_key.zig");
        const key = if (binding.public_key_literal) |literal|
            try keys.fromLiteralSyntax(graph.allocator, literal)
        else
            try keys.fromSyntax(graph.allocator, binding.exported_name);
        defer key.deinit(graph.allocator);
        if (std.mem.eql(u8, key.text, "__esModule")) return false;
        if (std.mem.eql(u8, key.text, "default")) has_default = true;
    }
    return has_default;
}

/// Constructor-owned runtime modules publish their internal named ABI even
/// when the user's library entry requests a scalar or no public result.
pub fn pmInternalNamedProvider(graph: *const ModuleGraph, module: *const Module) !bool {
    if (!graph.preserve_modules) return false;
    const constructor = module.runtime_helper_constructor orelse return false;
    if (graph.getModule(module.index) != module or module.codegen_output_owner == .unassigned or
        !@import("../../../runtime_helper_modules.zig").matchesModuleConstructor(constructor, graph.helper_plugin_opts, module.source))
        return error.InvalidRuntimeHelperExportProvider;
    return true;
}

/// Public ESM-backed named namespaces need own live properties even when
/// there is no import interop or async wrapper in the output.
pub fn cjsEntryDescriptorCandidate(graph: *const ModuleGraph, module: *const Module, format: @import("../types.zig").Format, mode: @import("../types.zig").OutputExports) !bool {
    // Registry factories also publish this compiler provider as named CJS,
    // irrespective of their IIFE/UMD/AMD outer library format.
    // The compiler readiness provider is its own named CJS output even when
    // it is not a user entry and the user requested a scalar/no public export.
    // Use its captured producer tuple, never its generated helper spelling.
    if (format == .cjs or format.isWrappedFormat()) if (graph.tla_readiness_all) |known| {
        if (module.index == known.module_index) {
            if (graph.getModule(known.module_index) != module) return error.InvalidTlaReadinessHelper;
            const semantic = module.semantic orelse return error.InvalidTlaReadinessHelper;
            const origin = module.runtime_helper_source orelse return error.InvalidTlaReadinessHelper;
            if (origin.catalog != .readiness_all or
                !@import("../../../runtime_helper_modules.zig").matchesConstructedSource(origin, graph.helper_plugin_opts, module.source))
                return error.InvalidTlaReadinessHelper;
            if (known.owner_token == .unassigned) return error.InvalidTlaReadinessHelper;
            if (semantic.owner_token != known.owner_token) return error.InvalidTlaReadinessHelper;
            if (known.export_index >= module.export_bindings.len) return error.InvalidTlaReadinessHelper;
            if (@backingInt(known.symbol_id) >= semantic.symbols.items.len) return error.InvalidTlaReadinessHelper;
            const binding = module.export_bindings[known.export_index];
            if (module.exportBindingSemanticIndex(binding) != @as(?u32, @backingInt(known.symbol_id))) return error.InvalidTlaReadinessHelper;
            if (semantic.symbols.items[@backingInt(known.symbol_id)].kind != .function_decl) return error.InvalidTlaReadinessHelper;
            if (!std.mem.eql(u8, binding.exported_name, "__tlaReadyAll")) return error.InvalidTlaReadinessHelper;
            if (module.wrap_kind != .none) return error.InvalidTlaReadinessHelper;
            return true;
        }
    };
    if (format == .cjs) {
        if (try pmInternalNamedProvider(graph, module)) return true;
        if (graph.pm_default_builtin) |known| {
            if (module.index == known.module_index) {
                const actual = try @import("runtime/pm_default_builtin.zig").exact(graph);
                if (graph.getModule(actual.module) != module) return error.InvalidPmDefaultBuiltin;
                return true;
            }
        }
        // Hoisted named functions can be minified before cyclic evaluation too.
        // Keep the descriptor intrinsic ready for their instantiation-time names.
        if (graph.preserve_modules and mode != .none and module.wrap_kind == .none and
            graph.transform_options_base.keep_names)
            return true;
    }
    if (format != .cjs or mode == .none or mode == .default_ or module.wrap_kind == .cjs or
        (!module.is_entry_point and !graph.preserve_modules) or module.export_bindings.len == 0) return false;
    return hasNamedOutput(graph, module, mode);
}

fn hasNamedOutput(graph: *const ModuleGraph, module: *const Module, mode: @import("../types.zig").OutputExports) !bool {
    if (mode == .none or mode == .default_ or module.export_bindings.len == 0) return false;
    if (mode == .named) return true;
    for (module.export_bindings) |binding| {
        const keys = @import("../symbol/public_export_key.zig");
        const key = if (binding.public_key_literal) |literal| try keys.fromLiteralSyntax(graph.allocator, literal) else try keys.fromSyntax(graph.allocator, binding.exported_name);
        defer key.deinit(graph.allocator);
        if (!std.mem.eql(u8, key.text, "default")) return true;
    }
    return false;
}

/// How a split file shows its exports. Only import() opens an internal file, and other files read
/// its names, so a single default must not replace `module.exports` there.
pub fn splitExportsMode(module: *const Module, mode: @import("../types.zig").OutputExports) @import("../types.zig").OutputExports {
    const is_internal = module.dynamic_importers.items.len != 0 and !module.is_entry_point and
        !module.is_federation_expose and !module.is_emitted_chunk_entry;
    return if (is_internal) .named else mode;
}

/// IIFE, UMD and AMD registries expose the same CJS properties as a CJS file.
/// Dynamic entries need not be user entry points in the source graph.
pub fn splitDescriptorCandidate(graph: *const ModuleGraph, module: *const Module, format: @import("../types.zig").Format, mode: @import("../types.zig").OutputExports) !bool {
    if (try cjsEntryDescriptorCandidate(graph, module, format, mode)) return true;
    if (module.wrap_kind != .none or !graph.mayPublishSplitEntry(module, format)) return false;
    return hasNamedOutput(graph, module, splitExportsMode(module, mode));
}

/// Describe the required provider roots. Only the application phase may
/// activate a provider and mutate the analyzer's reachability storage.
pub const InteropDemand = struct { wrapped: bool, interop: bool, descriptor: bool };

pub fn planBundleInterop(graph: *ModuleGraph, linker: *Linker, format: @import("../types.zig").Format, mode: @import("../types.zig").OutputExports) !?InteropDemand {
    const provider = graph.interop_ast_provider orelse return null;
    const shaker = if (linker.reachability) |*view| view else null;
    if (shaker) |view| try view.validateOwner(graph);
    var needs = false;
    var needs_interop = false;
    var needs_descriptor = false;
    var wrapped = false;
    var modules = graph.modulesIterator();
    while (modules.next()) |module| {
        if (module.index == provider.module_index) continue;
        if (shaker) |s| if (!s.isIncluded(module.index.toU32())) continue;
        if (!module.module_type.emitsJavaScript()) continue;
        const module_wrapped = module.wrap_kind == .esm;
        var live_dynamic = false;
        // Finding the calls that are left reads the whole module, so first look whether the
        // answer matters.
        const opens_commonjs = graph.inline_dynamic_imports and for (module.import_records) |record| {
            if (record.kind != .dynamic_import or record.resolved.isNone()) continue;
            const target = graph.getModule(record.resolved) orelse continue;
            if (target.wrap_kind == .cjs) break true;
        } else false;
        if (opens_commonjs) {
            var actual_origins = try @import("runtime/interop_callsite.zig").collectLiveDynamicOrigins(graph.allocator, module);
            defer actual_origins.deinit(graph.allocator);
            for (module.import_records, 0..) |record, index| {
                if (record.kind != .dynamic_import or record.resolved.isNone()) continue;
                if (!actual_origins.contains(record.call_node)) continue;
                const target = graph.getModule(record.resolved) orelse continue;
                if (target.wrap_kind != .cjs) continue;
                if (shaker) |s| if (!s.isImportRecordLive(module, index)) continue;
                live_dynamic = true;
                break;
            }
        }
        const module_needs = module_wrapped or try moduleNeedsToEsmInterop(graph.allocator, module, graph, linker) or
            try moduleReExportsCjsDefaultNeedsToEsm(graph.allocator, module, graph, linker) or live_dynamic or
            try asyncReadyMarkerCandidate(graph, module) or
            // The file of a CommonJS module that import() opens makes a namespace of it.
            (graph.code_splitting and module.wrap_kind == .cjs and
                (module.dynamic_importers.items.len != 0 or module.is_federation_expose or module.is_emitted_chunk_entry));
        const descriptor = try splitDescriptorCandidate(graph, module, format, mode);
        if (!module_needs and !descriptor) continue;
        needs = true;
        needs_interop = needs_interop or module_needs;
        needs_descriptor = needs_descriptor or descriptor;
        wrapped = wrapped or module_wrapped;
        // A split provider is rendered in each consumer's prologue. Linking
        // it as a source dependency would also emit its entire module body.
        if (!graph.code_splitting) try graph.linkDependency(module.index, provider.module_index);
    }
    return if (needs) .{ .wrapped = wrapped, .interop = needs_interop, .descriptor = needs_descriptor } else null;
}

/// 번들 레벨 런타임 헬퍼 주입 (CJS interop + decorator + async).
/// emitWithTreeShaking에서 사용.
pub fn emitBundleRuntimeHelpers(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    sorted_modules: []const *const Module,
    graph: *const ModuleGraph,
    linker: ?*const Linker,
    options: *const EmitOptions,
) !void {
    // 런타임 헬퍼 주입: 래핑 모듈 유형에 따라 필요한 헬퍼 결정.
    // An update can bring the first CommonJS module and the first import of one.
    var needs_cjs_runtime = options.useDevModuleRegistry();
    var needs_esm_wrap_runtime = false;
    var needs_to_esm_runtime = needs_cjs_runtime;
    var needs_cjs_descriptor_runtime = false;
    var needs_to_binary = false;
    for (sorted_modules) |m| {
        if (m.wrap_kind == .cjs) needs_cjs_runtime = true;
        if (m.wrap_kind == .esm) needs_esm_wrap_runtime = true;
        if (try cjsEntryDescriptorCandidate(graph, m, options.format, options.output_exports)) {
            needs_to_esm_runtime = true;
            needs_cjs_descriptor_runtime = true;
        }
        if (try moduleNeedsToEsmInterop(allocator, m, graph, linker)) needs_to_esm_runtime = true;
        // (#4120) entry 가 `export { default } from './cjs'`(non can_skip)면 buildFinalExports 가
        // `var _default = __toESM(require_X()).default` 를 materialize 한다 — default 를 import 하는
        // consumer 가 없어 moduleNeedsToEsmInterop(import_bindings 만 스캔)이 못 잡는다(단일번들에서
        // `__toESM is not defined` ReferenceError). emitChunkRuntimeHelpers 와 동일 검사 추가.
        if (try moduleReExportsCjsDefaultNeedsToEsm(allocator, m, graph, linker)) needs_to_esm_runtime = true;
        // (#4510) 인라인된 CJS 동적 import → `__toESM(require_x())` 로 재작성(rewriteDynamicImports*).
        // 단일 번들은 모든 모듈이 같은 파일이라 항상 인라인 대상.
        if (graph.inline_dynamic_imports and moduleInlinesDynamicCjsImport(m, graph, alwaysSameUnit, undefined)) {
            needs_to_esm_runtime = true;
        }
        if (m.loader == .binary) needs_to_binary = true;
        if (needs_cjs_runtime and needs_esm_wrap_runtime and needs_to_esm_runtime and needs_to_binary) break;
    }
    if (graph.interop_ast_provider) |provider| needs_to_esm_runtime = provider.active or needs_cjs_descriptor_runtime;
    if (needs_cjs_runtime or needs_esm_wrap_runtime or needs_to_esm_runtime) {
        // Node ESM 출력에서 *external require 호출* (예: `require("fs")`) 이 bundle 에 emit
        // 되면 그 `require` 가 런타임에 미정의 — `createRequire(import.meta.url)` shim 필요.
        // `__commonJS` wrapper 자체는 cb 를 직접 호출하므로 shim 필요 조건은
        // `kind=.require and is_external` 한 import_record 의 존재로 좁혀진다.
        if (needsRequireShim(sorted_modules, options)) {
            const create_require_local = try requireShimCreateRequireLocal(allocator, sorted_modules, linker);
            defer allocator.free(create_require_local);
            try rt.appendRequireShimWithLocalName(output, allocator, options.minify_whitespace, create_require_local);
        }
        if (needs_cjs_runtime) {
            const factory_name = if (linker) |l|
                try l.cjsFactoryRuntimeName()
            else if (options.minify_whitespace)
                rt.NAMES.CJS_FACTORY_MIN
            else
                "__commonJS";
            const internal_names: @import("../../../runtime_helper_names.zig").CjsRuntimeInternalNames = if (linker) |l|
                try l.cjsFactoryRuntimeInternalNames()
            else
                .{};
            try rt.appendCommonJsFactoryRuntimeWithNames(output, allocator, options.minify_whitespace, options.unsupported.arrow, options.configurable_exports, options.dev_mode, factory_name, internal_names);
        }
        // __toCommonJS는 __copyProps/__defProp 에 의존 -> ESM wrap 런타임을 emit 하면
        // 어떤 import site 도 __toESM 을 부르지 않더라도 __toESM 클러스터가 필요.
        if ((needs_to_esm_runtime or needs_esm_wrap_runtime) and graph.interop_ast_provider == null) {
            const helper_names = if (linker) |l|
                try l.esmInteropRuntimeNames()
            else
                rt_names.defaultEsmInteropRuntimeNames(options.minify_whitespace);
            const internal_names = if (linker) |l|
                try l.esmInteropRuntimeInternalNames()
            else
                rt_names.EsmInteropRuntimeInternalNames{};
            try rt.appendToEsmRuntimeWithInternalNames(output, allocator, options.minify_whitespace, options.unsupported.arrow, options.configurable_exports, leavesOutName(graph, linker, options), helper_names, internal_names);
        }
    }
    if (graph.interop_ast_provider) |provider| {
        if (needs_to_esm_runtime or needs_esm_wrap_runtime) {
            if (!provider.active) return error.InteropAstProviderNotActivated;
            try @import("runtime/runtime_interop_ast.zig").emit(output, allocator, graph, linker orelse return error.InteropAstProviderMissingLinker, options);
        }
    }
    if (graph.dynamic_import_ast_provider != null) try @import("runtime/runtime_dynamic_import_ast.zig").emit(output, allocator, graph, linker orelse return error.InteropAstProviderMissingLinker, options);
    if (needs_esm_wrap_runtime) {
        const factory_name = if (linker) |l|
            try l.esmFactoryRuntimeName()
        else if (options.minify_whitespace)
            rt.NAMES.ESM_FACTORY_MIN
        else
            "__esm";
        const helper_names = if (linker) |l|
            try l.esmInteropRuntimeNames()
        else
            rt_names.defaultEsmInteropRuntimeNames(options.minify_whitespace);
        const internal_names = if (linker) |l|
            try l.esmFactoryRuntimeInternalNames()
        else
            rt_names.EsmRuntimeInternalNames{};
        if (graph.interop_ast_provider != null) {
            try rt.appendEsmFactoryRuntimeWithNames(output, allocator, options.minify_whitespace, options.unsupported.arrow, options.configurable_exports, options.dev_mode, factory_name, internal_names);
        } else {
            const interop_internal_names = if (linker) |l| try l.esmInteropRuntimeInternalNames() else rt_names.EsmInteropRuntimeInternalNames{};
            try rt.appendEsmWrapRuntimeWithGraphInternalNames(output, allocator, options.minify_whitespace, options.unsupported.arrow, options.configurable_exports, options.dev_mode, factory_name, helper_names, internal_names, interop_internal_names);
        }
    }
    // Legacy decorators use the transformer's named virtual-module import.
    // An option-wide preamble would define __decorateClass a second time.
    // __async는 이후 appendRuntimeHelpers(collected_helpers)에서 실제 사용 여부 기반으로
    // 주입됨 — 여기서 target 기반으로 또 주입하면 중복 emit 된다.
    // dev mode: HMR 런타임 주입 (__zntc_modules, __zntc_require, __zntc_apply_update 등).
    // HMR 런타임이 $RefreshReg$/$RefreshSig$도 정의하므로 별도 스텁 불필요.
    if (options.dev_mode) {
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
        const helper_names = if (linker) |l|
            try l.currentEsmInteropRuntimeNames()
        else
            rt_names.defaultEsmInteropRuntimeNames(options.minify_whitespace);
        const hmr_names = if (linker) |l|
            try l.hmrRuntimeInternalNames()
        else
            rt_names.HmrRuntimeInternalNames{};
        try rt.appendHmrRuntimeWithInternalNames(output, allocator, options.minify_whitespace, cjs_factory_name, esm_factory_name, helper_names, hmr_names);
        // RN: react-refresh/runtime 의 dev_id 를 전역(__zntc_g.__zntc_refresh_id)으로 주입.
        // __zntc_resolveRefresh()가 전역 require 대신 __zntc_modules[id] 로 runtime 을 꺼내
        // setUpReactRefresh 와 동일 인스턴스를 공유한다(Metro 호환). 브라우저는 null → 미주입.
        if (options.react_refresh_runtime_dev_id) |rid| {
            try output.appendSlice(allocator, hmr_names.global);
            try output.appendSlice(allocator, ".__zntc_refresh_id=");
            try @import("../../../string_escape.zig").appendJsonString(output, allocator, rid);
            try output.appendSlice(allocator, ";\n");
        }
        // The runtime falls back on the address of the page. An ES module knows its own. Without a use of
        // it, `import.meta` stays out, so that the bundle still runs as a script.
        if (options.format == .esm and options.platform == .browser and options.collect_module_codes and !options.code_splitting) {
            var modules = graph.modulesIterator();
            const used = while (modules.next()) |module| {
                if (module.ast) |*ast| if (@import("../../../codegen/calls.zig").readsImportMetaUrl(ast)) break true;
            } else false;
            try output.print(allocator, "{s}.__zntc_url={s};\n", .{ hmr_names.global, if (used) "import.meta.url" else "null" });
        }
    } else if (options.react_refresh) {
        // 비-dev 모드에서 react_refresh만 활성화된 경우 스텁 주입
        try output.appendSlice(allocator, rt.REFRESH_STUB);
    }
    // entry_error_guard: Metro `guardedLoadModule` 동등 mechanism 의 helper 주입.
    // 실제 wrap 은 emit 단계에서 module init 호출 site 별로 `__zntc_guarded(fn)` 으로 emit.
    if (options.entry_error_guard) {
        if (options.entry_guard_runtime_name == null) try output.appendSlice(allocator, rt.guardedRuntime(options.minify_whitespace, options.code_splitting));
        // The runtime starts the modules of a development bundle and of its updates. The guard can
        // stand in a module behind it.
        if (options.useDevModuleRegistry()) {
            const names = if (linker) |l| try l.hmrRuntimeInternalNames() else rt_names.HmrRuntimeInternalNames{};
            try output.print(allocator, "{s}.guard=function(fn){{return {s}(fn)}};\n", .{ names.make_hot, options.guardFunctionName() });
        }
    }
    // silent_console_error_patterns: 패턴 비어있으면 emit X — vanilla RN 등 trigger 없는
    // 환경에서 dead code 0. consumer 가 환경 (e.g. expo) 감지 후 패턴 주입.
    try rt.emitConsoleErrorInterceptInto(output, allocator, options.silent_console_error_patterns, options.minify_whitespace);
    try emitOptionPathHelpers(output, allocator, needs_to_binary, options, linker);
}

/// 한 모듈이 어떤 식으로든 CJS 모듈의 default/namespace 를 가져오면 __toESM 래핑이 필요.
/// `linker.cjsImportNeedsToEsmInterop` 가 leaf predicate (linker 의 emit 분기와 공유).
///
/// linker 가 있으면 `getResolvedBinding` 의 chain 끝까지 따라가 ESM re-export
/// (`export { default } from "./cjs"`) 와 다단계 re-export 도 캐치. linker 가 없으면
/// (linker_test 단독 등) importer 의 직접 target 만 검사하는 보수적 fallback.
/// (#3975) 모듈이 *순수* CJS star re-export(ESM 이 단일 `export * from <CJS>` 만,
/// 자체 named/default export·다른 star 없음)인지. metadata.zig 의 pureCjsStarTarget
/// 와 동일 조건 — namespace import 가 이 모듈을 가리키면 underlying CJS 로 redirect 되어
/// `__toESM(require())` 가 emit 되므로 헬퍼 필요 판정에 쓴다.
fn isPureCjsStarReExport(target: *const Module, graph: *const ModuleGraph) bool {
    if (target.wrap_kind == .cjs) return false;
    var found_cjs_star = false;
    for (target.export_bindings) |eb| {
        if (eb.kind.isReExportAll() and std.mem.eql(u8, eb.exported_name, "*")) {
            const ri = eb.import_record_index orelse return false;
            if (ri >= target.import_records.len) return false;
            const src = target.import_records[ri].resolved;
            if (src.isNone()) return false;
            const sm = graph.getModule(src) orelse return false;
            if (sm.wrap_kind != .cjs) return false;
            if (found_cjs_star) return false; // 다중 star → 순수 아님
            found_cjs_star = true;
        } else {
            return false; // 자체 export 또는 export * as ns
        }
    }
    return found_cjs_star;
}

/// (#3975) namespace target(ESM)이 CJS 를 `export *`/`export * as` 로 재노출하는지
/// (혼합·다중·inner 포함, pure-single 상위집합). metadata.zig 의 namespaceHasCjsStar 와
/// 동일 조건 — 이 경로는 per-module preamble 이 `__copyProps(ns, require())`/`__toESM`
/// 을 emit 하므로 두 헬퍼가 필요하다. 두 함수는 lockstep 유지 (어긋나면 헬퍼 미정의 →
/// ReferenceError).
fn namespaceTargetHasCjsStar(target: *const Module, graph: *const ModuleGraph) bool {
    if (target.wrap_kind == .cjs) return false;
    for (target.export_bindings) |eb| {
        if (!eb.kind.isReExportAll() or !std.mem.eql(u8, eb.exported_name, "*")) continue;
        const ri = eb.import_record_index orelse continue;
        if (ri >= target.import_records.len) continue;
        const src = target.import_records[ri].resolved;
        if (src.isNone()) continue;
        const sm = graph.getModule(src) orelse continue;
        if (sm.wrap_kind == .cjs) return true;
    }
    return false;
}

/// Whether `target` has an `export * as name` of a CommonJS file, whose object the helper makes.
fn namesCjsNamespace(target: *const Module, graph: *const ModuleGraph) bool {
    if (target.wrap_kind == .cjs) return false;
    for (target.export_bindings) |eb| {
        if (eb.kind != .re_export_namespace) continue;
        const index = eb.import_record_index orelse continue;
        if (index >= target.import_records.len) continue;
        const source = graph.getModule(target.import_records[index].resolved) orelse continue;
        if (source.wrap_kind == .cjs) return true;
    }
    return false;
}

/// Whether `module` exports the namespace of a CommonJS module, itself, through other files, or as a member
/// of a namespace that it exports.
fn passesCjsNamespace(l: *const Linker, module: *const Module, depth: u32) bool {
    if (!l.exports_commonjs_namespace or module.wrap_kind == .cjs or depth > 16) return false;
    for (module.export_bindings) |eb| {
        if (eb.kind == .re_export_star) {
            const index = eb.import_record_index orelse continue;
            if (index >= module.import_records.len) continue;
            const source = l.getModule(module.import_records[index].resolved.toU32()) orelse continue;
            if (source != module and passesCjsNamespace(l, source, depth + 1)) return true;
            continue;
        }
        const target = l.resolveExportChain(module.index, eb.exported_name, 0) orelse continue;
        if (std.mem.eql(u8, target.export_name, linker_mod.CJS_NS_EXPORT_NAME)) return true;
        const inner = l.getModule((l.exportedNamespace(module.index, eb.exported_name) orelse continue).toU32()) orelse continue;
        if (inner != module and passesCjsNamespace(l, inner, depth + 1)) return true;
    }
    return false;
}

fn moduleNeedsToEsmInterop(allocator: std.mem.Allocator, module: *const Module, graph: *const ModuleGraph, linker: ?*const Linker) !bool {
    if (linker) |l| if (try @import("../linking/external_default.zig").fileNeedsInterop(l, module)) return true;
    if (linker) |l| if (passesCjsNamespace(l, module, 0)) return true;
    for (module.import_bindings) |ib| {
        if (ib.import_record_index >= module.import_records.len) continue;
        if (graph.interop_ast_provider != null) {
            if (linker) |l| if (!l.isInteropImportLive(module, ib)) continue;
        }

        // namespace import: chain follow 가 아니라 importer 의 직접 target 만 확인.
        // (`import * as ns from "./cjs"` 면 항상 __toESM(req()) 로 emit.)
        if (ib.kind == .namespace) {
            const record = module.import_records[ib.import_record_index];
            if (record.resolved.isNone()) continue;
            const target = graph.getModule(record.resolved) orelse continue;
            if (target.wrap_kind == .cjs) return true;
            // (#3975) target 이 ESM 이라도 *pure* CJS-star re-export(단일 `export * from
            // <CJS>`, 자체 export 없음)면 metadata 가 underlying CJS 로 redirect 해 per-module
            // preamble 이 `var ns = __toESM(require())` 를 emit → __toESM 헬퍼 필요. redirect
            // 조건(metadata.zig pureCjsStarTarget)과 동일하게 감지한다.
            // Exact names are copied without a helper.
            const exact = @import("../linking/star_sources.zig").seesExactNames(ib);
            if (!exact and isPureCjsStarReExport(target, graph)) return true;
            // (#3975) 혼합/다중/inner: per-module preamble 이 `__copyProps(ns, require())`
            // (+ inner 는 __toESM) 를 emit → 헬퍼 필요.
            if (!exact and namespaceTargetHasCjsStar(target, graph)) return true;
            if (namesCjsNamespace(target, graph)) return true;
            // The getters of the namespace object read the defaults that the target re-exports.
            if (graph.preserve_modules and try moduleReExportsCjsDefaultNeedsToEsm(allocator, target, graph, linker)) return true;
            if (linker) |l| if (namespaceReadsCjsDefault(l, target)) return true;
            if (linker) |l| if (passesCjsNamespace(l, target, 0)) return true;
            continue;
        }

        // default / named import: linker 가 있으면 re-export chain 끝까지 따라가
        // canonical 이 CJS 의 "default" 면 emit 시 `__toESM(req()).default` 가 나온다.
        // named (non-default) 는 chain 끝도 named 라 `req().name` 직접 접근 -> __toESM 불필요.
        if (linker) |l| {
            if (l.getResolvedBinding(module.index.toU32(), ib.local_span)) |rb| {
                const canonical_mod = graph.getModule(rb.canonical.module_index) orelse continue;
                if (canonical_mod.wrap_kind == .cjs and
                    linker_mod.cjsImportNeedsToEsmInterop(false, rb.canonical.export_name) and
                    (std.mem.eql(u8, rb.canonical.export_name, linker_mod.CJS_NS_EXPORT_NAME) or
                        !module.canUseDirectCjsDefaultImport(canonical_mod)))
                {
                    return true;
                }
                if (l.exports_commonjs_namespace) if (l.exportedNamespace(rb.canonical.module_index, rb.canonical.export_name)) |namespace| {
                    if (passesCjsNamespace(l, l.getModule(namespace.toU32()) orelse continue, 0)) return true;
                };
                continue;
            }
        }

        // Fallback: linker 없거나 binding 미해결. importer 의 직접 target 검사.
        if (!ib.importsDefault()) continue;
        const record = module.import_records[ib.import_record_index];
        if (record.resolved.isNone()) continue;
        const target = graph.getModule(record.resolved) orelse continue;
        if (target.wrap_kind == .cjs and !module.canUseDirectCjsDefaultImport(target)) return true;
    }
    return false;
}

/// (#4120) CJS 모듈 `m` 이 cross-chunk 으로 default 를 노출하고 그 default 가 __toESM interop 을
/// 거쳐야 하면 true. provider 청크가 `var g = __toESM(require_X()).default` 를 materialize 하므로
/// 그 청크에 __toESM 헬퍼가 필요하다. `module.exports = X` shape(can_skip)는 `require_X()` direct 라 제외.
fn cjsCrossChunkDefaultNeedsToEsm(m: *const Module, linker: ?*const Linker) bool {
    if (m.wrap_kind != .cjs) return false;
    const l = linker orelse return false;
    // (#4510) namespace 전역명(키 "*")이 있으면 provider 가 `var ns$x = __toESM(require_X())` 를
    // materialize 한다 — ns 객체는 can_skip shape 여도 __toESM 이 필요하다(default 만 있는 값이
    // 아니라 프로퍼티까지 복사한 객체라야 `ns.member` 가 동작).
    if (l.getCrossChunkGlobalName(m.index.toU32(), linker_mod.CJS_NS_EXPORT_NAME) != null) return true;
    if (m.can_skip_cjs_default_interop) return false;
    return l.getCrossChunkGlobalName(m.index.toU32(), "default") != null;
}

/// Whether a member that is read from the namespace of `target` is the default of a CommonJS
/// module. This may be the only use of the helper: `target` itself can be gone.
fn namespaceReadsCjsDefault(l: *const Linker, target: *const Module) bool {
    // The target and what it exports with `export *`.
    var modules: [64]*const Module = undefined;
    modules[0] = target;
    var count: usize = 1;
    var next: usize = 0;
    while (next < count) : (next += 1) {
        const module = modules[next];
        for (module.export_bindings) |eb| {
            if (eb.kind == .re_export_star and std.mem.eql(u8, eb.exported_name, "*")) {
                const record = eb.import_record_index orelse continue;
                if (record >= module.import_records.len or module.import_records[record].resolved.isNone()) continue;
                const source = l.graph.getModule(module.import_records[record].resolved) orelse continue;
                if (std.mem.indexOfScalar(*const Module, modules[0..count], source) != null) continue;
                if (count == modules.len) return true;
                modules[count] = source;
                count += 1;
                continue;
            }
            if (l.reachability) |shaker| if (!shaker.isExportUsed(target.index.toU32(), eb.exported_name)) continue;
            if (eb.kind == .re_export and isInteropDefault(l, module.index, eb.exported_name)) return true;
            if (exportsCjsNamespace(l, module, eb)) return true;
        }
    }
    return false;
}

/// `import * as x from './x.cjs'; export { x }` or `export * as x from './x.cjs'`.
fn exportsCjsNamespace(l: *const Linker, module: *const Module, eb: @import("../symbol/binding_scanner.zig").ExportBinding) bool {
    const record = if (eb.kind == .re_export_namespace) eb.import_record_index orelse return false else for (module.import_bindings) |ib| {
        if (ib.kind == .namespace and @import("../symbol/canonical_export.zig").sameImportedSourceLocal(module, eb, ib)) break ib.import_record_index;
    } else return false;
    if (record >= module.import_records.len or module.import_records[record].resolved.isNone()) return false;
    const source = l.graph.getModule(module.import_records[record].resolved) orelse return false;
    return source.wrap_kind == .cjs;
}

fn isInteropDefault(l: *const Linker, module: ModuleIndex, exported_name: []const u8) bool {
    const canonical = l.resolveExportChain(module, exported_name, 0) orelse return false;
    if (!std.mem.eql(u8, canonical.export_name, "default")) return false;
    const provider = l.graph.getModule(canonical.module_index) orelse return false;
    return provider.wrap_kind == .cjs and !provider.can_skip_cjs_default_interop;
}

/// (#4120) 모듈 `m` 이 CJS default 를 ESM re-export(`export { default } from './cjs'`) 하고 그
/// default 가 __toESM interop 을 거쳐야 하면 true. entry/dynamic 청크의 buildFinalExports 가
/// `var _default = __toESM(require_X()).default` 를 materialize 하므로 __toESM 헬퍼가 필요하다.
/// named re-export 는 `require_X().m`(헬퍼 불요), `module.exports = X` shape(can_skip)는 direct 라 제외.
fn moduleReExportsCjsDefaultNeedsToEsm(allocator: std.mem.Allocator, m: *const Module, graph: *const ModuleGraph, linker: ?*const Linker) !bool {
    const l = linker orelse return false;
    var sources: std.AutoArrayHashMapUnmanaged(ModuleIndex, void) = .empty;
    defer sources.deinit(allocator);
    try sources.put(allocator, m.index, {});
    var next: usize = 0;
    while (next < sources.count()) : (next += 1) {
        const source = graph.getModule(sources.keys()[next]) orelse continue;
        for (source.export_bindings) |eb| {
            // A preserved file prints the names of `export *` itself, and their owner is another file.
            if (eb.kind == .re_export_star and graph.preserve_modules) {
                const record = eb.import_record_index orelse continue;
                if (record < source.import_records.len and !source.import_records[record].resolved.isNone())
                    try sources.put(allocator, source.import_records[record].resolved, {});
                continue;
            }
            if (eb.kind != .re_export) continue;
            if (graph.interop_ast_provider != null) {
                if (l.reachability) |shaker| if (!shaker.isExportUsed(source.index.toU32(), eb.exported_name)) continue;
            }
            if (isInteropDefault(l, source.index, eb.exported_name)) return true;
        }
    }
    return false;
}

/// (#4510) 모듈 `m` 이 **같은 출력 단위 안에 인라인된 CJS 모듈** 을 동적 import 하는지.
/// 그 `import('./x.cjs')` 는 `Promise.resolve().then(()=>__toESM(require_x()))` 로 재작성되므로
/// (chunks.zig `dynamicCjsNamespaceExpr`) __toESM 헬퍼가 필요하다 — import_bindings 만 보는
/// `moduleNeedsToEsmInterop` 은 dynamic import record 를 못 잡는다.
/// `same_unit` 은 "대상이 이 출력 단위(번들/청크)에 함께 있는가" 판정 — 재작성 조건과 일치해야
/// 한다(다른 청크면 specifier 치환만 하므로 헬퍼 불요).
fn moduleInlinesDynamicCjsImport(
    m: *const Module,
    graph: *const ModuleGraph,
    same_unit: *const fn (ctx: *const anyopaque, target: ModuleIndex) bool,
    ctx: *const anyopaque,
) bool {
    for (m.import_records) |rec| {
        if (rec.kind != .dynamic_import) continue;
        if (rec.resolved == .none) continue;
        const target = graph.getModule(rec.resolved) orelse continue;
        if (target.wrap_kind != .cjs) continue;
        if (same_unit(ctx, rec.resolved)) return true;
    }
    return false;
}

/// (#4524) preserve-modules: 모듈 `m` 이 **다른 파일**의 ESM-wrap 모듈을 가져오는가.
/// 그 preamble 은 `(init_X(), __toCommonJS(exports_X))` 라 `__toCommonJS`(= ESM-wrap 런타임)
/// 가 소비자 청크에 필요하다. preserve-modules 는 모듈 하나 = 파일 하나라 dep 은 늘 다른 파일.
fn moduleImportsWrappedEsmAcrossFile(m: *const Module, graph: *const ModuleGraph) bool {
    for (m.import_records) |rec| {
        if (rec.resolved == .none) continue;
        const target = graph.getModule(rec.resolved) orelse continue;
        if (target.wrap_kind == .esm) return true;
    }
    return false;
}

/// (#4524) 모듈 `m` 이 CJS 모듈을 **동적 import** 하는가 (같은 단위 여부 무관).
/// preserve-modules 는 대상이 늘 다른 파일이라 `moduleInlinesDynamicCjsImport` 의
/// same-unit 판정으로는 못 잡는다.
fn moduleDynamicallyImportsCjs(m: *const Module, graph: *const ModuleGraph) bool {
    for (m.import_records) |rec| {
        if (rec.kind != .dynamic_import) continue;
        if (rec.resolved == .none) continue;
        const target = graph.getModule(rec.resolved) orelse continue;
        if (target.wrap_kind == .cjs) return true;
    }
    return false;
}

/// 단일 번들: 모든 모듈이 한 파일 → 대상이 항상 같은 단위.
fn alwaysSameUnit(_: *const anyopaque, _: ModuleIndex) bool {
    return true;
}

/// 청크: 대상 모듈이 이 청크의 module 목록에 있는지.
fn chunkContainsModule(ctx: *const anyopaque, target: ModuleIndex) bool {
    const chunk: *const Chunk = @ptrCast(@alignCast(ctx));
    for (chunk.modules.items) |mi| {
        if (mi == target) return true;
    }
    return false;
}

/// transformer 비트맵 외 경로의 helper (asset binary loader / `--keep-names` 옵션)
/// preamble. emitBundleRuntimeHelpers / emitChunkRuntimeHelpers 양쪽 공용 (#1961 PR 1h).
/// Whether a file copies the names of a CommonJS file onto its exports without `default`. An update of a
/// development build can bring the first one.
fn leavesOutName(graph: *const ModuleGraph, linker: ?*const Linker, options: anytype) bool {
    if (options.dev_mode) return true;
    if (linker) |l| return l.commonjs_names.count() > 0;
    return @import("../linking/star_sources.zig").passesCommonJs(graph);
}

fn emitOptionPathHelpers(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    needs_to_binary: bool,
    options: *const EmitOptions,
    linker: ?*const Linker,
) !void {
    if (needs_to_binary) {
        const helper_name = if (linker) |l|
            try l.toBinaryRuntimeName()
        else
            rt_names.helperName("__toBinary", options.minify_whitespace);
        try rt.appendToBinaryRuntimeNamed(output, allocator, options.minify_whitespace, helper_name);
    }
    if (options.keep_names) {
        try output.appendSlice(allocator, if (options.minify_whitespace) rt.KEEP_NAMES_RUNTIME_MIN else rt.KEEP_NAMES_RUNTIME);
    }
}

/// Whether the chunk gets the function of a CommonJS module from another chunk and reads its value itself.
fn takesCommonJs(graph: *const ModuleGraph, chunk: *const Chunk) bool {
    var imports = chunk.wrappers.imports.valueIterator();
    while (imports.next()) |list| for (list.items) |id| {
        const owner = graph.getModule(id.module) orelse continue;
        if (owner.wrap_kind == .cjs) return true;
    };
    return false;
}

/// 청크별 런타임 헬퍼 주입.
/// emitChunks에서 사용.
pub fn emitChunkRuntimeHelpers(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    chunk: *const Chunk,
    graph: *const ModuleGraph,
    linker: ?*const Linker,
    options: *const EmitOptions,
    collected_helpers: ?RuntimeHelpers,
    interop_emitted: *bool,
) !void {
    _ = collected_helpers;
    var facts: Linker.ChunkRenameFacts = .{};
    return emitChunkRuntimeHelpersWithFacts(output, allocator, chunk, graph, linker, options, &facts, interop_emitted);
}

pub fn emitChunkRuntimeHelpersWithFacts(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    chunk: *const Chunk,
    graph: *const ModuleGraph,
    linker: ?*const Linker,
    options: *const EmitOptions,
    facts: *Linker.ChunkRenameFacts,
    interop_emitted: *bool,
) !void {
    interop_emitted.* = false;
    var needs_cjs_runtime = false;
    var needs_esm_wrap_runtime = false;
    var needs_to_common_js_runtime = false;
    var needs_to_esm_runtime = false;
    var needs_to_binary = false;
    var reads_external_default = false;
    var converts_namespace = false;
    for (chunk.modules.items) |mod_idx| {
        const m = graph.getModule(mod_idx) orelse continue;
        if (linker) |l| if (try @import("../linking/external_default.zig").fileNeedsInterop(l, m)) {
            reads_external_default = true;
        };
        if (m.wrap_kind == .cjs) needs_cjs_runtime = true;
        if (m.wrap_kind == .esm) needs_esm_wrap_runtime = true;
        if (try cjsEntryDescriptorCandidate(graph, m, options.format, options.output_exports) or
            (!options.preserve_modules and options.format != .esm and chunk.kind == .entry_point and
                chunk.kind.entry_point.module == m.index and m.wrap_kind == .none and
                try hasNamedOutput(graph, m, splitExportsMode(m, options.output_exports)))) needs_to_esm_runtime = true;
        if (try moduleNeedsToEsmInterop(allocator, m, graph, linker)) needs_to_esm_runtime = true;
        for (m.import_records) |record| {
            if (Module.esmRecordWrapperUse(record.kind) != .init_and_namespace or record.resolved.isNone()) continue;
            const target = graph.getModule(record.resolved) orelse continue;
            if (target.wrap_kind == .esm) needs_to_common_js_runtime = true;
        }
        // (#4120) cross-chunk 으로 default 를 노출하는 CJS 모듈은 provider 청크 자체가
        // `var g = __toESM(require_X()).default` 를 materialize(chunks.zig writeCjsInteropMaterialize)
        // 한다 — 그 모듈이 *직접 import* 를 안 해도 __toESM 가 필요하다. (consumer 의 preamble 은
        // #4120 가드로 억제돼 소비자 청크 헬퍼만으론 부족.) can_skip shape 는 direct(require_X())라 제외.
        if (cjsCrossChunkDefaultNeedsToEsm(m, linker)) needs_to_esm_runtime = true;
        // (#4120) entry/dynamic 청크: CJS default 를 ESM re-export(`export { default } from cjs`)하는
        // 모듈은 buildFinalExports 가 `var _default = __toESM(require_X()).default` 를 materialize →
        // 이 청크에 __toESM 필요. named 는 require_X().m(헬퍼 불요), can_skip shape 는 direct 라 제외.
        if (try moduleReExportsCjsDefaultNeedsToEsm(allocator, m, graph, linker)) needs_to_esm_runtime = true;
        // (#4510) 같은 청크 안 CJS 를 동적 import → `__toESM(require_x())` 로 재작성(same_chunk 분기).
        if (moduleInlinesDynamicCjsImport(m, graph, chunkContainsModule, chunk)) needs_to_esm_runtime = true;
        // (#4524) preserve-modules: **다른 파일**의 CJS 를 동적 import 하면 소비자가
        // `.then((m)=>__toESM(m.require_X()))` 로 namespace 를 합성한다(chunks.zig pm_dyn_cjs)
        // → 헬퍼가 **소비자 청크**에 필요하다. same-chunk 판정을 보는 위 검사로는 못 잡는다.
        if (options.preserve_modules and moduleDynamicallyImportsCjs(m, graph)) needs_to_esm_runtime = true;
        if (!options.preserve_modules) if (linker) |l| for (m.import_records) |record| {
            if (record.kind != .dynamic_import or record.resolved.isNone()) continue;
            const target = graph.getModule(record.resolved) orelse continue;
            if (target.wrap_kind == .cjs and chunks.convertsCjsNamespace(l, m, target)) converts_namespace = true;
        };
        if (converts_namespace) needs_to_esm_runtime = true;
        // (#4524) preserve-modules: **다른 파일**의 ESM-wrap 모듈을 정적으로 가져오면 소비자
        // preamble 이 `(init_X(), __toCommonJS(exports_X))` 를 낸다 — `__toCommonJS` 는
        // ESM-wrap 런타임 소속이라 이 청크에 그 런타임이 있어야 한다. 소비자 청크 자체엔
        // wrap 된 모듈이 없을 수 있어(`m.wrap_kind == .esm` 검사로는 못 잡음) 별도로 본다.
        if (options.preserve_modules and moduleImportsWrappedEsmAcrossFile(m, graph)) {
            needs_esm_wrap_runtime = true;
        }
        if (m.loader == .binary) needs_to_binary = true;
        if (needs_cjs_runtime and needs_esm_wrap_runtime and needs_to_common_js_runtime and needs_to_esm_runtime and needs_to_binary) break;
    }
    // (#4510/#4522) dynamic entry 청크의 CJS entry 는 `export default __toESM(require_x())` 를
    // 깐다(chunks.zig cjs_dyn_entry) — 그 모듈을 import 하는 바인딩이 이 청크에 없어도 필요.
    //
    // 술어는 provider/consumer 와 **같은 소스**(chunks.dynamicCjsNamespaceEntry)를 봐야 한다.
    // 복붙해 두면 조용히 어긋난다 — 실제로 `linker == null` 을 provider 만 보고 있었다.
    //
    // ⚠️ can_skip shape 예외를 두면 안 된다. #4510 때는 `default` **값 하나**만 실어 보내서
    // can_skip 이면 `require_x()` direct(헬퍼 불요)였지만, #4522 부터는 **namespace 통째**를
    // 보내므로 shape 와 무관하게 항상 `__toESM` 이 필요하다. 예외를 남기면 청크가
    // `ReferenceError: __toESM is not defined` 로 죽는다.
    if (chunks.dynamicCjsNamespaceEntry(chunk, graph, linker != null, options.preserve_modules) != null) {
        needs_to_esm_runtime = true;
    } else if (!options.preserve_modules and chunk.kind == .entry_point and chunk.kind.entry_point.is_dynamic) {
        // federation expose / plugin emitFile 청크는 기존 계약(`default` = module.exports 값)
        // 을 유지한다 — non can_skip shape 만 `__toESM(require_x()).default` 라 헬퍼가 필요.
        if (graph.getModule(chunk.kind.entry_point.module)) |em| {
            if (em.wrap_kind == .cjs and !em.can_skip_cjs_default_interop) needs_to_esm_runtime = true;
        }
    }
    if (needs_cjs_runtime or needs_esm_wrap_runtime or needs_to_common_js_runtime) {
        // bundle 경로와 동일 정책. chunk 의 module index 들을 graph 로 resolve 후 동일 검사.
        if (needsRequireShimForChunk(chunk, graph, options)) {
            var chunk_modules: std.ArrayList(*const Module) = .empty;
            defer chunk_modules.deinit(allocator);
            for (chunk.modules.items) |mod_idx| {
                if (graph.getModule(mod_idx)) |m| try chunk_modules.append(allocator, m);
            }
            const create_require_local = try requireShimCreateRequireLocal(allocator, chunk_modules.items, linker);
            defer allocator.free(create_require_local);
            try rt.appendRequireShimWithLocalName(output, allocator, options.minify_whitespace, create_require_local);
        }
        if (needs_cjs_runtime) {
            const factory_name = if (linker) |l|
                try l.cjsFactoryRuntimeName()
            else if (options.minify_whitespace)
                rt.NAMES.CJS_FACTORY_MIN
            else
                "__commonJS";
            const internal_names: @import("../../../runtime_helper_names.zig").CjsRuntimeInternalNames = if (linker) |l|
                try l.cjsFactoryRuntimeInternalNames()
            else
                .{};
            try rt.appendCommonJsFactoryRuntimeWithNames(output, allocator, options.minify_whitespace, options.unsupported.arrow, options.configurable_exports, options.dev_mode, factory_name, internal_names);
        }
        if ((needs_to_esm_runtime or needs_esm_wrap_runtime or needs_to_common_js_runtime) and graph.interop_ast_provider == null) {
            const helper_names = if (linker) |l|
                try l.esmInteropRuntimeNames()
            else
                rt_names.defaultEsmInteropRuntimeNames(options.minify_whitespace);
            const internal_names = if (linker) |l|
                try l.esmInteropRuntimeInternalNamesForChunk(facts)
            else
                rt_names.EsmInteropRuntimeInternalNames{};
            try rt.appendToEsmRuntimeWithInternalNames(output, allocator, options.minify_whitespace, options.unsupported.arrow, options.configurable_exports, leavesOutName(graph, linker, options), helper_names, internal_names);
            interop_emitted.* = true;
        }
    } else if ((options.preserve_modules or reads_external_default or converts_namespace or takesCommonJs(graph, chunk)) and needs_to_esm_runtime and graph.interop_ast_provider == null) {
        // (#4524) preserve-modules 의 소비자 청크는 CJS 도 ESM-wrap 도 없는 **순수 ESM 파일**
        // 인데, 다른 파일의 CJS 를 동적 import 하면 자기가 `__toESM(m.default)` 로 namespace 를
        // 합성한다 — 위 게이트만으론 그 청크를 통째로 건너뛰어 `__toESM is not defined` 다.
        //
        // ⚠️ 게이트를 통째로 `or needs_to_esm_runtime` 로 넓히면 **일반 splitting 이 깨진다**:
        // `needsRequireShimForChunk` 가 순수 ESM 청크에서도 돌아 `import { createRequire }` 를
        // 한 번 더 깔고(모듈 자신이 이미 import 했으면 **중복 바인딩 → 파싱 불가**), 쓰지도
        // 않는 __toESM 블록(~900B)이 붙는다. 그래서 preserve-modules 로 좁히고 __toESM 만 낸다.
        const helper_names = if (linker) |l|
            try l.esmInteropRuntimeNames()
        else
            rt_names.defaultEsmInteropRuntimeNames(options.minify_whitespace);
        const internal_names = if (linker) |l|
            try l.esmInteropRuntimeInternalNamesForChunk(facts)
        else
            rt_names.EsmInteropRuntimeInternalNames{};
        try rt.appendToEsmRuntimeWithInternalNames(output, allocator, options.minify_whitespace, options.unsupported.arrow, options.configurable_exports, leavesOutName(graph, linker, options), helper_names, internal_names);
        interop_emitted.* = true;
    }
    if (graph.interop_ast_provider) |provider| {
        if (needs_to_esm_runtime or needs_esm_wrap_runtime or needs_to_common_js_runtime) {
            if (!provider.active) return error.InteropAstProviderNotActivated;
            try @import("runtime/runtime_interop_ast.zig").emit(output, allocator, graph, linker orelse return error.InteropAstProviderMissingLinker, options);
            interop_emitted.* = true;
        }
    }
    if (needs_esm_wrap_runtime) {
        const factory_name = if (linker) |l|
            try l.esmFactoryRuntimeName()
        else if (options.minify_whitespace)
            rt.NAMES.ESM_FACTORY_MIN
        else
            "__esm";
        const helper_names = if (linker) |l|
            try l.esmInteropRuntimeNames()
        else
            rt_names.defaultEsmInteropRuntimeNames(options.minify_whitespace);
        const internal_names = if (linker) |l|
            try l.esmFactoryRuntimeInternalNames()
        else
            rt_names.EsmRuntimeInternalNames{};
        if (graph.interop_ast_provider != null) {
            try rt.appendEsmFactoryRuntimeWithNames(output, allocator, options.minify_whitespace, options.unsupported.arrow, options.configurable_exports, options.dev_mode, factory_name, internal_names);
        } else {
            const interop_internal_names = if (linker) |l| try l.esmInteropRuntimeInternalNamesForChunk(facts) else rt_names.EsmInteropRuntimeInternalNames{};
            try rt.appendEsmWrapRuntimeWithGraphInternalNames(output, allocator, options.minify_whitespace, options.unsupported.arrow, options.configurable_exports, options.dev_mode, factory_name, helper_names, internal_names, interop_internal_names);
        }
    }
    if (needs_to_common_js_runtime and !needs_esm_wrap_runtime and graph.interop_ast_provider == null) {
        const names = if (linker) |l| try l.esmInteropRuntimeNames() else rt_names.defaultEsmInteropRuntimeNames(options.minify_whitespace);
        const internal = if (linker) |l| try l.esmInteropRuntimeInternalNamesForChunk(facts) else rt_names.EsmInteropRuntimeInternalNames{};
        try rt.appendEsmInteropWrappersWithGraphInternalNames(output, allocator, options.minify_whitespace, options.unsupported.arrow, options.configurable_exports, names, internal);
    }
    // The virtual decorator module is distributed with its importing chunk.
    // #1961: RuntimeHelpers 비트맵 기반 helper (es_decorator / async_helper / generator
    // 등) 는 transformer 가 graph parse 단계에서 named import 으로 emit -> graph 가 chunk
    // 분배. chunk-level prepend 는 중복 정의를 만들기 때문에 제거.
    try emitOptionPathHelpers(output, allocator, needs_to_binary, options, linker);
}

/// 모듈의 출력에 `require` 라는 이름이 남는지 — node ESM 빌드의 `createRequire` shim 필요성 검사.
/// 외부 모듈의 `require("fs")` 와, CommonJS 파일이 값으로 읽는 `require` 가 그렇다.
fn keepsRequire(module: *const Module) bool {
    for (module.import_records) |rec| {
        if (rec.kind == .require and rec.is_external) return true;
    }
    const ast = if (module.ast) |*ast| ast else return false;
    const semantic = if (module.semantic) |*semantic| semantic else return false;
    if (module.def_format.isNodeEsm() or !semantic.unresolved_references.contains("require")) return false;
    return @import("../../../transformer/host_names.zig").readsRequireIn(ast, semantic.symbol_ids);
}

fn needsRequireShim(modules: []const *const Module, options: *const EmitOptions) bool {
    if (options.platform != .node or options.format != .esm) return false;
    for (modules) |module| if (keepsRequire(module)) return true;
    return false;
}

fn needsRequireShimForChunk(chunk: *const Chunk, graph: *const ModuleGraph, options: *const EmitOptions) bool {
    if (options.platform != .node or options.format != .esm) return false;
    for (chunk.modules.items) |mod_idx| {
        if (keepsRequire(graph.getModule(mod_idx) orelse continue)) return true;
    }
    return false;
}

/// Pick the createRequire import binding against every local name that can
/// appear in this output unit. The runtime shim is emitted after linking, so
/// it must account for both source spellings and names already assigned by the
/// linker, including cross-chunk consumer aliases.
fn requireShimCreateRequireLocal(
    allocator: std.mem.Allocator,
    modules: []const *const Module,
    linker: ?*const Linker,
) ![]const u8 {
    if (linker) |l| return @constCast(l).prepareRequireShimLocalName(allocator, modules);
    for (modules) |module| {
        if (module.semantic != null) return error.RequireShimLinkerMissing;
    }

    var suffix: u32 = 0;
    while (true) : (suffix += 1) {
        const candidate = if (suffix == 0)
            try allocator.dupe(u8, "createRequire")
        else
            try std.fmt.allocPrint(allocator, "createRequire${d}", .{suffix});
        if (!requireShimNameInUse(candidate, modules, linker)) return candidate;
        allocator.free(candidate);
        if (suffix == std.math.maxInt(u32)) return error.RequireShimAliasExhausted;
    }
}

fn requireShimNameInUse(candidate: []const u8, modules: []const *const Module, linker: ?*const Linker) bool {
    if (linker) |l| {
        if (l.reserved_globals.contains(candidate) or l.canonical_names_used.contains(candidate)) return true;
        for (l.global_identifiers) |name| {
            if (std.mem.eql(u8, name, candidate)) return true;
        }
        var renamed = l.rename_table.map.valueIterator();
        while (renamed.next()) |name| {
            if (std.mem.eql(u8, name.*, candidate)) return true;
        }
        var cross_chunk = l.cross_chunk_global_names.valueIterator();
        while (cross_chunk.next()) |names| {
            var values = names.valueIterator();
            while (values.next()) |name| {
                if (std.mem.eql(u8, name.*, candidate)) return true;
            }
        }
        var consumer_imports = l.consumer_import_local.valueIterator();
        while (consumer_imports.next()) |names| {
            var values = names.valueIterator();
            while (values.next()) |name| {
                if (std.mem.eql(u8, name.text, candidate)) return true;
            }
        }
    }

    for (modules) |m| {
        const sem = m.semantic orelse continue;
        if (sem.unresolved_references.contains(candidate)) return true;
        for (sem.symbols.items) |symbol| {
            if (std.mem.eql(u8, symbol.nameText(m.source), candidate)) return true;
        }
    }
    return false;
}
