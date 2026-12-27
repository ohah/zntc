//! ZNTC Bundler — Compiled output cache
//!
//! 모듈 단위 Transformer→Codegen 결과 (`CompiledModule`) 를 input hash 로 키잉하여
//! HMR/watch rebuild 시 변경되지 않은 모듈의 emit 을 스킵한다.
//!
//! ### input_hash 구성 (in-memory cache 한정)
//! `mtime_ns + source_hash + options_hash(수동) + used_names_hash + import_records_hash`.
//! `options_hash` 는 emit 영향 필드만 수동 집계 — slice 필드 (`plugins` /
//! `define` / `drop_labels` / `polyfills` / `run_before_main`) 때문에 comptime
//! reflection (`autoHash`) 은 부적합.
//!
//! ### 장기 확장 포인트 (persistent disk cache 도입 시 반드시 추가)
//! 현재 구성은 동일 binary 프로세스 내에서만 정확하다. 디스크 캐시/크로스프로세스
//! 공유로 확장할 때는 아래 차원이 누락되면 stale output 이 발생한다:
//!
//! 1. `compiler_build_hash` — ZNTC binary rebuild 시 semantic/transformer 로직이
//!    바뀌어 동일 source 여도 emit 결과 다름. in-memory 에서는 restart 로 대체
//!    되지만 disk cache 에서는 필수. Bazel/Turborepo 의 `tool_version` 과 동일
//!    개념 (build.zig 에서 git SHA / timestamp 주입).
//! 2. Merkle DAG — `import_records_hash` 가 specifier + resolved id 만 다루므로
//!    imported 모듈의 mangle/export rename 을 놓친다. 각 모듈의
//!    `final_hash = local + Σ(dep.final_hash)` 로 확장.
//! 3. `plugin_version` — 포인터 identity 는 process 내 한정. user plugin 저자가
//!    명시하는 version 필드 도입 (AST plugin epic 이후 재평가).

const std = @import("std");
const Module = @import("../graph/module.zig").Module;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const ResolveCache = @import("../dependency/resolve_cache.zig").ResolveCache;
const emitter = @import("../emission/emitter.zig");
const EmitOptions = emitter.EmitOptions;
const CompiledModule = @import("compiled_module.zig").CompiledModule;
const SourceMap = @import("../../../codegen/sourcemap.zig");

// ===========================================================================
// InputHasher — Wyhash 기반 순차 update 빌더
// ===========================================================================

/// cache key 구성 전용 해시 빌더. 길이 prefix 로 boundary 충돌 방지.
pub const InputHasher = struct {
    inner: std.hash.Wyhash,

    pub fn init(seed: u64) InputHasher {
        return .{ .inner = std.hash.Wyhash.init(seed) };
    }

    pub fn addU64(self: *InputHasher, v: u64) void {
        self.inner.update(std.mem.asBytes(&v));
    }

    pub fn addU32(self: *InputHasher, v: u32) void {
        self.inner.update(std.mem.asBytes(&v));
    }

    pub fn addI128(self: *InputHasher, v: i128) void {
        self.inner.update(std.mem.asBytes(&v));
    }

    pub fn addBool(self: *InputHasher, v: bool) void {
        self.inner.update(&[_]u8{if (v) 1 else 0});
    }

    /// 길이 prefix 로 "ab"+"cd" 와 "abc"+"d" 의 boundary 충돌을 방지한다.
    pub fn addStr(self: *InputHasher, s: []const u8) void {
        self.addU64(s.len);
        self.inner.update(s);
    }

    pub fn addOptStr(self: *InputHasher, s: ?[]const u8) void {
        if (s) |v| {
            self.addBool(true);
            self.addStr(v);
        } else self.addBool(false);
    }

    pub fn addStrList(self: *InputHasher, list: []const []const u8) void {
        self.addU64(list.len);
        for (list) |s| self.addStr(s);
    }

    pub fn final(self: *InputHasher) u64 {
        return self.inner.final();
    }
};

// ===========================================================================
// hashEmitOptions — 수동 options_hash (emit 영향 필드만)
// ===========================================================================

