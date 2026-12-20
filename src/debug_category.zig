const std = @import("std");

/// 로그 카테고리. 추가 시 이 enum 에만 이름 넣으면 됨.
pub const Category = enum {
    compiled_cache,
    /// Standalone transpile fast-path routing: `.none` / `.bindings` / `.full`
    /// and `SemanticPlanReason` hit-rate diagnostics.
    transform_plan,
    /// AST mutation 추적 — `Ast.addNode` / `addString` / `addNodeList` 시점 로그.
    /// RFC #1672 D1 (Ast mutable + clone 제거) 디버깅용. parse_arena 소유권과
    /// transformer 의 in-place append 상호작용 확인.
    ast_mutation,
    /// `Ast.addString` intern map 의 hit/miss 통계. PR #2496 의 dedupe 효과
    /// 측정용. 모듈별 (parser/transformer 두 ast 합산) dump.
    string_intern,
    /// Runtime core-js usage detection and graph prelude decisions.
    runtime_polyfills,
    /// 빌드 끝에 모듈 분류 히스토그램 출력 — 출처(node_modules/유저) · wrap 종류 ·
    /// 변환 feature(jsx/decorator/ts) · semantic 보유 여부. 빌드 작업이 어디 쏠려있는지
    /// 파악용. 다른 카테고리와 달리 멀티라인 블록을 출력한다 (`bundler.dumpModuleStats`).
    module_stats,
    /// `buildMetadataForAst` sub-phase (skip_nodes / import_bindings / require_rewrites
    /// 등) 의 per-module 분포 — wrap_kind · input size (records/bindings) · result size
    /// · 경과 ns. `--profile` 이 aggregate self-time 만 주는 것과 달리 이쪽은
    /// 모듈 단위 분포를 보고 hot 모듈/빈 결과 비율을 식별하는 용도. issue #3142.
    metadata_audit,
    /// `resolve.zig` resolver / file.exists / extensions probe 의 per-call 분포 —
    /// node_modules walk-up depth · 실패한 extension probe 횟수 · 경과 ns. issue #3142.
    resolve_audit,
    /// `graph.discover` 의 fs IO (특히 `pm.setup.read.open`) 분포 — file size ·
    /// open ns · path 길이. parallel batching/precache 여지 식별. issue #3142.
    graph_io_audit,
    /// Top-level mangle candidate per-row dump
    /// (`module\tsymbol_id\torig\tmangled\tref_count\tkind\tmod_included`).
    /// `--mangle-report` 의 집계만으로는 "1글자 이름 발급 vs 실제 출력 잔존" 격차를 식별
    /// 불가 — 이 dump 를 외부 grep 으로 bundle 과 대조해 어떤 candidate 가 짧은 이름
    /// 풀을 잠식하는지 확인. mangle 식별자 풀 미소진 진단.
    mangle_dump,
    /// Phase A (cross-module top-level) + Phase B (per-module nested) 의 1-char
    /// skip 분포 + slot/counter summary. mangle 식별자 풀 1-char 잠식 진단용.
    mangle_audit,
    /// `removeDeadStores` 가 module-level scope (scope_idx == 0) 가드로 skip 한
    /// declaration 의 개수 + size 합. mobx production define 후 dead 가 된 error
    /// message dict 같은 cascade-dead binding 식별. issue #3267 N RFC.
    dead_toplevel_audit,
    /// shared namespace preamble (`var foo_ns = {get a(){return a}, ...};`) per-entry
    /// dump — var name · export count · object literal bytes. zntc 의 inline `get`
    /// 패턴 vs esbuild/rolldown 의 arrow `__export(ns, {name:()=>val})` 패턴 격차
    /// 식별용. 큰 namespace 일수록 zntc 가 손해.
    ns_inline_audit,
    /// HMR rename 재사용 스냅샷(perf/hmr-link-rename-reuse) 진단. 특히
    /// `buildRenameSnapshot` 이 유효하지 않은 exact SymbolID를 만나
    /// 스냅샷을 폐기(capture 실패 → 다음 rebuild 가 full computeRenames)한 빈도를
    /// 관측. 실앱(RN 8067 모듈)에서 null capture 가 실제로 0 인지 확인용 (F5).
    rename_reuse,
    /// HMR 위상 보존(canPreserveTopology) fallback 게이트 진단 — 보존 경로 진입이 거부될 때
    /// 걸린 게이트(plugin/splitting/lazy/inject/run_before_main/worker/emit_chunk/non-dev)를
    /// 전부 출력. mobile-seller 가 무엇 때문에 fallback 하는지 측정용.
    topology_preserve,

    /// 카테고리 이름으로 enum 조회 (공백 제거 + 대소문자 무시).
    pub fn fromString(s: []const u8) ?Category {
        const trimmed = std.mem.trim(u8, s, " \t");
        if (trimmed.len == 0) return null;
        inline for (@typeInfo(Category).@"enum".field_names) |name| {
            if (std.ascii.eqlIgnoreCase(trimmed, name)) {
                return @field(Category, name);
            }
        }
        return null;
    }
};
