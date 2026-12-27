//! Final graph promotion/wrapping passes for ModuleGraph.

const std = @import("std");
const types = @import("../types.zig");
const module_mod = @import("module.zig");
const Module = module_mod.Module;
const ModuleSemanticData = module_mod.ModuleSemanticData;
const CjsRuntimeInternalSymbolIds = @import("module.zig").CjsRuntimeInternalSymbolIds;
const EsmRuntimeInternalSymbolIds = @import("module.zig").EsmRuntimeInternalSymbolIds;
const semantic_symbol = @import("../../../semantic/symbol.zig");
const scope_mod = @import("../../../semantic/scope.zig");
const Scope = scope_mod.Scope;
const ScopeId = scope_mod.ScopeId;
const Scanner = @import("../../../lexer/scanner.zig").Scanner;
const Ast = @import("../../../parser/ast.zig").Ast;
const NodeIndex = @import("../../../parser/ast.zig").NodeIndex;
const Span = @import("../../../lexer/token.zig").Span;
const runtime_helper_names = @import("../../../runtime_helper_names.zig");
const graph_mod = @import("graph.zig");
const ModuleGraph = graph_mod.ModuleGraph;

/// 모듈의 exports_kind와 wrap_kind를 소비자에 따라 결정한다. (esbuild 모델)
/// 2-pass: require()를 먼저 처리하여 래핑을 결정하고, import는 나중에 처리.
/// - ESM 모듈 + require 소비 → WrapKind.esm (__esm 래퍼)
/// - CJS/none 모듈 + require 소비 → WrapKind.cjs (__commonJS 래퍼)
/// - .none 모듈 + import 소비 → .esm 승격 (래핑된 모듈은 변경하지 않음)
pub fn promoteExportsKinds(self: *ModuleGraph, seen_eager: *std.DynamicBitSet) void {
    {
        var it = self.modules.iterator(0);
        while (it.next()) |m| {
            if (m.parsed_kinds) |kinds| {
                m.exports_kind = kinds.exports;
                m.wrap_kind = kinds.wrap;
            } else m.parsed_kinds = .{ .exports = m.exports_kind, .wrap = m.wrap_kind };
        }
    }
    // Pass 1: require() 소비 처리 (래핑 결정)
    // 모든 모듈의 require를 먼저 처리해야 함 — 다른 모듈의 import가
    // 같은 타겟을 ESM으로 승격시키기 전에 wrap_kind가 결정되어야 한다.
    {
        var it = self.modules.iterator(0);
        while (it.next()) |m| {
            for (m.import_records) |rec| {
                if (rec.kind != .require) continue;
                if (rec.resolved.isNone()) continue;
                const target_idx = @backingInt(rec.resolved);
                if (target_idx >= self.modules.count()) continue;

                var target = self.modules.at(target_idx);

                if (target.module_type == .json) {
                    target.exports_kind = .commonjs;
                    target.wrap_kind = .cjs;
                } else if (shouldUseMetroCjsForMixedModule(self, target)) {
                    // 분기 순서 invariant: mixed (`.esm_with_dynamic_fallback` +
                    // CJS export signal) 분기는 반드시 `.isEsm()` 분기보다 위에
                    // 있어야 한다 (#3141 2dfb2620). `esm_with_dynamic_fallback` 도
                    // `isEsm()==true` 라 순서가 뒤집히면 mixed 가 강제로 ESM 으로
                    // 처리되어 `module.exports =` 가 wrapper 안에서 ReferenceError.
                    target.exports_kind = .commonjs;
                    target.wrap_kind = .cjs;
                } else if (target.exports_kind.isEsm()) {
                    target.wrap_kind = .esm;
                } else {
                    target.exports_kind = .commonjs;
                    target.wrap_kind = .cjs;
                }
            }
        }
    }

    // Pass 2: import 소비 처리 (래핑 안 된 .none 모듈만 승격)
    {
        var it = self.modules.iterator(0);
        while (it.next()) |m| {
            for (m.import_records) |rec| {
                if (!rec.kind.isEagerEvalDependency()) continue;
                if (rec.resolved.isNone()) continue;
                const target_idx = @backingInt(rec.resolved);
                if (target_idx >= self.modules.count()) continue;

                var target = self.modules.at(target_idx);

                // 이미 래핑된 모듈은 건드리지 않음
                if (target.wrap_kind != .none) continue;

                if (target.exports_kind == .none) {
                    if (isImplicitCjs(target)) {
                        target.exports_kind = .commonjs;
                        target.wrap_kind = .cjs;
                    } else {
                        target.exports_kind = .esm;
                    }
                }
            }
        }
    }

    // A shared chunk loads before the importing chunk's body. For
    // entry -> peer -> entry, followed by entry -> shared, evaluating the
    // shared lexical here would let peer call a hoisted entry function and
    // observe an initialized value too soon. Delay just that dependency to
    // its importer's normal init call. Its own eager edges follow pass 2.5.
    if (self.code_splitting and !self.preserve_modules and self.transform_options_base.unsupported.block_scoping) {
        std.debug.assert(seen_eager.capacity() == self.modules.count() and seen_eager.count() == 0);
        var it = self.modules.iterator(0);
        while (it.next()) |m| {
            if (m.cycle_group == 0 or m.wrap_kind != .none) continue;
            var earlier_peer = false;
            for (m.import_records, 0..) |record, i| {
                if (!record.kind.isEagerEvalDependency() or record.callsite_lowered) continue;
                const target = resolveImportTarget(self, m, i) orelse continue;
                // Repeated imports evaluate once, at the first occurrence.
                const dep = @backingInt(record.resolved);
                if (target == m or seen_eager.isSet(dep)) continue;
                seen_eager.set(dep);
                if (target.cycle_group == m.cycle_group) {
                    // Exclude the back edge. Only the peers in this cycle
                    // share a DFS root. The shared module's DFS position may
                    // come from another CLI entry that never runs at all.
                    if (target.exec_index < m.exec_index) earlier_peer = true;
                    continue;
                }
                if (!earlier_peer or target.wrap_kind != .none or
                    (target.importers.items.len < 2 and target.dynamic_importers.items.len == 0)) continue;
                const semantic = target.semantic orelse continue;
                for (target.export_bindings) |binding| {
                    if (binding.kind != .local) continue;
                    const sid = target.exportBindingSemanticIndex(binding) orelse continue;
                    // React Native bundles have no flag for most exports, and the read would be undefined.
                    if (!self.transform_options_base.early_export_reads_undefined and
                        semantic.symbols.items[sid].lexical_initialization.state != .lowered_module) continue;
                    _ = promoteToEsmWrap(target);
                    break;
                }
            }
            // Clear only this module's edges, avoiding a graph-wide reset for
            // each member of a cycle. Duplicates are harmless.
            for (m.import_records, 0..) |record, i| {
                if (!record.kind.isEagerEvalDependency() or record.callsite_lowered) continue;
                const target = resolveImportTarget(self, m, i) orelse continue;
                if (target != m) seen_eager.unset(@backingInt(record.resolved));
            }
        }
        std.debug.assert(seen_eager.count() == 0);
    }

    // Pass 2.5: 래핑된 모듈의 re_export source는 lazy 체인 보존을 위해
    // __esm 래핑 (#1340). barrel `export { default as X } from './m'` 패턴에서
    // m이 scope-hoist되면 barrel의 init body가 비고 `_default = ...` 할당이
    // 누락된다. re_export만 cascade — static_import는 binding rewrite로 해결됨.
    // wrap_kind 변경이 또 다른 모듈을 promote할 수 있어 iterative 수행.
    wrapDependenciesOfWrapped(self, null);

    // Pass 3: 모든 ESM 모듈을 __esm 래핑 (RN + dev mode).
    // - RN: circular dep 체인에서 초기화 순서 보장 (Rolldown 호환 lazy loading)
    // - dev mode: HMR을 위해 모든 모듈이 개별 팩토리 함수로 래핑되어야 함
    //   (scope-hoisted flat 모듈은 개별 교체 불가)
    //   lazy 청크로 나뉜 dev 빌드도 같다 — 모듈이 글로벌 __zntc_modules 에 하나씩 등록되어
    //   다른 청크에서도 교체할 수 있다. 청크 사이의 static import 는 __zntc_require 가 푼다(#4038).
    if (self.resolve_cache.platform == .react_native or self.dev_mode) {
        var it = self.modules.iterator(0);
        while (it.next()) |m| {
            if (m.wrap_kind != .none) continue;
            // Pass 2 left an entry without import and export as it is, because nobody imports it.
            // It can be replaced like any other module.
            if (self.dev_mode and m.is_entry_point and m.exports_kind == .none and m.semantic != null) {
                m.exports_kind = if (isImplicitCjs(m)) .commonjs else .esm;
                if (m.exports_kind == .commonjs) m.wrap_kind = .cjs;
            }
            // 분기 순서 invariant: Pass 1 과 동일 — mixed 분기는 반드시 `.isEsm()`
            // 분기보다 위. Pass 3 의 wrap-all 로 흘러올 때도 같은 함정.
            if (shouldUseMetroCjsForMixedModule(self, m)) {
                m.exports_kind = .commonjs;
                m.wrap_kind = .cjs;
                continue;
            }
            if (!m.exports_kind.isEsm()) continue;
            // RN production: side-effect free + non-cyclic + no TLA + no re_export 모듈은
            // scope-hoist 유지. re_export 가 있는 barrel 은 wrap 필수 (#1340/#1193 —
            // barrel factory body 의 init 호출이 side-effect import 전파).
            // dev_mode 는 HMR 위해 모두 wrap (factory 단위 swap).
            if (!self.dev_mode and isPlainHelper(m)) continue;
            if (!self.dev_mode and !m.side_effects and m.cycle_group == 0 and !m.uses_top_level_await and !m.is_context_dep and !moduleHasReExport(m)) continue;
            m.wrap_kind = .esm;
        }
    }

    // Pass 3b: require.context 매치 모듈(is_context_dep)은 런타임 `ctx(req)` 가 모듈을
    // init-call(`(init_X(),__toCommonJS(exports_X))`)로 참조하므로 **항상 wrap** 되어
    // init_X/exports_X 를 가져야 한다. Pass 3 은 dev/RN 게이트라 production·code_splitting
    // 에선 안 돌아 매치 모듈이 scope-hoist 되어 init_X 가 없었다(issue #4039 + production
    // require.context). 게이트 무관 별도 pass 로 강제 wrap.
    {
        var it = self.modules.iterator(0);
        while (it.next()) |m| {
            if (!m.is_context_dep or m.wrap_kind != .none) continue;
            m.wrap_kind = if (m.exports_kind.isEsm()) .esm else .cjs;
        }
    }

    // Pass 4: inlineDynamicImports — dynamic-import target 을 __esm 래핑.
    // 정적으로 닿는 모듈은 scope-hoisting 그대로, dynamic target 은 lazy factory 로
    // 묶어서 emitter 가 `import("./x")` 호출을 init/exports 호출로 재작성.
    //
    // target 이 정적으로 import 하는 모듈도 `import()` 로만 닿는다면 함께 감싼다. 그대로
    // 두면 entry 뒤에 펼쳐져서, 불러오지 않아도 실행되고 `await import()` 에는 아직 없다.
    //
    // exports_kind 검사: `.commonjs` 는 Pass 1 의 require 처리에서 이미 wrap_kind
    // =.cjs 로 set 됐어야 (require 안 받은 CJS 도 exports_kind 만 있고 .none 인
    // wrap_kind 면 여기서 wrap 안전). `.none` (script / side-effect only) 도
    // ESM lazy wrap 으로 승격해야 호출이 init() 으로 재작성됨 — 그렇지 않으면
    // codegen 의 `.none` arm fallback 으로 외부 sibling 파일 의존 (#2211 후속).
    if (self.inline_dynamic_imports) {
        var it = self.modules.iterator(0);
        while (it.next()) |m| {
            m.plain = false;
            if (m.dynamic_importers.items.len == 0 and !m.only_dynamically_reached) continue;
            if (m.wrap_kind != .none) continue;
            if (m.exports_kind == .commonjs) continue; // Pass 1 책임
            if (m.exports_kind == .none) m.exports_kind = .esm;
            m.wrap_kind = .esm;
            // 후보. `require()` 처럼 다른 이유로 이미 감싼 모듈은 위에서 걸러졌다.
            m.plain = m.only_dynamically_reached;
        }
        // 어느 모듈이 .cjs 인지 정해진 뒤에 고른다.
        @import("plain_modules.zig").select(self);
        // 정적으로 닿는 모듈은 대개 `import()` 보다 먼저 끝난다. 다만 top-level await 가
        // 멈춘 사이에 `import()` 가 끝날 수 있으므로, 그 뒤에 놓이는 모듈은 먼저 부를 수
        // 있게 감싼다.
        if (firstTopLevelAwait(self)) |first| wrapDependenciesOfWrapped(self, first);
    }

    // #4520: 여기까지가 wrap_kind 의 그래프 전역 결정. 이후 AST 변형 resync 가
    // 단일 모듈 재스캔으로 이 결과를 덮어쓰지 못하게 잠근다.
    self.wrap_kinds_finalized = true;
}

fn shouldUseMetroCjsForMixedModule(self: *ModuleGraph, module: *const Module) bool {
    return self.resolve_cache.platform == .react_native and
        module.exports_kind == .esm_with_dynamic_fallback and
        module.has_cjs_export_signal;
}

pub fn promoteRunBeforeMainModules(self: *ModuleGraph) void {
    for (self.run_before_main_files) |rbm_path| {
        const idx = self.path_to_module.get(rbm_path) orelse continue;
        const i = @backingInt(idx);
        if (i >= self.modules.count()) continue;
        var m = self.modules.at(i);
        if (!m.module_type.isJavaScriptLike() or m.wrap_kind != .none) continue;
        if (m.exports_kind == .none) m.exports_kind = .esm;
        if (m.exports_kind.isEsm()) m.wrap_kind = .esm;
    }
}

/// Register synthetic wrapper symbols once after deciding which modules
/// need them. The linker and emitter resolve every use through the symbol.
/// Unique names cover multiple installed copies and cached registrations.
pub fn registerWrapperSymbols(self: *ModuleGraph) !void {
    return registerWrapperSymbolsOnThreads(self, null);
}

/// The parameters of the CommonJS wrappers. Each module has its own tables, and this is by far
/// the longest part of the registration.
const WrapperParameters = struct {
    modules: []const *Module,
    failures: []?anyerror,

    fn registerAll(self: *ModuleGraph, io: ?std.Io) !void {
        var modules: std.ArrayList(*Module) = .empty;
        defer modules.deinit(self.allocator);
        var it = self.modules.iterator(0);
        while (it.next()) |m| {
            // The others get their tables below.
            if (m.wrap_kind != .cjs or m.semantic == null or module_mod.CjsWrapperRegistration.isCurrent(m)) continue;
            try modules.append(self.allocator, m);
        }
        const failures = try self.allocator.alloc(?anyerror, modules.items.len);
        defer self.allocator.free(failures);
        @memset(failures, null);
        const work: WrapperParameters = .{ .modules = modules.items, .failures = failures };
        @import("module_workers.zig").forEach(io, self.runtime.parallelism(self.max_threads), modules.items.len, &work, step);
        // In the order of the modules, like the numbers that a record hands out.
        for (modules.items, failures) |m, failure| {
            if (failure) |err| return err;
            module_mod.CjsWrapperRegistration.record(m);
        }
    }

    fn step(self: *const WrapperParameters, index: usize) void {
        registerCjsWrapperParameters(self.modules[index]) catch |err| {
            self.failures[index] = err;
        };
    }
};

