//! ZNTC Bundler
//!
//! 여러 JS/TS 파일을 하나의 번들로 합치는 모듈 번들러.
//! Phase 6 — resolver, 모듈 그래프, 스코프 호이스팅, tree-shaking, code splitting.
//!
//! 설계:
//!   - D056: 품질 먼저 → 속도 추가 (Rolldown 전략)
//!   - D057: 모듈 그래프가 모든 기능의 기반
//!   - D081: 3계층 resolver (resolver + cache + plugin)
//!
//! 사용법:
//!   const bundler = @import("bundler/mod.zig");
//!   var b = bundler.Bundler.init(allocator, options);
//!   defer b.deinit();
//!   const result = try b.bundle(io);
//!   defer result.deinit(allocator);

pub const types = @import("domain/types.zig");
pub const import_scanner = @import("domain/dependency/import_scanner.zig");
pub const resolver = @import("domain/dependency/resolver.zig");
pub const package_json = @import("domain/dependency/package_json.zig");
pub const resolve_cache = @import("domain/dependency/resolve_cache.zig");
pub const module = @import("domain/graph/module.zig");
pub const runtime_interop_ast = @import("domain/emission/runtime/runtime_interop_ast.zig");
pub const graph = @import("domain/graph/graph.zig");
pub const graph_plugins = @import("domain/graph/plugins.zig");
pub const emitter = @import("domain/emission/emitter.zig");
pub const binding_scanner = @import("domain/symbol/binding_scanner.zig");
pub const linker = @import("domain/linking/linker.zig");
pub const tree_shaker = @import("domain/tree_shaking/tree_shaker.zig");
pub const statement_shaker = @import("domain/tree_shaking/statement_shaker.zig");
pub const purity = @import("domain/analysis/purity.zig");
pub const stmt_info = @import("domain/analysis/stmt_info.zig");
pub const chunk = @import("domain/chunk/chunk.zig");
pub const module_id = @import("domain/graph/module_id.zig");
pub const runtime_helpers = @import("domain/emission/runtime/runtime_helpers.zig");
pub const runtime_polyfills = @import("domain/graph/polyfill_plan.zig");
pub const bundler_core = @import("composition.zig");
pub const DiskOutput = bundler_core.DiskOutput;
pub const mpsc_channel = @import("domain/graph/mpsc_channel.zig");
pub const json_to_esm = @import("domain/graph/json_to_esm.zig");
pub const plugin = @import("ports/plugin.zig");
pub const module_store = @import("domain/graph/module_store.zig");
pub const semantic_codec = @import("domain/cache/semantic_codec.zig");
pub const module_codec = @import("domain/cache/module_codec.zig");
pub const ModuleCache = @import("ports/module_cache.zig").ModuleCache;
pub const disk_cache = @import("adapters/cache/disk_cache.zig");
pub const cache_key = @import("domain/cache/cache_key.zig");
pub const disk_module_store = @import("adapters/cache/disk_module_store.zig");
pub const css_scanner = @import("domain/dependency/css_scanner.zig");
pub const css_emitter = @import("domain/emission/css_emitter.zig");
pub const symbol = @import("domain/symbol/symbol.zig");
pub const asset_meta = @import("domain/graph/asset_meta.zig");
pub const block_list = @import("domain/dependency/block_list.zig");
pub const default_inputs = bundler_core.default_inputs;
pub const BuildInputs = @import("application/inputs.zig").Inputs;
pub const FileSystem = @import("ports/filesystem.zig").FileSystem;
pub const runtime = @import("ports/runtime.zig");
pub const fs = @import("adapters/filesystem/filesystem.zig");
pub const publication = @import("application/publication.zig");
pub const report = @import("application/report.zig");
pub const watch = @import("application/watch.zig");