/// `EmitOptions` 필드 개수. 구조체가 바뀌면 이 값을 갱신하고 hashEmitOptions
/// 에 새 필드를 반영해야 한다 — comptime 에 필드 누락을 감지하는 fail-stop.
/// 누락이 invisible bug (stale cache) 로 번지므로 이 barrier 는 load-bearing.
///
/// **`intentionally_unhashed`**: 의도적으로 hash 에서 제외하는 필드 화이트리스트.
/// 새 필드 추가 시 (a) hashEmitOptions 에 등록 또는 (b) 본 화이트리스트에 추가 — 둘
/// 중 하나 필수. 새 필드를 "안 적어도 통과" 처리 금지 (silent stale cache 회귀).
///
/// 현 화이트리스트:
/// - `skip_bundle_output`: emit_concat (full bundle) + emit_sourcemap_finalize 만 skip.
///   emit_module_pass 의 per-module 결과 (dev_codes / compiled_cache entry) 는 동일하므로
///   module-level cache key 에 영향 없음. dev_mode incremental rebuild 가 first=false 만
///   set 해도 first build 의 entry 와 동일 input_hash → cache hit.
const expected_emit_options_field_count: usize = 80;
const intentionally_unhashed_fields = [_][]const u8{
    "skip_bundle_output",
    // Per-build counters affect diagnostics only.
    "dead_toplevel_audit",
    "metafile",
    // Applied to the text of the finished file.
    "ascii_only",
    // PR-3b-i: 어느 청크를 outputs 로 쓸지(chunk 선택)만 거르고 per-module 컴파일 결과는
    // 동일하므로 module-level cache key 와 무관 (skip_bundle_output 과 동일 성격).
    "restrict_to_chunk",
    // Decides what stands around an `import()` in the finished chunk, not how a module is compiled.
    "chunk_css_sheets",
    "page_links_css",
    // Goes into the names of the files only.
    "entry_name_salt",
    // Works on the finished bundle.
    "host",
    // Takes an error, decides nothing.
    "hook_ctx",
};

comptime {
    const actual = @typeInfo(EmitOptions).@"struct".field_names.len;
    if (actual != expected_emit_options_field_count) {
        @compileError(std.fmt.comptimePrint(
            "EmitOptions 필드 개수 변경 감지 (expected {d}, actual {d}). " ++
                "compiled_cache.zig hashEmitOptions 를 업데이트 후 expected 값을 맞추세요.",
            .{ expected_emit_options_field_count, actual },
        ));
    }
}