pub fn registerWrapperSymbolsOnThreads(self: *ModuleGraph, io: ?std.Io) !void {
    self.wrapper_symbols_registered = true;
    var runtime_owners = self.modules.iterator(0);
    while (runtime_owners.next()) |owner| {
        if (owner.semantic != null) try validateRuntimeIdentitySnapshot(@constCast(owner));
    }
    // key 들은 module 의 parse_arena (graph teardown 까지 살아있음 — `Module.deinit`
    // 까지) 에서 빌리거나 본 함수 안의 arena 에서 새로 할당. used_names 는 이 함수
    // 안에서 defer deinit 되므로 모든 키가 map 보다 오래 산다.
    var public_key_arena = std.heap.ArenaAllocator.init(self.allocator);
    defer public_key_arena.deinit();
    var used_names: std.StringHashMapUnmanaged(u32) = .empty;
    defer used_names.deinit(self.allocator);

    // 이미 등록된 모듈 (incremental rebuild) 의 이름을 먼저 seed — 새 모듈이 같은
    // base 를 쓰면 collision 이 재발하므로. seed 후 카운터는 1 (다음 충돌 시 $2 부여).
    // base 자체가 이미 suffix 형태일 수도 있지만 contains-check 만 쓰는 uniqueName
    // 의 retry 루프로 안전하게 처리.
    var seed_it = self.modules.iterator(0);
    while (seed_it.next()) |m| {
        if (m.wrap_kind == .none) continue;
        _ = findWrapperSymbol(m, &m.init_symbol, .esm_init);
        _ = findWrapperSymbol(m, &m.exports_symbol, .cjs_exports);
        _ = findWrapperSymbol(m, &m.require_symbol, .cjs_require);
        // RFC #3940 L.4c-2a-i: mangle 전 단계 (canonical 미설정) → rt null, synthetic_name 조회.
        if (m.getInitName(null)) |n| try used_names.put(self.allocator, n, 1);
        if (m.getExportsName(null)) |n| try used_names.put(self.allocator, n, 1);
        if (m.getRequireName(null)) |n| try used_names.put(self.allocator, n, 1);
    }
    // Direct eval and `with` freeze the names around them. A wrapper call placed
    // inside such a function would reach a local of the same name instead.
    var frozen_it = self.modules.iterator(0);
    while (frozen_it.next()) |m| {
        const semantic = m.semantic orelse continue;
        for (semantic.scopes, 0..) |scope, i| {
            if (i == 0 or !scope.blocksMangling() or i >= semantic.scope_maps.len) continue;
            var locals = semantic.scope_maps[i].keyIterator();
            while (locals.next()) |name| try used_names.put(self.allocator, name.*, 1);
        }
    }
    if (self.preserve_modules) {
        // Public aliases and internal wrapper handles share the emitted ESM
        // export namespace. Reserve public spellings before creating handles;
        // the resulting exact wrapper SID remains authoritative everywhere.
        var public_it = self.modules.iterator(0);
        while (public_it.next()) |module| {
            for (module.export_bindings) |binding| {
                const key = try @import("../symbol/public_export_key.zig").fromSyntax(public_key_arena.allocator(), binding.exported_name);
                try used_names.put(self.allocator, key.text, 1);
            }
        }
    }

    var cjs_runtime_identity_registered = false;
    var to_binary_runtime_identity_registered = false;
    var esm_runtime_identity_registered = false;
    var existing_cjs_it = self.modules.iterator(0);
    while (existing_cjs_it.next()) |m| {
        // The module that originally owned this graph-level identity can stop
        // being wrapped after an incremental rebuild. Its cached semantic row
        // still represents the same graph identity, so recover it before
        // considering a new CJS owner.
        if (!cjs_runtime_identity_registered and findCjsRuntimeFactorySymbol(m) != null) {
            try registerCjsRuntimeFactorySymbol(m);
            cjs_runtime_identity_registered = true;
        }
        // An owner can also leave the graph and come back when another module owns the
        // identity by now. Then the first one keeps it, and the others give up their claim.
        if (to_binary_runtime_identity_registered) {
            m.to_binary_runtime_symbol = null;
        } else if (findBundlerRuntimeHelperSymbol(m, &m.to_binary_runtime_symbol, "__toBinary") != null) {
            try registerBundlerRuntimeHelperSymbol(m, &m.to_binary_runtime_symbol, "__toBinary");
            to_binary_runtime_identity_registered = true;
        }
        if (esm_runtime_identity_registered) {
            m.esm_runtime_factory_symbol = null;
        } else if (findBundlerRuntimeHelperSymbol(m, &m.esm_runtime_factory_symbol, "__esm") != null) {
            try registerBundlerRuntimeHelperSymbol(m, &m.esm_runtime_factory_symbol, "__esm");
            esm_runtime_identity_registered = true;
        }
    }
    var compact_names: CompactWrapperNames = .{};
    try WrapperParameters.registerAll(self, io);
    var it = self.modules.iterator(0);
    while (it.next()) |m| {
        if (m.wrap_kind == .none) continue;
        // Chunks find each other's modules by id. A stylesheet has no wrapper: the registry
        // answers for it, also by id.
        if (self.dev_mode and !self.code_splitting and m.dev_number == 0 and !std.mem.endsWith(u8, m.path, ".css"))
            m.dev_number = try (self.module_numbers orelse &self.own_module_numbers).of(self.allocator, m.path);
        // Runtime helpers are graph-owned symbols too. Establish the semantic
        // shell before registering them for AST-less wrappers, and reject an
        // AST-bearing module whose analysis data disappeared.
        if (m.semantic == null) {
            if (m.ast != null) return error.MissingSemantic;
            try ensureSyntheticModuleSemantic(self, m);
        }
        if (m.wrap_kind == .cjs) {
            // Each registration copies the tables of the module into its arena, which lives
            // as long as the module: also from one graph to the next, through the store.
            if (!module_mod.CjsWrapperRegistration.isCurrent(m)) {
                try registerCjsWrapperParameters(m);
                module_mod.CjsWrapperRegistration.record(m);
            }
            if (!cjs_runtime_identity_registered and m.ast != null) {
                try registerCjsRuntimeFactorySymbol(m);
                cjs_runtime_identity_registered = true;
            }
        }
        if (m.wrap_kind == .esm and !esm_runtime_identity_registered and m.ast != null) {
            try registerBundlerRuntimeHelperSymbol(m, &m.esm_runtime_factory_symbol, "__esm");
            esm_runtime_identity_registered = true;
        }
        const needs_init = (m.ast != null or m.wrap_kind == .esm) and m.init_symbol == null;
        const needs_exports = (m.ast != null or m.wrap_kind == .esm) and m.exports_symbol == null;
        const needs_require = m.wrap_kind == .cjs and m.require_symbol == null;
        if (!needs_init and !needs_exports and !needs_require) continue;

        const arena = if (m.parse_arena) |a| a.allocator() else return error.OutOfMemory;
        const sem_ptr = if (m.semantic) |*s| s else return error.MissingSemantic;

        // The same initializer can occur at hundreds of import sites.
        // Assign short names in module order instead of repeating a package
        // path at each site. Development and preserved files keep their own
        // naming scheme. A cached symbol may outlive this number, so still
        // reserve and disambiguate the name through the regular symbol table.
        const compact = m.compactDependencyWrapper(self.dev_mode, self.preserve_modules);
        if (needs_init) {
            const init_base = if (m.dev_number != 0)
                try std.fmt.allocPrint(arena, "init_{d}", .{m.dev_number})
            else if (compact)
                try compact_names.next(arena)
            else
                try types.makeInitVarName(arena, m.path);
            const init_name = try uniqueName(arena, init_base, &used_names, self.allocator);
            m.init_symbol = semantic_symbol.extendSymbol(
                arena,
                &sem_ptr.symbols,
                .function_decl,
                .esm_init,
                init_name,
                Span.EMPTY,
            ) catch return error.OutOfMemory;
        }

        if (needs_exports) {
            const exports_base = if (m.dev_number != 0)
                try std.fmt.allocPrint(arena, "$_{d}", .{m.dev_number})
            else if (compact)
                try compact_names.next(arena)
            else
                try types.makeExportsVarName(arena, m.path);
            const exports_name = try uniqueName(arena, exports_base, &used_names, self.allocator);
            m.exports_symbol = semantic_symbol.extendSymbol(
                arena,
                &sem_ptr.symbols,
                .variable_var,
                .cjs_exports,
                exports_name,
                Span.EMPTY,
            ) catch return error.OutOfMemory;
        }

        if (needs_require) {
            const require_base = if (m.dev_number != 0)
                try std.fmt.allocPrint(arena, "require_{d}", .{m.dev_number})
            else if (compact)
                try compact_names.next(arena)
            else
                try types.makeRequireVarName(arena, m.path);
            const require_name = try uniqueName(arena, require_base, &used_names, self.allocator);
            m.require_symbol = semantic_symbol.extendSymbol(
                arena,
                &sem_ptr.symbols,
                .function_decl,
                .cjs_require,
                require_name,
                Span.EMPTY,
            ) catch return error.OutOfMemory;
        }
    }

    // If the graph still contains parsed JavaScript, anchor the graph-level
    // runtime factory identity to a parsed module. For an entirely generated
    // graph, reuse an AST-less module's synthetic semantic shell so the factory
    // still has a normal SymbolID owner.
    if (!cjs_runtime_identity_registered) {
        var has_cjs_wrapper = false;
        var cjs_it = self.modules.iterator(0);
        while (cjs_it.next()) |m| {
            if (m.wrap_kind == .cjs) {
                has_cjs_wrapper = true;
                break;
            }
        }
        if (has_cjs_wrapper) {
            var semantic_it = self.modules.iterator(0);
            while (semantic_it.next()) |m| {
                if (m.ast == null or m.semantic == null or m.parse_arena == null) continue;
                try registerCjsRuntimeFactorySymbol(m);
                cjs_runtime_identity_registered = true;
                break;
            }
            if (!cjs_runtime_identity_registered) {
                var synthetic_it = self.modules.iterator(0);
                while (synthetic_it.next()) |m| {
                    if (m.ast != null) continue;
                    try ensureSyntheticModuleSemantic(self, m);
                    try registerCjsRuntimeFactorySymbol(m);
                    cjs_runtime_identity_registered = true;
                    break;
                }
            }
            if (!cjs_runtime_identity_registered) return error.MissingRuntimeHelperSymbol;
        }
    }

    // Binary loader modules are semantic-less and their call expression is
    // generated from asset bytes. Anchor the shared preamble/call identity to
    // parsed semantics when available, or to an AST-less module's synthetic
    // semantic shell in an entirely generated graph.
    if (!to_binary_runtime_identity_registered) {
        var has_binary_asset = false;
        var binary_it = self.modules.iterator(0);
        while (binary_it.next()) |m| {
            if (m.loader == .binary and m.source.len > 0) {
                has_binary_asset = true;
                break;
            }
        }
        if (has_binary_asset) {
            var semantic_it = self.modules.iterator(0);
            while (semantic_it.next()) |m| {
                if (m.ast == null or m.semantic == null or m.parse_arena == null) continue;
                try registerBundlerRuntimeHelperSymbol(m, &m.to_binary_runtime_symbol, "__toBinary");
                to_binary_runtime_identity_registered = true;
                break;
            }
            if (!to_binary_runtime_identity_registered) {
                var synthetic_binary_it = self.modules.iterator(0);
                while (synthetic_binary_it.next()) |m| {
                    if (m.loader != .binary or m.source.len == 0 or m.ast != null) continue;
                    try ensureSyntheticModuleSemantic(self, m);
                    try registerBundlerRuntimeHelperSymbol(m, &m.to_binary_runtime_symbol, "__toBinary");
                    to_binary_runtime_identity_registered = true;
                    break;
                }
            }
            if (!to_binary_runtime_identity_registered) return error.MissingRuntimeHelperSymbol;
        }
    }

    // ESM wrappers can be emitted from semantic-less modules in plugin or
    // incremental paths. Anchor their graph-level factory identity to parsed
    // semantics when available, or use an AST-less module's synthetic semantic
    // shell in an entirely generated graph.
    if (!esm_runtime_identity_registered) {
        var has_esm_wrapper = false;
        var esm_it = self.modules.iterator(0);
        while (esm_it.next()) |m| {
            if (m.wrap_kind == .esm) {
                has_esm_wrapper = true;
                break;
            }
        }
        if (has_esm_wrapper) {
            var semantic_it = self.modules.iterator(0);
            while (semantic_it.next()) |m| {
                if (m.ast == null or m.semantic == null or m.parse_arena == null) continue;
                try registerBundlerRuntimeHelperSymbol(m, &m.esm_runtime_factory_symbol, "__esm");
                esm_runtime_identity_registered = true;
                break;
            }
            if (!esm_runtime_identity_registered) {
                var synthetic_it = self.modules.iterator(0);
                while (synthetic_it.next()) |m| {
                    if (m.ast != null) continue;
                    try ensureSyntheticModuleSemantic(self, m);
                    try registerBundlerRuntimeHelperSymbol(m, &m.esm_runtime_factory_symbol, "__esm");
                    esm_runtime_identity_registered = true;
                    break;
                }
            }
            if (!esm_runtime_identity_registered) return error.MissingRuntimeHelperSymbol;
        }
    }
    // Actual owner/backing registration prepares all memory and duplicate
    // checks before its final nonfallible owner publication.
    try @import("../../../semantic/output_runtime_registration.zig").refresh(self);
}

/// Runtime helpers and wrappers can be emitted for modules without source ASTs
/// (for example, assets and disabled modules). Keep their virtual symbols in
/// the usual module-owned semantic storage without pretending that the module
/// has source scopes or an AST. `parse_arena` owns the symbol array, matching
/// ordinary semantic data and its incremental lifetime.
fn ensureSyntheticModuleSemantic(graph: *ModuleGraph, m: *Module) !void {
    if (m.semantic != null) return;
    if (m.ast != null) return error.MissingSemantic;
    if (m.parse_arena == null) {
        m.parse_arena = module_mod.createParseArena(graph.allocator) orelse return error.OutOfMemory;
    }
    m.semantic = .{
        .symbols = .empty,
        .scopes = &.{},
        .scope_maps = &.{},
        .exported_names = .empty,
        .symbol_ids = &.{},
        .unresolved_references = .empty,
    };
}

fn findWrapperSymbol(
    m: *Module,
    identity: *?semantic_symbol.SymbolId,
    expected_kind: semantic_symbol.SyntheticKind,
) ?semantic_symbol.SymbolId {
    const sem = if (m.semantic) |*value| value else {
        identity.* = null;
        return null;
    };
    if (identity.*) |existing| {
        const raw: usize = @backingInt(existing);
        if (raw < sem.symbols.items.len and sem.symbols.items[raw].synthetic_kind == expected_kind) return existing;
        identity.* = null;
    }
    for (sem.symbols.items, 0..) |symbol, index| {
        if (symbol.synthetic_kind != expected_kind) continue;
        identity.* = @fromBackingInt(@intCast(index));
        return identity.*;
    }
    return null;
}

fn registerBundlerRuntimeHelperSymbol(m: *Module, identity: *?semantic_symbol.SymbolId, name: []const u8) !void {
    const sem = if (m.semantic) |*value| value else return error.MissingSemantic;
    const arena = if (m.parse_arena) |value| value.allocator() else return error.MissingSemantic;
    const snapshot = try sem.ensureRuntimeIdentities(arena);
    const cached = if (std.mem.eql(u8, name, "__esm")) snapshot.esm_factory else snapshot.to_binary;
    if (cached) |id| identity.* = id;
    if (findBundlerRuntimeHelperSymbol(m, identity, name) == null) {
        identity.* = semantic_symbol.extendSymbol(
            arena,
            &sem.symbols,
            .variable_var,
            .bundler_runtime_helper,
            name,
            Span.EMPTY,
        ) catch return error.OutOfMemory;
    }
    if (findBundlerRuntimeHelperSymbol(m, identity, name) == null) return error.MissingRuntimeHelperSymbol;
    if (std.mem.eql(u8, name, "__esm")) {
        try registerEsmRuntimeInternalSymbols(m, sem, arena);
        snapshot.esm_factory = identity.*;
    } else {
        snapshot.to_binary = identity.*;
    }
}

fn validRuntimeIdentity(
    sem: *const ModuleSemanticData,
    id: semantic_symbol.SymbolId,
    family: semantic_symbol.SyntheticKind,
    kind: semantic_symbol.SymbolKind,
    protocol_name: ?[]const u8,
) bool {
    const raw = @backingInt(id);
    if (raw >= sem.symbols.items.len) return false;
    const symbol = sem.symbols.items[raw];
    if (symbol.synthetic_kind != family or symbol.kind != kind) return false;
    return if (protocol_name) |name| std.mem.eql(u8, symbol.synthetic_name, name) else true;
}

