// bundler_test.zig — 테스트 허브 (실제 테스트는 bundler_test/ 하위 파일에 있음)
//
// 카테고리별 분리:
//   basic.zig              — 기본 번들링, 링커, re-export, scope hoisting, circular
//   typescript_format.zig  — TypeScript, deep chain, real-world, format, edge, complex
//   compat.zig             — Rollup/esbuild/Bun/Rolldown/Webpack 호환성, stress
//   default_deconflict.zig — default export, deconflict, assignment, TS/circular 고급
//   patterns.zig           — real-world 패턴, error, format 고급, mixed, hoisting
//   expressions.zig        — expression, new, codegen, class, module, control flow, async
//   jsx.zig                — JSX 컴포넌트, TS 고급, deconflict, edge
//   resolution.zig         — package.json, extension, dynamic import, namespace, JSON
//   tree_shake.zig         — tree shaking, @__PURE__, sideEffects, integration
//   cjs_esm.zig            — CJS interop, ESM wrap, TLA
//   splitting_dev.zig      — code splitting, dev mode, profiling
//   minify_loader.zig      — minify, asset loader, scope hoist regression
//   plugin_misc.zig        — plugin, worker, Flow, ESM live binding, JSX auto, RN, misc
//   function_map.zig       — Metro x_facebook_sources function map 번들러 통합 테스트

comptime {
    _ = @import("scenarios/basic.zig");
    _ = @import("scenarios/typescript_format.zig");
    _ = @import("scenarios/compat.zig");
    _ = @import("scenarios/default_deconflict.zig");
    _ = @import("scenarios/consumer_local_lifetime.zig");
    _ = @import("scenarios/plain_import_alias.zig");
    _ = @import("scenarios/patterns.zig");
    _ = @import("scenarios/expressions.zig");
    _ = @import("scenarios/jsx.zig");
    _ = @import("scenarios/resolution.zig");
    _ = @import("scenarios/tree_shake.zig");
    _ = @import("scenarios/cjs_esm.zig");
    _ = @import("scenarios/preserved_cycle_semantics.zig");
    _ = @import("scenarios/cjs_native_namespace.zig");
    _ = @import("scenarios/splitting_dev.zig");
    _ = @import("scenarios/splitting_mangle.zig");
    _ = @import("scenarios/minify_loader.zig");
    _ = @import("scenarios/lowered_tla_publication.zig");
    _ = @import("scenarios/native_module_using.zig");
    _ = @import("scenarios/native_module_await_using.zig");
    _ = @import("scenarios/plugin_misc.zig");
    _ = @import("scenarios/function_map.zig");
    _ = @import("scenarios/virtual_ns_treeshake.zig");
    _ = @import("scenarios/ns_member_shadow.zig");
    _ = @import("scenarios/exports_name_dedup.zig");
    _ = @import("scenarios/import_mutation.zig");
    _ = @import("scenarios/lowering_rename_leak.zig");
    _ = @import("scenarios/manual_chunks.zig");
    _ = @import("scenarios/runtime_helper_shadow.zig");
    _ = @import("scenarios/mangle_edge_cases.zig");
    _ = @import("scenarios/polyfill_edge_cases.zig");
    _ = @import("scenarios/multi_format.zig");
    _ = @import("scenarios/incremental_bench.zig");
    _ = @import("scenarios/incremental_bench_v2.zig");
    _ = @import("scenarios/incremental_bench_v4.zig");
    _ = @import("scenarios/link_subphase_bench.zig");
    _ = @import("scenarios/ns_dblfree_repro.zig");
    _ = @import("../domain/graph/transform_prepass.zig");
    _ = @import("namespace_access_test.zig");
}

test {
    _ = @import("scenarios/barrel_import_target.zig");
}

test {
    _ = @import("scenarios/namespace_holder_hygiene.zig");
}

test {
    _ = @import("scenarios/preserved_cycle_cache.zig");
}

test {
    _ = @import("scenarios/preserved_native_default.zig");
}