// 공개 타입 re-export
pub const ModuleIndex = types.ModuleIndex;
pub const ImportKind = types.ImportKind;
pub const ModuleType = types.ModuleType;
pub const ImportRecord = types.ImportRecord;
pub const BundlerDiagnostic = types.BundlerDiagnostic;
pub const extractImports = import_scanner.extractImports;
pub const Resolver = resolver.Resolver;
pub const ResolveResult = resolver.ResolveResult;
pub const ResolveCache = resolve_cache.ResolveCache;
pub const Platform = resolve_cache.Platform;
pub const EmitStore = @import("domain/emission/emit_store.zig").EmitStore;
pub const Module = module.Module;
pub const ModuleGraph = graph.ModuleGraph;
pub const Linker = linker.Linker;
pub const LinkingMetadata = linker.LinkingMetadata;
pub const TreeShaker = tree_shaker.TreeShaker;
pub const ChunkIndex = types.ChunkIndex;
pub const BitSet = chunk.BitSet;
pub const Chunk = chunk.Chunk;
pub const ChunkKind = chunk.ChunkKind;
pub const ChunkGraph = chunk.ChunkGraph;
pub const Bundler = bundler_core.Bundler;
pub const BundleOptions = bundler_core.BundleOptions;
pub const asyncLimitForJobs = bundler_core.asyncLimitForJobs;
pub const MfBundleConfig = types.MfBundleConfig; // #3318 P1-1
pub const federation = @import("domain/federation/federation.zig"); // #3318 (mfSharedGlobalName 단일 소스)
pub const mf_options = @import("domain/federation/mf_options.zig"); // #3318 mf DTO→Bundle + seam 단일 소스(CLI·NAPI 공용)
pub const OutputExports = bundler_core.OutputExports;
pub const BundleResult = bundler_core.BundleResult;
pub const RN_BOOL_PRESET = bundler_core.RN_BOOL_PRESET;
pub const defaultFormat = bundler_core.defaultFormat;
pub const splittingConflict = bundler_core.splittingConflict;
pub const RN_DEFAULT_ASSET_REGISTRY = bundler_core.RN_DEFAULT_ASSET_REGISTRY;
pub const RN_DEFAULT_BLOCK_LIST = bundler_core.RN_DEFAULT_BLOCK_LIST;
pub const Plugin = plugin.Plugin;
pub const PluginRunner = plugin.PluginRunner;
pub const PersistentModuleStore = module_store.PersistentModuleStore;
pub const SymbolId = symbol.SymbolId;
pub const SymbolRef = symbol.SymbolRef;
pub const SymbolKind = symbol.SymbolKind;
pub const AliasTable = symbol.AliasTable;
pub const incremental = @import("composition.zig").incremental;
pub const IncrementalBundler = incremental.IncrementalBundler;
pub const compiled_cache = @import("domain/cache/compiled_cache.zig");
pub const CompiledOutputCache = compiled_cache.CompiledOutputCache;
pub const chunk_emit_cache = @import("domain/chunk/chunk_emit_cache.zig");
pub const ChunkEmitCache = chunk_emit_cache.ChunkEmitCache;