/// Protocol labels validate a known role; they never select a SymbolId. An
/// invalid cached role must fail instead of allocating a replacement identity.
fn validateRuntimeIdentitySnapshot(owner: *Module) !void {
    const sem = &owner.semantic.?;
    var bootstrap: module_mod.RuntimeIdentitySnapshot = .{};
    var needs_cjs = false;
    var needs_esm = false;
    var needs_binary = false;
    // This scan only detects missing provenance. It never selects an ID.
    // Existing same-kind decoys cannot replace a missing canonical role.
    for (sem.symbols.items) |symbol| {
        switch (symbol.synthetic_kind orelse continue) {
            .cjs_runtime_factory, .cjs_runtime_internal_local => needs_cjs = true,
            .esm_runtime_internal_local => needs_esm = true,
            .bundler_runtime_helper => {
                if (std.mem.eql(u8, symbol.synthetic_name, "__esm")) needs_esm = true;
                if (std.mem.eql(u8, symbol.synthetic_name, "__toBinary")) needs_binary = true;
            },
            else => {},
        }
    }
    if (sem.runtime_identities == null) {
        // The remaining reanalysis bridge carries exact Module-owned handles
        // into its new graph. Bootstrap only those roles that actually exist;
        // obsolete convenience fields from the old graph are not provenance.
        if (needs_cjs) {
            bootstrap.cjs_factory = owner.cjs_runtime_factory_symbol;
            bootstrap.cjs_internal = owner.cjs_runtime_internal_symbols;
        }
        if (needs_esm) {
            bootstrap.esm_factory = owner.esm_runtime_factory_symbol;
            bootstrap.esm_internal = owner.esm_runtime_internal_symbols;
        }
        if (needs_binary) bootstrap.to_binary = owner.to_binary_runtime_symbol;
    }
    const snapshot = sem.runtime_identities orelse &bootstrap;
    if ((needs_cjs and (snapshot.cjs_factory == null or snapshot.cjs_internal == null)) or
        (needs_esm and (snapshot.esm_factory == null or snapshot.esm_internal == null)) or
        (needs_binary and snapshot.to_binary == null)) return error.MissingRuntimeHelperSymbol;
    if ((snapshot.cjs_factory == null) != (snapshot.cjs_internal == null) or
        (snapshot.esm_factory == null) != (snapshot.esm_internal == null)) return error.MissingRuntimeHelperSymbol;
    if (snapshot.cjs_factory) |id| {
        if (!validRuntimeIdentity(sem, id, .cjs_runtime_factory, .variable_var, null)) return error.MissingRuntimeHelperSymbol;
    }
    if (snapshot.esm_factory) |id| {
        if (!validRuntimeIdentity(sem, id, .bundler_runtime_helper, .variable_var, "__esm")) return error.MissingRuntimeHelperSymbol;
    }
    if (snapshot.to_binary) |id| {
        if (!validRuntimeIdentity(sem, id, .bundler_runtime_helper, .variable_var, "__toBinary")) return error.MissingRuntimeHelperSymbol;
    }
    if (snapshot.cjs_internal) |ids| {
        const names: runtime_helper_names.CjsRuntimeInternalNames = .{};
        inline for (@typeInfo(CjsRuntimeInternalSymbolIds).@"struct".field_names) |field| {
            const kind: semantic_symbol.SymbolKind = if (comptime std.mem.eql(u8, field, "catch_parameter")) .catch_binding else if (comptime std.mem.eql(u8, field, "require_function")) .function_decl else .parameter;
            if (!validRuntimeIdentity(sem, @field(ids, field), .cjs_runtime_internal_local, kind, @field(names, field))) return error.MissingRuntimeHelperSymbol;
        }
    }
    if (snapshot.esm_internal) |ids| {
        const names: runtime_helper_names.EsmRuntimeInternalNames = .{};
        inline for (@typeInfo(EsmRuntimeInternalSymbolIds).@"struct".field_names) |field| {
            const kind: semantic_symbol.SymbolKind = if (comptime std.mem.eql(u8, field, "catch_parameter")) .catch_binding else if (comptime std.mem.eql(u8, field, "init_function")) .function_decl else if (comptime std.mem.eql(u8, field, "factory_local")) .variable_var else .parameter;
            if (!validRuntimeIdentity(sem, @field(ids, field), .esm_runtime_internal_local, kind, @field(names, field))) return error.MissingRuntimeHelperSymbol;
        }
    }
    // Interop roles are published by their exact producers. Module convenience
    // fields and old rows cannot bootstrap a missing canonical group.
    if (snapshot.interop_internal != null and snapshot.interop_helpers == null) return error.EsmInteropRuntimeIdentityMissing;
    if (snapshot.interop_helpers) |ids| {
        if (!module_mod.validEsmInteropHelperIds(ids, sem.symbols.items)) return error.EsmInteropRuntimeIdentityInvalid;
        owner.esm_interop_runtime_helper_symbols = ids;
    } else if (owner.esm_interop_runtime_helper_symbols != null or module_mod.hasEsmInteropHelperRows(sem.symbols.items)) {
        return error.EsmInteropRuntimeIdentityMissing;
    }
    if (snapshot.interop_internal) |ids| {
        if (!module_mod.validEsmInteropInternalIds(ids, sem.symbols.items)) return error.EsmInteropRuntimeInternalSymbolsInvalid;
        owner.esm_interop_runtime_internal_symbols = ids;
    } else if (owner.esm_interop_runtime_internal_symbols != null or module_mod.hasEsmInteropInternalRows(sem.symbols.items)) {
        return error.EsmInteropRuntimeInternalSymbolsMissing;
    }
    if (snapshot.hmr_internal) |ids| {
        if (!module_mod.validHmrRuntimeIds(ids, sem.symbols.items)) return error.HmrRuntimeInternalSymbolsInvalid;
        owner.hmr_runtime_internal_symbols = ids;
    } else if (owner.hmr_runtime_internal_symbols != null or module_mod.hasHmrRuntimeRows(sem.symbols.items)) {
        return error.HmrRuntimeInternalSymbolsMissing;
    }
    if (sem.runtime_identities == null and (needs_cjs or needs_esm or needs_binary)) {
        const arena = if (owner.parse_arena) |value| value.allocator() else return error.MissingSemantic;
        (try sem.ensureRuntimeIdentities(arena)).* = bootstrap;
    }
}

fn registerEsmRuntimeInternalSymbols(m: *Module, sem: *ModuleSemanticData, arena: std.mem.Allocator) !void {
    const names: runtime_helper_names.EsmRuntimeInternalNames = .{};
    const snapshot = try sem.ensureRuntimeIdentities(arena);
    const existing = snapshot.esm_internal orelse m.esm_runtime_internal_symbols;
    m.esm_runtime_internal_symbols = .{
        .factory_parameter = try ensureEsmRuntimeInternalSymbol(sem, arena, if (existing) |ids| ids.factory_parameter else null, names.factory_parameter, .parameter),
        .result_parameter = try ensureEsmRuntimeInternalSymbol(sem, arena, if (existing) |ids| ids.result_parameter else null, names.result_parameter, .parameter),
        .catch_parameter = try ensureEsmRuntimeInternalSymbol(sem, arena, if (existing) |ids| ids.catch_parameter else null, names.catch_parameter, .catch_binding),
        .init_function = try ensureEsmRuntimeInternalSymbol(sem, arena, if (existing) |ids| ids.init_function else null, names.init_function, .function_decl),
        .factory_local = try ensureEsmRuntimeInternalSymbol(sem, arena, if (existing) |ids| ids.factory_local else null, names.factory_local, .variable_var),
    };
    snapshot.esm_internal = m.esm_runtime_internal_symbols;
}

fn ensureEsmRuntimeInternalSymbol(
    sem: *ModuleSemanticData,
    arena: std.mem.Allocator,
    existing: ?semantic_symbol.SymbolId,
    name: []const u8,
    kind: semantic_symbol.SymbolKind,
) !semantic_symbol.SymbolId {
    if (existing) |symbol_id| {
        const raw: usize = @backingInt(symbol_id);
        if (raw < sem.symbols.items.len) {
            const symbol = sem.symbols.items[raw];
            if (symbol.synthetic_kind == .esm_runtime_internal_local and symbol.kind == kind and std.mem.eql(u8, symbol.synthetic_name, name)) return symbol_id;
        }
    }
    return try semantic_symbol.extendSymbol(arena, &sem.symbols, kind, .esm_runtime_internal_local, name, Span.EMPTY);
}

fn findBundlerRuntimeHelperSymbol(m: *Module, identity: *?semantic_symbol.SymbolId, name: []const u8) ?semantic_symbol.SymbolId {
    const sem = if (m.semantic) |*value| value else return null;
    if (sem.runtime_identities) |snapshot| {
        const cached = if (std.mem.eql(u8, name, "__esm")) snapshot.esm_factory else snapshot.to_binary;
        if (cached) |id| identity.* = id;
    }
    if (identity.*) |existing| {
        const raw: usize = @backingInt(existing);
        if (raw < sem.symbols.items.len) {
            const symbol = sem.symbols.items[raw];
            if (symbol.synthetic_kind == .bundler_runtime_helper and
                std.mem.eql(u8, symbol.synthetic_name, name)) return existing;
        }
        identity.* = null;
    }
    return null;
}

/// Add a semantic identity for the graph-level CJS runtime factory. The helper
/// body and wrapper callsites are emitted outside source AST nodes, so this is
/// a virtual bundler symbol like the other wrapper symbols. The cached semantic
/// row remains the graph identity if its original module stops being CJS.
fn registerCjsRuntimeFactorySymbol(m: *Module) !void {
    const sem = if (m.semantic) |*value| value else return error.MissingSemantic;
    const arena = if (m.parse_arena) |value| value.allocator() else return error.MissingSemantic;
    const snapshot = try sem.ensureRuntimeIdentities(arena);
    if (snapshot.cjs_factory) |id| m.cjs_runtime_factory_symbol = id;
    if (snapshot.cjs_internal) |ids| m.cjs_runtime_internal_symbols = ids;
    if (findCjsRuntimeFactorySymbol(m) == null) {
        m.cjs_runtime_factory_symbol = semantic_symbol.extendSymbol(
            arena,
            &sem.symbols,
            .variable_var,
            .cjs_runtime_factory,
            "__commonJS",
            Span.EMPTY,
        ) catch return error.OutOfMemory;
    }
    if (m.cjs_runtime_factory_symbol == null) return error.MissingRuntimeHelperSymbol;

    const names: runtime_helper_names.CjsRuntimeInternalNames = .{};
    const callback_parameter = ensureCjsRuntimeInternalSymbol(
        sem,
        arena,
        if (m.cjs_runtime_internal_symbols) |ids| ids.callback_parameter else null,
        names.callback_parameter,
        .parameter,
    ) catch return error.OutOfMemory;
    const module_parameter = ensureCjsRuntimeInternalSymbol(
        sem,
        arena,
        if (m.cjs_runtime_internal_symbols) |ids| ids.module_parameter else null,
        names.module_parameter,
        .parameter,
    ) catch return error.OutOfMemory;
    const catch_parameter = ensureCjsRuntimeInternalSymbol(
        sem,
        arena,
        if (m.cjs_runtime_internal_symbols) |ids| ids.catch_parameter else null,
        names.catch_parameter,
        .catch_binding,
    ) catch return error.OutOfMemory;
    const require_function = ensureCjsRuntimeInternalSymbol(
        sem,
        arena,
        if (m.cjs_runtime_internal_symbols) |ids| ids.require_function else null,
        names.require_function,
        .function_decl,
    ) catch return error.OutOfMemory;
    m.cjs_runtime_internal_symbols = .{
        .callback_parameter = callback_parameter,
        .module_parameter = module_parameter,
        .catch_parameter = catch_parameter,
        .require_function = require_function,
    };
    snapshot.cjs_factory = m.cjs_runtime_factory_symbol;
    snapshot.cjs_internal = m.cjs_runtime_internal_symbols;
}

fn ensureCjsRuntimeInternalSymbol(
    sem: *ModuleSemanticData,
    arena: std.mem.Allocator,
    existing: ?semantic_symbol.SymbolId,
    name: []const u8,
    kind: semantic_symbol.SymbolKind,
) !semantic_symbol.SymbolId {
    if (existing) |symbol_id| {
        const raw: usize = @backingInt(symbol_id);
        if (raw < sem.symbols.items.len) {
            const symbol = sem.symbols.items[raw];
            if (symbol.synthetic_kind == .cjs_runtime_internal_local and symbol.kind == kind and std.mem.eql(u8, symbol.synthetic_name, name)) {
                return symbol_id;
            }
        }
    }
    return try semantic_symbol.extendSymbol(
        arena,
        &sem.symbols,
        kind,
        .cjs_runtime_internal_local,
        name,
        Span.EMPTY,
    );
}

fn findCjsRuntimeFactorySymbol(m: *Module) ?semantic_symbol.SymbolId {
    const sem = if (m.semantic) |*value| value else return null;
    if (sem.runtime_identities) |snapshot| {
        if (snapshot.cjs_factory) |id| m.cjs_runtime_factory_symbol = id;
    }
    if (m.cjs_runtime_factory_symbol) |existing| {
        const raw: usize = @backingInt(existing);
        if (raw < sem.symbols.items.len and sem.symbols.items[raw].synthetic_kind == .cjs_runtime_factory) return existing;
        m.cjs_runtime_factory_symbol = null;
    }
    return null;
}

/// Register the implicit callback scope and its two CommonJS parameter bindings.
/// The parsed Program scope remains the body scope, with the emitted callback
/// function scope as its parent. `scope_maps[0]` keeps its historical module
/// lookup entries; parent bindings are also present in the callback scope map.
fn registerCjsWrapperParameters(m: *Module) !void {
    const original = m.semantic orelse return error.MissingSemantic;
    const arena = if (m.parse_arena) |a| a.allocator() else return error.MissingSemantic;
    // The actual registered producer owns this edit. Detached maps/rows and
    // the cache ID mirror prevent an OOM in any later reserve from publishing
    // a partial wrapper, its references, or their frequency counts.
    var candidate = m.*;
    var semantic = original;
    semantic.symbols = .empty;
    try semantic.symbols.appendSlice(arena, original.symbols.items);
    // A new wrapper needs one more scope. Let ensureCjsWrapperParameterScope
    // copy the original rows directly into the larger arrays in that case.
    if (m.ast == null or original.scopes.len == 0 or !original.scopes[0].parent.isNone()) {
        semantic.scopes = try arena.dupe(Scope, original.scopes);
        const maps = try arena.dupe(std.StringHashMapUnmanaged(usize), original.scope_maps);
        if (maps.len != 0) maps[0] = try maps[0].clone(arena);
        if (original.scopes.len != 0 and !original.scopes[0].parent.isNone()) {
            const wrapper = original.scopes[0].parent.toIndex();
            if (wrapper != 0 and wrapper < maps.len) maps[wrapper] = try maps[wrapper].clone(arena);
        }
        semantic.scope_maps = maps;
    }
    semantic.unresolved_references = try original.unresolved_references.clone(arena);
    candidate.semantic = semantic;
    try registerCjsWrapperParametersInStaging(&candidate);
    if (m.ast) |*actual_ast| {
        const history = @import("../../../semantic/scope_frame_history.zig");
        // Birth and frame records only append events. Existing source owners,
        // source edges and lowering proofs are immutable for this edit.
        const has_history = original.scope_history.source_scopes.len != 0;
        var recorder = if (has_history)
            history.Recorder{ .enabled = true }
        else
            try history.Recorder.init(arena, actual_ast, original.scopes, &original.scope_owner_map);
        const staged = &candidate.semantic.?;
        const actor: history.Actor = .{ .role = .cjs_wrapper, .module_index = @backingInt(m.index) };
        if (staged.scopes.len > original.scopes.len) {
            for (staged.scopes[original.scopes.len..], original.scopes.len..) |frame, raw| {
                try recorder.recordBirth(arena, actual_ast, @fromBackingInt(@as(u32, @intCast(raw))), frame, .none, actor);
            }
        }
        if (original.scopes.len != 0 and staged.scopes.len != 0 and !staged.scopes[0].parent.isNone())
            try recorder.recordFrames(arena, actual_ast, original.scopes, staged.scopes, &original.scope_owner_map, @fromBackingInt(@as(u32, 0)), staged.scopes[0].parent, actor);
        if (!has_history) {
            staged.scope_history = try recorder.finish(arena);
        } else if (recorder.events.items.len != 0) {
            const prior = original.scope_history.events;
            staged.scope_history.events = if (prior.len == 0)
                recorder.events.items
            else
                try std.mem.concat(arena, history.Event, &.{ prior, recorder.events.items });
        }
        // Retained semantic snapshots still need their source origins. Only
        // detach the table if a newly bound leaf actually has one to clear.
        var detached = false;
        var origins = original.node_scope_provenance.iterator();
        while (origins.next()) |entry| {
            if (entry.value_ptr.source_external == null) continue;
            const node = entry.key_ptr.*;
            const raw = @backingInt(node);
            if (raw >= original.symbol_ids.len or original.symbol_ids[raw] != null or raw >= staged.symbol_ids.len) continue;
            const sid = staged.symbol_ids[raw] orelse continue;
            if (sid != @backingInt(candidate.cjs_wrapper_exports_parameter_symbol.?) and
                sid != @backingInt(candidate.cjs_wrapper_module_parameter_symbol.?)) continue;
            if (!detached) {
                staged.node_scope_provenance = try original.node_scope_provenance.clone(arena);
                detached = true;
            }
            staged.node_scope_provenance.getPtr(node).?.source_external = null;
        }
    }
    var changed_rows = original.symbols.items.len != candidate.semantic.?.symbols.items.len or original.references.len != candidate.semantic.?.references.len;
    if (!changed_rows) for (original.references, candidate.semantic.?.references) |before, after| {
        if (!std.meta.eql(before, after)) {
            changed_rows = true;
            break;
        }
    };
    // No fallible work remains; source AST/header and all unrelated metadata
    // retain their installed domains. The candidate was never source proof.
    m.semantic = candidate.semantic;
    m.transform_cache = candidate.transform_cache;
    m.cjs_wrapper_exports_parameter_symbol = candidate.cjs_wrapper_exports_parameter_symbol;
    m.cjs_wrapper_module_parameter_symbol = candidate.cjs_wrapper_module_parameter_symbol;
    // The next consumer rebuilds statement buckets from the now-complete rows.
    if (changed_rows) m.prebuilt_stmt_info = null;
}