/// EmitOptions 의 emit 결과에 영향을 주는 모든 필드를 순차 hash.
pub fn hashEmitOptions(h: *InputHasher, options: *const EmitOptions) void {
    h.addBool(options.native_self_default_import != null);
    if (options.native_self_default_import) |capability| {
        h.addU32(capability.owner.index.toU32());
        h.addStr(capability.quoted_specifier);
        // The owner address and observed-emission pointer are local to this
        // invocation. Their addresses/previous values do not select bytes.
    }
    h.addBool(options.synchronous_module_environment != null);
    if (options.synchronous_module_environment) |environment| {
        h.addStr(environment.environment_name);
        h.addStr(environment.prefix);
        h.addU64(@intCast(environment.dependencies.len));
        for (environment.dependencies) |dependency| h.addU32(dependency.toU32());
    }
    // The actual selected guard binding changes raw per-module call bytes.
    h.addOptStr(options.entry_guard_runtime_name);
    // This pointer is process-local; cache the actual public cell/source
    // mapping and selected output names, never a compiler owner token.
    h.addBool(options.native_module_publication != null);
    if (options.native_module_publication) |plan| h.addU64(plan.fingerprint());
    // Final compiler path projections affect bytes. Hash node/value content,
    // never map addresses or iteration order. The emitter additionally refuses
    // module-cache reuse while a final artifact projection is installed.
    h.addBool(options.compiler_literal_overrides != null);
    if (options.compiler_literal_overrides) |literals| {
        h.addU64(@intCast(literals.count()));
        var combined: u64 = 0;
        var iterator = literals.iterator();
        while (iterator.next()) |entry| {
            var item = InputHasher.init(0);
            item.addU32(entry.key_ptr.*);
            item.addStr(entry.value_ptr.*);
            combined ^= item.final();
        }
        h.addU64(combined);
    }

    h.addU32(@backingInt(options.format));
    // Deferred emission has an owned writer result as well as code bytes.
    // Hash its role, never a transient output pointer or previously written value.
    h.addBool(options.defer_async_entry_exports != null);
    if (options.defer_async_entry_exports) |deferred| {
        h.addU32(deferred.module_index);
        h.addBool(deferred.cjs_value);
        h.addBool(deferred.assign_cjs);
        h.addBool(deferred.pm_protocol);
        h.addBool(deferred.internal_module);
    }
    h.addBool(options.deferred_module_exports != null);
    if (options.deferred_module_exports) |contexts| {
        h.addU64(@intCast(contexts.len));
        for (contexts) |context| {
            h.addU32(context.module_index);
            h.addBool(context.cjs_value);
            h.addBool(context.assign_cjs);
            h.addBool(context.pm_protocol);
            h.addBool(context.internal_module);
        }
    }
    h.addBool(options.preinitialized_esm_namespace != null);
    if (options.preinitialized_esm_namespace) |namespace| {
        h.addU32(@backingInt(namespace.module));
        h.addU32(@backingInt(namespace.inner));
    }
    h.addBool(options.minify_whitespace);
    h.addBool(options.minify_syntax);
    h.addBool(options.decl_coalesce_disabled);
    h.addBool(options.minify_identifiers);
    // sourcemap: SourceMapOptions — 하위 필드 각각 해시. lazy 는 emit 경로 분기
    // (JSON vs builder 이관) → cache 키 분리 필수.
    h.addBool(options.sourcemap.enable);
    h.addBool(options.sourcemap.debug_ids);
    h.addBool(options.sourcemap.function_map);
    h.addBool(options.sourcemap.lazy);
    h.addOptStr(options.sourcemap.source_root);
    h.addBool(options.sourcemap.sources_content);
    h.addBool(options.dev_mode);
    // code_splitting 은 dev init lowering(__zntc_modules vs init_X)을 가른다 → 출력 영향, hash 필수.
    h.addBool(options.code_splitting);
    // lazy_compilation 은 useDevModuleRegistry()/isDevSplit() 분기를 가른다 → emit 출력 영향, hash 필수.
    h.addBool(options.lazy_compilation);
    h.addOptStr(options.root_dir);
    h.addBool(options.react_refresh);
    // RN refresh runtime dev_id — emit 시 __zntc_g.__zntc_refresh_id 한 줄 주입 여부/값에
    // 영향 → cache 키 분리 필수 (null vs 특정 dev_id 가 다른 출력).
    h.addOptStr(options.react_refresh_runtime_dev_id);
    h.addBool(options.worklet_transform);
    h.addOptStr(options.worklet_plugin_version);
    h.addBool(options.collect_module_codes);
    // skip_bundle_output 은 emit_concat (full bundle) + emit_sourcemap_finalize 만 skip —
    // emit_module_pass 가 만드는 per-module 결과 (dev_codes / compiled_cache entry) 는
    // 동일하다. 따라서 hash 에서 *제외*. incremental rebuild 가 dev_mode 패키지로
    // skip_bundle_output=true 를 set 해도 first build 의 compiled_cache entry 와 동일한
    // input_hash → cache hit. (이전엔 "일관성" 명목으로 hash 에 포함했으나 실측 결과
    // dev_server 의 first/rebuild 옵션 불일치 → 전체 cache miss 발생, root cause 였음.)

    h.addU64(options.define.len);
    for (options.define) |d| {
        h.addStr(d.key);
        h.addStr(d.value);
    }

    h.addBool(options.experimental_decorators);
    h.addBool(options.emit_decorator_metadata);
    h.addBool(options.use_define_for_class_fields);
    h.addBool(options.verbatim_module_syntax);
    // UnsupportedFeatures 는 packed struct → asBytes 로 일괄 hash
    h.inner.update(std.mem.asBytes(&options.unsupported));
    h.addU32(@backingInt(options.platform));
    h.addStr(options.public_path);
    h.addOptStr(options.banner_js);
    h.addOptStr(options.footer_js);
    h.addOptStr(options.intro_js);
    h.addOptStr(options.outro_js);
    h.addOptStr(options.global_name);
    // #1824 IIFE external globals 매핑 — spec/global 둘 다 hash 에 포함해 cache 분리.
    h.addU64(options.globals.len);
    for (options.globals) |g| {
        h.addStr(g.specifier);
        h.addStr(g.global_name);
    }
    h.addOptStr(options.out_extension_js);
    // chunk_css_hrefs: 청크별 CSS link prologue 주입 여부/대상이 emit 출력에
    // 직접 반영 → cache 키에 포함.
    if (options.chunk_css_hrefs) |hrefs| {
        h.addBool(true);
        h.addU64(hrefs.len);
        for (hrefs) |hr| h.addOptStr(hr);
    } else h.addBool(false);
    h.addStr(options.output_filename);
    h.addBool(options.charset_utf8);
    h.addU32(@backingInt(options.codegenQuotes()));
    h.addStr(options.entry_names);
    h.addStr(options.chunk_names);
    h.addStr(options.asset_names);
    h.addU32(@backingInt(options.legal_comments));
    h.addU32(options.line_limit);
    h.addBool(options.keep_names);
    h.addStrList(options.drop_labels);
    h.addStrList(options.pure);
    h.addU32(@backingInt(options.output_exports));
    h.addU32(@backingInt(options.jsx_runtime));
    h.addStr(options.jsx_factory);
    h.addStr(options.jsx_fragment);
    h.addStr(options.jsx_import_source);

    // plugins: in-memory cache 한정 — name + 훅 함수 포인터 identity 로 식별.
    // disk cache 로 가면 plugin_version 필드 도입 필요 (파일 상단 장기 확장 포인트 3).
    h.addU64(options.plugins.len);
    for (options.plugins) |p| {
        h.addStr(p.name);
        h.addU64(@intFromPtr(p.context));
        // 훅 포인터 집합도 plugin identity 의 일부 (동일 name 의 다른 구현 구분)
        h.addU64(if (p.resolveId) |f| @intFromPtr(f) else 0);
        h.addU64(if (p.load) |f| @intFromPtr(f) else 0);
        h.addU64(if (p.transform) |f| @intFromPtr(f) else 0);
        h.addU64(if (p.renderChunk) |f| @intFromPtr(f) else 0);
        h.addU64(if (p.generateBundle) |f| @intFromPtr(f) else 0);
    }

    h.addU64(options.polyfills.len);
    for (options.polyfills) |poly| {
        h.addStr(poly.name);
        h.addStr(poly.content);
    }

    h.addStrList(options.run_before_main);
    h.addBool(options.configurable_exports);
    h.addBool(options.strict_execution_order);
    h.addBool(options.entry_error_guard);
    h.addBool(options.strict_scope);
    h.addStrList(options.silent_console_error_patterns);
    h.addBool(options.iife_split_factory);
    h.addBool(options.preserve_modules);
    h.addOptStr(options.preserve_modules_root);
    // #1961 PR 1f: transform_options_base — emit 시점에는 EmitOptions 의 다른 필드 (정의된
    // experimental_decorators 등) 와 동일 값이라 redundant 지만, fingerprint 의 단일 source
    // 로 base 가 변할 때 cache invalidation 보장.
    h.addBool(options.transform_options_base.minify_whitespace);
    h.addBool(options.transform_options_base.minify_syntax);
    h.addBool(options.transform_options_base.experimental_decorators);
    h.addBool(options.transform_options_base.emit_decorator_metadata);
    h.addBool(options.transform_options_base.use_define_for_class_fields);
    h.addBool(options.transform_options_base.verbatim_module_syntax);
    h.addBool(options.transform_options_base.keep_names);
    h.addBool(options.transform_options_base.tla_entry_exports_awaited);
    h.addBool(options.transform_options_base.native_async_module_boundaries);
    h.addBool(options.transform_options_base.early_export_reads_undefined);
    h.addU64(@bitCast(options.transform_options_base.unsupported));
    // #4598 `tla_chunk_wrapped` 는 여기 따로 안 넣는다 — `format`·`code_splitting`·
    // `unsupported` 로 **완전히 결정되는 파생값**이고 셋 다 이미 위에서 해싱된다.
    // ⚠️ 게이트에 위 셋이 아닌 입력(예: `options.output.len`)을 추가하면 그 입력을
    //    반드시 여기 함께 넣어야 한다. 안 그러면 두 빌드가 같은 키를 공유한다.

    h.addOptStr(options.browser_worker_base);
    // worker_map_per_module: HashMap iteration 순서 무관하게 결정적 hash. entry 별 sub-hash
    // 를 XOR aggregate. outer key (module 절대 경로) 가 entry 마다 unique 라 XOR 충돌 가능성
    // 없음 (서로 다른 sub-hash 가 같은 값일 확률만 존재 → 64-bit 에서 무시).
    if (options.worker_map_per_module) |outer| {
        h.addU64(outer.count());
        var combined: u64 = 0;
        var oit = outer.iterator();
        while (oit.next()) |oe| {
            var sub = InputHasher.init(0);
            sub.addStr(oe.key_ptr.*);
            sub.addU64(oe.value_ptr.count());
            var iit = oe.value_ptr.iterator();
            while (iit.next()) |ie| {
                sub.addStr(ie.key_ptr.*);
                sub.addStr(ie.value_ptr.*);
            }
            combined ^= sub.final();
        }
        h.addU64(combined);
    } else {
        h.addU64(0);
    }
}