test {
    _ = @import("application/phases.zig");
    _ = @import("domain/diagnostic_policy.zig");
    _ = @import("domain/finalization.zig");
    _ = @import("domain/emission/runtime/native_module_namespace_runtime.zig");
    _ = publication;
    _ = report;
    _ = watch;
    _ = json_to_esm;
    _ = types;
    _ = import_scanner;
    _ = resolver;
    _ = package_json;
    _ = resolve_cache;
    _ = module;
    _ = mpsc_channel; // #4009 send OOM → recv error.SendFailed 회귀 가드
    _ = graph;
    _ = @import("domain/graph/parse_module.zig");
    _ = @import("domain/graph/parse_scratch.zig");
    _ = @import("domain/graph/repeated_parse.zig");
    _ = emitter;
    _ = binding_scanner;
    _ = linker;
    _ = tree_shaker;
    _ = purity;
    _ = stmt_info;
    _ = chunk;
    _ = module_id;
    _ = runtime_helpers;
    _ = runtime_polyfills;
    _ = bundler_core;
    _ = plugin;
    _ = module_store;
    _ = symbol;
    _ = chunk_emit_cache; // RFC_EMIT_INCREMENTAL Sub-PR-C.1 — 인라인 test 발견

    // emitter/ 하위 파일 (dev.zig 등) 의 인라인 test 블록을 test 빌드가
    // 발견하도록 명시적으로 reference. emitter.zig 는 dev 를 사용하지만
    // `pub const` 가 아닌 file-private const 로만 import → 다른 파일이
    // dev 를 직접 reference 안 하면 test reachability 안 잡힘.
    _ = @import("domain/emission/dev.zig");
    _ = @import("domain/emission/dead_store.zig"); // exact export SID guards DSE liveness
    _ = @import("domain/emission/hot_importers.zig");
    _ = @import("domain/emission/outer_scopes.zig");
    _ = @import("domain/emission/unused_exports.zig");
    _ = @import("domain/emission/entry_exports.zig"); // public wrapped-entry writer regressions
    _ = @import("domain/emission/chunks.zig"); // inline test (rewriteImportSpecifier 등)
    _ = @import("domain/emission/chunk_hashes.zig");
    _ = @import("domain/tree_shaking/cjs_patterns.zig"); // inline retained-graph fallback regressions

    // test files
    _ = @import("tests/bundler_test.zig");
    _ = @import("domain/symbol/build_path.zig");
    _ = @import("domain/symbol/canonical_export.zig");
    _ = @import("domain/linking/statement_owner_projection.zig"); // erased declaration coordinate regressions
    _ = @import("domain/analysis/exports_reads.zig");
    _ = @import("domain/analysis/used_exports.zig");
    _ = @import("domain/linking/export_chains.zig");
    _ = @import("domain/emission/runtime/runtime_interop_ast.zig");
    _ = @import("domain/emission/runtime/interop_callsite.zig");
    _ = @import("domain/linking/strict_function_context.zig");
    _ = @import("domain/graph/module_workers.zig");
    _ = @import("domain/emission/runtime/static_import_callsite.zig");
    _ = @import("tests/static_import_source_anchor_test.zig");
    _ = @import("tests/module_map_binding_semantic_test.zig");
    _ = @import("tests/export_lexical_const_test.zig");
    _ = @import("domain/emission/runtime/guarded_import_callsite.zig");
    _ = @import("domain/emission/runtime/runtime_dynamic_import_ast.zig");
    _ = @import("domain/emission/runtime/runtime_entry_guard_ast.zig");
    _ = @import("domain/emission/runtime/runtime_entry_guard_calls.zig");
    _ = @import("tests/semantic_codec_test.zig");
    _ = @import("tests/module_codec_test.zig");
    _ = @import("tests/disk_cache_test.zig");
    _ = @import("tests/cache_key_test.zig");
    _ = @import("tests/disk_module_store_test.zig");
    _ = @import("tests/tree_shaker_test.zig");
    _ = @import("domain/tree_shaking/constant_facts.zig"); // atomic tracked materialization OOM regressions
    _ = @import("domain/tree_shaking/const_materialize.zig"); // numeric post-pass retains prepass deltas on the same graph
    _ = @import("tests/linker_test.zig");
    _ = @import("tests/parallel_emit_test.zig");
    _ = @import("tests/parallel_lowering_test.zig");
    _ = @import("tests/parallel_resolve_test.zig");
    _ = @import("domain/linking/preamble_writer_test.zig"); // #4510 CJS interop 회귀 가드
    _ = @import("domain/symbol/namespace_path.zig");
    _ = @import("domain/linking/namespace_access_test.zig"); // #4596 JSX 태그 namespace 접근 색인 가드
    _ = @import("domain/linking/shared_namespace_output_test.zig");
    _ = @import("domain/linking/emit_fingerprints_test.zig");
    _ = @import("domain/linking/shared_namespace.zig");
    _ = @import("tests/emitter_test.zig");
    _ = @import("domain/emission/external_imports_test.zig");
    _ = @import("domain/emission/legal_comments.zig");
    _ = @import("tests/chunk_test.zig");
    _ = @import("domain/federation/mf_integrity.zig"); // #3422 inline test (computeSri)
    _ = @import("domain/federation/mf_contract.zig"); // #3435 P3-0 inline test (parseContract)
    _ = @import("domain/federation/mf_options.zig"); // #3318 inline test (fromDto/seam 단일소스)
    _ = @import("domain/dependency/semver.zig"); // #3437 P3-2 inline test (satisfies)
    _ = @import("domain/federation/federation_emit.zig"); // #3436/#3437 P3-1/2 inline test (verifyHostContract)
    _ = @import("tests/statement_shaker_test.zig");
    _ = runtime;
    _ = @import("tests/graph_test.zig");
    _ = @import("domain/graph/transform_prepass.zig"); // const materialization semantic graph retention
    _ = @import("domain/graph/project_root.zig");
    _ = @import("domain/graph/module_numbers.zig");
    _ = @import("domain/graph/glob.zig");
    _ = @import("tests/resolver_test.zig");
    _ = @import("tests/package_json_test.zig");
    _ = @import("tests/binding_scanner_test.zig");
    _ = @import("tests/purity_test.zig");
    _ = @import("tests/import_scanner_test.zig");
    _ = @import("tests/stmt_info_test.zig");
    _ = @import("tests/resolve_cache_test.zig");
    _ = @import("tests/types_test.zig");
    _ = @import("tests/module_test.zig");
    _ = @import("tests/plugin_test.zig");
    _ = @import("tests/require_context_resolve_test.zig");
    _ = asset_meta;
    _ = block_list;
    _ = incremental;
    _ = fs;
    _ = @import("tests/incremental_test.zig");
    _ = @import("tests/hmr_session_test.zig");
    _ = @import("adapters/output/disk.zig");
    _ = @import("adapters/output/disk_test.zig");
    _ = @import("tests/fs_test.zig");
    _ = @import("tests/filesystem_port_test.zig");
}