fn registerCjsWrapperParametersInStaging(m: *Module) !void {
    const sem_ptr = if (m.semantic) |*sem| sem else return error.MissingSemantic;
    const arena = if (m.parse_arena) |a| a.allocator() else return error.MissingSemantic;

    // AST-less CJS wrappers have no source AST. Model their empty body and
    // emitted callback with exact ScopeIds, plus the same parameter aliases
    // in the body map that parsed CJS modules expose.
    const ast_ptr = if (m.ast) |*ast| ast else {
        const wrapper_scope = try ensureAstlessCjsWrapperParameterScopes(sem_ptr, arena);
        const wrapper_scope_raw: usize = @backingInt(wrapper_scope);
        const root_scope_ptr = @constCast(&sem_ptr.scopes[0]);
        const wrapper_scope_ptr = @constCast(&sem_ptr.scopes[wrapper_scope_raw]);
        const root_map = @constCast(&sem_ptr.scope_maps[0]);
        const wrapper_map = @constCast(&sem_ptr.scope_maps[wrapper_scope_raw]);
        const existing_exports = findCjsWrapperParameter(sem_ptr.symbols.items, .cjs_wrapper_exports_parameter, "exports");
        const existing_module = findCjsWrapperParameter(sem_ptr.symbols.items, .cjs_wrapper_module_parameter, "module");
        if (existing_exports != null and existing_exports == existing_module) return error.CjsWrapperParameterIdentityCollision;
        const new_symbol_count: usize = @as(usize, @intFromBool(existing_exports == null)) +
            @as(usize, @intFromBool(existing_module == null));
        const new_root_map_count: usize =
            @as(usize, @intFromBool(!root_map.contains("exports"))) +
            @as(usize, @intFromBool(!root_map.contains("module")));
        const new_wrapper_map_count: usize =
            @as(usize, @intFromBool(!wrapper_map.contains("exports"))) +
            @as(usize, @intFromBool(!wrapper_map.contains("module")));
        const wrapper_owner_count: usize =
            @as(usize, @intFromBool(existing_exports == null or sem_ptr.symbols.items[@backingInt(existing_exports.?)].scope_id != wrapper_scope)) +
            @as(usize, @intFromBool(existing_module == null or sem_ptr.symbols.items[@backingInt(existing_module.?)].scope_id != wrapper_scope));
        if (@as(usize, wrapper_scope_ptr.symbol_count) > std.math.maxInt(u16) - wrapper_owner_count)
            return error.CjsWrapperParameterScopeOverflow;
        try sem_ptr.symbols.ensureUnusedCapacity(arena, new_symbol_count);
        try root_map.ensureUnusedCapacity(arena, @intCast(new_root_map_count));
        try wrapper_map.ensureUnusedCapacity(arena, @intCast(new_wrapper_map_count));
        const old_symbol_count = sem_ptr.symbols.items.len;
        m.cjs_wrapper_exports_parameter_symbol = existing_exports orelse try addCjsWrapperParameter(
            sem_ptr,
            arena,
            "exports",
            .cjs_wrapper_exports_parameter,
        );
        m.cjs_wrapper_module_parameter_symbol = existing_module orelse try addCjsWrapperParameter(
            sem_ptr,
            arena,
            "module",
            .cjs_wrapper_module_parameter,
        );
        try attachCjsWrapperParameter(
            sem_ptr,
            root_scope_ptr,
            wrapper_scope_ptr,
            root_map,
            wrapper_map,
            wrapper_scope,
            m.cjs_wrapper_exports_parameter_symbol.?,
            "exports",
        );
        try attachCjsWrapperParameter(
            sem_ptr,
            root_scope_ptr,
            wrapper_scope_ptr,
            root_map,
            wrapper_map,
            wrapper_scope,
            m.cjs_wrapper_module_parameter_symbol.?,
            "module",
        );
        const exports_raw: usize = @backingInt(m.cjs_wrapper_exports_parameter_symbol.?);
        const module_raw: usize = @backingInt(m.cjs_wrapper_module_parameter_symbol.?);
        if (root_map.get("exports")) |existing| {
            if (existing != exports_raw) return error.CjsWrapperParameterScopeMismatch;
        } else root_map.putAssumeCapacity("exports", exports_raw);
        if (root_map.get("module")) |existing| {
            if (existing != module_raw) return error.CjsWrapperParameterScopeMismatch;
        } else root_map.putAssumeCapacity("module", module_raw);
        try validateAstlessCjsWrapperParameterScope(
            sem_ptr,
            wrapper_scope,
            m.cjs_wrapper_exports_parameter_symbol.?,
            m.cjs_wrapper_module_parameter_symbol.?,
        );
        if (new_symbol_count > 0) try extendCachedRefDeltas(arena, m, old_symbol_count, sem_ptr.symbols.items.len);
        return;
    };
    if (sem_ptr.scopes.len == 0 or sem_ptr.scope_maps.len != sem_ptr.scopes.len) return error.MissingSemantic;

    // Capture the original contexts before adding the wrapper scope. Keep
    // the temporary lookup data out of the module arena. An unproved context
    // uses the legacy binding path and cannot authorize graph optimizations.
    var scratch = std.heap.ArenaAllocator.init(m.parse_arena.?.child_allocator);
    defer scratch.deinit();
    var reference_plan = try PreparedCjsReferences.init(scratch.allocator(), ast_ptr, sem_ptr);
    const wrapper_scope = try ensureCjsWrapperParameterScope(sem_ptr, arena);
    const wrapper_scope_raw: usize = @backingInt(wrapper_scope);
    const root_scope_ptr = @constCast(&sem_ptr.scopes[0]);
    const wrapper_scope_ptr = @constCast(&sem_ptr.scopes[wrapper_scope_raw]);
    const root_map = @constCast(&sem_ptr.scope_maps[0]);
    const wrapper_map = @constCast(&sem_ptr.scope_maps[wrapper_scope_raw]);

    const exports_conflict = hasIncompatibleCjsRootBinding(sem_ptr, ast_ptr, "exports", .cjs_wrapper_exports_parameter);
    const module_conflict = hasIncompatibleCjsRootBinding(sem_ptr, ast_ptr, "module", .cjs_wrapper_module_parameter);
    const existing_exports = if (exports_conflict)
        findCjsWrapperParameter(sem_ptr.symbols.items, .cjs_wrapper_exports_parameter, "exports")
    else
        cjsRootBinding(sem_ptr, ast_ptr, "exports", .cjs_wrapper_exports_parameter);
    const existing_module = if (module_conflict)
        findCjsWrapperParameter(sem_ptr.symbols.items, .cjs_wrapper_module_parameter, "module")
    else
        cjsRootBinding(sem_ptr, ast_ptr, "module", .cjs_wrapper_module_parameter);
    if (existing_exports != null and existing_exports == existing_module) return error.CjsWrapperParameterIdentityCollision;

    const new_symbol_count: usize = @as(usize, @intFromBool(existing_exports == null)) +
        @as(usize, @intFromBool(existing_module == null));
    const new_root_map_count: usize = @as(usize, @intFromBool(!exports_conflict and !root_map.contains("exports"))) +
        @as(usize, @intFromBool(!module_conflict and !root_map.contains("module")));
    const new_wrapper_map_count: usize = @as(usize, @intFromBool(!wrapper_map.contains("exports"))) +
        @as(usize, @intFromBool(!wrapper_map.contains("module")));
    const wrapper_owner_count: usize =
        @as(usize, @intFromBool(existing_exports == null or sem_ptr.symbols.items[@backingInt(existing_exports.?)].scope_id != wrapper_scope)) +
        @as(usize, @intFromBool(existing_module == null or sem_ptr.symbols.items[@backingInt(existing_module.?)].scope_id != wrapper_scope));
    const root_move_count: usize =
        @as(usize, @intFromBool(existing_exports != null and sem_ptr.symbols.items[@backingInt(existing_exports.?)].scope_id == @as(ScopeId, @fromBackingInt(@intCast(0))))) +
        @as(usize, @intFromBool(existing_module != null and sem_ptr.symbols.items[@backingInt(existing_module.?)].scope_id == @as(ScopeId, @fromBackingInt(@intCast(0)))));
    if (wrapper_owner_count > 0 and @as(usize, wrapper_scope_ptr.symbol_count) > std.math.maxInt(u16) - wrapper_owner_count) {
        return error.CjsWrapperParameterScopeOverflow;
    }
    if (root_move_count > @as(usize, root_scope_ptr.symbol_count)) return error.CjsWrapperParameterScopeMismatch;

    // Reserve both parameter maps before publishing any binding. The root map
    // remains a compatibility lookup for no-conflict callback names; conflicting
    // source lexical bindings keep their original root entries.
    try sem_ptr.symbols.ensureUnusedCapacity(arena, new_symbol_count);
    try root_map.ensureUnusedCapacity(arena, @intCast(new_root_map_count));
    try wrapper_map.ensureUnusedCapacity(arena, @intCast(new_wrapper_map_count));

    const old_symbol_count = sem_ptr.symbols.items.len;
    const exports_symbol = existing_exports orelse try addCjsWrapperParameter(
        sem_ptr,
        arena,
        "exports",
        .cjs_wrapper_exports_parameter,
    );
    const module_symbol = existing_module orelse try addCjsWrapperParameter(
        sem_ptr,
        arena,
        "module",
        .cjs_wrapper_module_parameter,
    );
    try attachCjsWrapperParameter(sem_ptr, root_scope_ptr, wrapper_scope_ptr, root_map, wrapper_map, wrapper_scope, exports_symbol, "exports");
    try attachCjsWrapperParameter(sem_ptr, root_scope_ptr, wrapper_scope_ptr, root_map, wrapper_map, wrapper_scope, module_symbol, "module");

    // Keep the historic module-root lookup for parameters that are visible
    // without a lexical source binding. Conflicting body locals remain mapped
    // only in the body scope and shadow their callback parameter normally.
    if (!exports_conflict) {
        const raw: usize = @backingInt(exports_symbol);
        if (root_map.get("exports")) |existing| {
            if (existing != raw) return error.CjsWrapperParameterScopeMismatch;
        } else root_map.putAssumeCapacity("exports", raw);
    }
    if (!module_conflict) {
        const raw: usize = @backingInt(module_symbol);
        if (root_map.get("module")) |existing| {
            if (existing != raw) return error.CjsWrapperParameterScopeMismatch;
        } else root_map.putAssumeCapacity("module", raw);
    }

    try validateCjsWrapperParameterScope(
        sem_ptr,
        ast_ptr,
        wrapper_scope,
        exports_symbol,
        module_symbol,
        exports_conflict,
        module_conflict,
    );

    const exports_reference_symbol = if (exports_conflict)
        cjsRootBinding(sem_ptr, ast_ptr, "exports", .cjs_wrapper_exports_parameter) orelse return error.CjsWrapperSourceBindingMissing
    else
        exports_symbol;
    const module_reference_symbol = if (module_conflict)
        cjsRootBinding(sem_ptr, ast_ptr, "module", .cjs_wrapper_module_parameter) orelse return error.CjsWrapperSourceBindingMissing
    else
        module_symbol;
    const explicit_globals = if (m.transform_cache) |cache| cache.explicit_global_ref_nodes else &.{};
    const transform_cache = if (m.transform_cache) |*value| value else null;
    const export_assignment_references = if (m.transform_cache) |cache| cache.cjs_export_assignment_references else &.{};
    // Prepare the exact marker consumption before publishing any reference.
    var remaining_globals: std.ArrayList(u32) = .empty;
    for (explicit_globals) |raw| {
        var consumed = false;
        for (export_assignment_references) |record| if (@backingInt(record.reference) == raw) {
            consumed = true;
        };
        if (!consumed) try remaining_globals.append(arena, raw);
    }
    const remaining_global_nodes = try remaining_globals.toOwnedSlice(arena);

    // Parser semantic analysis predates the CJS wrapper environment. Resolve
    // only references that remain unresolved in the exact AST/SymbolId table;
    // nested source bindings and explicit globals therefore keep their IDs.
    const bound_refs = if (reference_plan) |*prepared|
        try prepared.publish(arena, ast_ptr, sem_ptr, transform_cache, explicit_globals, export_assignment_references, exports_symbol, module_symbol)
    else blk: {
        const ids = try CjsSymbolIds.detach(arena, sem_ptr, transform_cache);
        break :blk bindCjsWrapperReferences(ast_ptr, ids.semantic, ids.cache, &sem_ptr.symbols, explicit_globals, exports_reference_symbol, module_reference_symbol);
    };
    if (reference_plan != null) {
        if (m.transform_cache) |*cache| cache.explicit_global_ref_nodes = remaining_global_nodes;
    } else if (export_assignment_references.len != 0) return error.InvalidCjsWrapperReference;
    if (!bound_refs.has_unbound_exports) {
        _ = sem_ptr.unresolved_references.remove("exports");
    }
    if (!bound_refs.has_unbound_module) {
        _ = sem_ptr.unresolved_references.remove("module");
    }

    if (new_symbol_count > 0) try extendCachedRefDeltas(arena, m, old_symbol_count, sem_ptr.symbols.items.len);

    m.cjs_wrapper_exports_parameter_symbol = exports_symbol;
    m.cjs_wrapper_module_parameter_symbol = module_symbol;
}