/// Cached code cannot replay an owned deferred writer or a current output
/// artifact's exact literal projection. This gate precedes cache lookup/write.
pub fn canCacheModule(options: *const EmitOptions) bool {
    return options.defer_async_entry_exports == null and options.deferred_module_exports == null and
        options.compiler_literal_overrides == null and options.synchronous_module_environment == null and
        options.native_self_default_import == null;
}

/// 전체 emit 에 1회만 계산하면 되는 options_hash 를 캐싱용으로 반환.
pub fn computeOptionsHash(options: *const EmitOptions) u64 {
    var h = InputHasher.init(0);
    hashEmitOptions(&h, options);
    return h.final();
}

/// **디스크 캐시(#4438)용** options_hash. `computeOptionsHash` 와 같되 plugin 을 포인터 identity
/// (`@intFromPtr`)가 아니라 **이름 + 훅 존재 비트**로 식별한다 — 포인터는 프로세스 재시작마다
/// 바뀌어(ASLR) disk 키가 매 실행 달라지므로(in-memory 와 달리 disk 는 프로세스 간 안정해야 함).
/// 같은 이름·훅 모양의 **다른 IMPL**: 빌트인 plugin 은 `build_id`(zts git SHA)로, user plugin 은
/// `plugin_version`(향후, AST plugin epic)으로 구분 — 그 전까지는 user plugin impl 변경이
/// disk 캐시를 무효화하지 못하는 한계(commit/재설치로 우회).
pub fn computeDiskOptionsHash(options: *const EmitOptions) u64 {
    var no_plugins = options.*; // 값 복사(슬라이스 헤더만) — plugins 만 비워 포인터 해시 제외
    no_plugins.plugins = &.{};
    var h = InputHasher.init(0);
    h.addU64(computeOptionsHash(&no_plugins)); // plugins 외 전체 옵션(안정)
    h.addU64(options.plugins.len);
    for (options.plugins) |p| {
        h.addStr(p.name);
        var hooks: u8 = 0; // 훅 존재 비트(포인터 아님 → 안정)
        if (p.resolveId != null) hooks |= 1;
        if (p.load != null) hooks |= 2;
        if (p.transform != null) hooks |= 4;
        if (p.renderChunk != null) hooks |= 8;
        if (p.generateBundle != null) hooks |= 16;
        h.addU64(hooks);
    }
    return h.final();
}