/// A disabled/AST-less CommonJS module still emits a function callback. Model
/// its empty body and callback as the same two-scope shape used for parsed CJS
/// modules; the body map can contain only the two callback parameter aliases.
fn ensureAstlessCjsWrapperParameterScopes(sem: *ModuleSemanticData, allocator: std.mem.Allocator) !ScopeId {
    if (sem.scopes.len == 0 and sem.scope_maps.len == 0) {
        const scopes = try allocator.alloc(Scope, 2);
        const scope_maps = try allocator.alloc(std.StringHashMapUnmanaged(usize), 2);
        scopes[0] = .{
            .parent = @fromBackingInt(@intCast(1)),
            .kind = .global,
            .is_strict = false,
        };
        scopes[1] = .{
            .parent = .none,
            .kind = .function,
            .is_strict = false,
        };
        scope_maps[0] = .empty;
        scope_maps[1] = .empty;
        sem.scopes = scopes;
        sem.scope_maps = scope_maps;
    }

    if (sem.scopes.len != 2 or sem.scope_maps.len != 2) return error.CjsWrapperParameterScopeMismatch;
    const wrapper_scope: ScopeId = @fromBackingInt(@intCast(1));
    const body_scope = sem.scopes[0];
    const callback_scope = sem.scopes[1];
    if (body_scope.parent != wrapper_scope or body_scope.kind != .global or body_scope.symbol_count != 0 or
        sem.scope_maps[0].count() > 2 or callback_scope.parent != .none or callback_scope.kind != .function)
    {
        return error.CjsWrapperParameterScopeMismatch;
    }
    return wrapper_scope;
}

fn validateAstlessCjsWrapperParameterScope(
    sem: *const ModuleSemanticData,
    wrapper_scope_id: ScopeId,
    exports_id: semantic_symbol.SymbolId,
    module_id: semantic_symbol.SymbolId,
) !void {
    if (sem.scopes.len != 2 or sem.scope_maps.len != 2 or wrapper_scope_id != @as(ScopeId, @fromBackingInt(@intCast(1))) or
        sem.scopes[0].parent != wrapper_scope_id or sem.scopes[0].kind != .global or sem.scopes[0].symbol_count != 0 or
        sem.scope_maps[0].count() != 2)
    {
        return error.CjsWrapperParameterScopeMismatch;
    }
    const callback_scope = sem.scopes[@backingInt(wrapper_scope_id)];
    const callback_map = sem.scope_maps[@backingInt(wrapper_scope_id)];
    if (callback_scope.parent != .none or callback_scope.kind != .function or callback_scope.symbol_count != 2 or
        callback_map.count() != 2 or exports_id == module_id)
    {
        return error.CjsWrapperParameterScopeMismatch;
    }

    const params = .{
        .{ .id = exports_id, .name = "exports", .kind = semantic_symbol.SyntheticKind.cjs_wrapper_exports_parameter },
        .{ .id = module_id, .name = "module", .kind = semantic_symbol.SyntheticKind.cjs_wrapper_module_parameter },
    };
    inline for (params) |param| {
        const raw: usize = @backingInt(param.id);
        if (raw >= sem.symbols.items.len or callback_map.get(param.name) != raw or sem.scope_maps[0].get(param.name) != raw)
            return error.CjsWrapperParameterScopeMismatch;
        const symbol = sem.symbols.items[raw];
        if (symbol.scope_id != wrapper_scope_id or symbol.origin_scope != wrapper_scope_id or symbol.kind != .parameter or
            !symbol.decl_flags.is_parameter or symbol.synthetic_kind != param.kind or
            !std.mem.eql(u8, symbol.synthetic_name, param.name))
        {
            return error.CjsWrapperParameterScopeMismatch;
        }
    }
}

fn ensureCjsWrapperParameterScope(sem: *ModuleSemanticData, allocator: std.mem.Allocator) !ScopeId {
    if (sem.scopes.len == 0 or sem.scope_maps.len != sem.scopes.len) return error.MissingSemantic;
    const root_parent = sem.scopes[0].parent;
    if (!root_parent.isNone()) {
        const parent_raw: usize = @backingInt(root_parent);
        if (parent_raw >= sem.scopes.len or sem.scopes[parent_raw].kind != .function or
            !sem.scopes[parent_raw].parent.isNone()) return error.InvalidCjsWrapperParameterScope;
        return root_parent;
    }
    if (sem.scopes.len >= @as(usize, std.math.maxInt(u32))) return error.CjsWrapperParameterScopeOverflow;

    const old_len = sem.scopes.len;
    const new_len = old_len + 1;
    const wrapper_scope: ScopeId = @fromBackingInt(@intCast(@as(u32, @intCast(old_len))));
    const source_root = sem.scopes[0];
    const scopes = try allocator.alloc(Scope, new_len);
    @memcpy(scopes[0..old_len], sem.scopes);
    scopes[0].parent = wrapper_scope;
    scopes[old_len] = .{
        .parent = .none,
        .kind = .function,
        .is_strict = source_root.is_strict,
        .subtree_has_direct_eval = source_root.subtree_has_direct_eval,
        .subtree_has_with = source_root.subtree_has_with,
    };
    const maps = try allocator.alloc(std.StringHashMapUnmanaged(usize), new_len);
    @memcpy(maps[0..old_len], sem.scope_maps);
    maps[0] = try maps[0].clone(allocator);
    maps[old_len] = .empty;
    sem.scopes = scopes;
    sem.scope_maps = maps;
    return wrapper_scope;
}

fn cjsRootBinding(
    sem: *const @import("module.zig").ModuleSemanticData,
    ast: *const @import("../../../parser/ast.zig").Ast,
    name: []const u8,
    kind: semantic_symbol.SyntheticKind,
) ?semantic_symbol.SymbolId {
    var bindings = sem.scope_maps[0].valueIterator();
    while (bindings.next()) |raw_ptr| {
        const raw = raw_ptr.*;
        if (raw < sem.symbols.items.len and cjsWrapperIdentifierEquals(sem.symbols.items[raw].nameText(ast.source), name)) {
            return @fromBackingInt(@intCast(@as(u32, @intCast(raw))));
        }
    }
    return findCjsWrapperParameter(sem.symbols.items, kind, name);
}

fn hasIncompatibleCjsRootBinding(
    sem: *const @import("module.zig").ModuleSemanticData,
    ast: *const @import("../../../parser/ast.zig").Ast,
    name: []const u8,
    kind: semantic_symbol.SyntheticKind,
) bool {
    var bindings = sem.scope_maps[0].valueIterator();
    while (bindings.next()) |raw_ptr| {
        const raw = raw_ptr.*;
        if (raw >= sem.symbols.items.len) continue;
        const symbol = sem.symbols.items[raw];
        if (!cjsWrapperIdentifierEquals(symbol.nameText(ast.source), name)) continue;
        if (symbol.synthetic_kind == kind) return false;
        return symbol.kind != .variable_var and !symbol.kind.isFunctionLike();
    }
    return false;
}

fn cjsWrapperIdentifierEquals(raw: []const u8, expected: []const u8) bool {
    var scratch: [7]u8 = undefined;
    return expected.len <= scratch.len and Scanner.identifierTextEqualsAscii(raw, expected, scratch[0..expected.len]);
}

fn addCjsWrapperParameter(
    sem: *@import("module.zig").ModuleSemanticData,
    allocator: std.mem.Allocator,
    name: []const u8,
    kind: semantic_symbol.SyntheticKind,
) !semantic_symbol.SymbolId {
    return semantic_symbol.extendSymbol(
        allocator,
        &sem.symbols,
        .parameter,
        kind,
        name,
        Span.EMPTY,
    );
}

fn attachCjsWrapperParameter(
    sem: *@import("module.zig").ModuleSemanticData,
    root_scope: *Scope,
    wrapper_scope: *Scope,
    root_map: *std.StringHashMapUnmanaged(usize),
    wrapper_map: *std.StringHashMapUnmanaged(usize),
    wrapper_scope_id: ScopeId,
    id: semantic_symbol.SymbolId,
    name: []const u8,
) !void {
    const raw: usize = @backingInt(id);
    if (raw >= sem.symbols.items.len) return error.InvalidCjsWrapperParameterSymbol;
    const symbol = &sem.symbols.items[raw];
    if (wrapper_map.get(name)) |existing| {
        if (existing != raw) return error.CjsWrapperParameterScopeMismatch;
    } else {
        wrapper_map.putAssumeCapacity(name, raw);
    }

    if (symbol.scope_id == wrapper_scope_id) return;
    if (symbol.scope_id == @as(ScopeId, @fromBackingInt(@intCast(0)))) {
        if (!scopeMapContainsIdentifier(root_map, name, raw)) {
            return error.CjsWrapperParameterScopeMismatch;
        }
        if (root_scope.symbol_count == 0) return error.CjsWrapperParameterScopeMismatch;
        root_scope.symbol_count -= 1;
    } else if (symbol.scope_id.isNone()) {
        symbol.origin_scope = wrapper_scope_id;
    } else {
        return error.CjsWrapperParameterScopeMismatch;
    }
    symbol.scope_id = wrapper_scope_id;
    wrapper_scope.symbol_count += 1;
}

fn scopeMapContainsIdentifier(
    map: *const std.StringHashMapUnmanaged(usize),
    name: []const u8,
    raw_symbol_id: usize,
) bool {
    var found = false;
    var entries = map.iterator();
    while (entries.next()) |entry| {
        if (!cjsWrapperIdentifierEquals(entry.key_ptr.*, name)) continue;
        if (entry.value_ptr.* != raw_symbol_id) return false;
        found = true;
    }
    return found;
}

fn validateCjsWrapperParameterScope(
    sem: *const ModuleSemanticData,
    ast: *const @import("../../../parser/ast.zig").Ast,
    wrapper_scope_id: ScopeId,
    exports_id: semantic_symbol.SymbolId,
    module_id: semantic_symbol.SymbolId,
    exports_conflict: bool,
    module_conflict: bool,
) !void {
    if (sem.scopes.len == 0 or sem.scope_maps.len != sem.scopes.len or wrapper_scope_id.isNone())
        return error.CjsWrapperParameterScopeMismatch;
    const wrapper_raw: usize = @backingInt(wrapper_scope_id);
    if (wrapper_raw >= sem.scopes.len or sem.scopes[0].parent != wrapper_scope_id) return error.CjsWrapperParameterScopeMismatch;
    const wrapper_scope = sem.scopes[wrapper_raw];
    if (wrapper_scope.kind != .function or !wrapper_scope.parent.isNone() or wrapper_scope.symbol_count != 2)
        return error.CjsWrapperParameterScopeMismatch;
    if (exports_id == module_id) return error.CjsWrapperParameterIdentityCollision;

    const params = .{
        .{ .id = exports_id, .name = "exports", .kind = semantic_symbol.SyntheticKind.cjs_wrapper_exports_parameter, .conflict = exports_conflict },
        .{ .id = module_id, .name = "module", .kind = semantic_symbol.SyntheticKind.cjs_wrapper_module_parameter, .conflict = module_conflict },
    };
    inline for (params) |param| {
        const raw: usize = @backingInt(param.id);
        if (raw >= sem.symbols.items.len or sem.scope_maps[wrapper_raw].get(param.name) != raw)
            return error.CjsWrapperParameterScopeMismatch;
        const symbol = sem.symbols.items[raw];
        if (symbol.scope_id != wrapper_scope_id) return error.CjsWrapperParameterScopeMismatch;
        if (symbol.synthetic_kind) |synthetic_kind| {
            if (synthetic_kind != param.kind or symbol.kind != .parameter) return error.CjsWrapperParameterScopeMismatch;
        } else if (symbol.kind != .variable_var and !symbol.kind.isFunctionLike()) {
            return error.CjsWrapperParameterScopeMismatch;
        }

        if (param.conflict) {
            const source_id = cjsRootBinding(sem, ast, param.name, param.kind) orelse return error.CjsWrapperParameterScopeMismatch;
            if (source_id == param.id) return error.CjsWrapperParameterScopeMismatch;
            const source_raw: usize = @backingInt(source_id);
            if (source_raw >= sem.symbols.items.len or sem.symbols.items[source_raw].scope_id != @as(ScopeId, @fromBackingInt(@intCast(0))))
                return error.CjsWrapperParameterScopeMismatch;
        } else if (!scopeMapContainsIdentifier(&sem.scope_maps[0], param.name, raw)) {
            return error.CjsWrapperParameterScopeMismatch;
        }
    }
}

fn findCjsWrapperParameter(
    symbols: []const semantic_symbol.Symbol,
    kind: semantic_symbol.SyntheticKind,
    name: []const u8,
) ?semantic_symbol.SymbolId {
    for (symbols, 0..) |symbol, raw| {
        if (symbol.synthetic_kind != kind or !std.mem.eql(u8, symbol.synthetic_name, name)) continue;
        return @fromBackingInt(@intCast(@as(u32, @intCast(raw))));
    }
    return null;
}

const CjsWrapperBindings = struct {
    has_unbound_exports: bool = false,
    has_unbound_module: bool = false,
};

/// Source-known callback bindings have real AST reference leaves even though
/// their declarations are emitted by the wrapper. Publish those rows once,
/// without adding the legacy frequency a second time.
// The cache can share the entire semantic ID table, or carry independent
// IDs for transformed nodes. Preserve that distinction on the first write.
const CjsSymbolIds = struct {
    semantic: []?u32,
    cache: ?[]?u32,

    fn detach(arena: std.mem.Allocator, sem: *ModuleSemanticData, cache: ?*module_mod.TransformCache) !CjsSymbolIds {
        const before = sem.symbol_ids;
        const ids = try arena.dupe(?u32, before);
        const mirror = if (cache) |c| blk: {
            const shared = c.symbol_ids.ptr == before.ptr and c.symbol_ids.len == before.len;
            const copy = if (shared) ids else try arena.dupe(?u32, c.symbol_ids);
            c.symbol_ids = copy;
            break :blk copy;
        } else null;
        sem.symbol_ids = ids;
        return .{ .semantic = ids, .cache = mirror };
    }
};

const PreparedCjsReferences = struct {
    contexts: []const @import("../../../semantic/output_runtime_witness.zig").ReferenceContext,
    ids_len: usize,
    references_len: usize,
    counts: []Counts,
    /// The row in `references` for the node of each context.
    rows: std.AutoHashMapUnmanaged(NodeIndex, Row),
    const Counts = struct { uses: u32, writes: u32 };
    const Row = struct { index: ?usize = null, is_unusable: bool = false };

    /// Only the context and lookup data are needed before the first edit.
    fn init(a: std.mem.Allocator, ast: *const Ast, sem: *const ModuleSemanticData) !?PreparedCjsReferences {
        if (ast.nodes.items.len == 0) return null;
        const root = ast.transformed_root orelse @as(NodeIndex, @fromBackingInt(@as(u32, @intCast(ast.nodes.items.len - 1))));
        const contexts = (try @import("../../../semantic/output_runtime_witness.zig").captureNamedReferenceContexts(a, ast, root, &.{ "exports", "module" }, sem.symbol_ids, sem.symbols.items, sem.scopes, &sem.scope_owner_map)) orelse return null;
        var rows: std.AutoHashMapUnmanaged(NodeIndex, Row) = .empty;
        try rows.ensureTotalCapacity(a, @intCast(contexts.len));
        for (contexts) |context| rows.putAssumeCapacity(context.node, .{});
        if (contexts.len != 0) for (sem.references, 0..) |reference, index| {
            const row = rows.getPtr(reference.node_index) orelse continue;
            if (row.index != null or reference.flags.declare or !reference.declaration_node_index.isNone()) row.is_unusable = true;
            row.index = index;
        };
        return .{
            .rows = rows,
            .contexts = contexts,
            .ids_len = sem.symbol_ids.len,
            .references_len = sem.references.len,
            .counts = try a.alloc(Counts, sem.symbols.items.len + 2),
        };
    }

    fn changeCount(self: *PreparedCjsReferences, sid: u32, flags: semantic_symbol.ReferenceFlags, add: bool) !void {
        if (sid >= self.counts.len) return error.InvalidCjsWrapperReference;
        const count = &self.counts[sid];
        if (flags.read or flags.write) {
            if (add) {
                if (count.uses == std.math.maxInt(u32)) return error.InvalidCjsWrapperReference;
                count.uses += 1;
            } else {
                if (count.uses == 0) return error.InvalidCjsWrapperReference;
                count.uses -= 1;
            }
        }
        if (flags.write) {
            if (add) {
                if (count.writes == std.math.maxInt(u32)) return error.InvalidCjsWrapperReference;
                count.writes += 1;
            } else {
                if (count.writes == 0) return error.InvalidCjsWrapperReference;
                count.writes -= 1;
            }
        }
    }

    fn publish(self: *PreparedCjsReferences, arena: std.mem.Allocator, ast: *const Ast, sem: *ModuleSemanticData, cache: ?*module_mod.TransformCache, explicit_globals: []const u32, export_assignments: []const @import("../../../transformer/cjs_export_assignment.zig").ModuleReference, exports: semantic_symbol.SymbolId, module: semantic_symbol.SymbolId) !CjsWrapperBindings {
        if (sem.symbols.items.len > self.counts.len or sem.symbol_ids.len != self.ids_len or sem.references.len != self.references_len) return error.InvalidCjsWrapperReference;
        // Only this source-created syntax receipt can consume an explicit
        // host marker into the actual registered callback parameter.
        for (export_assignments, 0..) |record, index| {
            if (!record.validates(ast)) return error.InvalidCjsWrapperReference;
            for (export_assignments[0..index]) |previous| {
                if (previous.reference == record.reference or previous.source == record.source or previous.statement == record.statement)
                    return error.InvalidCjsWrapperReference;
            }
            var contexts: usize = 0;
            for (self.contexts) |context| {
                if (context.node != record.reference) continue;
                if (context.scope != record.scope or !context.flags.read or context.flags.write or context.flags.declare or context.flags.type_context or context.flags.value_as_type)
                    return error.InvalidCjsWrapperReference;
                contexts += 1;
            }
            if (contexts != 1) return error.InvalidCjsWrapperReference;
        }
        // Validate against the input cache even when both output tables alias.
        const cache_ids = if (cache) |c| c.symbol_ids else null;
        var detached: ?CjsSymbolIds = null;
        var references: []semantic_symbol.Reference = &.{};
        var references_len = self.references_len;
        for (sem.symbols.items, 0..) |symbol, sid| self.counts[sid] = .{ .uses = symbol.reference_count, .writes = symbol.write_count };
        var result: CjsWrapperBindings = .{};
        for (self.contexts) |context| {
            const raw = @backingInt(context.node);
            const node = ast.getNode(context.node);
            const name = ast.getText(node.data.string_ref);
            const is_exports = std.mem.eql(u8, name, "exports");
            const is_module = std.mem.eql(u8, name, "module");
            if (!is_exports and !is_module) continue;
            var export_assignment = false;
            for (export_assignments) |record| if (record.reference == context.node) {
                export_assignment = true;
            };
            if (containsSortedNode(explicit_globals, raw) and !export_assignment) {
                if (is_exports) result.has_unbound_exports = true else result.has_unbound_module = true;
                continue;
            }
            const target = if (is_exports) exports else module;
            const target_raw = @backingInt(target);
            if (raw >= self.ids_len or target_raw >= sem.symbols.items.len or context.scope.isNone() or context.scope.toIndex() >= sem.scopes.len) return error.InvalidCjsWrapperReference;
            var cursor = context.scope;
            var fuel = sem.scopes.len + 1;
            while (!cursor.isNone() and fuel > 0 and cursor != sem.symbols.items[target_raw].scope_id) : (fuel -= 1) cursor = sem.scopes[cursor.toIndex()].parent;
            if (cursor.isNone() or fuel == 0) return error.InvalidCjsWrapperReference;
            const row = self.rows.get(context.node).?;
            if (row.is_unusable) return error.InvalidCjsWrapperReference;
            const existing_row = row.index;
            const before = sem.symbol_ids[raw];
            if (before) |old| {
                if (old >= sem.symbols.items.len) return error.InvalidCjsWrapperReference;
                if (old != target_raw) {
                    const expected_kind: semantic_symbol.SyntheticKind = if (is_exports) .cjs_wrapper_exports_parameter else .cjs_wrapper_module_parameter;
                    if (sem.symbols.items[old].synthetic_kind != expected_kind) {
                        if (export_assignment) return error.InvalidCjsWrapperReference;
                        continue;
                    }
                }
                if (existing_row) |index| {
                    const reference = if (detached != null) references[index] else sem.references[index];
                    if (@backingInt(reference.symbol_id) != old or reference.scope_id != context.scope or !std.meta.eql(reference.flags, context.flags) or reference.stmt_idx != context.stmt_idx or reference.scope_stmt_idx != context.scope_stmt_idx) return error.InvalidCjsWrapperReference;
                    if (old == target_raw) continue;
                    try self.changeCount(old, reference.flags, false);
                } else {
                    // Legacy callback bindings counted one value use per node but
                    // had no ordinary row. Consume exactly that old frequency.
                    try self.changeCount(old, .{ .read = true }, false);
                }
            } else if (existing_row != null) return error.InvalidCjsWrapperReference;
            if (cache_ids) |ids| {
                if (raw >= ids.len or ids[raw] != before) return error.InvalidCjsWrapperReference;
            }
            try self.changeCount(target_raw, context.flags, true);
            const reference: semantic_symbol.Reference = .{ .node_index = context.node, .symbol_id = target, .scope_id = context.scope, .flags = context.flags, .stmt_idx = context.stmt_idx, .scope_stmt_idx = context.scope_stmt_idx };
            if (detached == null) {
                references = try arena.alloc(semantic_symbol.Reference, sem.references.len + self.contexts.len);
                @memcpy(references[0..sem.references.len], sem.references);
                detached = try CjsSymbolIds.detach(arena, sem, cache);
            }
            if (existing_row) |index| references[index] = reference else {
                references[references_len] = reference;
                references_len += 1;
            }
            detached.?.semantic[raw] = target_raw;
            if (detached.?.cache) |ids| ids[raw] = target_raw;
        }
        if (detached != null) sem.references = references[0..references_len];
        for (sem.symbols.items, 0..) |*symbol, sid| {
            symbol.reference_count = self.counts[sid].uses;
            symbol.write_count = self.counts[sid].writes;
        }
        return result;
    }
};

fn bindCjsWrapperReferences(
    ast: *const @import("../../../parser/ast.zig").Ast,
    symbol_ids: []?u32,
    cache_symbol_ids: ?[]?u32,
    symbols: *std.ArrayList(semantic_symbol.Symbol),
    explicit_global_ref_nodes: []const u32,
    exports_symbol: ?semantic_symbol.SymbolId,
    module_symbol: ?semantic_symbol.SymbolId,
) CjsWrapperBindings {
    var result: CjsWrapperBindings = .{};
    var exports_bound_count: u32 = 0;
    var module_bound_count: u32 = 0;
    for (ast.nodes.items, 0..) |node, raw| {
        var reference_raw = raw;
        var name: []const u8 = "";
        switch (node.tag) {
            .identifier_reference, .assignment_target_identifier => name = ast.getText(node.data.string_ref),
            .jsx_identifier => {
                name = ast.getSourceText(node.span);
                if (name.len == 0 or std.ascii.isLower(name[0])) continue;
            },
            .jsx_member_expression => {
                var root_idx = node.data.binary.left;
                while (ast.getNode(root_idx).tag == .jsx_member_expression) {
                    root_idx = ast.getNode(root_idx).data.binary.left;
                }
                const root = ast.getNode(root_idx);
                if (root.tag != .jsx_identifier) continue;
                reference_raw = @backingInt(root_idx);
                name = ast.getSourceText(root.span);
            },
            else => continue,
        }
        const is_exports = std.mem.eql(u8, name, "exports");
        const is_module = std.mem.eql(u8, name, "module");
        const symbol_id = if (is_exports) exports_symbol else if (is_module) module_symbol else null;
        const id = symbol_id orelse continue;
        if (reference_raw >= symbol_ids.len) {
            if (is_exports) result.has_unbound_exports = true else result.has_unbound_module = true;
            continue;
        }
        if (containsSortedNode(explicit_global_ref_nodes, @intCast(reference_raw))) {
            if (is_exports) result.has_unbound_exports = true else result.has_unbound_module = true;
            continue;
        }
        const raw_id = @backingInt(id);
        if (symbol_ids[reference_raw]) |existing_raw| {
            if (existing_raw == raw_id) continue;
            if (existing_raw >= symbols.items.len or raw_id >= symbols.items.len) continue;

            // A previous wrapper-registration pass may have attached this
            // unresolved source reference to the callback parameter before a
            // canonical escaped lexical binding was recovered. The current
            // root binding shadows that parameter, so repair only that exact
            // stale wrapper edge; nested source bindings remain untouched.
            const expected_kind: semantic_symbol.SyntheticKind = if (is_exports)
                .cjs_wrapper_exports_parameter
            else
                .cjs_wrapper_module_parameter;
            if (symbols.items[existing_raw].synthetic_kind != expected_kind) continue;
            symbols.items[existing_raw].reference_count -|= 1;
            symbol_ids[reference_raw] = raw_id;
            if (cache_symbol_ids) |cache_ids| {
                if (reference_raw < cache_ids.len) cache_ids[reference_raw] = raw_id;
            }
            if (is_exports) {
                exports_bound_count +|= 1;
            } else {
                module_bound_count +|= 1;
            }
            continue;
        }
        symbol_ids[reference_raw] = raw_id;
        if (cache_symbol_ids) |cache_ids| {
            if (reference_raw < cache_ids.len and cache_ids[reference_raw] == null) cache_ids[reference_raw] = raw_id;
        }
        if (is_exports) {
            exports_bound_count +|= 1;
        } else {
            module_bound_count +|= 1;
        }
    }
    // Any unresolved source reference bound here contributes to its target's
    // final symbol frequency. Already-resolved source references were counted
    // by the analyzer and are skipped above.
    if (exports_symbol) |id| {
        const raw: usize = @backingInt(id);
        if (raw < symbols.items.len) symbols.items[raw].reference_count +|= exports_bound_count;
    }
    if (module_symbol) |id| {
        const raw: usize = @backingInt(id);
        if (raw < symbols.items.len) symbols.items[raw].reference_count +|= module_bound_count;
    }
    return result;
}

fn containsSortedNode(nodes: []const u32, target: u32) bool {
    var low: usize = 0;
    var high = nodes.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (nodes[mid] < target) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    return low < nodes.len and nodes[low] == target;
}

fn extendCachedRefDeltas(allocator: std.mem.Allocator, m: *Module, old_symbol_count: usize, new_symbol_count: usize) !void {
    const cache = if (m.transform_cache) |*value| value else return;
    if (cache.ref_deltas.len == 0 or cache.ref_deltas.len != old_symbol_count) return;
    const deltas = try allocator.alloc(u32, new_symbol_count);
    @memset(deltas, 0);
    @memcpy(deltas[0..cache.ref_deltas.len], cache.ref_deltas);
    cache.ref_deltas = deltas;
}

/// A single sequence across all wrapper roles. The trailing underscore
/// prevents keywords and keeps these names distinct from shortened external
/// namespaces (trailing '$'). The caller also checks all retained names.
const CompactWrapperNames = struct {
    number: u32 = 0,

    fn next(self: *CompactWrapperNames, arena: std.mem.Allocator) ![]const u8 {
        var buffer: [8]u8 = undefined;
        const name = @import("../../../codegen/mangler.zig").base54(self.number, &buffer);
        self.number = std.math.add(u32, self.number, 1) catch return error.OutOfMemory;
        buffer[name.len] = '_';
        return arena.dupe(u8, buffer[0 .. name.len + 1]);
    }
};

/// 같은 base name 이 여러 모듈에서 나오면 `$2`, `$3`... suffix 로 unique 화.
/// 이미 등록된 suffix 와도 충돌하면 다음 N 으로 retry — incremental rebuild 에서
/// `{base, base$2}` 가 이미 seed 된 상태에서 새 모듈이 들어오면 `$3` 으로 회피.
fn uniqueName(
    name_arena: std.mem.Allocator,
    base: []const u8,
    used: *std.StringHashMapUnmanaged(u32),
    map_alloc: std.mem.Allocator,
) std.mem.Allocator.Error![]const u8 {
    if (!used.contains(base)) {
        try used.put(map_alloc, base, 1);
        return base;
    }
    var n: u32 = 2;
    while (true) : (n += 1) {
        const candidate = try std.fmt.allocPrint(name_arena, "{s}${d}", .{ base, n });
        if (!used.contains(candidate)) {
            try used.put(map_alloc, candidate, 1);
            return candidate;
        }
    }
}

/// `m.import_records[rec_idx].resolved`를 따라 target Module 포인터를 얻는다.
/// bounds/none 체크 실패 시 null. wrap_kind 결정 패스들의 공통 진입점.
fn resolveImportTarget(self: *ModuleGraph, m: anytype, rec_idx: usize) ?*Module {
    if (rec_idx >= m.import_records.len) return null;
    const target_mod_idx = m.import_records[rec_idx].resolved;
    if (target_mod_idx.isNone()) return null;
    const target_idx = @backingInt(target_mod_idx);
    if (target_idx >= self.modules.count()) return null;
    return self.modules.at(target_idx);
}

/// 모듈에 re_export binding 이 하나라도 있는지. Pass 3 의 selective scope-hoist
/// 가드용 — barrel 모듈은 factory body 의 init 호출로 source 의 side-effect 를
/// 전파해야 하므로 wrap 유지 (#1340/#1193).
fn moduleHasReExport(m: *const Module) bool {
    for (m.export_bindings) |eb| {
        if (eb.kind.isAnyReExport()) return true;
    }
    return false;
}

/// Wraps the ESM modules that a wrapped module evaluates eagerly, until none is
/// left. With `after`, only those placed later than that position are wrapped.
fn wrapDependenciesOfWrapped(self: *ModuleGraph, after: ?u32) void {
    var changed = true;
    while (changed) {
        changed = false;
        var it = self.modules.iterator(0);
        while (it.next()) |m| {
            if (m.wrap_kind == .none) continue;
            // A factory must evaluate its eager ESM dependencies before
            // its source body. Leaving one dependency scope-hoisted can
            // run the factory before that later top-level body, especially
            // when a require edge enters an ESM cycle.
            for (m.import_records, 0..) |record, record_index| {
                if (!record.kind.isEagerEvalDependency() or record.callsite_lowered) continue;
                const target = resolveImportTarget(self, m, record_index) orelse continue;
                if (after) |position| if (target.exec_index <= position) continue;
                if (isInjectedRoot(self, target) or isPlainHelper(target)) continue;
                if (promoteToEsmWrap(target)) changed = true;
            }
            for (m.export_bindings) |eb| {
                if (!eb.kind.isAnyReExport()) continue;
                const rec_idx = eb.import_record_index orelse continue;
                const target = resolveImportTarget(self, m, rec_idx) orelse continue;
                if (after) |position| if (target.exec_index <= position) continue;
                if (promoteToEsmWrap(target)) changed = true;
            }
        }
    }
}

/// An injected file runs before all others. A factory that uses it finds it evaluated.
fn isInjectedRoot(self: *const ModuleGraph, target: *const Module) bool {
    if (target.cycle_group != 0 or target.uses_top_level_await) return false;
    for (self.inject_files) |path| if (std.mem.eql(u8, path, target.path)) return true;
    return false;
}

/// A runtime helper only defines functions, and its position is before every module that
/// uses it. Wrapped, each of those modules would have to call its initializer.
fn isPlainHelper(target: *const Module) bool {
    return @import("../../../runtime_helper_modules.zig").isVirtualId(target.path) and
        target.cycle_group == 0 and !target.uses_top_level_await;
}

/// The position of the first module whose own body awaits at the top level.
fn firstTopLevelAwait(self: *ModuleGraph) ?u32 {
    var first: ?u32 = null;
    var it = self.modules.iterator(0);
    while (it.next()) |m| {
        if (m.only_dynamically_reached) continue;
        if (!m.self_uses_top_level_await and m.tla_iife_stmt == null) continue;
        if (first == null or m.exec_index < first.?) first = m.exec_index;
    }
    return first;
}

/// `.none` 상태의 ESM 모듈을 `.esm`으로 promote. 이미 래핑됐거나, 래퍼가 필요 없거나
/// (`plain`), ESM이 아니면 no-op. 변경 발생 시 true (Pass 2.5 fixpoint loop의 changed 플래그용).
fn promoteToEsmWrap(target: *Module) bool {
    if (target.wrap_kind != .none or target.plain) return false;
    if (!target.exports_kind.isEsm()) return false;
    target.wrap_kind = .esm;
    return true;
}