// ===========================================================================
// computeInputHash — 모듈별 최종 hash
// ===========================================================================

/// 모듈 emit 결과에 영향을 주는 모든 외부 상태를 결합.
/// `used_export_names == null` = "모두 사용" sentinel (tree-shaking 미적용).
/// `options_hash` 는 caller 가 computeOptionsHash 로 1회 계산한 값 재사용.
/// `graph` 는 `ModuleIndex` → path 조회용. `ModuleIndex` 자체는 빌드 간
/// 재할당되므로 path 로 hash 해야 initial/rebuild 간 input_hash 가 안정적.
pub fn computeInputHash(
    module: *const Module,
    options_hash: u64,
    used_export_names: ?[]const []const u8,
    graph: *const ModuleGraph,
    /// #4535: ModuleIndex → provider 의 `Linker.computeEmitFingerprints` (completed SCC dependency table).
    /// 소비자 emit 바이트가 관측하는 provider 의 post-link 상태(wrap_kind/상수값/canonical 이름 등)를
    /// **re-export barrel 통한 전이까지** 키에 접는다. 빈 slice = folding 비활성(non-incremental /
    /// dev / linker 없음 — 종전 동작). ⚠️ **deep** 값이라 아래 per-record fold 와 own-index fold
    /// 둘 다 필요 — own-index fold(자신의 deep)가 consumer-induced wrap flip 을, per-record fold 가
    /// 각 provider 변경을 잡는다(어느 쪽도 제거하면 stale-hit).
    provider_emit_fps: []const u64,
) u64 {
    var h = InputHasher.init(0);
    h.addI128(module.mtime);
    // 플러그인 load/transform 이후 실제 파싱·분석·emit 입력. 같은 파일 mtime 과
    // 같은 플러그인 identity 에서 transform 결과만 바뀌어도 stale emit 재사용 금지.
    h.addStr(module.source);
    h.addU64(options_hash);

    if (used_export_names) |names| {
        h.addBool(true);
        h.addStrList(names);
    } else h.addBool(false);

    // #4535: 이 모듈 **자신의** emit_fingerprint 도 접는다 — 다른 모듈이 `require()`/`import`
    // 를 추가해 이 모듈의 wrap_kind/exports_kind 가 flip 되면(consumer-induced), 자기 source/
    // mtime 은 그대로여도 자기 emit 바이트가 바뀐다. provider fingerprint(아래 import 루프)만으론
    // 이 self-flip 을 못 잡는다.
    const own_idx = module.index.toUsize();
    if (own_idx < provider_emit_fps.len) h.addU64(provider_emit_fps[own_idx]);

    h.addU64(module.import_records.len);
    for (module.import_records) |rec| {
        h.addStr(rec.specifier);
        h.addBool(rec.is_external);
        h.addU32(@backingInt(rec.kind));
        // resolved 는 `graph.getModule(index).path` 로 hash — ModuleIndex 는 빌드 간
        // 재할당되므로 path 가 안정적. external/unresolved 는 specifier 만.
        if (rec.is_external or rec.resolved.isNone()) {
            h.addBool(false);
        } else {
            h.addBool(true);
            if (graph.getModule(rec.resolved)) |resolved_mod| {
                h.addStr(resolved_mod.path);
            } else {
                // 방어: 범위 밖이면 stable sentinel 로 hash (극히 이례적).
                h.addStr("");
            }
            // #4535: provider 의 emit fingerprint 를 접는다 — provider 내용/wrap 이 바뀌어
            // 소비자 emit 바이트가 바뀌어야 하는데 소비자 source/path 는 그대로인 stale-hit 방지.
            const ridx = rec.resolved.toUsize();
            if (ridx < provider_emit_fps.len) h.addU64(provider_emit_fps[ridx]);
        }
    }

    return h.final();
}