/// node_modules 내 .js 파일이 ESM/CJS 신호 없으면 CJS로 간주.
/// Node.js 규칙: package.json "type": "module"이 없으면 .js는 CJS.
fn isImplicitCjs(module: *const Module) bool {
    // node_modules 밖이면 ESM으로 간주 (사용자 코드)
    const nm = "node_modules" ++ std.fs.path.sep_str;
    if (std.mem.indexOf(u8, module.path, nm) == null) return false;
    // def_format이 파싱 시점에 이미 결정됨 — 디스크 I/O 불필요
    return switch (module.def_format) {
        .cjs, .cts, .cjs_package_json => true,
        .esm_mjs, .esm_mts, .esm_package_json, .esm_module_field => false,
        .unknown => true, // node_modules 내 .js는 기본 CJS
    };
}

/// TLA 전이적 전파: TLA 모듈을 static import하는 모듈도 TLA로 표시.
/// await가 포함된 모듈의 실행이 완료되기 전에 이를 import하는 모듈이
/// 실행될 수 없으므로, import하는 쪽도 TLA로 간주해야 한다.
/// 동적 import는 비동기이므로 전파하지 않는다.
///
/// 역방향 BFS O(n + edges): 역의존성 맵을 빌드한 뒤,
/// TLA 모듈에서 시작하여 importers를 따라 전파한다.
pub fn propagateTopLevelAwait(self: *ModuleGraph) !void {
    const count = self.modules.count();
    if (count == 0) return;

    // Base reset: `uses_top_level_await` 를 각 모듈의 self(자기 await) 값으로 되돌린 뒤 전파.
    // 이 함수의 전파는 set-only(아래 BFS 는 true 만 set, 절대 demote 안 함)라, HMR 위상 보존
    // (Phase B) 처럼 unchanged 모듈을 reparse 하지 않는 경로에서 직전 빌드의 transitive true 가
    // stale 로 남는다 — 예: dep 가 await 를 제거했는데 그 importer 가 여전히 true → emit 이
    // fresh(sync) 와 달리 async wrapper 를 박아 byte 가 갈린다. self 로 base 를 깔면 그 stale 이
    // 지워진다. fresh full 빌드에선 모든 모듈이 reparse 되어 `uses==self` 라 이 loop 는 no-op.
    {
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const m = self.modules.at(i);
            m.uses_top_level_await = m.self_uses_top_level_await;
        }
    }

    // Fast path: TLA 모듈이 없으면 전파할 것도 없다.
    var has_tla = false;
    {
        var it = self.modules.iterator(0);
        while (it.next()) |m| {
            if (m.uses_top_level_await) {
                has_tla = true;
                break;
            }
        }
    }
    if (!has_tla) return;

    // 역의존성 맵 빌드: reverse_deps[target] = [importers...]
    var reverse_deps = try self.allocator.alloc(std.ArrayListUnmanaged(u32), count);
    defer {
        for (reverse_deps) |*list| list.deinit(self.allocator);
        self.allocator.free(reverse_deps);
    }
    for (reverse_deps) |*list| list.* = .empty;

    {
        var it = self.modules.iterator(0);
        var src_idx: usize = 0;
        while (it.next()) |m| : (src_idx += 1) {
            for (m.import_records) |rec| {
                if (rec.resolved.isNone()) continue;
                if (!rec.kind.isEagerEvalDependency()) continue;
                const target_idx = @backingInt(rec.resolved);
                if (target_idx >= count) continue;
                try reverse_deps[target_idx].append(self.allocator, @intCast(src_idx));
            }
        }
    }

    // BFS: TLA 모듈 → importers 전파
    var visited = try std.DynamicBitSet.initEmpty(self.allocator, count);
    defer visited.deinit();
    var queue: std.ArrayListUnmanaged(u32) = .empty;
    defer queue.deinit(self.allocator);

    {
        var it = self.modules.iterator(0);
        var idx: usize = 0;
        while (it.next()) |m| : (idx += 1) {
            if (m.uses_top_level_await) {
                visited.set(idx);
                try queue.append(self.allocator, @intCast(idx));
            }
        }
    }

    var head: usize = 0;
    while (head < queue.items.len) {
        const tla_idx = queue.items[head];
        head += 1;
        for (reverse_deps[tla_idx].items) |importer_idx| {
            if (visited.isSet(importer_idx)) continue;
            visited.set(importer_idx);
            self.modules.at(importer_idx).uses_top_level_await = true;
            try queue.append(self.allocator, importer_idx);
        }
    }
}

/// #4598: **async cone** 계산 — TLA 모듈과, 그것을 동기 소비하는 모든 모듈.
///
/// `propagateTopLevelAwait` 와 두 가지가 다르다:
/// 1. **`require` 엣지도 탄다.** CJS 모듈이 TLA 모듈을 동기 require 하는 위상을 잡아야
///    한다 — Node 도 그 조합을 `ERR_REQUIRE_ASYNC_MODULE` 로 거부한다.
/// 2. **판정 전용 필드**(`in_async_cone`)에만 쓴다. `uses_top_level_await` 를 넓히면
///    `appendModuleCall`(`await init_X()`) 등이 함께 바뀐다(#4598 4차 회귀 원인).
///
/// dynamic import 는 이미 promise 경계라 전파하지 않는다.
pub fn computeAsyncCone(self: *ModuleGraph) !void {
    const count = self.modules.count();
    if (count == 0) return;

    var seed = false;
    {
        var it = self.modules.iterator(0);
        while (it.next()) |m| {
            // ⚠️ `self_uses_top_level_await` 만으로는 부족하다. 그 값은 **변환 뒤** analyzer
            // 가 세우는데, TLA lowering 이 await 를 async IIFE 안으로 옮기면
            // `isInsideFunctionScope()` 가 true 라 false 가 된다. lowering 이 IIFE 를
            // 만들었다는 사실(`tla_iife_stmt`)이 정확한 신호다.
            m.in_async_cone = m.self_uses_top_level_await or m.tla_iife_stmt != null;
            if (m.in_async_cone) seed = true;
        }
    }
    if (!seed) return;

    // 역의존성 맵: static import 계열 + require.
    var rdeps = try self.allocator.alloc(std.ArrayListUnmanaged(u32), count);
    defer {
        for (rdeps) |*l| l.deinit(self.allocator);
        self.allocator.free(rdeps);
    }
    for (rdeps) |*l| l.* = .empty;
    {
        var it = self.modules.iterator(0);
        var src: usize = 0;
        while (it.next()) |m| : (src += 1) {
            for (m.import_records) |rec| {
                if (rec.resolved.isNone()) continue;
                const eager = rec.kind.isEagerEvalDependency() or rec.kind == .require;
                if (!eager) continue;
                const t = @backingInt(rec.resolved);
                if (t >= count) continue;
                try rdeps[t].append(self.allocator, @intCast(src));
            }
        }
    }

    var queue: std.ArrayListUnmanaged(u32) = .empty;
    defer queue.deinit(self.allocator);
    {
        var it = self.modules.iterator(0);
        var i: usize = 0;
        while (it.next()) |m| : (i += 1) {
            if (m.in_async_cone) try queue.append(self.allocator, @intCast(i));
        }
    }
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const cur = queue.items[head];
        for (rdeps[cur].items) |imp| {
            const m = self.modules.at(imp);
            if (m.in_async_cone) continue;
            m.in_async_cone = true;
            try queue.append(self.allocator, imp);
        }
    }
}

/// #4598: async cone 모듈을 `__esm` 래퍼로 승격.
///
/// 래핑돼야 소비자가 `await init_X()` 로 **기다릴 대상**을 갖는다. scope-hoist 된 채로는
/// 기다릴 것이 없어 최상위 await(=타겟 위반) 말고는 방법이 없다.
///
/// ⚠️ 폐기된 시도(`ba943dec`)가 깨진 원인을 전부 가드로 막는다:
/// - **entry 는 export 가 없을 때만** 승격. export 가 있는 라이브러리 entry 를 래핑하면
///   `export { ... }` 가 래퍼 심볼로 바뀌어 **공개 API 가 통째로 사라진다**(실측).
/// - `.cjs` 래퍼는 제외 — `__commonJS` 는 factory 반환값을 버려 promise 를 못 흘린다.
///   그 위상은 별도 진단 대상이다(Node 도 `ERR_REQUIRE_ASYNC_MODULE` 로 거부).
/// - splitting / preserve-modules / multi-format 제외 — 각각 진입·청크 계약이 달라
///   폐기본에서 개별 결함이 났다.
/// - async 문법이 없는 타겟(es5)은 상태머신 낮추기가 선행돼야 한다.
///
/// `computeAsyncCone` **뒤에**, `registerWrapperSymbols` **앞에** 불러야 한다.
pub fn promoteAsyncConeToEsmWrap(self: *ModuleGraph) void {
    const base = &self.transform_options_base;
    if (!base.unsupported.top_level_await) return; // 타겟이 TLA 지원 → 손대지 않음
    const protocol_readiness = (self.preserve_modules or self.code_splitting) and base.tla_entry_exports_awaited;
    // The protocol's synchronous outer factory returns its registered inner IIFE
    // promise; the owned protocol waits for it without native async syntax.
    if (!base.asyncInitWrappersAllowed() and !protocol_readiness) return warnUnawaitedDynamicImport(self);
    if (self.code_splitting and !protocol_readiness) return;
    // PM/split readiness instantiates each ESM module's namespace and hoisted
    // functions before requiring dependencies, then awaits its exact init.
    // Modes without that output role keep their old evaluation path.
    if (self.preserve_modules and !protocol_readiness) return;
    // 청크 위임(#4625)이 이 청크를 async factory 로 감싸면 모듈을 또 래핑하지 않는다.
    // 위임 산물이 scope-hoist 라 더 작고 이미 검증돼 있다 — 겹치면 커지기만 한다.
    if (base.tla_chunk_wrapped and !protocol_readiness) return;

    var warned_async_fallback = false;
    var it = self.modules.iterator(0);
    while (it.next()) |m| {
        if (!m.in_async_cone) continue;
        if (!m.module_type.isJavaScriptLike()) continue;
        if (m.wrap_kind != .none) continue; // 이미 래핑(cjs 포함) → 그 기계에 맡긴다
        // 라이브러리 entry(= export 가 있는 entry)는 승격하지 않는다 — 래핑하면
        // `export { … }` 가 래퍼 심볼로 바뀌어 **공개 API 가 사라진다**(실측).
        // ⚠️ 대신 emitter 가 승격 안 된 TLA 모듈에 최상위 `await <temp>;` 를 낸다.
        //    안 그러면 `lowerProgram` 이 옮긴 초기화식을 아무도 기다리지 않아 export 값이
        //    조용히 `undefined` 가 된다(리뷰 실측: main `V= 41` → `V= undefined`).
        if (m.is_entry_point and m.export_bindings.len > 0 and !base.tla_entry_exports_awaited) continue;
        // ⚠️ **순수 re-export entry**(`export { v } from './dep'`)가 소비자면 승격하면 안 된다.
        //    그 위상엔 `init_X()` 를 부르는 경로가 아예 없어(import 바인딩도 wrap 도 없음)
        //    factory 가 정의만 되고 호출되지 않는다 → export 값이 영구히 `undefined`
        //    (리뷰 실측: main `v= 41` → `v= undefined`). 승격 안 하면 scope-hoist 로
        //    남아 emitter 의 최상위 await fallback 이 처리한다.
        if (!protocol_readiness and hasOnlyReExportImporters(self, m)) continue;
        if (m.exports_kind == .none) m.exports_kind = .esm;
        if (m.exports_kind.isEsm()) m.wrap_kind = .esm;
        // webpack 과 같이 경고: 기다리려면 async 초기화 함수가 필요한데 타겟에 async 가 없다.
        if (base.tla_async_init_fallback and !warned_async_fallback and m.wrap_kind == .esm) {
            warned_async_fallback = true;
            self.addDiag(
                .top_level_await_target,
                .warning,
                m.path,
                Span.EMPTY,
                .link,
                "Top-level await is kept in order with async module initializers, but the configured target does not support async/await",
                "Use --format=esm, or set --target=es2017 or later.",
            );
        }
    }
    promoteModulesAfterFirstAsync(self);
}

/// `import()` 로 불러온 모듈의 top-level await 를 기다리려면 async 초기화 함수가 필요하다.
/// 타겟에 async 가 없으면 기다릴 수 없으므로, 조용히 덜 끝난 값을 넘기는 대신 알린다.
fn warnUnawaitedDynamicImport(self: *ModuleGraph) void {
    if (!self.inline_dynamic_imports) return;
    var it = self.modules.iterator(0);
    while (it.next()) |m| {
        if (!m.in_async_cone or m.dynamic_importers.items.len == 0 or m.wrap_kind != .esm) continue;
        self.addDiag(
            .top_level_await_target,
            .warning,
            m.path,
            Span.EMPTY,
            .link,
            "import() of this module does not wait for its top-level await, because the configured target does not support async/await",
            "Set --target=es2017 or later, or enable --splitting.",
        );
        return;
    }
}

/// #5580: 실행 순서상 첫 TLA 모듈 **뒤**에 오는 scope-hoist 모듈도 (동기) `__esm` 으로 감싼다.
///
/// scope-hoist 된 코드는 entry 의 `init_X()` 가 async 체인을 시작하기 **전에** 최상위에서 돈다.
/// 그래서 `import './a'`(TLA) 다음의 `import './b'` 가 a 보다 먼저 실행됐다(`b1 a1 a2`).
/// 감싸면 importer 의 init 이 import 순서대로 `await init_a(); init_b();` 를 불러
/// `a1 a2 b1` 이 된다 — rolldown·esbuild(TLA 유지)와 zntc es2022 출력의 순서와 같다.
/// 네이티브(`a1 b1 a2`)는 형제가 await 구간에 끼어드는 스케줄링이 필요해 따르지 않는다.
///
/// entry 가 모두 래핑됐을 때만 한다 — 래핑되지 않은 entry(export 가 있는 라이브러리
/// entry)는 init 체인이 없어 감싼 모듈을 부를 곳이 없다.
fn promoteModulesAfterFirstAsync(self: *ModuleGraph) void {
    var first_async: ?u32 = null;
    var it = self.modules.iterator(0);
    while (it.next()) |m| {
        if (m.only_dynamically_reached) continue;
        if (m.is_entry_point and m.wrap_kind != .esm) return;
        if (!m.in_async_cone or m.wrap_kind != .esm) continue;
        if (!(m.self_uses_top_level_await or m.tla_iife_stmt != null)) continue;
        if (first_async == null or m.exec_index < first_async.?) first_async = m.exec_index;
    }
    const threshold = first_async orelse return;

    // A module re-exported by a barrel this loop wraps becomes reachable
    // through that barrel's init (#5662): repeat until nothing changes.
    var changed = true;
    while (changed) {
        changed = false;
        it = self.modules.iterator(0);
        while (it.next()) |m| {
            if (m.only_dynamically_reached or m.is_entry_point) continue;
            if (m.exec_index <= threshold) continue;
            if (!m.module_type.isJavaScriptLike()) continue;
            if (m.wrap_kind != .none) continue;
            if (hasOnlyReExportImporters(self, m)) continue;
            if (m.exports_kind == .none) m.exports_kind = .esm;
            if (m.exports_kind.isEsm()) {
                m.wrap_kind = .esm;
                changed = true;
            }
        }
    }
}

/// #4598: 이 모듈을 소비하는 importer 가 **전부 re-export 뿐**이고, 그 re-export 모듈도
/// 래핑되지 않았는지(래핑된 배럴은 init 이 소스 init 을 부른다, #5662).
/// 그 위상엔 `init_X()` 호출 경로가 없어 승격하면 factory 가 영영 안 돈다.
fn hasOnlyReExportImporters(self: *ModuleGraph, target: *const Module) bool {
    const t_idx = blk: {
        var it = self.modules.iterator(0);
        var i: u32 = 0;
        while (it.next()) |m| : (i += 1) {
            if (m == target) break :blk i;
        }
        return false;
    };
    var saw_any = false;
    var it = self.modules.iterator(0);
    while (it.next()) |m| {
        for (m.import_records) |rec| {
            if (rec.resolved.isNone()) continue;
            if (@backingInt(rec.resolved) != t_idx) continue;
            saw_any = true;
            if (rec.kind != .re_export) return false;
            // A wrapped barrel's init runs its re-export sources' inits (#5662).
            if (m.wrap_kind == .esm) return false;
            // A non-ESM library entry has an actual ready-value writer. Its
            // pending wrapper owns this static dependency even when ModuleStore
            // iteration visits the dependency before the entry.
            if (self.transform_options_base.tla_entry_exports_awaited and
                m.is_entry_point and m.in_async_cone and m.export_bindings.len > 0 and
                m.wrap_kind == .none and m.module_type.isJavaScriptLike()) return false;
        }
    }
    return saw_any;
}

test "finalize: runtime synthetic symbol registration propagates OOM" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var arena = std.heap.ArenaAllocator.init(failing.allocator());
    defer arena.deinit();

    var module = Module.init(@fromBackingInt(@intCast(0)), "generated.cjs");
    module.parse_arena = &arena;
    module.semantic = .{
        .symbols = .empty,
        .scopes = &.{},
        .scope_maps = &.{},
        .exported_names = .empty,
        .symbol_ids = &.{},
        .unresolved_references = .empty,
    };

    try std.testing.expectError(
        error.OutOfMemory,
        registerBundlerRuntimeHelperSymbol(&module, &module.to_binary_runtime_symbol, "__toBinary"),
    );
    try std.testing.expectError(error.OutOfMemory, registerCjsRuntimeFactorySymbol(&module));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(module.to_binary_runtime_symbol == null);
    try std.testing.expect(module.cjs_runtime_factory_symbol == null);
    try std.testing.expectEqual(@as(usize, 0), module.semantic.?.symbols.items.len);
}

test "finalize: CJS wrapper parameter allocation propagates OOM" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var arena = std.heap.ArenaAllocator.init(failing.allocator());
    defer arena.deinit();

    var ast = Ast.init(std.testing.allocator, "");
    defer ast.deinit();
    var scopes = [_]Scope{.{
        .parent = ScopeId.none,
        .kind = .module,
        .is_strict = true,
    }};
    var scope_maps = [_]std.StringHashMapUnmanaged(usize){.empty};
    var module = Module.init(@fromBackingInt(@intCast(0)), "entry.cjs");
    module.ast = ast;
    module.parse_arena = &arena;
    module.semantic = .{
        .symbols = .empty,
        .scopes = &scopes,
        .scope_maps = &scope_maps,
        .exported_names = .empty,
        .symbol_ids = &.{},
        .unresolved_references = .empty,
    };

    try std.testing.expectError(error.OutOfMemory, registerCjsWrapperParameters(&module));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), module.semantic.?.symbols.items.len);
}

test "Buffer CJS wrapper reference producer is idempotent and OOM atomic" {
    var source_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer source_arena.deinit();
    const source_alloc = source_arena.allocator();
    const source = "exports.answer=7;module.exports=exports;function f(){module.exports=9}exports++;module=exports;externalValue;";
    var scanner = try Scanner.init(source_alloc, source);
    var parser = @import("../../../parser/parser.zig").Parser.init(source_alloc, &scanner);
    parser.configureFromExtension(".cjs");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer.init(source_alloc, &parser.ast);
    analyzer.is_module = false;
    analyzer.is_strict_mode = false;
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.enable_source_external_origins = true;
    try analyzer.analyze();
    const original: ModuleSemanticData = .{
        .symbols = analyzer.symbols,
        .scopes = analyzer.scopes.items,
        .scope_maps = analyzer.scope_maps.items,
        .scope_owner_map = analyzer.scope_owner_map,
        .symbol_ids = analyzer.symbol_ids.items,
        .exported_names = analyzer.exported_names,
        .unresolved_references = analyzer.unresolved_references,
        .references = analyzer.references.items,
    };
    const original_ids = try source_alloc.dupe(?u32, original.symbol_ids);
    const original_symbols = try source_alloc.dupe(semantic_symbol.Symbol, original.symbols.items);
    const original_scopes = try source_alloc.dupe(Scope, original.scopes);
    // Nonzero cache-history sentinels test byte preservation/ownership only;
    // semantic frequency assertions below derive independently from real rows.
    const history = try source_alloc.alloc(u32, original.symbols.items.len);
    for (history, 0..) |*delta, index| delta.* = @intCast(index + 1);
    var oom_count: usize = 0;
    var saw_success = false;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var arena = std.heap.ArenaAllocator.init(failing.allocator());
        defer arena.deinit();
        var module = Module.init(@fromBackingInt(@as(u32, 0)), "wrapper.cjs");
        module.wrap_kind = .cjs;
        module.ast = parser.ast;
        module.parse_arena = &arena;
        module.semantic = original;
        var module_origins = try analyzer.node_scope_provenance.clone(source_alloc);
        try std.testing.expect(module_origins.count() > 1);
        module.semantic.?.node_scope_provenance = module_origins;
        module.transform_cache = .{ .runtime_helpers = .{}, .symbol_ids = original.symbol_ids, .ref_deltas = history };
        if (registerCjsWrapperParameters(&module)) |_| {
            saw_success = true;
        } else |err| {
            if (err != error.OutOfMemory) return err;
            oom_count += 1;
            var origin_entries = module_origins.valueIterator();
            while (origin_entries.next()) |entry| try std.testing.expect(entry.source_external != null);
            try std.testing.expectEqual(@intFromPtr(original.symbol_ids.ptr), @intFromPtr(module.semantic.?.symbol_ids.ptr));
            try std.testing.expectEqual(@intFromPtr(original.references.ptr), @intFromPtr(module.semantic.?.references.ptr));
            try std.testing.expectEqual(@intFromPtr(original.scopes.ptr), @intFromPtr(module.semantic.?.scopes.ptr));
            try std.testing.expectEqual(@intFromPtr(original.symbols.items.ptr), @intFromPtr(module.semantic.?.symbols.items.ptr));
            try std.testing.expectEqualSlices(?u32, original_ids, original.symbol_ids);
            try std.testing.expectEqualSlices(semantic_symbol.Symbol, original_symbols, original.symbols.items);
            try std.testing.expectEqualSlices(Scope, original_scopes, original.scopes);
            try std.testing.expect(module.cjs_wrapper_exports_parameter_symbol == null and module.cjs_wrapper_module_parameter_symbol == null);
            try std.testing.expectEqual(@intFromPtr(original.symbol_ids.ptr), @intFromPtr(module.transform_cache.?.symbol_ids.ptr));
            try std.testing.expectEqual(@intFromPtr(history.ptr), @intFromPtr(module.transform_cache.?.ref_deltas.ptr));
            try std.testing.expectEqualSlices(u32, history, module.transform_cache.?.ref_deltas);
            for (original.scope_maps, module.semantic.?.scope_maps) |before, after| {
                try std.testing.expectEqual(before.count(), after.count());
                var entries = before.iterator();
                while (entries.next()) |entry| try std.testing.expectEqual(@as(?usize, entry.value_ptr.*), after.get(entry.key_ptr.*));
            }
            failing.fail_index = std.math.maxInt(usize);
            try registerCjsWrapperParameters(&module);
        }
        // The injection window covered the first operation above. The
        // independent idempotence check must run with a recovered allocator.
        failing.fail_index = std.math.maxInt(usize);
        const first = module.semantic.?;
        try std.testing.expect(first.symbol_ids.ptr != original.symbol_ids.ptr);
        try std.testing.expect(first.symbol_ids.ptr == module.transform_cache.?.symbol_ids.ptr);
        try std.testing.expectEqualSlices(?u32, original_ids, original.symbol_ids);
        try std.testing.expectEqualSlices(Scope, original_scopes, original.scopes);
        try std.testing.expect(!original.scope_maps[0].contains("exports") and !original.scope_maps[0].contains("module"));
        var leaves = module_origins.iterator();
        var kept: usize = 0;
        var promoted: usize = 0;
        while (leaves.next()) |leaf| {
            const node = leaf.key_ptr.*;
            const value = first.node_scope_provenance.getPtr(node).?;
            try std.testing.expect(leaf.value_ptr != value);
            try std.testing.expect(leaf.value_ptr.source_external != null);
            if (first.symbol_ids[@backingInt(node)]) |sid| {
                try std.testing.expect(sid == @backingInt(module.cjs_wrapper_exports_parameter_symbol.?) or
                    sid == @backingInt(module.cjs_wrapper_module_parameter_symbol.?));
                try std.testing.expect(value.source_external == null);
                promoted += 1;
            } else {
                try std.testing.expect(value.source_external != null);
                kept += 1;
            }
        }
        try std.testing.expect(promoted > 0 and kept == 1);
        try std.testing.expectEqual(first.symbols.items.len, module.transform_cache.?.ref_deltas.len);
        try std.testing.expectEqualSlices(u32, history, module.transform_cache.?.ref_deltas[0..history.len]);
        for (module.transform_cache.?.ref_deltas[history.len..]) |delta| try std.testing.expectEqual(@as(u32, 0), delta);
        const ids = try source_alloc.dupe(?u32, first.symbol_ids);
        const rows = try source_alloc.dupe(semantic_symbol.Reference, first.references);
        const symbols = try source_alloc.dupe(semantic_symbol.Symbol, first.symbols.items);
        var wrapper_uses: usize = 0;
        var wrapper_writes: usize = 0;
        for ([_]semantic_symbol.SymbolId{ module.cjs_wrapper_exports_parameter_symbol.?, module.cjs_wrapper_module_parameter_symbol.? }) |sid| {
            var uses: u32 = 0;
            var writes: u32 = 0;
            for (first.references) |reference| {
                if (reference.symbol_id != sid or reference.flags.declare) continue;
                try std.testing.expectEqual(@as(?u32, @backingInt(sid)), first.symbol_ids[@backingInt(reference.node_index)]);
                uses += @intFromBool(reference.flags.read or reference.flags.write);
                writes += @intFromBool(reference.flags.write);
            }
            wrapper_uses += uses;
            wrapper_writes += writes;
            try std.testing.expectEqual(uses, first.symbols.items[@backingInt(sid)].reference_count);
            try std.testing.expectEqual(writes, first.symbols.items[@backingInt(sid)].write_count);
        }
        try std.testing.expect(wrapper_uses > 0 and wrapper_writes > 0);
        for (first.references, 0..) |reference, index| {
            if (reference.node_index.isNone()) continue;
            for (first.references[0..index]) |earlier| try std.testing.expect(earlier.node_index != reference.node_index);
        }
        try registerCjsWrapperParameters(&module);
        // A second registration still validates the graph, without recopying
        // either snapshot when no binding changes.
        try std.testing.expect(first.symbol_ids.ptr == module.semantic.?.symbol_ids.ptr);
        try std.testing.expect(first.symbol_ids.ptr == module.transform_cache.?.symbol_ids.ptr);
        try std.testing.expect(first.references.ptr == module.semantic.?.references.ptr);
        try std.testing.expect(first.scope_history.source_scopes.ptr == module.semantic.?.scope_history.source_scopes.ptr);
        try std.testing.expect(first.scope_history.events.ptr == module.semantic.?.scope_history.events.ptr);
        for (0..first.symbol_ids.len) |raw| {
            const node: NodeIndex = @fromBackingInt(@as(u32, @intCast(raw)));
            try std.testing.expectEqual(first.node_scope_provenance.getPtr(node), module.semantic.?.node_scope_provenance.getPtr(node));
        }
        try std.testing.expectEqualSlices(?u32, ids, module.semantic.?.symbol_ids);
        try std.testing.expectEqualSlices(semantic_symbol.Reference, rows, module.semantic.?.references);
        try std.testing.expectEqualSlices(semantic_symbol.Symbol, symbols, module.semantic.?.symbols.items);
        try std.testing.expectEqualSlices(?u32, module.semantic.?.symbol_ids, module.transform_cache.?.symbol_ids);
        if (saw_success) break;
    }
    try std.testing.expect(saw_success and oom_count > 0);
    std.debug.print("BUFFER_WRAPPER_PUBLICATION underlying_oom_windows={d} retry=1 idempotent=1\n", .{oom_count});
}

test "finalize: CJS wrapper preserves independent cache IDs and immutable scope history" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "function f(x){return x} exports.get=f; module.exports.value=f(1);");
    var parser = @import("../../../parser/parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".cjs");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_module = false;
    analyzer.is_strict_mode = false;
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.enable_source_external_origins = true;
    try analyzer.analyze();
    const history = @import("../../../semantic/scope_frame_history.zig");
    var recorder = try history.Recorder.init(a, &parser.ast, analyzer.scopes.items, &analyzer.scope_owner_map);
    const original: ModuleSemanticData = .{
        .symbols = analyzer.symbols,
        .scopes = analyzer.scopes.items,
        .scope_maps = analyzer.scope_maps.items,
        .scope_owner_map = analyzer.scope_owner_map,
        .scope_history = try recorder.finish(a),
        .node_scope_provenance = analyzer.node_scope_provenance,
        .symbol_ids = analyzer.symbol_ids.items,
        .exported_names = analyzer.exported_names,
        .unresolved_references = analyzer.unresolved_references,
        .references = analyzer.references.items,
    };
    const source_ids = try a.dupe(?u32, original.symbol_ids);
    const source_rows = try a.dupe(semantic_symbol.Reference, original.references);
    var module = Module.init(@fromBackingInt(@as(u32, 7)), "separate.cjs");
    module.wrap_kind = .cjs;
    module.ast = parser.ast;
    module.parse_arena = &arena;
    module.semantic = original;

    // A prefix starts at the same address but cannot mirror all references.
    var last: usize = 0;
    var origins = original.node_scope_provenance.keyIterator();
    while (origins.next()) |node| last = @max(last, @backingInt(node.*));
    try std.testing.expect(last > 0 and last < source_ids.len);
    module.transform_cache = .{ .runtime_helpers = .{}, .symbol_ids = original.symbol_ids[0..last] };
    try std.testing.expectError(error.InvalidCjsWrapperReference, registerCjsWrapperParameters(&module));
    try std.testing.expectEqual(last, module.transform_cache.?.symbol_ids.len);
    try std.testing.expect(module.semantic.?.symbol_ids.ptr == original.symbol_ids.ptr);
    try std.testing.expect(module.semantic.?.references.ptr == original.references.ptr);
    try std.testing.expect(module.semantic.?.scope_maps.ptr == original.scope_maps.ptr);
    try std.testing.expectEqualSlices(?u32, source_ids, original.symbol_ids);
    try std.testing.expectEqualSlices(semantic_symbol.Reference, source_rows, original.references);

    // A transformed node outside the parser domain must keep its own ID.
    const extended = try a.alloc(?u32, source_ids.len + 1);
    @memcpy(extended[0..source_ids.len], source_ids);
    extended[source_ids.len] = 0;
    module.transform_cache.?.symbol_ids = extended;
    try registerCjsWrapperParameters(&module);
    const published = module.semantic.?;
    const mirror = module.transform_cache.?.symbol_ids;
    try std.testing.expect(mirror.ptr != extended.ptr and mirror.ptr != published.symbol_ids.ptr);
    try std.testing.expectEqualSlices(?u32, published.symbol_ids, mirror[0..source_ids.len]);
    try std.testing.expectEqual(@as(?u32, 0), mirror[source_ids.len]);
    try std.testing.expectEqualSlices(?u32, source_ids, extended[0..source_ids.len]);
    try std.testing.expectEqualSlices(?u32, source_ids, original.symbol_ids);
    try std.testing.expectEqualSlices(semantic_symbol.Reference, source_rows, original.references);
    try std.testing.expectEqual(original.scopes.len + 1, published.scopes.len);
    try std.testing.expect(original.scopes[0].parent.isNone());
    try std.testing.expectEqual(original.scopes.len, published.scopes[0].parent.toIndex());
    try std.testing.expect(!original.scope_maps[0].contains("exports") and !original.scope_maps[0].contains("module"));
    try std.testing.expect(published.scope_maps[0].contains("exports") and published.scope_maps[0].contains("module"));
    try std.testing.expect(published.scope_history.source_scopes.ptr == original.scope_history.source_scopes.ptr);
    try std.testing.expect(published.scope_history.source_owners.ptr == original.scope_history.source_owners.ptr);
    try std.testing.expect(original.scope_history.events.len == 0);
    const events = published.scope_history.events;
    try std.testing.expect(events.len == 2 and events[0].kind == .birth and events[1].kind == .frame);
    for (events) |event| {
        try std.testing.expect(event.actor.role == .cjs_wrapper);
        try std.testing.expectEqual(@as(?u32, 7), event.actor.module_index);
    }
}