// ===========================================================================
// CompiledOutputCache — path → (hash, compiled)
// ===========================================================================

/// HMR/watch 경로에서 변경 안 된 모듈의 emit 을 스킵하기 위한 in-memory cache.
/// 스레드 안전성: 호출자가 serialize 해서 사용 (emit 병렬 루프 진입 전 lookup,
/// 이후 순차 put 패턴). emit loop 내부에서 병렬로 put/tryHit 하지 않는다.
pub const CompiledOutputCache = struct {
    allocator: std.mem.Allocator,
    /// absolute path → entry. key 는 cache 가 owning.
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    /// 디버그: 실측용 hit/miss 카운터. emit 루프 밖에서 주기적으로 읽어 리셋.
    hits: u64 = 0,
    misses: u64 = 0,
    skipped_no_mtime: u64 = 0,
    /// PR-B: emit fast-path 의 options 변동 가드. 직전 빌드 options_hash. emit 진입 시 현재와
    /// 비교해 다르면(드묾) fast-path 전역 off → 전 모듈 full source-hash(stale 방지).
    last_options_hash: u64 = 0,

    /// The number of the current build, for `dropUnused`.
    build: u64 = 0,

    pub const Entry = struct {
        input_hash: u64,
        compiled: CompiledModule,
        last_used: u64,
    };

    pub fn init(allocator: std.mem.Allocator) CompiledOutputCache {
        return .{
            .allocator = allocator,
            .entries = .empty,
        };
    }

    pub const Stats = struct { hits: u64, misses: u64, skipped: u64 };

    /// 현재 카운터를 snapshot 으로 반환하고 0 으로 리셋.
    pub fn takeStats(self: *CompiledOutputCache) Stats {
        const s: Stats = .{ .hits = self.hits, .misses = self.misses, .skipped = self.skipped_no_mtime };
        self.hits = 0;
        self.misses = 0;
        self.skipped_no_mtime = 0;
        return s;
    }

    pub fn deinit(self: *CompiledOutputCache) void {
        self.clear();
        self.entries.deinit(self.allocator);
    }

    /// 모든 엔트리 해제 (key + CompiledModule 소유 자원).
    pub fn clear(self: *CompiledOutputCache) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.compiled.deinit(self.allocator);
        }
        self.entries.clearRetainingCapacity();
    }

    /// `input_hash` 일치 시 cache 소유의 compiled 포인터 반환 (borrow, 호출자 free 금지).
    pub fn tryHit(self: *CompiledOutputCache, path: []const u8, input_hash: u64) ?*const CompiledModule {
        const ptr = self.entries.getPtr(path) orelse {
            self.misses += 1;
            return null;
        };
        if (ptr.input_hash != input_hash) {
            self.misses += 1;
            return null;
        }
        self.hits += 1;
        ptr.last_used = self.build;
        return &ptr.compiled;
    }

    /// PR-B: hash 검증 없이 path 로 직전 Entry borrow(카운터 불변). emit fast-path 가 이번 빌드
    /// unchanged(reparse 안 됨)로 판정한 모듈에만 쓴다 — unchanged 면 input 물리 불변이라 저장
    /// input_hash 가 자기 자신과 일치(tryHit 자기 hit 과 동치). caller 가 input_hashes[i] 에
    /// ent.input_hash 를 그대로 재사용해 Phase 2.5 put 정합 유지.
    pub fn peekEntry(self: *CompiledOutputCache, path: []const u8) ?*const Entry {
        const entry = self.entries.getPtr(path) orelse return null;
        entry.last_used = self.build;
        return entry;
    }

    /// Forget the modules that the last build did not have. One that comes back is emitted again,
    /// so that its code can be sent.
    pub fn dropUnused(self: *CompiledOutputCache) !void {
        var unused: std.ArrayList([]const u8) = .empty;
        defer unused.deinit(self.allocator);
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.last_used != self.build) try unused.append(self.allocator, entry.key_ptr.*);
        }
        for (unused.items) |path| self.invalidate(path);
    }

    /// emit 결과를 cache 에 저장. `compiled` 의 slice 들은 cache allocator 로 dupe.
    /// 기존 엔트리가 있으면 해제 후 교체.
    pub fn put(
        self: *CompiledOutputCache,
        path: []const u8,
        input_hash: u64,
        compiled: CompiledModule,
    ) !void {
        const owned = try compiled.dupe(self.allocator);
        errdefer owned.deinit(self.allocator);

        if (self.entries.getPtr(path)) |existing| {
            existing.compiled.deinit(self.allocator);
            existing.* = .{ .input_hash = input_hash, .compiled = owned, .last_used = self.build };
            return;
        }

        const owned_key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_key);
        try self.entries.put(self.allocator, owned_key, .{ .input_hash = input_hash, .compiled = owned, .last_used = self.build });
    }

    /// 디버그 로그에 hit/miss stats 출력 + 카운터 리셋. `ZNTC_DEBUG=compiled_cache`
    /// 비활성 시 takeStats 호출도 스킵 — counter 부작용 없음.
    /// `prefix` 는 caller 가 추가할 선행 키 (예: "first=true "). 빈 문자열이면 prefix 없음.
    pub fn logStats(self: *CompiledOutputCache, trace: @import("../../ports/runtime.zig").Trace, prefix: []const u8) void {
        if (!trace.enabled(.compiled_cache)) return;
        const stats = self.takeStats();
        trace.print(
            .compiled_cache,
            "{s}hits={d} misses={d} no_mtime_skipped={d} (entries={d})\n",
            .{ prefix, stats.hits, stats.misses, stats.skipped, self.entries.count() },
        );
    }

    /// 특정 경로 엔트리를 무효화 (파일 삭제/graph 변경 시).
    pub fn invalidate(self: *CompiledOutputCache, path: []const u8) void {
        if (self.entries.fetchRemove(path)) |kv| {
            self.allocator.free(kv.key);
            var compiled = kv.value.compiled;
            compiled.deinit(self.allocator);
        }
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "InputHasher: boundary prefix 로 concat 충돌 방지" {
    var a = InputHasher.init(0);
    a.addStr("ab");
    a.addStr("cd");

    var b = InputHasher.init(0);
    b.addStr("abc");
    b.addStr("d");

    try std.testing.expect(a.final() != b.final());
}

test "InputHasher: 동일 입력은 동일 해시" {
    var a = InputHasher.init(0);
    a.addU64(42);
    a.addStr("foo");
    a.addStrList(&.{ "x", "yy" });

    var b = InputHasher.init(0);
    b.addU64(42);
    b.addStr("foo");
    b.addStrList(&.{ "x", "yy" });

    try std.testing.expectEqual(a.final(), b.final());
}

test "computeInputHash: transformed source participates in cache key (#2038)" {
    const alloc = std.testing.allocator;

    var resolve_cache = ResolveCache.init(alloc, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer resolve_cache.deinit();
    var graph = ModuleGraph.init(alloc, &resolve_cache);
    defer graph.deinit();

    var a = Module.init(@fromBackingInt(@intCast(0)), "/entry.ts");
    var b = Module.init(@fromBackingInt(@intCast(0)), "/entry.ts");
    a.mtime = 123;
    b.mtime = 123;
    a.source = "console.log('plugin output A');";
    b.source = "console.log('plugin output B');";

    const hash_a = computeInputHash(&a, 0xCAFE, null, &graph, &.{});
    const hash_b = computeInputHash(&b, 0xCAFE, null, &graph, &.{});
    try std.testing.expect(hash_a != hash_b);
}

test "computeInputHash: unchanged transformed source keeps cache key stable (#2038)" {
    const alloc = std.testing.allocator;

    var resolve_cache = ResolveCache.init(alloc, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer resolve_cache.deinit();
    var graph = ModuleGraph.init(alloc, &resolve_cache);
    defer graph.deinit();

    var a = Module.init(@fromBackingInt(@intCast(0)), "/entry.ts");
    var b = Module.init(@fromBackingInt(@intCast(0)), "/entry.ts");
    a.mtime = 123;
    b.mtime = 123;
    a.source = "console.log('same plugin output');";
    b.source = "console.log('same plugin output');";

    const hash_a = computeInputHash(&a, 0xCAFE, null, &graph, &.{});
    const hash_b = computeInputHash(&b, 0xCAFE, null, &graph, &.{});
    try std.testing.expectEqual(hash_a, hash_b);
}

test "CompiledOutputCache: put → tryHit 성공" {
    const alloc = std.testing.allocator;
    var cache = CompiledOutputCache.init(alloc);
    defer cache.deinit();

    const code = try alloc.dupe(u8, "const x = 1;");
    const compiled: CompiledModule = .{ .code = code };

    try cache.put("/path/a.ts", 0xDEADBEEF, compiled);
    // put 내부에서 dupe — caller 소유 slice 는 별도로 해제해야 함
    alloc.free(code);

    const hit = cache.tryHit("/path/a.ts", 0xDEADBEEF);
    try std.testing.expect(hit != null);
    try std.testing.expect(hit.?.code != null);
    try std.testing.expectEqualStrings("const x = 1;", hit.?.code.?);
}

test "CompiledOutputCache: tryHit 은 hash 불일치 시 null" {
    const alloc = std.testing.allocator;
    var cache = CompiledOutputCache.init(alloc);
    defer cache.deinit();

    const code = try alloc.dupe(u8, "x");
    defer alloc.free(code);
    try cache.put("/path/a.ts", 1, .{ .code = code });

    try std.testing.expect(cache.tryHit("/path/a.ts", 2) == null);
    try std.testing.expect(cache.tryHit("/path/b.ts", 1) == null);
}

test "CompiledOutputCache: invalidate 는 엔트리 제거" {
    const alloc = std.testing.allocator;
    var cache = CompiledOutputCache.init(alloc);
    defer cache.deinit();

    const code = try alloc.dupe(u8, "x");
    defer alloc.free(code);
    try cache.put("/path/a.ts", 1, .{ .code = code });

    cache.invalidate("/path/a.ts");
    try std.testing.expect(cache.tryHit("/path/a.ts", 1) == null);
}

test "public entry compiler path literals exclude module caching and hash their contents" {
    const a = std.testing.allocator;
    var left: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    defer left.deinit(a);
    var right: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    defer right.deinit(a);
    const text = try a.dupe(u8, "\"./body.js\"");
    defer a.free(text);
    try left.put(a, 7, text);
    try left.put(a, 9, "\"init\"");
    try right.put(a, 9, "\"init\"");
    try right.put(a, 7, "\"./body.js\"");
    var first: EmitOptions = .{};
    try std.testing.expect(canCacheModule(&first));
    first.compiler_literal_overrides = &left;
    const second: EmitOptions = .{ .compiler_literal_overrides = &right };
    try std.testing.expect(!canCacheModule(&first));
    try std.testing.expect(!canCacheModule(&second));
    try std.testing.expectEqual(computeOptionsHash(&first), computeOptionsHash(&second));
    try right.put(a, 7, "\"./other.js\"");
    try std.testing.expect(computeOptionsHash(&first) != computeOptionsHash(&second));
}

test "worker base name changes invalidate previously printed worker URLs" {
    var options: EmitOptions = .{};
    const plain = computeOptionsHash(&options);
    options.browser_worker_base = "__zntcWorkerBase";
    const original = computeOptionsHash(&options);
    try std.testing.expect(original != plain);
    options.browser_worker_base = "__zntcWorkerBase2";
    try std.testing.expect(computeOptionsHash(&options) != original);
}

test "native default self-import paths exclude module caching and hash physical content" {
    var owner = Module.init(@import("../types.zig").ModuleIndex.fromUsize(0), "/source.mjs");
    var other_header = owner;
    var observed = false;
    var other_observed = true;
    var options: EmitOptions = .{};
    try std.testing.expect(canCacheModule(&options));
    const plain = computeOptionsHash(&options);
    options.native_self_default_import = .{ .owner = &owner, .quoted_specifier = "\"./source.mjs\"", .emitted = &observed };
    try std.testing.expect(!canCacheModule(&options));
    const selected = computeOptionsHash(&options);
    try std.testing.expect(plain != selected);
    options.native_self_default_import.?.owner = &other_header;
    options.native_self_default_import.?.emitted = &other_observed;
    try std.testing.expectEqual(selected, computeOptionsHash(&options));
    options.native_self_default_import.?.quoted_specifier = "\"./renamed.mjs\"";
    try std.testing.expect(selected != computeOptionsHash(&options));
}

test "export coalescing policy affects both cache keys but audit ownership does not" {
    const baseline: EmitOptions = .{};
    var candidate = baseline;
    var audit: @import("../../../transformer/minify.zig").DeadToplevelAudit = .{ .trace = .{} };
    candidate.dead_toplevel_audit = &audit;
    try std.testing.expectEqual(computeOptionsHash(&baseline), computeOptionsHash(&candidate));
    try std.testing.expectEqual(computeDiskOptionsHash(&baseline), computeDiskOptionsHash(&candidate));
    candidate.decl_coalesce_disabled = true;
    try std.testing.expect(computeOptionsHash(&baseline) != computeOptionsHash(&candidate));
    try std.testing.expect(computeDiskOptionsHash(&baseline) != computeDiskOptionsHash(&candidate));
}
