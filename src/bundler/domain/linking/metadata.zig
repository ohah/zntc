//! Linker metadata 빌드 — buildMetadataForAst, buildDevMetadataForAst, buildMetadata

const std = @import("std");
const types = @import("../types.zig");
const rt = @import("../emission/runtime/runtime_helpers.zig");
const ModuleIndex = types.ModuleIndex;
const BundlerDiagnostic = types.BundlerDiagnostic;
const Module = @import("../graph/module.zig").Module;
const ModuleSemanticData = @import("../graph/module.zig").ModuleSemanticData;
const Scanner = @import("../../../lexer/scanner.zig").Scanner;
const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;
const ExportBinding = @import("../symbol/binding_scanner.zig").ExportBinding;
const Span = @import("../../../lexer/token.zig").Span;
const NodeIndex = @import("../../../parser/ast.zig").NodeIndex;
const Ast = @import("../../../parser/ast.zig").Ast;
const ast_walk = @import("../../../parser/ast_walk.zig");
const semantic_symbol = @import("../../../semantic/symbol.zig");
const bundler_symbol = @import("../symbol/symbol.zig");
const federation = @import("../federation/federation.zig"); // PR-1 (#3459) mfRemoteGlobalName/matchesRemoteSpec 단일소스
const linker_mod = @import("linker.zig");
const Linker = linker_mod.Linker;
const LinkingMetadata = linker_mod.LinkingMetadata;
const SymbolRef = linker_mod.SymbolRef;
const ResolvedBinding = linker_mod.ResolvedBinding;
const profile = @import("../../../profile.zig");
const PreambleWriter = linker_mod.PreambleWriter;
const NsExportPair = Linker.NsExportPair;
const getOrCreateRequireVar = linker_mod.getOrCreateRequireVar;
const isNamespaceUsedAsValue = Linker.isNamespaceUsedAsValue;
const isReservedName = Linker.isReservedName;
const NamePair = PreambleWriter.NamePair;
const NS_VAR_PREFIX = linker_mod.NS_VAR_PREFIX;
const EXPR_RENAME_MARKER = linker_mod.EXPR_RENAME_MARKER;
const CJS_NS_EXPORT_NAME = linker_mod.CJS_NS_EXPORT_NAME;
const preamble_writer = @import("preamble_writer.zig");
const shared_ns = @import("shared_namespace.zig");
const allocEsmInitExpr = shared_ns.allocEsmInitExpr;
const writeEsmInitExpr = shared_ns.writeEsmInitExpr;
const isMetroNonInlinedRequireSpecifier = linker_mod.isMetroNonInlinedRequireSpecifier;

/// CJS default import 의 interop 모드. **`isNodeEsm`** 을 쓴다 — `isEsm` 이 아니다.
/// `"module"` 필드로 해석된 ESM 빌드는 Node 기준 CJS 라 Babel 모드가 맞다 (#4659).
pub inline fn cjsInteropMode(self: *const Linker, importer: *const Module) types.Interop {
    if (self.graph.resolve_cache.platform == .react_native) return .babel;
    return if (importer.def_format.isNodeEsm()) .node else .babel;
}

fn canDeferStaticImportForInlineRequires(
    m: *const Module,
    rec_index: u32,
    target_mod: *const Module,
    exported_locals: *const std.StringHashMapUnmanaged(void),
) bool {
    if (target_mod.uses_top_level_await) return false;
    if (target_mod.isUserDeclaredSideEffectful()) return false;

    var saw_binding = false;
    for (m.import_bindings) |ib| {
        if (ib.import_record_index != rec_index) continue;
        saw_binding = true;

        if (ib.is_helper) return false;
        if (ib.kind != .named or ib.importsDefault()) return false;
        const identity = m.checkedImportBindingIdentity(ib) catch return false;
        if (exported_locals.contains(identity.name)) return false;
    }

    return saw_binding;
}

fn getOrCreateCjsRequireRef(
    self: *const Linker,
    cache: *std.AutoHashMapUnmanaged(u32, []const u8),
    mod_idx: u32,
) ![]const u8 {
    // 크로스청크 CJS 참조는 글로벌 레지스트리 lowering 으로 해석한다([[useDevModuleRegistry]]).
    // (예전엔 splitting 전체를 미지원으로 막아(#4038) lazy split 의 크로스청크 공유 CJS 의존이
    // ReferenceError 였다 — PR-2(#4088) 레지스트리로 해소.)
    if (!self.useDevModuleRegistry()) return getOrCreateRequireVar(self, cache, mod_idx);
    if (cache.get(mod_idx)) |cached| return cached;

    const target_mod = self.getModule(mod_idx).?;
    const ref = try target_mod.allocDevFunction(self.allocator, self.currentHmrRuntimeInternalNames());
    try cache.put(self.allocator, mod_idx, ref);
    return ref;
}

/// #1791 Phase D: import binding 의 local 이 value 로 참조된 적이 있는지 조회.
/// analyzer 가 각 Reference 에 `type_context` / `value_as_type` flag 를 기록하므로,
/// symbol 의 Reference 들 중 **순수 value read** 가 하나라도 있으면 false. 하나도 없으면
/// true → preamble / canonical rename 을 skip 해 bare `require()` fallback (RN factory
/// ReferenceError) 을 방지.
///
/// 기존 `reference_count == 0` 접근은 mangler 전용 카운트를 재활용해 false positive 가
/// 났음 (#1793 revert). 이제 Reference 단위로 value/type 문맥을 구분.
///
/// synthetic binding (JSX runtime 등) 은 semantic 이 추적하지 않으므로 "사용 중" 간주.
/// `references` 가 비어있어도 보수적 보존. 호출자가 `verbatim_module_syntax` 를 먼저
/// 확인해 true 이면 이 경로를 bypass.
/// #1824: IIFE/UMD/AMD wrapper 의 external → factory-param 이름 결정.
/// 정책:
///   - IIFE: `--globals` 매핑된 spec 만 반환 (없으면 null → linker 가 fatal #1791).
///     caller args 가 글로벌 변수 참조라 사용자가 명시 안 하면 어떤 이름인지 알 수 없음.
///   - UMD/AMD: 매핑 우선, 없으면 specifier 의 PascalCase 자동 추정 (rollup/rolldown 관행).
///     emitter 가 동일 정책으로 wrapper 의 factory param 을 만들기 때문에 일관 유지.
/// 반환 slice 는 allocator 소유 — 호출자가 free.
pub inline fn mappedExternalParam(
    self: *const Linker,
    format: types.Format,
    rec: types.ImportRecord,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!?[]const u8 {
    if (!rec.is_external) return null;
    if (self.externalParamNamesFor(rec.externalName())) |names| {
        return try allocator.dupe(u8, names.parameter_name);
    }
    // `--globals` 는 원문 지정자 기준 (rolldown 실측) — #4616 방출 이름과 축이 다르다.
    const mapped = types.GlobalEntry.lookup(self.iife_globals, rec.specifier);
    switch (format) {
        .iife => {
            const gname = mapped orelse return null;
            return try allocator.dupe(u8, gname);
        },
        .umd, .amd => {
            if (mapped) |gname| return try allocator.dupe(u8, gname);
            return try types.specifierToParamName(allocator, rec.externalName()); // #4616
        },
        else => return null,
    }
}

const usage = @import("../analysis/import_usage.zig");
pub const isImportElided = usage.isImportElided;
pub const isImportBindingTypeOnly = usage.isImportBindingTypeOnly;
const importBindingHasExpectedKind = usage.importBindingHasExpectedKind;

/// namespace re-export consumer 의 force_inline 결정. 멤버 접근
/// (isNamespaceExportConsumed) 뿐 아니라 whole-value 사용
/// (`Object.keys(ns)` 등, isNamespaceUsedAsValue)도 ns 객체 합성을 깨워야
/// 한다 — 안 그러면 단일번들 직접형 `export * as ns` 미합성 (#3321 후속).
fn nsForceInline(
    self: *const Linker,
    ast: *const Ast,
    symbol_ids: []const ?u32,
    sym_id: u32,
    module_index: u32,
    local_name: []const u8,
    target: u32,
) bool {
    if (outputReadsNamespace(self, module_index, sym_id, local_name) and isNamespaceUsedAsValue(self.allocator, ast, symbol_ids, sym_id)) return true;
    return exportsLocal(self, module_index, local_name) and passesOnObject(self, module_index, target);
}

/// Whether a file with `export { ns }` needs the object of the namespace for that. Between chunks the readers
/// are known, and they get the object from the chunk of its module. A wrapped file has it in its exports.
fn passesOnObject(self: *const Linker, module_index: u32, target: u32) bool {
    if (!self.ns_preamble_chunked or self.dev_mode or self.graph.preserve_modules) return true;
    const module = self.getModule(module_index) orelse return true;
    return module.wrap_kind != .none or self.readsNamespaceObject(module_index, target) or
        !@import("../chunk/chunk.zig").hasKnownExports(self.graph, @fromBackingInt(target), 0);
}

/// Whether nothing in the output but `export { ns }` names an import.
fn onlyExported(self: *const Linker, module: *const Module, semantic: *const ModuleSemanticData, sym_id: u32) bool {
    const tree = if (module.ast) |*value| value else return false;
    const view = self.reachability orelse return false;
    const infos = view.getModuleStmtInfos(module.index.toU32()) orelse return false;
    for (infos.referencingStmts(sym_id)) |statement| {
        if (statement >= infos.stmts.len) return false;
        if (!view.isStmtReachable(module.index.toU32(), statement)) continue;
        const node = tree.nodes.items[infos.stmts[statement].node_idx];
        switch (node.tag) {
            .import_declaration => {},
            .export_named_declaration => if (!tree.readExtraNode(node.data.extra, 0).isNone()) return false,
            .export_default_declaration => if (node.data.unary.flags & @import("../../../parser/module.zig").EXPORT_DEFAULT_NAMED_DECLARATION == 0) return false,
            else => return false,
        }
    }
    return semantic.symbols.items.len > sym_id;
}

/// Whether the module passes this import on to somebody. Every name counts as used in an entry, also
/// one that it does not export.
fn exportsLocal(self: *const Linker, module_index: u32, local_name: []const u8) bool {
    const module = self.getModule(module_index) orelse return true;
    for (module.export_bindings) |binding| {
        if (std.mem.eql(u8, module.exportBindingLocalName(binding), local_name) and
            self.isNamespaceExportConsumed(module_index, binding.exported_name)) return true;
    }
    return false;
}

/// False when only statements that are not in the output, or exports that nobody uses, name the import.
fn outputReadsNamespace(self: *const Linker, module_index: u32, sym_id: u32, local_name: []const u8) bool {
    const reachability = self.reachability orelse return true;
    const module = self.getModule(module_index) orelse return true;
    // Both write statements that the analysis does not call reachable.
    if (module.wrap_kind != .none or self.graph.preserve_modules) return true;
    if (reachability.isImportSymbolLive(module_index, bundler_symbol.SymbolRef.makeSemantic(module.index, sym_id))) return true;
    if (reachability.isExportUsed(module_index, "*")) return true;
    for (module.export_bindings) |binding| {
        if (reachability.isExportUsed(module_index, binding.exported_name) and
            std.mem.eql(u8, module.exportBindingLocalName(binding), local_name)) return true;
    }
    return false;
}

/// The names that the statements in the output read of a namespace, null when that can be all. A name that
/// only a dropped function reads would ask for an object that nobody uses. `list` holds the result.
fn namesInOutput(self: *const Linker, module: *const Module, binding: ImportBinding, list: *std.ArrayListUnmanaged([]const u8)) !?[]const []const u8 {
    const names = binding.usedNames() orelse return null;
    const reachability = self.reachability orelse return names;
    const index = module.index.toU32();
    if (module.wrap_kind != .none or self.graph.preserve_modules or index >= reachability.reachable_stmts.len) return names;
    const reachable = &(reachability.reachable_stmts[index] orelse return names);
    list.clearRetainingCapacity();
    for (names, 0..) |name, i| if (binding.isNameRead(i, reachable)) try list.append(self.allocator, name);
    return list.items;
}

/// Resolve the current module's import binding by its captured semantic identity.
/// If the linker-derived SID is absent, a retained scanner anchor can still prove
/// it without publishing a repaired field. Source-backed modules with no exact
/// anchor fail closed; only graphless low-level callers may use the legacy map.
fn importBindingLocalSemanticIndex(
    self: *const Linker,
    ib: ImportBinding,
    module: *const Module,
    semantic: *const ModuleSemanticData,
    module_scope: *const std.StringHashMapUnmanaged(usize),
    module_index: u32,
) ?u32 {
    if (ib.local_symbol.isValid()) {
        if (ib.local_symbol.moduleIndex() != ModuleIndex.fromUsize(module_index)) return null;
        const symbol_index = ib.local_symbol.semanticIndex() orelse return null;
        if (!importBindingHasExpectedKind(ib, semantic, symbol_index)) return null;
        // A same-module SID of the expected kind is not enough: verify it
        // still names this scanner-owned import when source is available.
        if (module.ast != null) {
            const anchored = module.checkedImportBindingSourceSymbol(ib) catch return null;
            if (!anchored.eql(ib.local_symbol)) return null;
        }
        return symbol_index;
    }
    if (ib.local_symbol_node != null) {
        const anchored = module.checkedImportBindingSourceSymbol(ib) catch return null;
        if (!anchored.isValid() or anchored.moduleIndex() != ModuleIndex.fromUsize(module_index)) return null;
        const symbol_index = anchored.semanticIndex() orelse return null;
        if (!importBindingHasExpectedKind(ib, semantic, symbol_index)) return null;
        return symbol_index;
    }
    if (module.ast != null) return null;
    const scope_index = module_scope.get(ib.local_name) orelse return null;
    self.validateMetadataScopeMapOwnerIdentity(module, semantic, ib.local_name, 0, scope_index) catch return null;
    if (!importBindingHasExpectedKind(ib, semantic, scope_index)) return null;
    return @intCast(scope_index);
}

const ambiguous_import_binding_index = std.math.maxInt(usize);

fn buildMetadataImportBindingNameIndex(
    allocator: std.mem.Allocator,
    bindings: []const ImportBinding,
) !std.StringHashMapUnmanaged(usize) {
    var result: std.StringHashMapUnmanaged(usize) = .empty;
    errdefer result.deinit(allocator);
    for (bindings, 0..) |binding, index| {
        const entry = try result.getOrPut(allocator, binding.local_name);
        if (entry.found_existing) {
            entry.value_ptr.* = ambiguous_import_binding_index;
        } else {
            entry.value_ptr.* = index;
        }
    }
    return result;
}

/// Resolve a root-map row for metadata renames. A row that independently proves
/// the exact root owner remains authoritative for source-local renames, even
/// when a generated import has the same spelling. If the row is malformed,
/// only an exact captured import SymbolRef may replace it.
fn metadataRootScopeMapOwner(
    self: *const Linker,
    module: *const Module,
    semantic: *const ModuleSemanticData,
    import_binding_name_index: *const std.StringHashMapUnmanaged(usize),
    name: []const u8,
    mapped_index: usize,
) !?usize {
    const binding_index = import_binding_name_index.get(name) orelse blk: {
        for (module.import_bindings, 0..) |binding, index| {
            if (Scanner.identifierNamesEqual(binding.local_name, name)) break :blk index;
        }
        break :blk null;
    };
    if (binding_index) |index| {
        if (index == ambiguous_import_binding_index or index >= module.import_bindings.len) return null;
        const binding = module.import_bindings[index];
        const mapped_row_is_owner = blk: {
            self.validateMetadataScopeMapOwnerIdentity(module, semantic, name, 0, mapped_index) catch break :blk false;
            break :blk true;
        };
        if (mapped_row_is_owner) {
            // Anchorless import compatibility remains role-checked. With a
            // captured identity, a valid root owner can instead be a distinct
            // source local that shares a generated import's spelling.
            if (binding.local_symbol.isValid() or importBindingHasExpectedKind(binding, semantic, mapped_index)) return mapped_index;
            return null;
        }
        if (binding.local_symbol.isValid()) {
            if (binding.local_symbol.moduleIndex() != module.index) return null;
            const symbol_index = binding.local_symbol.semanticIndex() orelse return null;
            if (!importBindingHasExpectedKind(binding, semantic, symbol_index)) return null;
            return symbol_index;
        }
        return null;
    }
    try self.validateMetadataScopeMapOwnerIdentity(module, semantic, name, 0, mapped_index);
    return mapped_index;
}

/// (#3975) namespace import target 이 *순수* CJS star re-export — ESM 모듈이 단일
/// `export * from <CJS>` 만 가지고 자체 named/default export·다른 star 가 없는 경우 —
/// 면 underlying CJS 모듈 인덱스를 반환한다. 이 경우 `import * as ns from mid` 는
/// `import * as ns from cjs`(직접) 와 의미가 동일하므로, namespace 를 정적 ns-object
/// (shared-ns preamble, CJS wrapper 정의 *전* emit → ReferenceError) 대신 직접 CJS
/// interop preamble(`var ns = __toESM(require())`, per-module = CJS region 후) 로
/// 처리하도록 canonical 을 redirect 한다(#3975 emit-ordering 근본 수정).
pub fn pureCjsStarTarget(self: *const Linker, mod_idx: u32) ?u32 {
    const m = self.getModule(mod_idx) orelse return null;
    if (m.wrap_kind == .cjs) return null; // 이미 CJS — redirect 불필요
    var cjs_src: ?u32 = null;
    for (m.export_bindings) |eb| {
        if (eb.kind.isReExportAll() and std.mem.eql(u8, eb.exported_name, "*")) {
            const rec_idx = eb.import_record_index orelse return null;
            if (rec_idx >= m.import_records.len) return null;
            const src = m.import_records[rec_idx].resolved;
            if (src.isNone()) return null;
            const sm = self.graph.getModule(src) orelse return null;
            if (sm.wrap_kind != .cjs) return null; // ESM star 는 정적 ns-object 로 처리 가능
            if (cjs_src != null) return null; // 다중 star → 순수 단일 아님
            cjs_src = @backingInt(src);
        } else {
            return null; // 자체 named/default export 또는 `export * as ns` 존재 → 순수 아님
        }
    }
    return cjs_src;
}

/// (#3975) namespace target(ESM)이 CJS 모듈을 `export *` 로 재노출하는지. pureCjsStarTarget 의
/// 일반화 — 혼합(local export + CJS star)·다중 CJS star 를 모두 포함한다. true 면 정적 ns-object 가 CJS 동적 멤버를
/// 못 담으므로 per-module preamble 에서 `var ns={...}; __copyProps(ns, require())` 로
/// 런타임 구성한다. (pure-single 케이스는 pureCjsStarTarget redirect 가 먼저 처리.)
pub fn namespaceHasCjsStar(self: *const Linker, mod_idx: u32) bool {
    const m = self.getModule(mod_idx) orelse return false;
    if (m.wrap_kind == .cjs) return false; // 직접 CJS namespace 는 별도 경로
    if (self.exportsAreNamespace(mod_idx)) return false;
    for (m.export_bindings) |eb| {
        if (!eb.kind.isReExportAll() or !std.mem.eql(u8, eb.exported_name, "*")) continue;
        const rec_idx = eb.import_record_index orelse continue;
        if (rec_idx >= m.import_records.len) continue;
        const src = m.import_records[rec_idx].resolved;
        if (src.isNone()) continue;
        const sm = self.graph.getModule(src) orelse continue;
        if (sm.wrap_kind == .cjs) return true;
    }
    return false;
}

fn canonicalNamespaceValue(self: *const Linker, provider: *const Module, export_name: []const u8) bool {
    const local = self.getExportLocalName(provider.index.toU32(), export_name) orelse export_name;
    for (provider.import_bindings) |binding| {
        if (binding.kind == .namespace and std.mem.eql(u8, binding.local_name, local)) return true;
    }
    return false;
}

// Both metadata's classic leaf rendering and the checked-read projection use
// this policy. These inputs are selected module/binding facts, not names used
// to recover a missing Source identity.
fn classicLazyEligible(self: *const Linker, consumer: *const Module, binding: ImportBinding, record: types.ImportRecord, direct: *const Module, value: *const Module, namespace_value: bool, synthetic: bool, exported_local: bool) bool {
    return self.inline_requires and consumer.wrap_kind == .esm and direct.wrap_kind == .esm and
        record.kind == .static_import and !linker_mod.isMetroNonInlinedRequireSpecifier(record.specifier) and
        direct.index != consumer.index and !binding.is_helper and binding.callsite_target == null and
        !binding.guarded_eager_init_lowered and binding.kind == .named and !binding.importsDefault() and
        !namespace_value and !direct.uses_top_level_await and !value.uses_top_level_await and
        !direct.isUserDeclaredSideEffectful() and !value.isUserDeclaredSideEffectful() and !exported_local and !synthetic;
}

pub const ClassicLazyTargets = struct { direct: bundler_symbol.SymbolID, value: bundler_symbol.SymbolID };

/// Only callers already holding an exact checked Source read use this query.
/// The ordinary metadata compatibility path need not invent a Source SID.
pub fn checkedClassicLazyTargets(self: *const Linker, consumer: *const Module, binding_index: usize, sid: u32, exported_local: bool) !?ClassicLazyTargets {
    if (binding_index >= consumer.import_bindings.len) return error.InvalidImportLocalSymbol;
    const binding = consumer.import_bindings[binding_index];
    if (binding.kind != .named or binding.importsDefault() or binding.is_helper or binding.callsite_target != null or binding.source_type_only == true or binding.guarded_lazy_calls_lowered) return null;
    const identity = try consumer.checkedImportBindingIdentity(binding);
    if (identity.symbol.semanticIndex() != @as(?u32, sid)) return error.InvalidImportLocalSymbol;
    if (binding.import_record_index >= consumer.import_records.len) return error.InvalidImportLocalSymbol;
    const record = consumer.import_records[binding.import_record_index];
    if (record.resolved.isNone() or record.is_external) return null;
    const direct = self.graph.getModule(record.resolved) orelse return error.InvalidImportLocalSymbol;
    if (direct.wrap_kind != .esm or (self.tree_shaker_active and !direct.is_included)) return null;
    const resolved = self.getResolvedBinding(consumer.index.toU32(), binding.local_span) orelse return error.InvalidImportLocalSymbol;
    const canonical = self.graph.getModule(resolved.canonical.module_index) orelse return error.InvalidImportLocalSymbol;
    const value = if (canonical.index != direct.index and canonical.wrap_kind == .esm) canonical else direct;
    if (self.tree_shaker_active and !value.is_included) return null;
    if (!classicLazyEligible(self, consumer, binding, record, direct, value, canonicalNamespaceValue(self, canonical, resolved.canonical.export_name), resolved.canonical.synthetic_member != null, exported_local)) return null;
    return .{ .direct = try direct.esmInitSymbol(), .value = try value.esmInitSymbol() };
}

fn allocLazyEsmImportExpr(self: *const Linker, import_mod: *const Module, value_mod: *const Module, target_name: []const u8) ![]const u8 {
    const sep = if (self.minify_whitespace) "," else ", ";
    const import_init = try allocEsmInitExpr(self, import_mod);
    defer self.allocator.free(import_init);
    if (import_mod.index == value_mod.index) {
        return try std.fmt.allocPrint(self.allocator, "({s}{s}{s})", .{ import_init, sep, target_name });
    }

    const value_init = try allocEsmInitExpr(self, value_mod);
    defer self.allocator.free(value_init);
    return try std.fmt.allocPrint(self.allocator, "({s}{s}{s}{s}{s})", .{ import_init, sep, value_init, sep, target_name });
}

/// #4598 3b: `await init_X()` 는 **양쪽 조건**이 맞을 때만 낸다.
///   ① target 이 기다릴 대상을 준다 (TLA 이거나 async cone 안)
///   ② importer 의 factory 가 async 다 — 아니면 non-async 함수 본문에 `await` 가 떨어져
///      **번들 전체가 SyntaxError** (폐기된 `ba943dec` 에서 리뷰가 잡은 구멍).
/// 예전엔 target 만 봤다.
fn appendEsmInitCall(
    self: *const Linker,
    preamble: anytype,
    target_mod: *const Module,
    importer: *const Module,
) !void {
    if (importer.plain) return; // Its importers do that.
    const needs_await = @import("../graph/module.zig").isAwaitableInit(target_mod, importer, &self.graph.transform_options_base);
    const guard = self.writesGuard(target_mod);
    if (needs_await) try preamble.write("await ");
    try writeEsmInitExpr(self, preamble, target_mod, guard);
    try preamble.writeEnd();
}

/// A function that is called at once has neither `require` nor `import`. One error for each module name.
fn reportUnreachableExternal(
    self: *const Linker,
    m: *const Module,
    rec: types.ImportRecord,
    seen: *?std.StringHashMapUnmanaged(void),
    diagnostics: *std.ArrayListUnmanaged(types.BundlerDiagnostic),
) !void {
    if (seen.* == null) seen.* = .empty;
    if ((try seen.*.?.getOrPut(self.allocator, rec.specifier)).found_existing) return;
    const message = try std.fmt.allocPrint(
        self.allocator,
        "unresolved import \"{s}\" cannot be emitted in IIFE format (no require/import available in factory scope)",
        .{rec.specifier},
    );
    errdefer self.allocator.free(message);
    try diagnostics.append(self.allocator, .{
        .code = .unresolved_import,
        .severity = .@"error",
        .message = message,
        .file_path = m.path,
        .span = rec.span,
        .step = .resolve,
        .suggestion = null,
    });
}

pub fn buildSkipNodes(allocator: std.mem.Allocator, ast: *const Ast, skip_imports: bool) !std.DynamicBitSet {
    const node_count = ast.nodes.items.len;
    var skip_nodes = try std.DynamicBitSet.initEmpty(allocator, node_count);
    errdefer skip_nodes.deinit();

    for (ast.nodes.items, 0..) |node, node_idx| {
        switch (node.tag) {
            // 래핑 모듈: import는 emitImportCJS가 처리 → skip하지 않음.
            // scope hoisted 타겟 import만 import_bindings 루프에서 개별 skip.
            .import_declaration => if (skip_imports) skip_nodes.set(node_idx),
            .export_named_declaration => {
                const e = node.data.extra;
                if (e + 3 < ast.extra_data.items.len) {
                    const decl_idx: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[e]));
                    if (decl_idx.isNone()) {
                        skip_nodes.set(node_idx); // export { } 또는 re-export
                    }
                    // export const → codegen에서 export 키워드만 생략
                }
            },
            // export default → codegen이 linking_metadata 체크하여 키워드만 생략
            .export_default_declaration => {},
            .export_all_declaration => skip_nodes.set(node_idx),
            // Only valid as the first line of a file. The file writer puts it there.
            .hashbang => skip_nodes.set(node_idx),
            else => {},
        }
    }
    return skip_nodes;
}

fn importDeclarationHasNamespaceSpecifier(ast: *const Ast, import_decl: *const @import("../../../parser/ast.zig").Node) bool {
    const ie = import_decl.data.extra;
    if (ie + 2 >= ast.extra_data.items.len) return false;
    const specs_start = ast.extra_data.items[ie];
    const specs_len = ast.extra_data.items[ie + 1];
    if (specs_len == 0) return false;
    if (specs_start + specs_len > ast.extra_data.items.len) return false;

    for (ast.extra_data.items[specs_start .. specs_start + specs_len]) |raw_idx| {
        if (raw_idx >= ast.nodes.items.len) continue;
        if (ast.nodes.items[raw_idx].tag == .import_namespace_specifier) return true;
    }
    return false;
}

fn markReactNativeWrappedBindingImports(
    self: *const Linker,
    ast: *const Ast,
    module: *const Module,
    skip_nodes: *std.DynamicBitSet,
) !void {
    if (self.graph.resolve_cache.platform != .react_native) return;
    if (!module.wrap_kind.isWrapped()) return;

    var linked_specifiers: std.StringHashMapUnmanaged(void) = .empty;
    defer linked_specifiers.deinit(self.allocator);
    for (module.import_records) |rec| {
        try linked_specifiers.put(self.allocator, rec.specifier, {});
    }
    if (linked_specifiers.count() == 0) return;

    for (ast.nodes.items, 0..) |inode, inode_idx| {
        if (inode.tag != .import_declaration) continue;
        const ie = inode.data.extra;
        if (ie + 3 > ast.extra_data.items.len) continue;
        const specs_len = ast.extra_data.items[ie + 1];
        if (specs_len == 0) continue;
        if (importDeclarationHasNamespaceSpecifier(ast, &inode)) continue;

        const source_idx: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[ie + 2]));
        if (source_idx.isNone()) continue;
        const src_node = ast.getNode(source_idx);
        if (src_node.tag != .string_literal) continue;
        const raw = ast.getText(src_node.data.string_ref);
        const spec = Ast.stripStringQuotes(raw);
        if (linked_specifiers.contains(spec)) {
            skip_nodes.set(inode_idx);
        }
    }
}

/// rename 문자열을 dupe 해서 metadata 가 소유하도록 저장 (#2429). canonical_strings /
/// unified_result 의 borrowed slice 는 per-chunk recompute 또는 deinit 시 freed →
/// 0xAA UAF 발생. dupe + owned 추적으로 회피.
fn putOwnedRename(
    self: *const Linker,
    renames: *std.AutoHashMapUnmanaged(u32, []const u8),
    owned: *std.ArrayListUnmanaged([]const u8),
    sid: u32,
    src: []const u8,
) !void {
    const v = try self.allocator.dupe(u8, src);
    try owned.append(self.allocator, v);
    try renames.put(self.allocator, sid, v);
}

/// import 바인딩의 최종 이름 — cross-chunk **전역 일관 네이밍**(#4101) 우선.
/// 바인딩이 cross-chunk 심볼로 해석되고 전역 이름이 있으면 그걸(provider/consumer 가
/// 합의한 deconflict 이름, 같은 이름 다른 모듈 `v`/`v$1` 구분), 아니면 per-chunk
/// `getCanonicalByRef`(같은 청크/비충돌), 그것도 없으면 `fallback`.
///
/// **소비자가 provider 와 다른 청크일 때만** 전역명을 쓴다 (#4492). 전역명 맵은
/// `(canonical module, export)` 키라 "다른 어떤 청크가 이 심볼을 소비하는가" 만 말해준다 —
/// **누가 묻는지는 모른다**. 게이트 없이 쓰면 같은 청크 소비자도 그 청크 바깥에서만
/// 존재하는 공개명을 받아 자유 변수가 된다 (원래 주석의 "같은 청크 import 는 전역 맵에
/// 없다" 는 전제가 틀렸다).
fn importBindingName(self: *const Linker, module_index: u32, ib: anytype, fallback: []const u8) []const u8 {
    if (self.getResolvedBinding(module_index, ib.local_span)) |rb| {
        const canon_mi = @backingInt(rb.canonical.module_index);
        if (self.isCrossChunkConsumer(module_index, canon_mi)) {
            if (self.getCrossChunkGlobalName(canon_mi, rb.canonical.export_name)) |g| return g;
        }
    }
    return self.getCanonicalByRef(ib.local_symbol) orelse fallback;
}

/// Build an import's emitted name from its exact local identity. A missing
/// linker-derived ref may use the scanner-owned source anchor, but spelling
/// maps never recreate it and the stored ImportBinding remains untouched.
fn importBindingNameFromMetadataIdentity(
    self: *const Linker,
    module_index: u32,
    ib: ImportBinding,
    module: *const Module,
    semantic: *const ModuleSemanticData,
    module_scope: *const std.StringHashMapUnmanaged(usize),
) error{InvalidImportLocalSymbol}![]const u8 {
    if (ib.local_symbol.isValid()) {
        const fallback = module.checkedImportBindingLocalName(ib) catch return error.InvalidImportLocalSymbol;
        return importBindingName(self, module_index, ib, fallback);
    }

    const symbol_index = importBindingLocalSemanticIndex(self, ib, module, semantic, module_scope, module_index) orelse
        return error.InvalidImportLocalSymbol;
    const source_ref = module.checkedImportBindingSourceSymbol(ib) catch return error.InvalidImportLocalSymbol;
    if (source_ref.moduleIndex() != module.index or source_ref.semanticIndex() != symbol_index) {
        return error.InvalidImportLocalSymbol;
    }
    const fallback = module.symbolName(@fromBackingInt(symbol_index)) orelse return error.InvalidImportLocalSymbol;
    var anchored_binding = ib;
    anchored_binding.local_symbol = source_ref;
    return importBindingName(self, module_index, anchored_binding, fallback);
}

/// The chunk of a CommonJS file has run it and exports the values that other chunks import. The wrapper
/// itself is not there for them.
fn takesValuesFromChunk(self: *const Linker, m: *const Module, record: usize, target: u32) bool {
    if (!self.isCrossChunkConsumer(m.index.toU32(), target)) return false;
    for (m.import_bindings) |binding| {
        if (binding.import_record_index != record or binding.is_helper) continue;
        const name = if (binding.kind == .namespace) linker_mod.CJS_NS_EXPORT_NAME else binding.imported_name;
        if (self.getCrossChunkGlobalName(target, name) != null) return true;
    }
    return false;
}

/// `Linker.unified_result` 에서 현재 모듈의 Phase B (nested) rename 을
/// `renames` 에 merge. Phase A 심볼 (module_scope_symbols bitset set) 은
/// 스킵 — self-rename 루프가 canonical_name 경로로 이미 처리했음.
fn mergeUnifiedPhaseB(
    self: *const Linker,
    module_index: u32,
    renames: *std.AutoHashMapUnmanaged(u32, []const u8),
    owned: *std.ArrayListUnmanaged([]const u8),
) !void {
    const ur = &(self.unified_result orelse return);
    const place = ur.placeOf(module_index) orelse return;
    const masks = self.unified_module_scopes orelse return;
    if (place >= masks.items.len) return;
    const module_bits = &masks.items[place];

    for (0..ur.nested[place].len) |i| {
        const name = ur.nestedName(place, i) orelse continue;
        const sid: u32 = @intCast(i);
        if (sid < module_bits.capacity() and module_bits.isSet(sid)) continue;
        if (renames.contains(sid)) continue;
        try putOwnedRename(self, renames, owned, sid, name);
    }
}

/// A native class declaration emits one name token for two semantic bindings.
/// The linker may deconflict its outer binding after analysis; its inner self
/// references must use that exact emitted spelling. The source class anchor
/// keeps this pairing independent of name searches or scope guesses.
fn synchronizeClassSelfNames(
    ast: *const Ast,
    sem: *const @import("../graph/module.zig").ModuleSemanticData,
    output_symbol_ids: []const ?u32,
    renames: *std.AutoHashMapUnmanaged(u32, []const u8),
    allocator: std.mem.Allocator,
) !void {
    // Below, only a class that is still a declaration with a name of its own counts.
    var classes = sem.class_self_symbol_map.iterator();
    while (classes.next()) |entry| {
        if (entry.key_ptr.* >= ast.nodes.items.len or entry.value_ptr.* >= sem.symbols.items.len) break;
        if (ast.nodes.items[entry.key_ptr.*].tag == .class_declaration and !classSelfWasLowered(sem, entry.value_ptr.*)) break;
    } else return;
    // Prepass transforms can retain semantic anchors for the original source
    // class after replacing its declaration with a named class expression.
    // Match the preserved anchor to an emitted declaration by the exact outer
    // SymbolId so copied declarations still synchronize while class-expression
    // lowerings do not inherit the outer variable's renamed spelling.
    var emitted_class_outer_ids: ?std.DynamicBitSet = null;
    if (ast.transformed_root) |root| {
        const reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, ast, root);
        defer allocator.free(reachable);

        var output_ids = try std.DynamicBitSet.initEmpty(allocator, sem.symbols.items.len);
        errdefer output_ids.deinit();
        for (reachable) |raw| {
            if (raw >= ast.nodes.items.len) continue;
            const class_node = ast.nodes.items[raw];
            if (class_node.tag != .class_declaration) continue;
            const name_raw = ast.extra_data.items[class_node.data.extra + @import("../../../parser/ast.zig").ClassExtra.name];
            const name_idx: NodeIndex = @fromBackingInt(@intCast(name_raw));
            if (name_idx.isNone()) continue;
            const name_node = @backingInt(name_idx);
            if (name_node >= output_symbol_ids.len) return error.InvalidClassDeclarationOutputName;
            const outer_id = output_symbol_ids[name_node] orelse return error.MissingClassDeclarationOutputSymbolId;
            if (outer_id < output_ids.capacity()) output_ids.set(outer_id);
        }
        emitted_class_outer_ids = output_ids;
    }
    defer if (emitted_class_outer_ids) |*ids| ids.deinit();

    var it = sem.class_self_symbol_map.iterator();
    while (it.next()) |entry| {
        const class_idx = entry.key_ptr.*;
        const inner_id = entry.value_ptr.*;
        if (class_idx >= ast.nodes.items.len or inner_id >= sem.symbols.items.len)
            std.debug.panic("class self anchor is outside semantic table", .{});
        const class_node = ast.nodes.items[class_idx];
        if (class_node.tag != .class_declaration) continue;
        const name_idx = ast.extra_data.items[class_node.data.extra + @import("../../../parser/ast.zig").ClassExtra.name];
        // An anonymous default class has no outer name to follow. Lowering can
        // still give it a generated self binding.
        if (name_idx == @backingInt(NodeIndex.none)) continue;
        if (name_idx >= output_symbol_ids.len) std.debug.panic("class outer binding node is outside semantic table", .{});
        const outer_id = output_symbol_ids[name_idx] orelse std.debug.panic("class outer binding has no SymbolId", .{});
        if (emitted_class_outer_ids) |ids| {
            if (outer_id >= ids.capacity() or !ids.isSet(outer_id)) continue;
        }
        if (outer_id == inner_id) std.debug.panic("class outer and self SymbolId collapsed", .{});
        // ES5 class lowering keeps the source class node in a retained graph but
        // moves the self binding into the IIFE as the constructor function's own
        // name. That inner name is independent of the outer `var` (#5445).
        if (classSelfWasLowered(sem, inner_id)) continue;
        if (renames.get(outer_id)) |name| {
            try renames.put(allocator, inner_id, name);
        } else {
            _ = renames.remove(inner_id);
        }
    }
}

fn classSelfWasLowered(sem: *const @import("../graph/module.zig").ModuleSemanticData, inner_id: u32) bool {
    const scope_id = sem.symbols.items[inner_id].scope_id;
    if (scope_id.isNone() or scope_id.toIndex() >= sem.scopes.len) return false;
    return sem.scopes[scope_id.toIndex()].kind != .class_body;
}

/// The source-order preamble and the decision to keep an import declaration use different
/// facts about the same bindings. Gather both in one walk, without changing record order.
const RecordBindings = packed struct {
    any: bool = false,
    namespace: bool = false,
    eager: bool = false,
    other: bool = false,

    fn collect(records: []RecordBindings, bindings: []const ImportBinding) void {
        @memset(records, .{});
        for (bindings) |binding| {
            if (binding.import_record_index >= records.len) continue;
            const flags = &records[binding.import_record_index];
            flags.any = true;
            if (binding.guarded_eager_init_lowered) {
                flags.eager = true;
            } else {
                if (!binding.guarded_lazy_calls_lowered) flags.other = true;
                if (binding.kind == .namespace) flags.namespace = true;
            }
        }
    }

    fn at(records: []const RecordBindings, index: usize) RecordBindings {
        return if (records.len == 0) .{} else records[index];
    }
};

test "namespace rewrite index keeps eager helpers, lazy calls and ordinary bindings separate" {
    const ns: ImportBinding = .{ .kind = .namespace, .local_name = "ns", .imported_name = "*", .local_span = .EMPTY, .import_record_index = 64 };
    var eager = ns;
    eager.guarded_eager_init_lowered = true;
    var lazy = ns;
    lazy.guarded_lazy_calls_lowered = true;
    var ordinary = ns;
    ordinary.kind = .named;
    var ignored = ns;
    ignored.import_record_index = 65;
    var records: [65]RecordBindings = undefined;
    RecordBindings.collect(&records, &.{ eager, ignored });
    try std.testing.expect(records[64].any and records[64].eager and !records[64].other and !records[64].namespace);
    RecordBindings.collect(&records, &.{ eager, lazy });
    try std.testing.expect(records[64].eager and !records[64].other and records[64].namespace);
    RecordBindings.collect(&records, &.{ ordinary, eager });
    try std.testing.expect(records[64].eager and records[64].other and !records[64].namespace);
    try std.testing.expect(!RecordBindings.at(&records, 63).any);
    try std.testing.expect(!RecordBindings.at(&.{}, 64).any);
}

/// Only inlineRequires and a namespace passed on without its own object need this set.
const ExportedLocals = struct {
    names: std.StringHashMapUnmanaged(void) = .empty,
    ready: bool = false,

    fn get(self: *ExportedLocals, allocator: std.mem.Allocator, m: *const Module) !*const std.StringHashMapUnmanaged(void) {
        if (!self.ready) {
            for (m.export_bindings) |eb| {
                // Facades capture an expression, even when an unrelated import is spelled `_default`.
                if (eb.kind == .local and !eb.has_default_export_facade) try self.names.put(allocator, m.exportBindingLocalName(eb), {});
            }
            self.ready = true;
        }
        return &self.names;
    }
};

/// transformer 이후의 ast를 기반으로 LinkingMetadata를 생성한다.
/// skip_nodes와 renames가 ast의 노드 인덱스와 일치.
pub fn buildMetadataForAst(
    self: *const Linker,
    ast: *const Ast,
    module_index: u32,
    is_entry: bool,
    override_symbol_ids: ?[]const ?u32,
    format: types.Format,
    /// (#4587 [3]) output.exports 가 named export 를 내는 모드(auto/named)인지. `none`/`default_`
    /// 면 preserve-modules CJS exports-as-storage rename 을 억제해 `exports.X` 누출을 막는다.
    /// codegen `.pm_cjs_storage`·끝-skip·소비자 ns-access 게이트와 **동일** 값이어야 정합.
    output_produces_named: bool,
) !LinkingMetadata {
    return buildMetadataForAstWithHolderReservations(self, ast, module_index, is_entry, override_symbol_ids, format, output_produces_named, null, null);
}

pub fn buildMetadataForAstWithHolderReservations(
    self: *const Linker,
    ast: *const Ast,
    module_index: u32,
    is_entry: bool,
    override_symbol_ids: ?[]const ?u32,
    format: types.Format,
    /// (#4587 [3]) output.exports 가 named export 를 내는 모드(auto/named)인지. `none`/`default_`
    /// 면 preserve-modules CJS exports-as-storage rename 을 억제해 `exports.X` 누출을 막는다.
    /// codegen `.pm_cjs_storage`·끝-skip·소비자 ns-access 게이트와 **동일** 값이어야 정합.
    output_produces_named: bool,
    reservations: ?*@import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations,
    native_self_default_owner: ?*const Module,
) !LinkingMetadata {
    _ = output_produces_named; // Retained caller ABI; storage lowering is no longer used.
    var local_reservations = @import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations.init(self.allocator);
    defer local_reservations.deinit();
    const holder_reservations = reservations orelse &local_reservations;
    const m_opt = self.getModule(module_index);
    // Only a module that imports or re-exports something can get a namespace holder.
    if (reservations == null and m_opt != null and m_opt.?.import_records.len != 0) try holder_reservations.seed(self);
    var scope = @import("../../../profile.zig").begin(.metadata);
    defer scope.end();

    if (native_self_default_owner) |owner| {
        if (m_opt == null or owner != m_opt.?) return error.InvalidDefaultNameProducer;
    }
    if (m_opt == null) {
        return .{
            .skip_nodes = try std.DynamicBitSet.initEmpty(self.allocator, 0),
            .renames = .empty,
            .final_exports = null,
            .symbol_ids = &.{},
            .allocator = self.allocator,
        };
    }

    const m = m_opt.?;
    // A registered foreign proof cannot disappear by changing its binding role.
    if (self.graph.self_namespace_holders.get(m.index.toU32())) |plan| {
        if (plan.foreign_target != null) try @import("../emission/runtime/self_namespace_ast.zig").validate(self.graph, m_opt.?);
    }
    // Reject a stale output proof before generic metadata code can inspect
    // corrupted scope ancestry or produce a replacement raw namespace holder.
    for (m.import_bindings) |binding| {
        if (binding.local_role != .materialized_const) continue;
        if (binding.kind != .namespace or format != .esm) return error.InvalidSelfNamespaceHolder;
        const actual_module = m_opt.?;
        try @import("../emission/runtime/self_namespace_ast.zig").validate(self.graph, actual_module);
        const actual_ast = if (actual_module.ast) |*value| value else return error.InvalidSelfNamespaceHolder;
        // The emitter prints a copy of the tree (`Ast.cloneForOutput`). It shares the source, and
        // its lists can only have grown.
        if (ast.source.ptr != actual_ast.source.ptr or ast.source.len != actual_ast.source.len or
            ast.nodes.items.len < actual_ast.nodes.items.len or
            ast.extra_data.items.len < actual_ast.extra_data.items.len or
            ast.string_table.items.len < actual_ast.string_table.items.len or
            ast.transformed_root != actual_ast.transformed_root or ast.transform_boundary != actual_ast.transform_boundary or
            ast.has_object_getter != actual_ast.has_object_getter) return error.InvalidSelfNamespaceHolder;
        if (override_symbol_ids) |ids| {
            const expected = actual_module.semantic.?.symbol_ids;
            if (ids.len != expected.len) return error.InvalidSelfNamespaceHolder;
            for (ids, expected) |current, known| if (current != known) return error.InvalidSelfNamespaceHolder;
        }
    }
    try self.prepareEsmInteropRuntimeNamesIfNeeded();
    try @constCast(self).ensureHmrRuntimeInternalNames();

    // 래핑 모듈 + semantic 없음: require_rewrites만 구축하고 조기 반환.
    // semantic 있으면 import_bindings 처리 경로로 진행하여
    // scope hoisted ESM 타겟에 대한 rename/preamble도 생성.
    if (m.wrap_kind.isWrapped() and m.semantic == null) {
        const node_count = ast.nodes.items.len;
        var skip_nodes = try std.DynamicBitSet.initEmpty(self.allocator, node_count);
        errdefer skip_nodes.deinit();
        try markReactNativeWrappedBindingImports(self, ast, m, &skip_nodes);
        return .{
            .skip_nodes = skip_nodes,
            .renames = .empty,
            .final_exports = null,
            .symbol_ids = &.{},
            .cjs_import_preamble = null,
            .require_rewrites = try self.buildRequireRewrites(m, format),
            .allocator = self.allocator,
        };
    }

    // 래핑 모듈: import를 skip하지 않음 (emitImportCJS가 처리).
    // scope hoisted 타겟 import만 import_bindings 루프에서 개별 skip.
    const skip_imports = !m.wrap_kind.isWrapped();
    var skip_nodes = blk: {
        var sn_scope = profile.begin(.metadata_skip_nodes);
        defer sn_scope.end();
        var audit = self.graph.runtime.trace.auditScope(.metadata_audit);
        const result = try buildSkipNodes(self.allocator, ast, skip_imports);
        if (audit.on) self.graph.runtime.trace.print(.metadata_audit, "sn wrap={s} nodes={d} ns={d}\n", .{ @tagName(m.wrap_kind), ast.nodes.items.len, audit.elapsedNs() });
        break :blk result;
    };
    errdefer skip_nodes.deinit();
    // wrap_kind.isWrapped() 인 경우 아래 본 분기 (`if (m.wrap_kind.isWrapped())`)
    // 가 같은 노드를 idempotent 하게 set 하므로 RN 헬퍼 호출은 early-return path
    // (semantic == null) 에서만 필요하다.

    var renames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    errdefer renames.deinit(self.allocator);

    // nested mangling에서 소유권을 이전받은 문자열 추적 (deinit에서 해제)
    var owned_nested_renames: std.ArrayListUnmanaged([]const u8) = .empty;

    // __esm live binding: __export getter에서 사용할 이름 override
    var export_getter_overrides: std.StringHashMapUnmanaged([]const u8) = .empty;
    var member_imports: std.AutoHashMapUnmanaged(u32, void) = .empty;
    errdefer member_imports.deinit(self.allocator);
    // External modules that the file has loaded already.
    var required_externals: std.StringHashMapUnmanaged(void) = .empty;
    defer required_externals.deinit(self.allocator);
    errdefer {
        export_getter_overrides.deinit(self.allocator);
        for (owned_nested_renames.items) |v| self.allocator.free(v);
        owned_nested_renames.deinit(self.allocator);
    }

    // 2. import 바인딩 리네임 (모듈의 semantic 기반)
    const sem = m.semantic orelse return .{
        .skip_nodes = skip_nodes,
        .renames = renames,
        .final_exports = null,
        .symbol_ids = &.{},
        .allocator = self.allocator,
    };
    var import_binding_name_index = try buildMetadataImportBindingNameIndex(self.allocator, m.import_bindings);
    defer import_binding_name_index.deinit(self.allocator);

    // CJS import preamble writer (#1621: minify 시 __toESM → $tE 등 축약)
    var preamble = PreambleWriter.init(self.allocator);
    preamble.minify = self.minify_whitespace;
    preamble.to_esm_name = (try self.currentEsmInteropRuntimeNames()).get(.to_esm);
    preamble.copy_props_name = (try self.currentEsmInteropRuntimeNames()).get(.copy_props);

    // __esm 모듈의 init_xxx() 호출 중복 방지 (같은 모듈을 여러 binding이 참조할 때)
    var esm_init_set: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer esm_init_set.deinit(self.allocator);
    var starts_in_order = false;
    defer preamble.deinit();

    // namespace member rewrite 엔트리 수집 (esbuild 방식)
    var ns_rewrite_list: std.ArrayList(LinkingMetadata.NsMemberRewrites.Entry) = .empty;
    errdefer {
        for (ns_rewrite_list.items) |*e| e.map.deinit(self.allocator);
        ns_rewrite_list.deinit(self.allocator);
    }
    // namespace 인라인 객체 수집 (값 사용 시)
    var ns_inline_list: std.ArrayList(LinkingMetadata.NsInlineObjects.Entry) = .empty;
    errdefer {
        for (ns_inline_list.items) |e| {
            self.allocator.free(e.object_literal);
            self.allocator.free(e.var_name);
        }
        ns_inline_list.deinit(self.allocator);
    }

    // 같은 importer 안에서 여러 namespace import 가 같은 source 의 hoisted ns_var 를
    // 공유하도록 caller-owned cache. registerNamespaceRewrites 가 source mod_idx 별로
    // ns_var_name 을 dedup. 값 (var_name) 의 owner 는 ns_inline_list — 중복 free 안 함.
    var ns_target_to_var: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    defer ns_target_to_var.deinit(self.allocator);

    // Modules whose namespace this one reads from the object that the chunks share.
    var shared_namespaces: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer shared_namespaces.deinit(self.allocator);

    // PR #3742 (C7 F3 follow-up): nested bindings set 도 caller-owned cache.
    // 같은 importer 안 N 개 ns import → per-importer 1회 build (lazy init).
    var names_read: std.ArrayListUnmanaged([]const u8) = .empty;
    defer names_read.deinit(self.allocator);
    var nested_bindings_cache: ?std.StringHashMapUnmanaged(void) = null;
    defer if (nested_bindings_cache) |*c| c.deinit(self.allocator);

    // CJS 모듈별 require_xxx 변수명 캐시 (같은 모듈에서 여러 named import 시 중복 생성 방지)
    var cjs_var_cache: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    defer {
        var vit = cjs_var_cache.valueIterator();
        while (vit.next()) |v| self.allocator.free(v.*);
        cjs_var_cache.deinit(self.allocator);
    }

    // CJS named import는 값 접근을 direct expression으로 유지해도, 정적 import의
    // 평가 효과는 importer 본문 전에 한 번 발생해야 한다.
    var cjs_static_init_set: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer cjs_static_init_set.deinit(self.allocator);

    // The records of namespace imports whose reads all go somewhere else. Their import statement in
    // a wrapped module has nothing to assign, and would replace the object that the others read.
    var settled_namespaces: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer settled_namespaces.deinit(self.allocator);
    var ns_var_list: std.ArrayListUnmanaged([]const u8) = .empty;
    // ns_var_list 소유권은 metadata.dev_ns_vars로 이전됨 (정상 경로)
    // 에러 시에만 여기서 해제
    errdefer {
        for (ns_var_list.items) |v| self.allocator.free(v);
        ns_var_list.deinit(self.allocator);
    }

    // #1791 IIFE unresolved build-time diag. 정상 경로에서는 emitter 가 serial 로
    // `linker.fatal_diagnostics` 에 flush. item.message 는 allocator 소유.
    var pending_diags: std.ArrayListUnmanaged(@import("../types.zig").BundlerDiagnostic) = .empty;
    errdefer {
        for (pending_diags.items) |d| self.allocator.free(d.message);
        pending_diags.deinit(self.allocator);
    }
    // IIFE dedupe 맵은 실제 IIFE 포맷 + unresolved 발생 시에만 lazy init — ESM/CJS
    // 빌드 (실측 99%+ 모듈) 에서 해시맵 backing alloc 비용을 피한다.
    var iife_diag_seen: ?std.StringHashMapUnmanaged(void) = null;
    defer if (iife_diag_seen) |*seen_map| seen_map.deinit(self.allocator);
    if (format == .iife) {
        next: for (m.export_bindings) |binding| {
            const index = binding.import_record_index orelse continue;
            if (index >= m.import_records.len or !m.import_records[index].is_external) continue;
            const rec = m.import_records[index];
            if (try mappedExternalParam(self, format, rec, self.allocator)) |name| {
                self.allocator.free(name);
                continue;
            }
            for (self.mf_remotes) |kv| if (federation.matchesRemoteSpec(rec.specifier, kv.key)) continue :next;
            try reportUnreachableExternal(self, m, rec, &iife_diag_seen, &pending_diags);
        }
    }

    // namespace import / inline object 캐시는 linker 전역 필드(`self.ns_export_cache`,
    // `self.ns_inline_cache`) 로 이동 — 같은 target 을 여러 모듈이 namespace import 해도
    // collectExportsRecursive DFS 를 한 번만 수행하도록 공유 (#1734).

    if (sem.scope_maps.len > 0) {
        var ib_scope = profile.begin(.metadata_import_bindings);
        defer ib_scope.end();
        var audit = self.graph.runtime.trace.auditScope(.metadata_audit);
        const ib_preamble_start: usize = if (audit.on) preamble.buf.items.len else 0;
        defer if (audit.on) self.graph.runtime.trace.print(.metadata_audit, "ib wrap={s} bindings={d} scopes={d} renames={d} preamble_bytes={d} ns={d}\n", .{ @tagName(m.wrap_kind), m.import_bindings.len, sem.scope_maps.len, renames.count(), preamble.buf.items.len - ib_preamble_start, audit.elapsedNs() });
        const module_scope = sem.scope_maps[0];

        var exported_locals: ExportedLocals = .{};
        defer exported_locals.names.deinit(self.allocator);
        var small: [64]RecordBindings = undefined;
        const record_count = if (m.wrap_kind.isWrapped() and m.import_bindings.len != 0) m.import_records.len else 0;
        const records = if (record_count <= small.len) small[0..record_count] else try self.allocator.alloc(RecordBindings, record_count);
        defer if (records.len > small.len) self.allocator.free(records);
        if (records.len > 0) RecordBindings.collect(records, m.import_bindings);

        // A module waiting on a top-level-await dependency (`in_async_cone`)
        // runs its imports in source order too: otherwise named-import inits
        // came before side-effect and re-export inits, and a module imported
        // after the awaited one ran first (#5662).
        // React Native starts most imports where they are used. Without that, all of them run
        // in source order, before the module.
        starts_in_order = m.wrap_kind == .esm and (self.strict_execution_order or m.in_async_cone or !self.inline_requires);
        if (starts_in_order) {
            // 정적 import/export-from의 평가 효과는 모든 importer 본문보다 먼저, 그리고
            // 소스에 나타난 순서대로 발생해야 한다. 단, RN inlineRequires 가 값 사용
            // 지점으로 내리는 named import 는 Metro 와 같이 여기서 선행 실행하지 않는다.
            for (m.import_records, 0..) |rec, rec_index| {
                if (!rec.kind.isEagerEvalDependency() or rec.callsite_lowered) continue;
                const flags = RecordBindings.at(records, rec_index);
                if (flags.eager and !flags.other) continue;
                if (rec.resolved.isNone()) continue;
                const target_mod = self.graph.getModule(rec.resolved) orelse continue;
                if (self.tree_shaker_active and !target_mod.is_included) continue;

                if (self.inline_requires and
                    m.wrap_kind == .esm and
                    rec.kind == .static_import and
                    !isMetroNonInlinedRequireSpecifier(rec.specifier) and
                    canDeferStaticImportForInlineRequires(
                        m,
                        @intCast(rec_index),
                        target_mod,
                        try exported_locals.get(self.allocator, m),
                    ))
                {
                    continue;
                }

                const target_idx: u32 = @intCast(@backingInt(rec.resolved));
                switch (target_mod.wrap_kind) {
                    .none => {
                        var starts: std.AutoArrayHashMapUnmanaged(ModuleIndex, void) = .empty;
                        defer starts.deinit(self.allocator);
                        try @import("../graph/plain_modules.zig").addStarts(self.graph, self.allocator, rec.resolved, &starts);
                        for (starts.keys()) |start| {
                            const started = self.graph.getModule(start).?;
                            if (start == m.index or (self.tree_shaker_active and !started.is_included)) continue;
                            if ((try esm_init_set.getOrPut(self.allocator, start.toU32())).found_existing) continue;
                            try appendEsmInitCall(self, &preamble, started, m);
                        }
                    },
                    .cjs => {
                        if (cjs_static_init_set.contains(target_idx) or takesValuesFromChunk(self, m, rec_index, target_idx)) continue;
                        try cjs_static_init_set.put(self.allocator, target_idx, {});
                        const req_var = try getOrCreateCjsRequireRef(self, &cjs_var_cache, target_idx);
                        try preamble.write(req_var);
                        try preamble.write("()");
                        try preamble.writeEnd();
                    },
                    .esm => {
                        if (esm_init_set.contains(target_idx)) continue;
                        try esm_init_set.put(self.allocator, target_idx, {});
                        try appendEsmInitCall(self, &preamble, target_mod, m);
                    },
                }
            }
        }

        // import 바인딩 → canonical 이름
        for (m.import_bindings) |source_binding| {
            var ib = source_binding;
            if (ib.callsite_target) |target| {
                const local = @import("../symbol/binding_scanner.zig").resolveImportLocalSymbol(ib, .{ .module_index = m.index, .ast = ast, .symbol_ids = sem.symbol_ids, .symbols = sem.symbols.items });
                const raw = local.semanticIndex() orelse return error.InvalidCallsiteBinding;
                // Nothing in the output reads the flag of a variable that is not in there itself.
                if (target.role == .lexical_initialization_flag) if (self.reachability) |*view| {
                    if (!view.isDeclared(target.symbol)) {
                        if (target.declaration.isNone() or @backingInt(target.declaration) >= ast.nodes.items.len) return error.InvalidCallsiteBinding;
                        skip_nodes.set(@backingInt(target.declaration));
                        continue;
                    }
                };
                var owned_dev_init: ?[]const u8 = null;
                defer if (owned_dev_init) |text| self.allocator.free(text);
                const name = if ((target.role == .tdz_helper or target.role == .keep_names_helper) and self.isCrossChunkConsumer(module_index, target.symbol.module.toU32())) selected_helper: {
                    try @import("../emission/runtime/runtime_callsite_targets.zig").validateTargetRole(self.graph, target);
                    if (!ib.symbol.eql(target.symbol.toRef()) or ib.local_role != .import_binding or !m.importBindingOwnsSource(ib, ast) or
                        (ib.local_symbol.isValid() and !ib.local_symbol.eql(local))) return error.InvalidCallsiteBinding;
                    const provider = self.graph.getModule(target.symbol.module) orelse return error.InvalidCallsiteTarget;
                    const known = if (target.role == .tdz_helper) self.graph.lexical_tdz_builtin else self.graph.legacy_name_builtin;
                    const helper = known orelse return error.InvalidCallsiteTarget;
                    if (helper.owner_token != target.owner or helper.module_index != target.symbol.module or helper.symbol_id != target.symbol.inner or helper.export_index >= provider.export_bindings.len or
                        !std.mem.eql(u8, ib.imported_name, provider.export_bindings[helper.export_index].exported_name)) return error.InvalidCallsiteBinding;
                    const published = self.getConsumerImportTarget(target.symbol.module.toU32(), ib.imported_name) orelse return error.MissingCallsiteImportDeclaration;
                    if (published.role != .binding) return error.InvalidCallsiteImportDeclaration;
                    break :selected_helper published.text;
                } else if (target.role == .readiness_all and self.graph.preserve_modules and
                    self.isCrossChunkConsumer(module_index, target.symbol.module.toU32()))
                selected_import: {
                    // The cross-chunk writer already published the actual local
                    // declaration. A provider's own minified name belongs to a
                    // different file and cannot name this consumer's binding.
                    try @import("../emission/runtime/runtime_callsite_targets.zig").validateTargetRole(self.graph, target);
                    const helper = self.graph.tla_readiness_all orelse return error.InvalidCallsiteTarget;
                    const provider = self.getModule(helper.module_index.toU32()) orelse return error.InvalidCallsiteTarget;
                    const provider_sem = provider.semantic orelse return error.InvalidCallsiteTarget;
                    if (helper.module_index != target.symbol.module or helper.symbol_id != target.symbol.inner or
                        helper.owner_token != target.owner or provider_sem.owner_token != target.owner or
                        helper.export_index >= provider.export_bindings.len or
                        ib.local_role != .import_binding or !m.importBindingOwnsSource(ib, ast) or
                        !ib.symbol.eql(target.symbol.toRef()) or
                        (ib.local_symbol.isValid() and !ib.local_symbol.eql(local))) return error.InvalidCallsiteBinding;
                    const public_binding = provider.export_bindings[helper.export_index];
                    if (provider.exportBindingSemanticIndex(public_binding) != @as(?u32, @backingInt(target.symbol.inner))) return error.InvalidCallsiteTarget;
                    const published = self.getConsumerImportTarget(helper.module_index.toU32(), public_binding.exported_name) orelse return error.MissingCallsiteImportDeclaration;
                    if (published.role != .binding) return error.InvalidCallsiteImportDeclaration;
                    break :selected_import published.text;
                } else if (target.role == .esm_init and self.useDevModuleRegistry()) dev_initializer: {
                    // This is an execution handle, not a snapshot of the
                    // initializer function: HMR can replace registry[id].fn.
                    const canonical = try self.callsiteTargetName(target);
                    const provider = self.graph.getModule(target.symbol.module) orelse return error.InvalidCallsiteTarget;
                    if (provider.wrap_kind != .esm) break :dev_initializer canonical;
                    if (provider.dev_id.len == 0 or !ib.symbol.eql(target.symbol.toRef()) or
                        ib.local_role != .import_binding or !m.importBindingOwnsSource(ib, ast) or
                        (ib.local_symbol.isValid() and !ib.local_symbol.eql(local))) return error.InvalidCallsiteBinding;
                    owned_dev_init = try provider.allocDevFunction(self.allocator, self.currentHmrRuntimeInternalNames());
                    break :dev_initializer owned_dev_init.?;
                } else try self.callsiteTargetName(target);
                try putOwnedRename(self, &renames, &owned_nested_renames, raw, name);
                if (target.declaration.isNone() or @backingInt(target.declaration) >= ast.nodes.items.len) return error.InvalidCallsiteBinding;
                skip_nodes.set(@backingInt(target.declaration));
                continue;
            }

            if (ib.import_record_index >= m.import_records.len) continue;
            var rec = m.import_records[ib.import_record_index];
            if (rec.callsite_lowered) continue;
            // The variable belongs to the import statement of this file, wherever the value comes from.
            const statement = ib;
            if (self.externalImport(m, ib)) |direct| {
                if (direct.several) |hub| {
                    if (!self.verbatim_module_syntax and isImportElided(m, &sem, statement)) continue;
                    const value = try @import("external_reexport.zig").readSeveral(self, hub, direct.binding.imported_name);
                    defer self.allocator.free(value);
                    if (m.wrap_kind != .esm) try preamble.write("var ");
                    try preamble.write(try importBindingNameFromMetadataIdentity(self, module_index, statement, m, &sem, &module_scope));
                    try preamble.write(" = ");
                    try preamble.write(value);
                    try preamble.write(";\n");
                    continue;
                }
                ib = direct.binding;
                rec = direct.record;
            }

            // Phase D elision: transformer 가 AST 에서 specifier 를 drop 하는 것과 대칭으로
            // linker 도 preamble 생성을 건너뛴다. verbatim_module_syntax=true 면 양쪽 모두 보존.
            if (!self.verbatim_module_syntax and isImportElided(m, &sem, statement)) continue;

            // resolve 미완료: external 또는 resolve 실패.
            if (rec.resolved.isNone()) {
                if (rec.is_lazy_resolved) continue;
                if (rec.kind.isEagerEvalDependency()) {
                    const preamble_name = if (ib.is_helper) blk: {
                        // Generated helpers can still need a require preamble
                        // after their cached SID goes stale. Resolve the exact
                        // source anchor into a local copy so output naming never
                        // trusts or repairs the stored ImportBinding.
                        var anchored_binding = ib;
                        const source_ref = m.checkedImportBindingSourceSymbol(ib) catch {
                            anchored_binding.local_symbol = .invalid;
                            break :blk importBindingName(self, module_index, anchored_binding, ib.local_name);
                        };
                        anchored_binding.local_symbol = source_ref;
                        const fallback = m.checkedImportBindingLocalName(anchored_binding) catch ib.local_name;
                        break :blk importBindingName(self, module_index, anchored_binding, fallback);
                    } else importBindingNameFromMetadataIdentity(self, module_index, statement, m, &sem, &module_scope) catch {
                        // The other imports stay as they are, but the output would read a variable
                        // that nothing declares.
                        const msg = try std.fmt.allocPrint(self.allocator, "internal error: the import \"{s}\" from \"{s}\" was lost", .{ ib.local_name, rec.specifier });
                        errdefer self.allocator.free(msg);
                        try pending_diags.append(self.allocator, .{
                            .code = .unresolved_import,
                            .severity = .@"error",
                            .message = msg,
                            .file_path = m.path,
                            .span = rec.span,
                            .step = .link,
                            .suggestion = null,
                        });
                        continue;
                    };
                    // A wrapped module declares the variable outside of its factory (esm_wrap).
                    const assigned = @import("wrapped_external.zig").isAssigned(m, rec, format);
                    const declare: []const u8 = if (assigned) "" else "var ";
                    const Mapped = struct { name: []const u8, remote: bool };
                    const mapped: ?Mapped = blk: {
                        if (try mappedExternalParam(self, format, rec, self.allocator)) |mp|
                            break :blk .{ .name = mp, .remote = false };
                        // PR-1/PR-2 (#3459): 정적 `import X from "remote/x"`
                        // 의 unresolved external 을 per-spec seam 글로벌
                        // (`__mf_remote_<san>`)로 합성 → mapped 경로 재사용
                        // (IIFE 에러 회피, GlobalEntry.lookup 무변경 =
                        // shared/일반 external 무회귀). spec 을 수집기에
                        // append(emitHostInit async preload-gate 가 그 spec
                        // 들을 __mfGuardedLoad 로 미리 로드 후 seam 글로벌
                        // 대입). remote=true → default import 는 ESM
                        // namespace 의 `.default`(아래).
                        if (format == .iife and rec.is_external) {
                            for (self.mf_remotes) |kv| {
                                if (federation.matchesRemoteSpec(rec.specifier, kv.key)) {
                                    if (self.mf_static_remotes) |c|
                                        try c.record(self.allocator, module_index, rec.specifier);
                                    break :blk .{
                                        .name = try federation.mfRemoteGlobalName(self.allocator, rec.specifier),
                                        .remote = true,
                                    };
                                }
                            }
                        }
                        break :blk null;
                    };
                    if (mapped) |mp| {
                        const param_name = mp.name;
                        defer self.allocator.free(param_name);
                        // IIFE/UMD/AMD: factory 매개변수에서 직접 참조. emitter 의 wrapper
                        // factory 시그니처와 동일 이름 (rollup `output.globals` 호환).
                        if (ib.kind == .namespace) {
                            // import * as NS → 네임스페이스 객체 전체(UMD 글로벌 ≅
                            // remote loadRemote ns). 동일 이름이면 재선언 생략.
                            if (!std.mem.eql(u8, preamble_name, param_name)) {
                                try preamble.write(declare);
                                try preamble.write(preamble_name);
                                try preamble.writeAssign();
                                try preamble.write(param_name);
                                try preamble.writeEnd();
                            }
                        } else if (ib.importsDefault()) {
                            if (mp.remote) {
                                // remote seam: loadRemote 결과는 ESM namespace
                                // → default = `.default`(동적경로 `m.default`
                                // 와 일관). 이름이 seam 글로벌과 항상 달라
                                // self-assign 가드 불필요.
                                try preamble.write(declare);
                                try preamble.write(preamble_name);
                                try preamble.writeAssign();
                                try preamble.write(param_name);
                                try preamble.write(".default");
                                try preamble.writeEnd();
                            } else if (!std.mem.eql(u8, preamble_name, param_name)) {
                                // import X → UMD: 글로벌 자체가 default. 동일
                                // 이름이면 self-assign 생략(기존 동작 보존).
                                try preamble.write(declare);
                                try preamble.write(preamble_name);
                                try preamble.writeAssign();
                                try preamble.write(param_name);
                                try preamble.writeEnd();
                            }
                        } else {
                            // import { useState } → var useState = React.useState
                            try preamble.write(declare);
                            try preamble.write(preamble_name);
                            try preamble.writeAssign();
                            try preamble.write(param_name);
                            try preamble.write(".");
                            try preamble.write(ib.imported_name);
                            try preamble.writeEnd();
                        }
                    } else if (format == .iife and !ib.is_helper) {
                        // #1791 IIFE: 매핑 안 된 unresolved external 은 의미 자체가 성립 안 함
                        // (factory 스코프에 require 없음, top-level import 도 불가).
                        // #1824: --globals 로 매핑된 external 은 위 `is_iife_mapped` 브랜치에서 처리됨.
                        // build-time 에러로 pending_diagnostics 에 쌓고 emitter 가 flush.
                        // specifier 단위로 dedupe — 같은 spec 의 binding 여러 개에 대해 한 번만.
                        try reportUnreachableExternal(self, m, rec, &iife_diag_seen, &pending_diags);
                    } else if (format == .esm and rec.is_external) {
                        // #1962 ESM external: chunk top 의 ESM `import` 구문이 binding 을
                        // 제공하므로 모듈 preamble 에 require() 를 두지 않는다.
                        // - emitter 의 `external_imports.emitChunkExternalImports` 가 dedup 후 emit.
                        // - codegen 은 import_declaration 노드를 skip (skip_imports=true).
                        // - canonical rename 은 emitter 측에서 동일 ImportBinding 을 보고 적용.
                    } else {
                        // CJS / 그 외: require() preamble 생성.
                        const interop = if (@import("external_default.zig").importNeedsInterop(self, ib, &rec)) cjsInteropMode(self, m) else null;
                        // Every use reads the module, whose values can change (`import_pkg.name`).
                        if (format == .cjs and rec.is_external and !ib.is_helper and ib.kind != .namespace and (interop != null or !ib.importsDefault())) {
                            const symbol = importBindingLocalSemanticIndex(self, statement, m, &sem, &module_scope, module_index) orelse return error.InvalidImportLocalSymbol;
                            // The variable of a default import holds the module, and so do those of a wrapped file.
                            const own = interop != null or assigned;
                            const variable = if (own) preamble_name else self.externalNamespace(rec.externalName()) orelse return error.InvalidImportLocalSymbol;
                            const access = try preamble_writer.allocMemberAccess(self.allocator, ib.imported_name);
                            defer self.allocator.free(access);
                            const value = try std.mem.concat(self.allocator, u8, &.{ variable, access });
                            defer self.allocator.free(value);
                            if (own or !(try required_externals.getOrPut(self.allocator, rec.externalName())).found_existing) {
                                if (assigned)
                                    try preamble.writeUnresolvedRequireAssignOnly(variable, rec.externalName(), ib.imported_name, true, interop)
                                else
                                    try preamble.writeUnresolvedRequire(variable, rec.externalName(), ib.imported_name, true, interop);
                            }
                            try putOwnedRename(self, &renames, &owned_nested_renames, symbol, value);
                            try member_imports.put(self.allocator, symbol, {});
                        } else if (assigned and ib.kind == .namespace and interop == null) {
                            try preamble.writeUnresolvedNamespace(preamble_name, rec.externalName());
                        } else if (assigned) {
                            try preamble.writeUnresolvedRequireAssignOnly(preamble_name, rec.externalName(), ib.imported_name, ib.kind == .namespace, interop);
                        } else {
                            try preamble.writeUnresolvedRequire(preamble_name, rec.externalName(), ib.imported_name, ib.kind == .namespace, interop);
                        }
                    }
                }
                continue;
            }

            var canonical_mod = @backingInt(rec.resolved);

            // (#3975) namespace import 가 pure-CJS-star ESM(단일 `export * from <CJS>`,
            // 자체 export 없음)을 가리키면 underlying CJS 로 redirect → 아래 CJS-interop
            // preamble 경로(`var ns = __toESM(require())`, per-module = CJS region 후, 올바른
            // ordering)로 처리. 정적 ns-object 경로는 shared-ns preamble 이 CJS wrapper 정의
            // *전* emit 돼 `require_x is not a function` 이 됐다(직접 import * as ns from cjs 와 동형화).
            if (ib.kind == .namespace and !@import("star_sources.zig").seesExactNames(ib)) {
                if (pureCjsStarTarget(self, canonical_mod)) |cjs_idx| canonical_mod = cjs_idx;
            }

            // __esm 모듈에서 CJS 타겟: body의 require_rewrites가
            // 할당문 + init 호출을 처리하므로 preamble 생성 skip.
            // __esm → __esm은 자기 자신이어도 live binding (preamble init + canonical rename) 사용.
            // 단, synthetic binding(JSX runtime 등)은 AST body에 require()가 없으므로 skip하지 않음.
            //
            // ESM-wrapped 모듈에서 CJS target을 import하는 경우:
            // named import는 `require_xxx().name` 직접 참조로 치환해 top-level
            // binding을 만들지 않는다. default/namespace는 interop 값 자체가 필요하므로
            // outer var를 선언하고 init preamble에서 할당한다.
            const is_helper_binding = ib.is_helper;
            const canonical_m_opt = self.getModule(canonical_mod);

            // (#4120) cross-chunk CJS-interop 소비 억제: 이 바인딩의 *resolved canonical* 이 CJS
            // 모듈이고 그게 소비자와 *다른 청크* 에 있으며, provider 가 그 멤버를 전역명으로
            // materialize+export(cross_chunk_global_names) 하면, 소비자는 per-importer interop
            // preamble(`var x = __toESM(require_X())…`) 대신 일반 cross-chunk import 로 받는다.
            // require_X 는 provider 청크에만 있어 여기서 preamble 을 내면 (a) require_X 미정의
            // (b) cross-chunk import 와 동명 중복선언이 된다. local 심볼만 전역명으로 rename(cross-
            // chunk import 바인딩명과 일치)하고 skip.
            // (#4494) canonical 해석은 `cjsCanonicalForBinding` 으로 통합 — re-export 포워딩(resolved
            // binding 존재)뿐 아니라 **직접 CJS import**(resolved binding 없음, import_record 가 곧
            // canonical)까지 커버한다. 예전엔 rb 만 봐서 직접 import 는 게이트가 발화하지 않았고,
            // 소비자가 preamble 을 그대로 내 provider 청크의 require 썽크를 참조했다(#4494).
            // chunk.zig 의 cross-chunk 심볼 등록과 **같은 판정 함수**를 써야 lockstep 이 유지된다.
            // (#4510) namespace(`import * as ns from './x.cjs'`)도 같은 기계로 처리한다 — CJS ns 는
            // 정적 멤버 해석이 불가능해 `var ns = __toESM(require_X())` preamble 로 만들어지는데,
            // require_X 는 provider 청크에만 있어 cross-chunk 소비 시 ReferenceError 였다. canonical
            // 은 `cjsNamespaceCanonical`(키 = "*"), 나머지 흐름(전역명 rename + preamble 억제)은
            // default/named 와 완전히 동일. ESM ns 는 여기 해당 없음(별도 ns 합성 경로).
            if (!is_helper_binding) {
                const canon_opt = if (ib.kind == .namespace)
                    self.cjsNamespaceCanonical(m, ib)
                else
                    self.cjsCanonicalForBinding(module_index, m, ib);
                if (canon_opt) |canon| {
                    const canon_mi = @backingInt(canon.module_index);
                    if (self.isCrossChunkConsumer(module_index, canon_mi)) {
                        if (self.getCrossChunkGlobalName(canon_mi, canon.export_name)) |g| {
                            if (importBindingLocalSemanticIndex(self, ib, m, &sem, &module_scope, module_index)) |sym_idx| {
                                try putOwnedRename(self, &renames, &owned_nested_renames, sym_idx, g);
                            }
                            continue;
                        }
                    }
                }
            }

            if (!is_helper_binding and m.wrap_kind == .esm and canonical_m_opt != null and canonical_m_opt.?.wrap_kind == .cjs) {
                const req_var = try getOrCreateCjsRequireRef(self, &cjs_var_cache, @intCast(canonical_mod));
                if (ib.kind == .named and
                    !std.mem.eql(u8, ib.imported_name, "default") and
                    !isMetroNonInlinedRequireSpecifier(rec.specifier))
                {
                    if (importBindingLocalSemanticIndex(self, ib, m, &sem, &module_scope, module_index)) |sym_idx| {
                        // (#4510) 비-식별자 멤버명(`import { 'foo-bar' as x }`)은 점 접근이
                        // 문법 오류 → `require_x()["foo-bar"]` computed 접근. 두 형태 모두
                        // `isImportExpressionRename` 이 인식해야 codegen 이 import 선언을 skip 한다.
                        const access = try preamble_writer.allocMemberAccess(self.allocator, ib.imported_name);
                        defer self.allocator.free(access);
                        const direct_access = try std.fmt.allocPrint(self.allocator, "{s}(){s}", .{ req_var, access });
                        errdefer self.allocator.free(direct_access);
                        try owned_nested_renames.append(self.allocator, direct_access);
                        try renames.put(self.allocator, sym_idx, direct_access);
                    }
                } else {
                    const interop_mode = cjsInteropMode(self, m);
                    const preamble_name = try importBindingNameFromMetadataIdentity(
                        self,
                        module_index,
                        ib,
                        m,
                        &sem,
                        &module_scope,
                    );
                    const hoisted_name = try self.allocator.dupe(u8, preamble_name);
                    errdefer self.allocator.free(hoisted_name);
                    try ns_var_list.append(self.allocator, hoisted_name);
                    if (ib.importsDefault() and m.canUseDirectCjsDefaultImport(canonical_m_opt.?)) {
                        try preamble.writeCjsDirectDefault(preamble_name, req_var, true);
                    } else {
                        try preamble.writeCjsImportAssignOnly(preamble_name, ib.imported_name, req_var, ib.kind == .namespace, interop_mode);
                    }

                    if (importBindingLocalSemanticIndex(self, ib, m, &sem, &module_scope, module_index)) |sym_idx| {
                        try putOwnedRename(self, &renames, &owned_nested_renames, sym_idx, preamble_name);
                    }
                }
                continue;
            }

            // CJS 모듈에서 import하는 경우: preamble에서 require_xxx() 호출 생성
            if (canonical_m_opt != null and canonical_m_opt.?.wrap_kind == .cjs) {
                // Tree-shake 가 target 을 번들에서 제외했으면 `__commonJS` wrapper 자체가
                // emit 되지 않아 `require_xxx is not defined` ReferenceError 가 난다.
                // namespace import (`import * as undici`) 의 모든 소비자가 다른 export 의
                // tree-shake 로 사라진 케이스 (cheerio 회귀 #2051) 에서 발생하므로 preamble
                // 도 같이 drop 한다. `tree_shaker_active` 가 false (linker 단독 unit test)
                // 면 `is_included` 비트가 신뢰할 수 없으므로 가드를 적용하지 않는다.
                if (self.tree_shaker_active and !canonical_m_opt.?.is_included) continue;
                const preamble_name = try importBindingNameFromMetadataIdentity(
                    self,
                    module_index,
                    ib,
                    m,
                    &sem,
                    &module_scope,
                );
                const req_var = try getOrCreateCjsRequireRef(self, &cjs_var_cache, @intCast(canonical_mod));
                if (!self.isInteropImportLive(m, ib)) {
                    // The source's evaluation remains observable even though
                    // its namespace/default value is unused.
                    if (!cjs_static_init_set.contains(@intCast(canonical_mod))) {
                        try cjs_static_init_set.put(self.allocator, @intCast(canonical_mod), {});
                        try preamble.write(req_var);
                        try preamble.write("()");
                        try preamble.writeEnd();
                    }
                    continue;
                }
                if (self.shared_cjs_imports.isReader(m, ib)) continue;
                const interop_mode = cjsInteropMode(self, m);
                // ESM-wrapped + helper binding: top-level 에 이미 var 선언됨 (esm_wrap) → 할당만
                if (is_helper_binding and m.wrap_kind == .esm) {
                    if (ib.importsDefault() and m.canUseDirectCjsDefaultImport(canonical_m_opt.?)) {
                        try preamble.writeCjsDirectDefault(preamble_name, req_var, true);
                    } else {
                        try preamble.writeCjsImportAssignOnly(preamble_name, ib.imported_name, req_var, ib.kind == .namespace, interop_mode);
                    }
                } else {
                    if (ib.importsDefault() and m.canUseDirectCjsDefaultImport(canonical_m_opt.?)) {
                        try preamble.writeCjsDirectDefault(preamble_name, req_var, false);
                    } else {
                        try preamble.writeCjsImport(preamble_name, ib.imported_name, req_var, ib.kind == .namespace, interop_mode);
                    }
                }
                continue;
            }

            // resolveImports()에서 이미 해결한 바인딩을 조회하거나, 직접 해결
            const resolved = self.getResolvedBinding(module_index, ib.local_span);

            // __esm 래핑 모듈에서 import: init_xxx() 호출을 preamble에 추가.
            // 호이스팅된 함수는 top-level에 있으므로 rename으로 참조 가능.
            // init 호출은 모듈당 1회만 (중복 방지는 esm_init_set으로).
            // `entry_error_guard` 활성 시 wrap. TLA 는 await 가 lambda 안에 못 들어가서 제외.
            var lazy_esm_import = false;
            var lazy_esm_import_mod: ?*const Module = null;
            if (canonical_m_opt != null and canonical_m_opt.?.wrap_kind == .esm) {
                // CJS path 와 동일하게 tree-shake 결과 반영 (#2398). `sideEffects: false`
                // 인 .esm wrap 모듈이 unused 로 drop 되면 `init_xxx is not defined` 가
                // 나므로 preamble 도 함께 생략. `tree_shaker_active=false` 인 단위 테스트
                // 환경에서는 is_included bit 가 신뢰 불가라 가드 미적용 (line 408 동일 정책).
                if (self.tree_shaker_active and !canonical_m_opt.?.is_included) continue;
                const target_mod = canonical_m_opt.?;
                // RN inlineRequires 정책: named import 만 `(__zntc_modules[...].
                // fn(), name)` 위치로 lazy 화하고 default / namespace import 는
                // eager require 로 유지한다.
                //
                // Metro 자체의 `inline-requires` Babel plugin 은 default 포함
                // 모든 import 를 `require()` access 로 inline 화한다. Metro 가 그렇게
                // 해도 안전한 이유는 모듈별 side-effect-free 여부를 transformer 단계
                // 에서 분석하기 때문이고 — ZNTC 는 그 정적 안전성 분석을 (아직) 갖고
                // 있지 않다. 그래서 보수적으로 default 만 eager 유지: top-level
                // provider 등록을 하는 모듈 (예: RNFirebase Firestore) 의 부작용이
                // lazy 화로 누락되어 Metro 와 다른 초기화 순서가 되는 것을 차단.
                var value_init_mod = target_mod;
                var value_init_mod_idx = canonical_mod;
                var import_is_namespace_export = false;
                if (resolved) |rb| {
                    const rb_idx = @backingInt(rb.canonical.module_index);
                    if (self.graph.getModule(rb.canonical.module_index)) |rb_mod| {
                        if (rb_idx != canonical_mod and rb_mod.wrap_kind == .esm) {
                            value_init_mod = rb_mod;
                            value_init_mod_idx = @intCast(rb_idx);
                        }
                        import_is_namespace_export = canonicalNamespaceValue(self, rb_mod, rb.canonical.export_name);
                    }
                }
                if (self.tree_shaker_active and !value_init_mod.is_included) continue;

                // #3664 P2: synthetic_named_exports 바인딩은 eager `{target}.{member}` 치환이라
                // lazy(inline-requires) 대상이 아니다. lazy 로 두면 아래 appendEsmInitCall 이 스킵돼
                // target(default) export 가 init_xxx() 호출 전에 참조됨 → 미초기화 ReferenceError
                // (code-review max 적발: RN/Metro inline_requires + esm-wrapped sideEffects:false).
                const is_synthetic_binding = if (resolved) |rb| rb.canonical.synthetic_member != null else false;
                // A prior lowering can inline an import completely while the scanner's
                // ImportBinding row remains for this metadata pass. With no live local
                // SymbolId, only the scanner-captured spelling remains available here.
                const import_local_name = if (ib.local_symbol.isValid())
                    (m.checkedImportBindingIdentity(ib) catch return error.InvalidImportLocalSymbol).name
                else
                    ib.local_name;
                lazy_esm_import = self.inline_requires and classicLazyEligible(self, m, ib, rec, target_mod, value_init_mod, import_is_namespace_export, is_synthetic_binding, (try exported_locals.get(self.allocator, m)).contains(import_local_name));
                if (lazy_esm_import) {
                    lazy_esm_import_mod = value_init_mod;
                }
                if (!lazy_esm_import and !ib.guarded_eager_init_lowered and !esm_init_set.contains(@intCast(canonical_mod))) {
                    try esm_init_set.put(self.allocator, @intCast(canonical_mod), {});
                    try appendEsmInitCall(self, &preamble, target_mod, m);
                }
                if (!lazy_esm_import and !ib.guarded_eager_init_lowered and value_init_mod_idx != canonical_mod and !esm_init_set.contains(@intCast(value_init_mod_idx))) {
                    try esm_init_set.put(self.allocator, @intCast(value_init_mod_idx), {});
                    try appendEsmInitCall(self, &preamble, value_init_mod, m);
                }
                // import binding은 아래의 rename 경로로 처리 (continue하지 않음)
            }

            // (#4532 증상3) 직접 import 대상(canonical_m_opt)이 **배럴**(non-wrap)이라 위 ESM 게이트를
            // 못 탔지만, re-export 체인 끝(resolved.canonical)이 **ESM-wrap** 이면 그 wrap dep 의 init_X()
            // 를 소비자 preamble 에 주입한다. 안 하면 forwarding 썽크(`let X; const init_X = ...`)가 호출
            // 안 돼 소비자가 undefined X 를 참조(`X is not a function`) — 배럴이 wrap dep 을 re-export 하는
            // 흔한 위상. canon 이 wrap 인 케이스는 위 블록이 이미 처리하므로 여기선 non-wrap 만.
            // 배럴이 출력에 없으면 여기 말고는 그 모듈을 실행하는 곳이 없다. 다른 청크의 init_X 는
            // `addCrossChunkSymbol` 이 이름과 함께 가져온다. dev 는 레지스트리에서 읽을 때 실행한다.
            if (!self.dev_mode and !ib.guarded_eager_init_lowered and
                !(canonical_m_opt != null and canonical_m_opt.?.wrap_kind == .esm))
            {
                if (resolved) |rb| {
                    const rb_idx: u32 = @intCast(@backingInt(rb.canonical.module_index));
                    if (rb_idx != canonical_mod) {
                        if (self.graph.getModule(rb.canonical.module_index)) |rw| {
                            if (rw.wrap_kind == .esm and !(self.tree_shaker_active and !rw.is_included) and
                                !esm_init_set.contains(rb_idx))
                            {
                                try esm_init_set.put(self.allocator, rb_idx, {});
                                try appendEsmInitCall(self, &preamble, rw, m);
                            }
                        }
                    }
                }
            }

            if (ib.local_role == .materialized_const) continue;

            // namespace import: esbuild 방식 — ns.prop → canonical_name 직접 치환.
            // __esm 타겟도 동일: rolldown 방식으로 변수가 래퍼 밖에 호이스팅되므로
            // canonical name으로 직접 치환 가능. exports_xxx rename은 변수 덮어쓰기 버그 유발.
            if (ib.kind == .namespace) {
                const ns_sym_id = importBindingLocalSemanticIndex(self, ib, m, &sem, &module_scope, module_index) orelse continue;
                const local_name = if (ib.local_symbol.isValid())
                    m.importBindingLocalName(ib)
                else
                    m.symbolName(@fromBackingInt(ns_sym_id)) orelse continue;
                if (try @import("../symbol/binding_scanner.zig").eagerNamespaceSymbol(self.graph, m, ib)) |namespace| {
                    const owner = self.graph.getModule(namespace.module) orelse return error.MissingWrapperSymbol;
                    const value = owner.getExportsName(null) orelse return error.MissingWrapperSymbol;
                    try putOwnedRename(self, &renames, &owned_nested_renames, ns_sym_id, value);
                    try settled_namespaces.put(self.allocator, @intCast(ib.import_record_index), {});
                    continue;
                }

                // (#3975) target 이 CJS 를 export*/export*-as 로 재노출하면(혼합·다중·inner),
                // 정적 ns-object 가 CJS 동적 멤버를 못 담는다. per-module preamble(CJS region
                // 후, 올바른 ordering)에 `var ns = <ESM-local getters>;` + 각 CJS star 마다
                // `__copyProps(ns, require_cjs())` 를 emit 해 런타임 구성한다. pure-single 케이스는
                // 위 pureCjsStarTarget redirect 가 이미 처리하므로 여기 도달하지 않는다.
                // dev_mode 는 별도 dev-metadata 경로(buildDevMetadata)가 namespace 를
                // 처리하므로 여기서 중복 emit 하지 않는다 — 그쪽에 CJS-star copyProps 추가.
                const cjs_star_target = self.getModule(canonical_mod);
                const target_included = if (cjs_star_target) |cm| cm.is_included else true;
                const has_cjs_star = namespaceHasCjsStar(self, canonical_mod) and !(self.tree_shaker_active and !target_included);
                if (!self.dev_mode and ((has_cjs_star and @import("star_sources.zig").seesExactNames(ib)) or
                    try @import("external_reexport.zig").namespaceNeedsCopies(self, ib, rec.resolved)))
                {
                    const preamble_name = importBindingName(self, module_index, ib, local_name);
                    const obj = try self.buildNamespaceInlineObject(module_index, @intCast(canonical_mod), 0);
                    defer self.allocator.free(obj);
                    try preamble.writeNamespaceObject(preamble_name, obj, m.wrap_kind == .esm);
                    const sources = try @import("star_sources.zig").collect(self.allocator, self, cjs_star_target.?);
                    defer self.allocator.free(sources);
                    const copies = try @import("../emission/entry_exports.zig").emitStarCopies(self.allocator, self, sources, preamble_name, false);
                    defer self.allocator.free(copies);
                    try preamble.write(copies);
                    try settled_namespaces.put(self.allocator, @intCast(ib.import_record_index), {});
                    const hoisted = try self.allocator.dupe(u8, preamble_name);
                    errdefer self.allocator.free(hoisted);
                    try ns_var_list.append(self.allocator, hoisted);
                    try putOwnedRename(self, &renames, &owned_nested_renames, ns_sym_id, preamble_name);
                    continue;
                }
                if (!self.dev_mode and has_cjs_star) {
                    const preamble_name = importBindingName(self, module_index, ib, local_name);
                    // ESM-local getter 객체 (CJS plain-star 멤버는 부재, inner-CJS 는 __toESM).
                    // emitter = 이 모듈(자기 self-preamble 로 들어감) → getter 이름이 이 청크 기준.
                    const obj = try self.buildNamespaceInlineObject(module_index, @intCast(canonical_mod), 0);
                    defer self.allocator.free(obj);
                    // A wrapped module declares the variable outside of its factory.
                    try preamble.writeNamespaceObject(preamble_name, obj, m.wrap_kind == .esm);
                    // 각 `export * from <CJS>` 의 동적 멤버를 런타임 복사.
                    const cm = cjs_star_target.?;
                    for (cm.export_bindings) |eb| {
                        if (!(eb.kind.isReExportAll() and std.mem.eql(u8, eb.exported_name, "*"))) continue;
                        const rec_idx = eb.import_record_index orelse continue;
                        if (rec_idx >= cm.import_records.len) continue;
                        const src = cm.import_records[rec_idx].resolved;
                        if (src.isNone()) continue;
                        const sm = self.graph.getModule(src) orelse continue;
                        if (sm.wrap_kind != .cjs) continue;
                        if (self.tree_shaker_active and !sm.is_included) continue;
                        const req_var = try getOrCreateCjsRequireRef(self, &cjs_var_cache, src.toU32());
                        try preamble.writeNamespaceCopyProps(preamble_name, req_var);
                    }
                    try settled_namespaces.put(self.allocator, @intCast(ib.import_record_index), {});
                    const hoisted = try self.allocator.dupe(u8, preamble_name);
                    errdefer self.allocator.free(hoisted);
                    try ns_var_list.append(self.allocator, hoisted);
                    try putOwnedRename(self, &renames, &owned_nested_renames, ns_sym_id, preamble_name);
                    continue;
                }

                if (canonical_m_opt != null and !self.graph.preserve_modules and self.exportsAreNamespace(@intCast(canonical_mod))) {
                    const namespace_owner = canonical_m_opt.?;
                    const namespace = try namespace_owner.esmNamespaceSymbol();
                    const reference = try namespace_owner.esmWrapperName(namespace, &self.rename_table);
                    try putOwnedRename(self, &renames, &owned_nested_renames, ns_sym_id, reference);
                    try settled_namespaces.put(self.allocator, @intCast(ib.import_record_index), {});
                    continue;
                }

                if (canonical_m_opt) |owner| if (self.readsThroughDevExports(owner)) {
                    const reference = try self.allocDevExports(owner);
                    defer self.allocator.free(reference);
                    try putOwnedRename(self, &renames, &owned_nested_renames, ns_sym_id, reference);
                    continue;
                };

                const effective_syms = override_symbol_ids orelse sem.symbol_ids;

                // esbuild 방식: ns.prop → 직접 치환, ns 값 사용 → 변수 선언 + 참조.
                // export { ns } 패턴은 다른 모듈이 그 namespace 를 *transitively
                // value 로 사용* 할 때만 inline 객체 필요. tree-shake 가 import
                // 안 하면 그 X_ns 는 dead — linker.isNamespaceExportConsumed 로
                // cross-module 사용 여부 확인 (effect 의 60 X_ns 중 34 dead 케이스).
                // shadow 충돌은 registerNamespaceRewrites 가 자체 감지해 ns_inline_list 활성화.
                const only_passed_on = !passesOnObject(self, module_index, @intCast(canonical_mod)) and onlyExported(self, m, &sem, ns_sym_id);
                const is_read = !only_passed_on and outputReadsNamespace(self, module_index, ns_sym_id, local_name);
                const force_inline = !only_passed_on and nsForceInline(self, ast, effective_syms, ns_sym_id, module_index, local_name, @intCast(canonical_mod));
                const inline_name = try self.registerNamespaceRewrites(
                    &ns_rewrite_list,
                    &ns_inline_list,
                    &owned_nested_renames,
                    &ns_target_to_var,
                    &nested_bindings_cache,
                    holder_reservations,
                    force_inline,
                    false,
                    if (is_read) try namesInOutput(self, m, ib, &names_read) else &.{},
                    module_index,
                    ns_sym_id,
                    @intCast(canonical_mod),
                    ib,
                );
                if (inline_name) |name| {
                    try putOwnedRename(self, &renames, &owned_nested_renames, ns_sym_id, name);
                    if (self.ns_preamble_chunked and self.readsNamespaceObject(module_index, @intCast(canonical_mod)))
                        try shared_namespaces.put(self.allocator, @intCast(canonical_mod), {});
                }
                if (inline_name != null or !(try exported_locals.get(self.allocator, m)).contains(local_name))
                    try settled_namespaces.put(self.allocator, @intCast(ib.import_record_index), {});
                continue;
            }

            // 롤다운 shimMissingExports 호환: 소스 모듈에 해당 export가 없으면
            // strict mode ReferenceError 대신 undefined를 반환하도록 shim 생성.
            if (resolved == null and self.shim_missing_exports) {
                const shim_name = try importBindingNameFromMetadataIdentity(
                    self,
                    module_index,
                    ib,
                    m,
                    &sem,
                    &module_scope,
                );
                try preamble.write("var ");
                try preamble.write(shim_name);
                try preamble.writeAssign();
                try preamble.write("void 0");
                try preamble.writeEnd();
                continue;
            }

            // re-export → CJS 패턴: canonical이 CJS 모듈을 가리키면
            // rename 대신 CJS preamble을 생성한다.
            // canonical.export_name을 사용하여 re-export 체인을 올바르게 추적:
            // import fn from './reexport' (default) → reexport: import { x } from 'cjs'; export default x
            // → canonical = { cjs, "x" } → req_cjs().x (not .default)
            if (resolved) |rb| {
                const cjs_mod: u32 = @intCast(@backingInt(rb.canonical.module_index));
                const cjs_mod_opt = self.graph.getModule(rb.canonical.module_index);
                if (cjs_mod_opt != null and cjs_mod_opt.?.wrap_kind == .cjs) {
                    if (self.shared_cjs_imports.isReader(m, ib)) continue;
                    const preamble_name = try importBindingNameFromMetadataIdentity(
                        self,
                        module_index,
                        ib,
                        m,
                        &sem,
                        &module_scope,
                    );
                    const req_var = try getOrCreateCjsRequireRef(self, &cjs_var_cache, cjs_mod);
                    // re-export 체인은 **소비자**가 아니라 CJS 를 직접 import 한 모듈이
                    // interop 을 정한다 (#4659 파생). 위 직접-import 분기와 달리 여기 `m` 은
                    // 체인 끝의 소비자라, 그대로 쓰면 중간 모듈의 형식이 무시된다.
                    // 체인 탐색 출발점 = 소비자가 직접 import 한 모듈(배럴/패키지 entry).
                    const chain_start: ?ModuleIndex = blk: {
                        if (ib.import_record_index >= m.import_records.len) break :blk null;
                        const r = m.import_records[ib.import_record_index].resolved;
                        break :blk if (r.isNone()) null else r;
                    };
                    const interop_mode2: types.Interop = if (self.reexportCjsInteropIsNode(
                        cjs_mod_opt.?,
                        cjs_mod,
                        m,
                        chain_start orelse @as(ModuleIndex, @fromBackingInt(@intCast(module_index))),
                        ib.imported_name,
                    )) .node else .babel;
                    const effective_name = rb.canonical.export_name;
                    // Functions of a wrapped module stand outside of its factory, so the variable does, too.
                    const assign_only = m.wrap_kind == .esm;
                    if (assign_only and !is_helper_binding) {
                        const hoisted_name = try self.allocator.dupe(u8, preamble_name);
                        errdefer self.allocator.free(hoisted_name);
                        try ns_var_list.append(self.allocator, hoisted_name);
                        if (importBindingLocalSemanticIndex(self, ib, m, &sem, &module_scope, module_index)) |sym_idx| {
                            try putOwnedRename(self, &renames, &owned_nested_renames, sym_idx, preamble_name);
                        }
                    }
                    if (std.mem.eql(u8, effective_name, "default") and m.canUseDirectCjsDefaultImport(cjs_mod_opt.?)) {
                        try preamble.writeCjsDirectDefault(preamble_name, req_var, assign_only);
                    } else {
                        try preamble.writeCjsImportInner(preamble_name, effective_name, req_var, false, interop_mode2, assign_only);
                    }
                    continue;
                }
            }

            // A read through an object instead of a variable.
            var live_target: ?[]const u8 = null;
            defer if (live_target) |value| self.allocator.free(value);
            if (resolved) |rb| if (self.graph.getModule(rb.canonical.module_index)) |owner| {
                if (rb.canonical.module_index.toU32() != module_index and self.readsThroughDevExports(owner))
                    live_target = try self.allocDevExportRead(owner, rb.canonical);
            };

            var ns_inline_target_name: ?[]const u8 = null;
            const target_name = if (live_target) |live| live else blk: {
                if (resolved) |rb| {
                    const local = self.resolveToLocalName(rb.canonical) orelse continue;
                    // namespace re-export 감지: export * as X → local_name == exported_name
                    // 이 경우 소스 모듈의 namespace 객체 preamble을 importer에 생성
                    if (self.graph.getModule(rb.canonical.module_index)) |cmod_ptr| {
                        for (cmod_ptr.export_bindings) |eb| {
                            if (eb.kind.isReExportAll() and
                                std.mem.eql(u8, eb.exported_name, rb.canonical.export_name) and
                                !std.mem.eql(u8, eb.exported_name, "*"))
                            {
                                // namespace re-export: ns_member_rewrites + 인라인 객체 등록
                                if (eb.import_record_index) |rec_idx| {
                                    if (rec_idx < cmod_ptr.import_records.len) {
                                        const src = cmod_ptr.import_records[rec_idx].resolved;
                                        if (!src.isNone()) {
                                            const import_sym_id = importBindingLocalSemanticIndex(self, ib, m, &sem, &module_scope, module_index) orelse break :blk ib.imported_name;
                                            const inline_name = try self.registerNamespaceRewrites(
                                                &ns_rewrite_list,
                                                &ns_inline_list,
                                                &owned_nested_renames,
                                                &ns_target_to_var,
                                                &nested_bindings_cache,
                                                holder_reservations,
                                                nsForceInline(self, ast, override_symbol_ids orelse sem.symbol_ids, @intCast(import_sym_id), module_index, ib.local_name, @backingInt(src)),
                                                true,
                                                if (outputReadsNamespace(self, module_index, @intCast(import_sym_id), ib.local_name)) try namesInOutput(self, m, ib, &names_read) else &.{},
                                                module_index,
                                                @intCast(import_sym_id),
                                                @backingInt(src),
                                                ib,
                                            );
                                            ns_inline_target_name = inline_name;
                                            break :blk inline_name orelse ib.local_name;
                                        }
                                    }
                                }
                            }
                        }
                    }
                    // canonical의 export local_name이 namespace import인 경우 → 인라인 객체
                    const cmod2: u32 = @intCast(@backingInt(rb.canonical.module_index));
                    const export_local = self.getExportLocalName(cmod2, rb.canonical.export_name) orelse rb.canonical.export_name;
                    if (self.graph.getModule(rb.canonical.module_index)) |cmod2_ptr| {
                        for (cmod2_ptr.import_bindings) |cib| {
                            if (cib.kind == .namespace and std.mem.eql(u8, cib.local_name, export_local)) {
                                // namespace import → 인라인 객체로 처리
                                const imp_sym = importBindingLocalSemanticIndex(self, ib, m, &sem, &module_scope, module_index) orelse break;
                                if (cib.import_record_index >= cmod2_ptr.import_records.len) break;
                                // The namespace of a package outside the bundle is the provider's
                                // own import; there are no exports to build an object from.
                                const ns_target = cmod2_ptr.import_records[cib.import_record_index].resolved;
                                if (ns_target.isNone()) break;
                                const ns_target_mod = @backingInt(ns_target);
                                const inline_name = try self.registerNamespaceRewrites(
                                    &ns_rewrite_list,
                                    &ns_inline_list,
                                    &owned_nested_renames,
                                    &ns_target_to_var,
                                    &nested_bindings_cache,
                                    holder_reservations,
                                    nsForceInline(self, ast, override_symbol_ids orelse sem.symbol_ids, @intCast(imp_sym), module_index, ib.local_name, @intCast(ns_target_mod)),
                                    true,
                                    if (outputReadsNamespace(self, module_index, @intCast(imp_sym), ib.local_name)) try namesInOutput(self, m, ib, &names_read) else &.{},
                                    module_index,
                                    @intCast(imp_sym),
                                    @intCast(ns_target_mod),
                                    ib,
                                );
                                ns_inline_target_name = inline_name;
                                break :blk inline_name orelse ib.local_name;
                            }
                        }
                    }
                    break :blk local;
                }
                break :blk ib.imported_name;
            };

            // import binding → target module의 canonical name으로 rename.
            // scope hoisting 후 import가 제거되므로, 같은 이름이라도
            // 항상 renames에 등록하여 codegen이 target 변수를 참조하도록 함.
            // 중첩 스코프 충돌은 resolveNestedShadowConflicts에서 이미 처리됨.
            // 방어 — target_name 이 use-after-free 로 0xAA / 0 등 invalid byte 로
            // 채워졌으면 rename 스킵 (#2429).
            // #4101 cross-chunk 전역 일관 네이밍 — 이 바인딩이 cross-chunk 심볼로 해석되고
            // 전역 이름이 있으면(같은 이름 다른 모듈 `v`/`v$1` 구분) per-chunk target_name 대신
            // 전역명을 본문 참조로 쓴다. synth_member/lazy_esm(특수 표현)은 target_name 유지.
            //
            // **소비자가 provider 와 다른 청크일 때만** 이다 (#4492). 전역명은 `(canonical
            // module, export)` 키라 **다른 어떤 청크든** 그 심볼을 소비하면 non-null 이 된다 —
            // 소비자를 안 보고 적용하면, provider 와 **같은 청크**에 있는 소비자까지 그 청크
            // 바깥에서만 존재하는 공개명(`exports.second` 의 좌변)으로 본문을 재작성한다.
            // minify_identifiers 로 로컬이 `n` 으로 mangle 되면 `second` 는 자유 변수가 되어
            // 런타임 `ReferenceError` (빌드·파싱은 통과). 형제 호출부(cjs_interop / entry
            // exports)는 이미 `isCrossChunkConsumer` 로 게이트한다 — 여기만 빠져 있었다.
            // `(init_x(),exports_x)` of a wrapped module, or the variable of the object.
            const reads_exports = if (ns_inline_target_name) |text| text[0] == '(' else false;
            var effective_target_role: Linker.ConsumerImportRole = if (reads_exports) .namespace_member_expression else .binding;
            const effective_target = if (live_target) |live| live else if (ns_inline_target_name) |inline_name| inline_name else if (resolved) |rb| blk_eff: {
                const canon_mi = @backingInt(rb.canonical.module_index);
                if (!self.isCrossChunkConsumer(module_index, canon_mi)) break :blk_eff target_name;
                if (self.splitLexicalRead(module_index, canon_mi, rb.canonical.export_name)) |live| {
                    effective_target_role = .namespace_member_expression;
                    break :blk_eff live;
                }
                if (self.getCrossChunkGlobalName(canon_mi, rb.canonical.export_name)) |g| break :blk_eff g;
                // (#4572) non-wrap ESM 동명 provider: 전역명이 없어(#4559 owner 한정) crossChunkBindingName
                // = `tag`(m1 과 충돌)로 붕괴한다. import 블록(먼저 방출)이 소비자-로컬로 deconflict 한
                // 이름(`import { tag as tag$3 }`)을 consumer_import_local 에 적어 뒀으면, body 참조도 그
                // 이름을 써서 import 문과 일치한다. provider public 명(`export { tag }`)은 그대로 유지.
                // preserve-modules 한정(splitting 은 전역명이 있어 map 미populate) — 명시 게이트.
                // ⚠️ canonical 이 non-wrap(.none)일 때만 map 이 채워지므로 `loc` 은 esm-wrap canonical
                // 전용인 export_getter_overrides(아래 1193) 경로에 절대 안 흘러간다(borrowed loc UAF 회피).
                if (self.graph.preserve_modules) {
                    if (self.getConsumerImportTarget(canon_mi, rb.canonical.export_name)) |target| {
                        effective_target_role = target.role;
                        break :blk_eff target.text;
                    }
                }
                break :blk_eff target_name;
            } else target_name;
            if (live_target == null) if (resolved) |binding| {
                const owner_index = @backingInt(binding.canonical.module_index);
                if (self.isCrossChunkConsumer(module_index, owner_index)) if (self.graph.getModule(binding.canonical.module_index)) |owner| {
                    if (self.readsWrappedExportThroughNamespace(owner, binding.canonical.export_name)) {
                        const namespace = try owner.esmNamespaceSymbol();
                        const namespace_name = try owner.esmWrapperName(namespace, &self.rename_table);
                        const key = try std.json.Stringify.valueAlloc(self.allocator, binding.canonical.export_name, .{});
                        defer self.allocator.free(key);
                        // A named import call must remain an unbound value, unlike ns.method().
                        if (binding.canonical.synthetic_member) |member| {
                            const member_key = try std.json.Stringify.valueAlloc(self.allocator, member, .{});
                            defer self.allocator.free(member_key);
                            live_target = try std.fmt.allocPrint(self.allocator, "(0,{s}[{s}][{s}])", .{ namespace_name, key, member_key });
                        } else {
                            live_target = try std.fmt.allocPrint(self.allocator, "(0,{s}[{s}])", .{ namespace_name, key });
                        }
                    }
                };
            };
            // Lexical names and producer-built expressions have different grammars.
            // Keep exact selected text/SID; a valid Unicode binding is not stale memory.
            const valid_target = if (live_target != null) true else switch (effective_target_role) {
                .binding => try @import("identifier_name.zig").isBindingName(self.allocator, effective_target, isReservedName),
                .namespace_member_expression => effective_target.len > 0 and std.unicode.utf8ValidateSlice(effective_target),
            };
            if (valid_target) {
                if (importBindingLocalSemanticIndex(self, ib, m, &sem, &module_scope, module_index)) |sym_idx| {
                    // #3664 P2: synthetic_named_exports → canonical(default/target) export 의 member
                    // access 로 rename(`{target_name}.{member}`). 정적으로 export 안 된 named import 를
                    // default export 객체의 member 참조로 치환. owned(allocPrint)라 lazy 와 같은
                    // 소유권 경로(owned_nested_renames)로 등록.
                    const synth_member: ?[]const u8 = if (resolved) |rb| rb.canonical.synthetic_member else null;
                    const lazy_prefix = lazy_esm_import and !ib.guarded_lazy_calls_lowered;
                    const rename_value = if (live_target) |live|
                        if (lazy_prefix)
                            try allocLazyEsmImportExpr(self, canonical_m_opt.?, lazy_esm_import_mod orelse canonical_m_opt.?, live)
                        else
                            try self.allocator.dupe(u8, live)
                    else if (synth_member) |member|
                        try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ target_name, member })
                    else if (lazy_prefix)
                        try allocLazyEsmImportExpr(self, canonical_m_opt.?, lazy_esm_import_mod orelse canonical_m_opt.?, effective_target)
                    else
                        effective_target;
                    if (live_target != null or synth_member != null or lazy_prefix) {
                        var rename_owned_by_list = false;
                        errdefer if (!rename_owned_by_list) self.allocator.free(rename_value);
                        try owned_nested_renames.append(self.allocator, rename_value);
                        rename_owned_by_list = true;
                        try renames.put(self.allocator, sym_idx, rename_value);
                        if (lazy_prefix and ns_inline_target_name != null) {
                            for (ns_inline_list.items) |*entry| {
                                if (entry.symbol_id != null and entry.symbol_id.? == sym_idx) entry.initialized_at_use = true;
                            }
                        }
                    } else {
                        try putOwnedRename(self, &renames, &owned_nested_renames, sym_idx, rename_value);
                    }
                    // __esm → __esm live binding: __export getter override 등록 +
                    // 자체 rename 루프에서 덮어쓰기 방지. synthetic member access(`_default.foo`)는
                    // live binding 이 아니므로(default export 객체의 member) getter override 대상 제외.
                    if (synth_member == null and m.wrap_kind == .esm and canonical_m_opt != null and
                        canonical_m_opt.?.wrap_kind == .esm)
                    {
                        const import_identity = m.checkedImportBindingIdentity(ib) catch return error.InvalidImportLocalSymbol;
                        try export_getter_overrides.put(self.allocator, import_identity.name, rename_value);
                    }
                }
            }
        }

        // Only compiler-owned TDZ reads use the provider's actual factory.
        // Ordinary initializer calls still use the forwarding declaration.
        if (self.split_factory_reads.count() != 0) {
            for (m.legacy_lexical_reads) |receipt| {
                const key = receipt.registry_key orelse continue;
                const factory = key.factory orelse continue;
                const expression = self.split_factory_reads.get(factory.identity) orelse continue;
                const sid = @backingInt(factory.local);
                if (!self.isCrossChunkConsumer(module_index, factory.identity.module.toU32()) or
                    !renames.contains(sid)) return error.InvalidLexicalInitializationRegistry;
                try putOwnedRename(self, &renames, &owned_nested_renames, sid, expression);
            }
        }

        // 래핑 모듈: preamble이 처리하는 import_declaration을 skip.
        // - scope hoisted 타겟: rename으로 직접 참조 → import 불필요
        // - __esm 모듈: preamble이 init 호출 + CJS require를 처리 → body에서 중복 방지
        if (m.wrap_kind.isWrapped()) {
            var hoisted_specifiers: std.StringHashMapUnmanaged(void) = .empty;
            defer hoisted_specifiers.deinit(self.allocator);
            var linked_specifiers: std.StringHashMapUnmanaged(void) = .empty;
            defer linked_specifiers.deinit(self.allocator);
            for (m.import_records, 0..) |rec, rec_i| {
                try linked_specifiers.put(self.allocator, rec.specifier, {});
                if (rec.resolved.isNone()) {
                    // Lazy barrel tree-shaking can intentionally leave unrequested
                    // static import records unresolved. The source AST still has
                    // the original import declaration, and wrapped IIFE/CJS
                    // codegen would lower it to a raw `require("...")`. React
                    // Native does not provide a global require there, so skip the
                    // original import node when graph linking also decided not to
                    // resolve this record.
                    // The preamble or the import statements of the file provide an external module.
                    const provided = m.wrap_kind == .esm and rec.is_external and (format == .esm or rec.kind == .static_import);
                    if (provided or !self.graph.shouldLinkResolvedRecordForModule(module_index, rec_i, rec)) {
                        try hoisted_specifiers.put(self.allocator, rec.specifier, {});
                    }
                    continue;
                }
                const tidx = @backingInt(rec.resolved);
                const tmod = self.graph.getModule(rec.resolved) orelse continue;
                if (tmod.wrap_kind == .none) {
                    try hoisted_specifiers.put(self.allocator, rec.specifier, {});
                } else if (tmod.wrap_kind == .cjs) {
                    // CJS target의 value import는 metadata rename 또는 preamble에서
                    // 처리한다. 원본 import_declaration을 남기면 body에서 raw
                    // require/destructuring이 다시 emit된다. side-effect-only import는
                    // binding 처리가 없으므로 유지한다.
                    const has_binding = RecordBindings.at(records, rec_i).any;
                    if (has_binding) {
                        try hoisted_specifiers.put(self.allocator, rec.specifier, {});
                    }
                } else if (tmod.wrap_kind == .esm) {
                    // __esm → __esm live binding: named import만 skip.
                    // namespace import는 공유 객체가 없을 때만 body codegen이 exports_xxx 할당을 생성한다.
                    // 단 tree-shaking 이 target wrapper 를 제거한 경우에는 원본 import
                    // lowering 도 반드시 제거해야 한다. 그렇지 않으면 body 에
                    // `(init_removed(), __toCommonJS(exports_removed))` orphan 호출이 남아
                    // RN release 런타임에서 ReferenceError 가 난다.
                    const has_namespace = RecordBindings.at(records, rec_i).namespace and !settled_namespaces.contains(@intCast(rec_i));
                    // The name of a namespace read from the exports object is the variable of its
                    // own module. An assignment here would replace it. The object that chunks share is
                    // imported or declared already, and a second declaration is a SyntaxError.
                    if (!has_namespace or tidx == module_index or self.readsThroughDevExports(tmod) or shared_namespaces.contains(tidx) or
                        self.exportsAreNamespace(tidx) or (self.tree_shaker_active and !tmod.is_included))
                    {
                        try hoisted_specifiers.put(self.allocator, rec.specifier, {});
                    }
                }
            }
            // AST에서 해당 specifier의 import_declaration 노드를 skip
            if (hoisted_specifiers.count() > 0 or linked_specifiers.count() > 0) {
                for (ast.nodes.items, 0..) |inode, inode_idx| {
                    if (inode.tag != .import_declaration) continue;
                    const ie = inode.data.extra;
                    if (ie + 3 > ast.extra_data.items.len) continue;
                    const specs_len = ast.extra_data.items[ie + 1];
                    const source_idx: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[ie + 2]));
                    if (source_idx.isNone()) continue;
                    const src_node = ast.getNode(source_idx);
                    if (src_node.tag != .string_literal) continue;
                    const raw = ast.getText(src_node.data.string_ref);
                    const spec = Ast.stripStringQuotes(raw);
                    if (hoisted_specifiers.contains(spec)) {
                        skip_nodes.set(inode_idx);
                    } else if (specs_len > 0 and linked_specifiers.contains(spec) and !importDeclarationHasNamespaceSpecifier(ast, &inode)) {
                        // Wrapped ESM lowers retained import declarations as CJS
                        // assignments in the factory body. For named/default
                        // imports, linker metadata already represents the value
                        // through canonical renames or preamble/init calls. If a
                        // binding import declaration reaches body codegen here,
                        // React Native IIFE has no global require and crashes.
                        // Namespace imports are the exception: body codegen may
                        // need to assign the namespace object value, so keep them
                        // unless the target-specific branch above marked them.
                        skip_nodes.set(inode_idx);
                    } else if (specs_len > 0 and !linked_specifiers.contains(spec)) {
                        // Tree-shaking can remove an unrequested barrel import
                        // record while the transformed AST still contains the
                        // original import declaration. Wrapped module codegen
                        // lowers remaining import declarations to require().
                        // React Native has no global require in that factory
                        // scope, so orphaned binding imports must be elided here.
                        skip_nodes.set(inode_idx);
                    }
                }
            }
        }

        // 자체 top-level 심볼 리네임 (이름 충돌 + mangling)
        // live binding으로 설정된 심볼은 skip (source 모듈의 canonical name 유지)
        var sit = module_scope.iterator();
        while (sit.next()) |scope_entry| {
            const sym_name = scope_entry.key_ptr.*;
            const owner_index = (try metadataRootScopeMapOwner(self, m, &sem, &import_binding_name_index, sym_name, scope_entry.value_ptr.*)) orelse continue;
            const sym_idx: u32 = @intCast(owner_index);
            const symbol_id = bundler_symbol.SymbolID.make(m.index, sym_idx);
            if (self.rename_table.get(symbol_id)) |renamed| {
                if (!export_getter_overrides.contains(sym_name) and !renames.contains(sym_idx)) {
                    try putOwnedRename(self, &renames, &owned_nested_renames, sym_idx, renamed);
                }
            }
        }

        const HoistedCtx = struct {
            linker: *const Linker,
            module: ModuleIndex,
            renames: *std.AutoHashMapUnmanaged(u32, []const u8),
            owned: *std.ArrayListUnmanaged([]const u8),
            fn add(c: @This(), _: []const u8, sym_idx: u32) anyerror!void {
                if (c.renames.contains(sym_idx)) return;
                const renamed = c.linker.rename_table.get(bundler_symbol.SymbolID.make(c.module, sym_idx)) orelse return;
                try putOwnedRename(c.linker, c.renames, c.owned, sym_idx, renamed);
            }
        };
        try self.forEachHoistedBlockOwner(m, HoistedCtx, .{
            .linker = self,
            .module = m.index,
            .renames = &renames,
            .owned = &owned_nested_renames,
        }, HoistedCtx.add);

        // (#4533) nested(scope 1+) 바인딩의 shadow-rename 반영. `resolveWrapperConsumerShadows`
        // 가 소비자의 가리는 바인딩을 `rename_table` 로 개명했는데, 위 self-rename 루프는
        // scope_maps[0] 만 본다. minify 빌드에선 mangler(아래 mergeUnifiedPhaseB)가 nested 를
        // 담당하고 scope-aware 라 shadow 를 자연히 피하므로 non-minify 에서만 스캔한다.
        if (!self.manglerActive() and self.moduleHasNestedShadow(module_index)) {
            var s: usize = 1;
            while (s < sem.scope_maps.len) : (s += 1) {
                var nit = sem.scope_maps[s].iterator();
                while (nit.next()) |e| {
                    try self.validateMetadataScopeMapOwnerIdentity(m, &sem, e.key_ptr.*, s, e.value_ptr.*);
                    const sym_idx: u32 = @intCast(e.value_ptr.*);
                    if (renames.contains(sym_idx)) continue;
                    if (self.nestedRenameFor(module_index, sym_idx)) |renamed| {
                        try putOwnedRename(self, &renames, &owned_nested_renames, sym_idx, renamed);
                    }
                }
            }
        }

        // nested rename 을 `Linker.unified_result` 에서 조회. Phase A (module
        // scope) 은 위 self-rename 루프에서 canonical_name 경유로 이미 처리됨.
        // metadata 가 dupe 하여 소유 — unified_result 가 deinit 되어도 안전.
        {
            var mb_scope = profile.begin(.metadata_merge_phase_b);
            defer mb_scope.end();
            try mergeUnifiedPhaseB(self, module_index, &renames, &owned_nested_renames);
        }

        // PM CJS publishes local-binding getters before dependency execution.
        // Never rewrite source storage into an exports property.

    }
    // The callback emitter and body references consume the same registered
    // parameter SID. Its virtual scope is outside the program scope above.
    if (m.wrap_kind == .cjs) {
        const Parameter = struct { id: ?semantic_symbol.SymbolId, name: []const u8, kind: semantic_symbol.SyntheticKind };
        for ([_]Parameter{
            .{ .id = m.cjs_wrapper_exports_parameter_symbol, .name = "exports", .kind = .cjs_wrapper_exports_parameter },
            .{ .id = m.cjs_wrapper_module_parameter_symbol, .name = "module", .kind = .cjs_wrapper_module_parameter },
        }) |parameter| {
            const id = parameter.id orelse continue;
            const selected = try @import("../emission/emitter.zig").cjsWrapperParamOutputName(m, id, parameter.name, parameter.kind, parameter.name, self);
            try putOwnedRename(self, &renames, &owned_nested_renames, @backingInt(id), selected);
        }
    }
    // A generated runtime-helper import and its transformed call references
    // share one exact SymbolId. The import/preamble emitter reads rename_table
    // directly, while identifier codegen reads LinkingMetadata.renames; carry
    // the selected spelling across that boundary so both consumers emit the
    // same local name even when the helper collides with a source binding or
    // identifier mangling changes it.
    for (sem.symbols.items, 0..) |symbol, raw_symbol_id| {
        if (symbol.synthetic_kind != .runtime_helper_import) continue;
        if (symbol.kind != .import_binding or symbol.scope_id.isNone() or
            symbol.output_name_hint.len == 0 or
            !std.mem.eql(u8, symbol.synthetic_name, symbol.output_name_hint))
            return error.InvalidRuntimeHelperImportOutputBinding;

        // For an internal import, the regular import-binding pass above has
        // already renamed this SymbolId to the provider's canonical name. The
        // helper's local mangled name is not a valid replacement: provider and
        // importer are distinct SymbolIds, so each can receive a different
        // short name even though scope-hoisting removes the import declaration.
        var linked_helper_import = false;
        for (m.import_bindings) |ib| {
            if (!ib.is_helper) continue;
            // This output pass classifies a producer-owned helper import;
            // use its scanner node as identity when the derived SID is absent.
            const source_ref = m.checkedImportBindingSourceSymbol(ib) catch continue;
            if (source_ref.moduleIndex() != m.index or
                source_ref.semanticIndex() != @as(?u32, @intCast(raw_symbol_id))) continue;
            // Missing derived identity can use the exact anchor; a present
            // ref that contradicts it is stale graph state and must fail closed.
            if (ib.local_symbol.isValid() and !ib.local_symbol.eql(source_ref))
                return error.InvalidImportLocalSymbol;
            if (ib.import_record_index >= m.import_records.len) continue;
            if (self.getResolvedBinding(module_index, ib.local_span) == null) continue;
            const rec = m.import_records[ib.import_record_index];
            if (rec.is_external or rec.resolved.isNone()) continue;
            if (self.graph.getModule(rec.resolved)) |target| {
                if (!target.is_external) {
                    linked_helper_import = true;
                    break;
                }
            }
        }
        if (linked_helper_import) continue;

        const symbol_id = bundler_symbol.SymbolID.make(
            @fromBackingInt(@intCast(module_index)),
            @as(u32, @intCast(raw_symbol_id)),
        );
        const selected = self.rename_table.get(symbol_id) orelse continue;
        if (std.mem.eql(u8, selected, symbol.synthetic_name)) continue;
        try putOwnedRename(
            self,
            &renames,
            &owned_nested_renames,
            @intCast(raw_symbol_id),
            selected,
        );
    }

    // The emitter's override table includes nodes generated by the transform
    // prepass. Source semantic IDs alone can be shorter than this output AST,
    // so class-name synchronization must inspect the exact table codegen uses.
    try synchronizeClassSelfNames(ast, &sem, override_symbol_ids orelse sem.symbol_ids, &renames, self.allocator);

    // Side-effect-only import has no ImportBinding, so scope-hoisted modules that
    // skip raw import declarations still need an explicit evaluation preamble for
    // wrapped targets.
    if (!m.wrap_kind.isWrapped() and !m.plain) {
        var bare_targets: std.AutoArrayHashMapUnmanaged(ModuleIndex, bool) = .empty;
        defer bare_targets.deinit(self.allocator);
        for (m.import_records) |rec| {
            // `import "x"`, `export * from "x"` and `export { y } from "x"` declare nothing here.
            if (format != .cjs or !rec.is_external or rec.ts_elided or rec.callsite_lowered) continue;
            if (rec.kind != .side_effect and rec.kind != .re_export) continue;
            const load = try std.fmt.allocPrint(self.allocator, "require({f});\n", .{std.json.fmt(rec.externalName(), .{})});
            defer self.allocator.free(load);
            try preamble.write(load);
        }
        for (m.import_records) |rec| {
            if (rec.kind != .side_effect) continue;
            if (rec.resolved.isNone()) continue;
            try self.addBareImportTargets(self.allocator, rec.resolved, &bare_targets);
        }
        for (m.export_bindings) |binding| {
            if (binding.kind != .re_export_star) continue;
            const record_index = binding.import_record_index orelse continue;
            if (record_index >= m.import_records.len) continue;
            const target = self.graph.getModule(m.import_records[record_index].resolved) orelse continue;
            if (target.wrap_kind == .cjs) try self.addBareImportTargets(self.allocator, target.index, &bare_targets);
        }
        // `export … from` runs the other file as well, whoever uses the names.
        if (!self.dev_mode) for (m.import_records) |rec| {
            if (rec.kind != .re_export or rec.resolved.isNone()) continue;
            const target_mod = self.graph.getModule(rec.resolved) orelse continue;
            if (target_mod.wrap_kind != .esm or (self.tree_shaker_active and !target_mod.is_included) or
                esm_init_set.contains(rec.resolved.toU32())) continue;
            try esm_init_set.put(self.allocator, rec.resolved.toU32(), {});
            try appendEsmInitCall(self, &preamble, target_mod, m);
        };
        for (bare_targets.keys(), bare_targets.values()) |target_index, runs| {
            if (!runs) continue;
            const target_mod = self.graph.getModule(target_index) orelse continue;

            switch (target_mod.wrap_kind) {
                .none => {},
                .cjs => {
                    const target = @backingInt(target_index);
                    if (cjs_static_init_set.contains(@intCast(target))) continue;
                    try cjs_static_init_set.put(self.allocator, @intCast(target), {});
                    const req_var = try getOrCreateCjsRequireRef(self, &cjs_var_cache, @intCast(target));
                    try preamble.write(req_var);
                    try preamble.write("()");
                    try preamble.writeEnd();
                },
                .esm => {
                    const target = @backingInt(target_index);
                    if (esm_init_set.contains(@intCast(target))) continue;
                    try esm_init_set.put(self.allocator, @intCast(target), {});
                    const is_tla = target_mod.uses_top_level_await;
                    const guard = self.writesGuard(target_mod);
                    if (is_tla) try preamble.write("await ");
                    try writeEsmInitExpr(self, &preamble, target_mod, guard);
                    try preamble.writeEnd();
                },
            }
        }
    }

    // CJS import preamble 저장
    const cjs_import_preamble = try preamble.toOwned();

    // collectModuleNames에서 등록한 _default 충돌의 canonical name을 조회.
    var default_export_name: []const u8 = "_default";
    var default_export_is_synthetic = false;
    for (m.export_bindings) |eb| {
        if (eb.hasSyntheticDefault(m.semanticSymbols())) {
            default_export_name = self.getCanonicalByRef(eb.symbol) orelse "_default";
            default_export_is_synthetic = true;
            break;
        }
        if (eb.kind == .local and std.mem.eql(u8, eb.exported_name, "default")) {
            default_export_name = self.getCanonicalByRef(eb.symbol) orelse m.exportBindingLocalName(eb);
            break;
        }
    }

    var compiler_module_meta_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    errdefer compiler_module_meta_nodes.deinit(self.allocator);
    try @import("../graph/legacy_initialization_registry.zig").collectMetaNodes(self.graph, m_opt.?, self.allocator, &compiler_module_meta_nodes);

    if (m.legacy_default_names.len != 0) {
        try @import("../graph/legacy_default_names.zig").validate(self.graph, m_opt.?);
        for (m.legacy_default_names) |receipt| skip_nodes.set(@backingInt(receipt.statement));
    }

    var native_default_function: @TypeOf(@as(LinkingMetadata, undefined).native_default_function) = null;
    if (self.graph.preserve_modules and !self.graph.dev_mode and format == .esm and m.wrap_kind == .none and is_entry) native_default: {
        for (m.export_bindings) |binding| {
            if (binding.kind != .local or !binding.has_default_export_facade) continue;
            const source = binding.default_export_node orelse continue;
            if (@backingInt(source) >= ast.nodes.items.len or @backingInt(source) >= sem.symbol_ids.len) return error.InvalidDefaultNameProducer;
            const wrapper = ast.getNode(source);
            if (wrapper.tag != .export_default_declaration) continue;
            const function = wrapper.data.unary.operand;
            if (function.isNone() or @backingInt(function) >= ast.nodes.items.len) return error.InvalidDefaultNameProducer;
            const declaration = ast.getNode(function);
            if (declaration.tag != .function_declaration or !ast.hasExtra(declaration.data.extra, @import("../../../parser/ast.zig").FunctionExtra.flags) or
                !ast.readExtraNode(declaration.data.extra, @import("../../../parser/ast.zig").FunctionExtra.name).isNone()) continue;
            const sid = m.exportBindingSemanticIndex(binding) orelse return error.InvalidDefaultNameProducer;
            if (sem.symbol_ids[@backingInt(source)] != sid or sid >= sem.symbols.items.len) return error.InvalidDefaultNameProducer;
            const symbol = sem.symbols.items[sid];
            if (symbol.kind != .variable_const or !symbol.decl_flags.is_default_export or !symbol.decl_flags.is_exported or
                symbol.lexical_initialization.state != .native or !symbol.lexical_initialization.flag.isNone()) return error.InvalidDefaultNameProducer;
            // An implicit native default binding has no emitted local spelling.
            // Preserve the ordinary producer if a real file-local use needs one.
            var needs_local_binding = false;
            for (sem.references) |reference| if (@backingInt(reference.symbol_id) == sid and reference.isValueUse()) {
                if (native_self_default_owner == null) break :native_default;
                needs_local_binding = true;
            };
            for (m.import_bindings) |imported| {
                const resolved = self.getResolvedBinding(module_index, imported.local_span) orelse continue;
                if (resolved.canonical.module_index == m.index and resolved.canonical.synthetic_member == null and std.mem.eql(u8, resolved.canonical.export_name, binding.exported_name)) {
                    if (native_self_default_owner == null) break :native_default;
                    needs_local_binding = true;
                }
            }
            native_default_function = .{ .source = source, .function = function, .symbol = sid, .needs_local_binding = needs_local_binding };
            break;
        }
    }

    // 3. 엔트리 포인트 final exports
    const final_export_entries = blk: {
        var fe_scope = profile.begin(.metadata_final_exports);
        defer fe_scope.end();
        const entries = try self.buildFinalExports(is_entry, module_index, m.export_bindings, &owned_nested_renames);
        if (native_default_function != null) {
            const all = entries orelse return error.InvalidDefaultNameProducer;
            var count: usize = 0;
            for (all) |entry| if (std.mem.eql(u8, entry.exported, "default")) {
                count += 1;
            };
            if (count != 1) return error.InvalidDefaultNameProducer;
            const remaining = try self.allocator.alloc(LinkingMetadata.FinalExportEntry, all.len - 1);
            var next: usize = 0;
            for (all) |entry| {
                if (std.mem.eql(u8, entry.exported, "default")) continue;
                remaining[next] = entry;
                next += 1;
            }
            self.allocator.free(all);
            break :blk remaining;
        }
        break :blk entries;
    };

    // 크로스-모듈 상수 인라인: import binding의 canonical export가 상수이면 매핑
    const const_values = try self.buildCrossModuleConstValues(self.getModule(module_index).?, sem);

    // ns_member_rewrites / ns_inline_objects 소유권 이동 + namespace preamble 생성.
    // finalizeNamespaceData가 리스트를 소비(deinit)하므로, 이후 에러 시
    // errdefer가 이미 해제된 리스트에 접근하지 않도록 마지막에 호출한다.
    for (ns_inline_list.items) |entry| {
        const sid = entry.symbol_id orelse continue;
        const rename = renames.get(sid) orelse return error.MissingNamespaceInlineObjectRename;
        if (!entry.isWrittenAs(rename)) return error.InvalidNamespaceInlineObjectRename;
    }
    if (m.wrap_kind == .esm) for (ns_inline_list.items) |entry| {
        if (entry.object_literal.len == 0) continue;
        const hoisted = try self.allocator.dupe(u8, entry.var_name);
        errdefer self.allocator.free(hoisted);
        try ns_var_list.append(self.allocator, hoisted);
    };
    const ns_result = blk: {
        var ns_scope = profile.begin(.metadata_finalize_ns);
        defer ns_scope.end();
        break :blk try finalizeNamespaceData(self.allocator, &ns_rewrite_list, &ns_inline_list, cjs_import_preamble, m.wrap_kind == .esm);
    };
    const ns_rewrites = ns_result.rewrites;
    const ns_inlines = ns_result.inlines;
    const combined_preamble = ns_result.combined_preamble;

    // ESM+CJS 혼합 모듈(esm_with_dynamic_fallback)이 scope hoisting될 때
    // 내부 require() 호출도 require_xxx()로 치환해야 함.
    const require_rewrites = blk: {
        var rr_scope = profile.begin(.metadata_require_rewrites);
        defer rr_scope.end();
        break :blk try self.buildRequireRewrites(m, format);
    };

    // ns_var_list → dev_ns_vars: backing slice 소유권 이전 (복사 없음)
    const dev_ns_vars: ?[]const []const u8 = if (ns_var_list.items.len > 0)
        try ns_var_list.toOwnedSlice(self.allocator)
    else
        null;

    // #1791 IIFE unresolved 진단 소유권 이전
    const pending_diags_slice: []const @import("../types.zig").BundlerDiagnostic = if (pending_diags.items.len > 0)
        try pending_diags.toOwnedSlice(self.allocator)
    else
        &.{};

    const metadata: LinkingMetadata = .{
        .skip_nodes = skip_nodes,
        .renames = renames,
        .final_exports = null,
        .final_export_entries = final_export_entries,
        .symbol_ids = sem.symbol_ids,
        .cjs_import_preamble = combined_preamble,
        .require_rewrites = require_rewrites,
        .default_export_name = default_export_name,
        .default_export_is_synthetic = default_export_is_synthetic,
        .starts_in_order = starts_in_order,
        .native_default_function = native_default_function,
        .compiler_module_meta_nodes = compiler_module_meta_nodes,
        .compiler_module_meta_cjs = format == .cjs,
        .compiler_module_meta_registry = self.graph.code_splitting and !self.graph.preserve_modules and format.isWrappedFormat(),
        .to_esm_name = (try self.currentEsmInteropRuntimeNames()).get(.to_esm),
        .ns_member_rewrites = ns_rewrites,
        .ns_inline_objects = ns_inlines,
        .const_values = const_values,
        .export_getter_overrides = export_getter_overrides,
        .member_imports = member_imports,
        .owned_rename_values = owned_nested_renames,
        .dev_ns_vars = dev_ns_vars,
        .pending_diagnostics = pending_diags_slice,
        .allocator = self.allocator,
    };
    if (std.debug.runtime_safety) try @import("written_names.zig").check(self, m, &metadata);
    return metadata;
}

/// 모듈의 import_records에서 require() → CJS 모듈 대상의 specifier → require_xxx() 맵 구축.
/// CJS 래핑 모듈과 scope hoisted ESM+CJS 혼합 모듈 모두에서 사용.
/// `format` 은 per-emit 인자 — 같은 Linker 가 다른 format 으로 호출될 수 있음.
pub fn buildRequireRewrites(self: *const Linker, m: *const Module, format: types.Format) !std.StringHashMapUnmanaged([]const u8) {
    var require_rewrites: std.StringHashMapUnmanaged([]const u8) = .empty;
    const self_idx = m.index.toU32();
    var audit = self.graph.runtime.trace.auditScope(.metadata_audit);
    defer if (audit.on) self.graph.runtime.trace.print(.metadata_audit, "rr wrap={s} imports={d} result={d} ns={d}\n", .{ @tagName(m.wrap_kind), m.import_records.len, require_rewrites.count(), audit.elapsedNs() });
    for (m.import_records) |rec| {
        if (rec.resolved.isNone()) {
            // UMD/AMD/IIFE+globals: external require → factory 매개변수 참조.
            // require("react") → React (factory params에서 주입, #1824 IIFE 확장).
            if (try mappedExternalParam(self, format, rec, self.allocator)) |param| {
                defer self.allocator.free(param);
                if (!require_rewrites.contains(rec.specifier)) {
                    // "(React)" 형태로 저장 — emitRewriteValue가 '('로 시작하면 ()를 붙이지 않음
                    const owned = try std.fmt.allocPrint(self.allocator, "({s})", .{param});
                    try require_rewrites.put(self.allocator, rec.specifier, owned);
                }
            } else if (rec.external_specifier) |ext_name| {
                // #4616: 소스의 `require('K')` 를 `require("V")` 로. 위 분기(UMD/AMD/IIFE
                // 매개변수 주입)가 안 걸리는 cjs/esm 출력에서 alias 가 통째로 누락됐다.
                if (!require_rewrites.contains(rec.specifier)) {
                    const owned = try std.fmt.allocPrint(self.allocator, "require(\"{s}\")", .{ext_name});
                    try require_rewrites.put(self.allocator, rec.specifier, owned);
                }
            }
            continue;
        }
        const target = @backingInt(rec.resolved);
        const target_mod = self.graph.getModule(rec.resolved) orelse continue;

        // 자기 자신을 require하는 ES 모듈: init 재귀 호출 없이 자신의 exports만 참조.
        // RN 패턴: ProgressBarAndroid.js가 require('./ProgressBarAndroid')로 자신을 참조.
        // CommonJS 는 아래와 같다. 실행 중인 `require_x()` 는 지금까지의 exports 를 돌려준다.
        if (target == self_idx and m.wrap_kind == .esm) {
            if (require_rewrites.get(rec.specifier)) |old| {
                self.allocator.free(old);
            }
            const exports_name = try m.allocExportsName(self.allocator, &self.rename_table);
            defer self.allocator.free(exports_name);
            const to_cjs_name = try self.esmInteropRuntimeHelperName(.to_common_js);
            const call_expr = try std.fmt.allocPrint(self.allocator, "({s}({s}))", .{ to_cjs_name, exports_name });
            try require_rewrites.put(self.allocator, rec.specifier, call_expr);
            continue;
        }

        if (target_mod.wrap_kind == .cjs) {
            // CJS 타겟: require("spec") → require_xxx()
            if (require_rewrites.get(rec.specifier)) |old| {
                self.allocator.free(old);
            }
            const req_ref = if (self.useDevModuleRegistry()) call: {
                const start = try target_mod.allocDevStart(self.allocator, self.currentHmrRuntimeInternalNames(), null);
                defer self.allocator.free(start);
                break :call try std.fmt.allocPrint(self.allocator, "({s})", .{start});
            } else try target_mod.allocRequireName(self.allocator, &self.rename_table);
            try require_rewrites.put(self.allocator, rec.specifier, req_ref);
        } else if (target_mod.wrap_kind == .esm) {
            // ESM 타겟: require("spec") → (init_xxx(), __toCommonJS(exports_xxx))
            if (require_rewrites.get(rec.specifier)) |old| {
                self.allocator.free(old);
            }
            if (self.useDevModuleRegistry()) {
                const start = try target_mod.allocDevStart(self.allocator, self.currentHmrRuntimeInternalNames(), null);
                defer self.allocator.free(start);
                const exports = try self.allocDevExports(target_mod);
                defer self.allocator.free(exports);
                const call_expr = try std.fmt.allocPrint(self.allocator, "({s}, {s}({s}))", .{ start, try self.esmInteropRuntimeHelperName(.to_common_js), exports });
                try require_rewrites.put(self.allocator, rec.specifier, call_expr);
            } else {
                const init_name = try target_mod.allocInitName(self.allocator, &self.rename_table);
                defer self.allocator.free(init_name);
                const exports_name = try target_mod.allocExportsName(self.allocator, &self.rename_table);
                defer self.allocator.free(exports_name);
                const to_cjs_name = try self.esmInteropRuntimeHelperName(.to_common_js);
                // ⚠️ #4598: 여기엔 `await` 를 넣지 않는다. 이 문자열은 모듈 안 **모든**
                //    `require(spec)` 지점에 치환되는데, RN `inline_requires` 처럼 중첩
                //    함수 본문에 있는 require 까지 포함된다 — non-async 함수 안에 await 가
                //    들어가 번들 전체가 파싱 불가가 된다(리뷰 실측). 초기화 순서는
                //    preamble 의 `appendEsmInitCall` 이 담당한다.
                const call_expr = try std.fmt.allocPrint(self.allocator, "({s}(), {s}({s}))", .{ init_name, to_cjs_name, exports_name });
                try require_rewrites.put(self.allocator, rec.specifier, call_expr);
            }
        }
    }
    return require_rewrites;
}

/// 엔트리 포인트의 최종 export entry를 생성한다.
/// is_entry가 false이거나 emit 대상 export가 없으면 null 반환. 반환 slice 의
/// `local`/`exported` 는 모듈 소유 — caller 는 slice 자체만 free.
///
/// `export * from "./x"` (re-export-all) 의 경우 source 모듈의 named export 를
/// `collectExportsRecursive` 로 평탄화해 entry 의 export 로 포함시킨다 — ECMAScript
/// 15.2.3.5 의 default 제외 규정 포함. scope-hoisted ESM 출력 (#2576).
///
/// `owned_strings` 는 caller 의 `owned_rename_values` (LinkingMetadata 의 owned
/// slice 영역). collectExportsRecursive 가 NsExportPair.owned=true 를 emit 하는
/// case (e.g. namespace inline literal 의 안전한 식별자) 시 ownership 을 caller
/// 로 이전 — LinkingMetadata.deinit 시 free.
pub fn selectedFinalImportLocal(self: *const Linker, module_index: u32, pair: NsExportPair) !?[]const u8 {
    // Owned/interop/namespace expressions follow their original ownership
    // transfer and materialization paths, never this borrowed binding path.
    if (pair.owned or pair.cjs_interop != null or pair.ns_target_mod != null) return null;
    if (pair.canonical_import) |handle| if (handle.canonical.synthetic_member != null) return null;
    const canonical = self.resolveExportChain(@fromBackingInt(@intCast(module_index)), pair.exported, 0) orelse return null;
    if (canonical.synthetic_member != null or
        !self.isCrossChunkConsumer(module_index, canonical.module_index.toU32())) return null;
    // 나뉜 청크는 다른 청크의 이름을 이 이름으로 가져온다.
    const imported_as = if (self.graph.preserve_modules) null else self.getCrossChunkGlobalName(canonical.module_index.toU32(), canonical.export_name);
    if (imported_as != null) {
        // 어느 파일을 거쳐 왔든 변수는 하나다.
    } else if (pair.canonical_import) |handle| {
        if (canonical.module_index != handle.canonical.module_index or
            !std.mem.eql(u8, canonical.export_name, handle.canonical.export_name)) return null;
        const provider = handle.provider;
        if (provider.owner.index != canonical.module_index or !std.mem.eql(u8, provider.public_name, canonical.export_name)) return null;
        provider.validate(self) catch return null;
        const actual_ref = switch (provider.role) {
            .semantic, .entry_guard => |known| known.original.symbol,
            else => return null,
        };
        if (!@import("../symbol/symbol.zig").SymbolRef.eql(actual_ref, handle.provider_symbol)) return null;
    } else if (!self.graph.preserve_modules) {
        // `export *` 로 받은 이름은 이 파일에 import 가 없고, 낮추면서 새로 만든 default 는 원본의 선언과 이어지지
        // 않는다. 보존된 파일은 어느 쪽이든 원본에서 가져온 자리를 읽는다.
        return null;
    }
    if (self.splitLexicalRead(module_index, canonical.module_index.toU32(), canonical.export_name)) |live| return live;
    if (imported_as) |name| return name;
    const target = self.getConsumerImportTarget(canonical.module_index.toU32(), canonical.export_name) orelse return null;
    if (target.role == .namespace_member_expression) {
        // Only the physical PM require producer authorizes a getter value;
        // ordinary namespace expressions and a retagged binding do not.
        if (target.producer == null) return null;
        if (self.format != .cjs or !self.graph.preserve_modules or target.text.len == 0 or !std.unicode.utf8ValidateSlice(target.text)) return null;
        return target.text;
    }
    if (!try @import("identifier_name.zig").isBindingName(self.allocator, target.text, isReservedName)) return null;
    return target.text;
}

/// preserve-modules 는 모듈의 export 를 모두 내보내지만, 아무도 쓰지 않는 re-export 의 원본 모듈은
/// 출력에서 빠질 수 있다. 그 이름을 남기면 선언 없는 이름을 내보내 파일 전체가 SyntaxError 가 된다.
/// CJS 는 getter 가 그 이름을 읽어 ReferenceError 가 된다.
fn exportProviderDropped(self: *const Linker, module_index: u32, pair: Linker.NsExportPair) bool {
    if (!self.graph.preserve_modules or (self.format != .esm and self.format != .cjs)) return false;
    const reachable = if (self.reachability) |*view| view else return false;
    // 이름공간의 값은 그 이름을 내보낸 파일이 아니라 이름공간의 모듈에서 온다.
    const provider_index: ModuleIndex = if (pair.ns_target_mod) |target|
        @fromBackingInt(target)
    else
        (self.resolveExportChain(@fromBackingInt(module_index), pair.exported, 0) orelse return false).module_index;
    const provider = self.graph.getModule(provider_index) orelse return false;
    return !provider.is_external and !provider.is_disabled and !reachable.isIncluded(provider_index.toU32());
}

pub fn buildFinalExports(
    self: *const Linker,
    is_entry: bool,
    module_index: u32,
    export_bindings: []const ExportBinding,
    owned_strings: *std.ArrayListUnmanaged([]const u8),
) !?[]const LinkingMetadata.FinalExportEntry {
    if (!is_entry or export_bindings.len == 0) return null;

    // collectExportsRecursive 가 직접 export + re-export-star 재귀 + diamond/circular
    // 를 한 번에 평탄화. ESM 스펙 (export * 는 default 제외) 도 처리.
    var pairs: std.ArrayList(@import("linker.zig").Linker.NsExportPair) = .empty;
    defer {
        // owned=true 가 아직 살아있는 (caller 로 이전 안 된) item 은 여기서 free.
        // 정상 path 에선 모두 owned=false 로 reset 후 ownership 이전됐어야 함.
        for (pairs.items) |p| if (p.owned) self.allocator.free(p.local);
        pairs.deinit(self.allocator);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(self.allocator);
    var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer visited.deinit(self.allocator);

    try self.collectExportsRecursive(
        &pairs,
        &seen,
        &visited,
        @fromBackingInt(@intCast(module_index)),
        0,
    );

    if (pairs.items.len == 0) return null;

    var entries: std.ArrayListUnmanaged(LinkingMetadata.FinalExportEntry) = .empty;
    errdefer entries.deinit(self.allocator);
    try entries.ensureTotalCapacityPrecise(self.allocator, pairs.items.len);
    for (pairs.items) |*p| {
        if (exportProviderDropped(self, module_index, p.*)) {
            // 이름을 빼면 default 하나만 남은 파일의 모양이 달라진다.
            if (self.format == .cjs) entries.appendAssumeCapacity(.{ .local = "void 0", .exported = p.exported });
            continue;
        }
        // 두 `export *` 가 서로 다른 값을 같은 이름으로 주면 그 이름은 export 되지 않는다.
        if (self.isAmbiguousStarExport(@fromBackingInt(module_index), p.exported)) continue;
        if (p.external) |external| if (p.owned) {
            // `emitChunkExternalImports` writes `export { x } from "pkg"`.
            if (self.format == .esm and !external.namespace and external.several == null) continue;
            try owned_strings.append(self.allocator, p.local);
            p.owned = false;
            // A variable keeps it the same object at each read.
            if ((self.format == .esm and external.several != null) or (self.format == .cjs and external.namespace)) {
                var name = try std.fmt.allocPrint(self.allocator, "external_{d}", .{entries.items.len});
                errdefer self.allocator.free(name);
                while (self.nameExistsAnywhere(name)) {
                    const longer = try std.fmt.allocPrint(self.allocator, "{s}$", .{name});
                    self.allocator.free(name);
                    name = longer;
                }
                const statement = try std.fmt.allocPrint(self.allocator, "var {s} = {s};\n", .{ name, p.local });
                errdefer self.allocator.free(statement);
                try owned_strings.ensureUnusedCapacity(self.allocator, 2);
                owned_strings.appendAssumeCapacity(name);
                owned_strings.appendAssumeCapacity(statement);
                entries.appendAssumeCapacity(.{ .local = name, .exported = p.exported, .materialize = statement });
                continue;
            }
            entries.appendAssumeCapacity(.{ .local = p.local, .exported = p.exported });
            continue;
        };
        // owned=true 는 buildInlineObjectStr 가 만든 namespace inline literal.
        // ownership 을 caller 의 owned_rename_values 로 이전해 LinkingMetadata.deinit
        // 시 free 되도록 — entries 의 .local 은 그 slice 를 borrow.
        // splitting: namespace re-export(`export * as X` / `import * as X;
        // export {X}`)의 entry-export local 은 정의자 청크에 materialize 된
        // shared ns 객체 변수여야 한다. 기본 local 은 로컬 심볼이 없거나
        // (직접형) elided 라 dangling `export { X }` → ReferenceError.
        // ns_var 은 ns_shared_inline_cache 가 소유(linker deinit 까지 유효) —
        // entries 는 borrow, owned_strings 불필요 (#3321 후속).
        if (self.use_shared_ns_preamble) {
            if (@import("shared_namespace.zig").importedNamespace(self, module_index, module_index, p.exported, p.ns_target_mod)) |local| {
                entries.appendAssumeCapacity(.{ .local = local, .exported = p.exported });
                continue;
            }
            if (p.ns_target_mod) |nt| {
                const ns_var = try @import("shared_namespace.zig").namespaceRead(self, @intCast(nt), owned_strings);
                entries.appendAssumeCapacity(.{ .local = ns_var, .exported = p.exported });
                continue;
            }
        }
        // (#4120) canonical 이 CJS 모듈인 re-export: default/named 모두 런타임 interop 멤버라 진짜
        // 로컬 바인딩이 없다(default=미정의 `_default`, named=`require_X().m` 표현식).
        //   - CJS 모듈이 *다른 청크*(cross-chunk): provider 청크가 이미 전역명으로 materialize+export
        //     (chunks.zig)하고 이 청크는 그걸 import 한다. 전역명을 local 로 써 import 바인딩 재노출만
        //     (require_X 미정의·`var named`↔`const{named}` 동명충돌 회피).
        //   - 같은 청크 + ESM: `var <syn> = <interop>;` materialize → `export { <syn> as x }` (ESM 은
        //     export specifier 에 표현식 불가).
        //   - 같은 청크 + CJS/iife/umd/amd: `exports.x = <interop>` / `return { x: <interop> }` 처럼
        //     RHS/값 자리에 표현식이 유효 → materialize 없이 interop 식을 local 로 직접 사용.
        if (p.cjs_interop) |canon| {
            if (self.graph.getModule(canon.module_index)) |cjs_mod| {
                const canon_mi = @backingInt(canon.module_index);
                if (self.isCrossChunkConsumer(module_index, canon_mi)) {
                    if (self.getCrossChunkGlobalName(canon_mi, canon.export_name)) |g| {
                        entries.appendAssumeCapacity(.{ .local = g, .exported = p.exported });
                        continue;
                    }
                }
                // minify_whitespace 시 helper 이름이 `$tE`(축약)라야 — `__toESM` 고정이면 minified
                // 번들에 `__toESM` 미정의(ReferenceError). preamble/metadata 와 동일 게이트.
                const expr = try self.cjsInteropAccessExpr(self.allocator, cjs_mod, canon.export_name, self.interopBehindExport(self.getModule(module_index).?, p.exported, cjs_mod));
                if (self.format == .esm) {
                    defer self.allocator.free(expr);
                    // materialize 를 export 문 앞에 깐다. 같은 멤버를 두 이름으로 내보내면 변수는 하나다.
                    if (self.cjsMemberLocal(module_index, canon)) |name| {
                        const declared = for (entries.items) |entry| {
                            if (entry.materialize != null and std.mem.eql(u8, entry.local, name)) break true;
                        } else false;
                        if (declared) {
                            entries.appendAssumeCapacity(.{ .local = name, .exported = p.exported, .materialize = "" });
                            continue;
                        }
                    }
                    const syn = self.cjsMemberLocal(module_index, canon) orelse if (std.mem.eql(u8, canon.export_name, CJS_NS_EXPORT_NAME))
                        try self.ensureSharedNsVar(canon.module_index)
                    else
                        self.resolveToLocalName(canon) orelse continue;
                    const stmt = try std.fmt.allocPrint(self.allocator, "var {s} = {s};\n", .{ syn, expr });
                    try owned_strings.append(self.allocator, stmt);
                    entries.appendAssumeCapacity(.{ .local = syn, .exported = p.exported, .materialize = stmt });
                } else {
                    // expr 는 owned — owned_strings 로 LinkingMetadata 수명에 귀속.
                    try owned_strings.append(self.allocator, expr);
                    entries.appendAssumeCapacity(.{ .local = expr, .exported = p.exported });
                }
                continue;
            }
        }
        if (try @import("shared_namespace.zig").wrappedMemberOfOtherChunk(self, module_index, module_index, p.exported)) |member| {
            errdefer self.allocator.free(member);
            try owned_strings.append(self.allocator, member);
            entries.appendAssumeCapacity(.{ .local = member, .exported = p.exported });
            continue;
        }
        if (try self.selectedFinalImportLocal(module_index, p.*)) |local| {
            entries.appendAssumeCapacity(.{ .local = local, .exported = p.exported });
            continue;
        }
        if (p.owned) {
            try owned_strings.append(self.allocator, p.local);
            p.owned = false;
        }
        // ESM `export { X as default }` 의 X 는 **모듈 로컬 바인딩**이어야 한다. `export default
        // Math` 처럼 전역을 default 로 내보내면 X 가 이 모듈에 선언돼 있지 않아
        // `SyntaxError: Export 'Math' is not defined in module` 이 된다 — splitting 으로 그
        // 모듈이 별도 청크가 될 때 드러난다(단일 번들에선 다른 경로라 무사했다).
        //
        // 전역 참조는 `unresolved_references` 로 판정한다(같은 집합을 `collectReservedGlobals`
        // 도 쓴다). 위 CJS interop 분기와 똑같이 `var <syn> = <global>;` 를 깔고 그 식별자를
        // 내보낸다 — ESM export specifier 에 표현식을 못 쓰는 제약이 같기 때문이다.
        if (self.format == .esm) {
            if (self.graph.getModule(@fromBackingInt(@intCast(module_index)))) |em| {
                if (em.semantic) |em_sem| {
                    if (em_sem.unresolved_references.contains(p.local)) {
                        const syn = try std.fmt.allocPrint(self.allocator, "_default_{s}", .{p.exported});
                        try owned_strings.append(self.allocator, syn);
                        const stmt = try std.fmt.allocPrint(self.allocator, "var {s} = {s};\n", .{ syn, p.local });
                        try owned_strings.append(self.allocator, stmt);
                        entries.appendAssumeCapacity(.{ .local = syn, .exported = p.exported, .materialize = stmt });
                        continue;
                    }
                }
            }
        }
        // Carry literal syntax only for an already resolved ordinary local export.
        // Re-export/default/wrapped authority remains on its existing path.
        const public_key_literal: ?[]const u8 = blk: {
            const module = self.graph.getModule(@fromBackingInt(@intCast(module_index))) orelse break :blk null;
            const binding = module.findExportBinding(p.exported) orelse break :blk null;
            const verified = try module.ordinaryQuotedExportLiteral(binding.*);
            break :blk if (verified) |value| value.literal_syntax else null;
        };
        entries.appendAssumeCapacity(.{
            .local = p.local,
            .exported = p.exported,
            .public_key_literal = public_key_literal,
        });
    }
    return try entries.toOwnedSlice(self.allocator);
}

/// 크로스-모듈 상수 인라인 맵을 생성한다.
/// import binding의 canonical export가 상수이면 symbol_id → ConstValue 매핑을 반환.
pub const ConstValuesProfile = @import("../analysis/analysis_links.zig").Links.ConstValuesProfile;

/// (#4557 B-precise) const provider 경로 수집기. `paths` 는 **diskPath 정규화**된 provider 경로들
/// (changed_files 도메인과 일치 — query strip, [2]). `incomplete` 는 어떤 const 라도 정밀 추적
/// 불가(다단 re-export 체인의 중간 barrel 을 clean named `.re_export` 로 끝까지 못 따라감 — star/
/// synthetic/.local 위장/cjs/깊이초과, [1])일 때 set. **all-or-nothing**: incomplete 면 caller 가
/// paths 를 버리고 소비자 `const_providers` 를 비워 두어 transferModulesToStore 가 crude-b(무조건
/// evict)로 폴백한다 → staleness 원천 차단([3]).
pub const ConstProviderCollector = @import("../analysis/analysis_links.zig").Links.ConstProviderCollector;

fn crossModuleConstImportLocalSemanticIndex(
    module: *const Module,
    semantic: *const ModuleSemanticData,
    binding: ImportBinding,
) ?u32 {
    const expected_kind: semantic_symbol.SymbolKind = switch (binding.local_role) {
        .import_binding => .import_binding,
        .materialized_var => .variable_var,
        .materialized_const => .variable_const,
    };
    if (binding.local_symbol.isValid()) {
        if (binding.local_symbol.moduleIndex() != module.index) return null;
        const sid = binding.local_symbol.semanticIndex() orelse return null;
        if (sid >= semantic.symbols.items.len or semantic.symbols.items[sid].kind != expected_kind) return null;
        if (module.ast != null) {
            // A same-module SID of the expected role is not provenance. When
            // source AST is available, require its exact scanner/declaration
            // anchor even if the retained node field was lost.
            const anchored = module.checkedImportBindingSourceSymbol(binding) catch return null;
            if (!binding.local_symbol.eql(anchored)) return null;
        }
        return sid;
    }
    if (binding.local_symbol_node == null) return null;
    const anchored = module.checkedImportBindingSourceSymbol(binding) catch return null;
    if (!anchored.isValid() or anchored.moduleIndex() != module.index) return null;
    const sid = anchored.semanticIndex() orelse return null;
    if (sid >= semantic.symbols.items.len or semantic.symbols.items[sid].kind != expected_kind) return null;
    return sid;
}

pub fn buildCrossModuleConstValues(
    self: *const Linker,
    m: *const Module,
    sem: @import("../graph/module.zig").ModuleSemanticData,
) !std.AutoHashMapUnmanaged(u32, semantic_symbol.ConstValue) {
    return buildCrossModuleConstValuesProfiled(self, m, sem, .{}, null);
}

/// `collector` (#4557 B-precise): non-null 이면, const 값이 확정되는 각 import binding 에 대해
/// **소비자→직접 import 대상→…→canonical origin** 의 re-export 체인 전체(중간 barrel 포함)를
/// clean named `.re_export` 로 따라가며 방문 모듈의 **diskPath** 를 `collector.paths` 에 넣는다
/// ([1][2]). 체인을 canon 까지 확실히 못 따라가면(star/synthetic/.local 위장/깊이초과) 그 소비자를
/// `collector.incomplete=true` 로 표시 → caller 가 crude-b 폴백. paths 키는 module.path 를 borrow
/// (이 함수 스코프 transient — caller 가 dupe 해 소유).
pub fn buildCrossModuleConstValuesProfiled(
    self: *const Linker,
    m: *const Module,
    sem: @import("../graph/module.zig").ModuleSemanticData,
    profile_cats: ConstValuesProfile,
    collector: ?*ConstProviderCollector,
) !std.AutoHashMapUnmanaged(u32, semantic_symbol.ConstValue) {
    var const_values: std.AutoHashMapUnmanaged(u32, semantic_symbol.ConstValue) = .empty;
    errdefer const_values.deinit(self.allocator);
    if (m.import_bindings.len == 0) return const_values;
    // An update replaces the file that exports the constant, and not this one.
    if (self.useDevModuleRegistry()) return const_values;
    // On React Native the first read of an import loads its module.
    if (self.graph.transform_options_base.early_export_reads_undefined) return const_values;
    for (m.import_bindings) |ib| {
        // Namespace-holder P edges keep their graph-local provider witness
        // through tree-shaker output validation. Inlining the constant here
        // would erase that binding and invalidate the atomic holder plan.
        if (ib.callsite_target) |target| {
            if (target.role == .namespace_export_value) continue;
        }
        if (ib.kind == .namespace) continue;
        if (ib.import_record_index >= m.import_records.len) continue;
        const rec = m.import_records[ib.import_record_index];
        if (rec.resolved.isNone()) continue;
        const canon = blk: {
            var scope = profile.beginMaybe(profile_cats.resolve);
            defer scope.end();
            break :blk self.resolveExportChain(rec.resolved, ib.imported_name, 0) orelse continue;
        };
        // #3664 P2: synthetic 바인딩(`{target}.{member}`)은 cross-module const 인라인 대상이 아니다.
        // canon 은 target export(예 scalar default 42)를 가리키지만 실제 값은 그 member 라, 인라인하면
        // import 이름이 target 전체 값으로 잘못 치환된다(rename 경로와도 충돌). synthetic 은 skip.
        if (canon.synthetic_member != null) continue;
        const Lookup = struct {
            sem: @import("../graph/module.zig").ModuleSemanticData,
            sym_idx: usize,
        };
        const lookup = blk: {
            var scope = profile.beginMaybe(profile_cats.lookup);
            defer scope.end();
            const target_module = self.graph.getModule(canon.module_index) orelse continue;
            // 순환 그룹 멤버는 ESM TDZ 순서 보장이 깨져 const inline 안전성을 잃는다 (D065).
            if (target_module.isInCycle()) continue;
            const target_sem = target_module.semantic orelse continue;
            // Canonical export-name resolution is a string contract. It does
            // not identify an ESM local binding for CJS/virtual fallbacks, so
            // const facts require the canonical module's exact local export SID.
            // Re-exports and namespace exports have no local scalar binding here.
            const export_entry = self.export_map.get(.{
                .module_index = canon.module_index.toU32(),
                .name = canon.export_name,
            }) orelse continue;
            if (export_entry.binding.kind != .local) continue;
            const target_sym_idx = target_module.exportBindingSemanticIndex(export_entry.binding) orelse continue;
            break :blk Lookup{
                .sem = target_sem,
                .sym_idx = target_sym_idx,
            };
        };
        const target_sym_idx = lookup.sym_idx;
        const target_sym = lookup.sem.symbols.items[target_sym_idx];
        // Symbol 은 kind 만 들고 numeric text 는 사이드테이블에서 lookup (#2505).
        const cv = blk: {
            if (target_sym.const_kind == .none) break :blk semantic_symbol.ConstValue{};
            const text = if (target_sym.const_kind == .number)
                lookup.sem.numericConstText(@intCast(target_sym_idx))
            else
                "";
            break :blk semantic_symbol.ConstValue{ .kind = target_sym.const_kind, .number_text = text };
        };
        if (cv.kind == .none or !cv.isSafeToInline()) continue;
        // const promotion: `let` 선언에 const_value가 설정되어 있어도 재할당이 있다면 skip.
        // `const`는 재할당 불가라 write_count가 무조건 0. `let` + write_count>0는 inline 금지.
        // 예: `export let counter = 42; counter++;` → counter 참조를 42로 inline하면 버그.
        if (target_sym.write_count > 0) continue;
        // Direct eval/with can write mutable bindings without a static write
        // edge. Consult the exact provider binding's current graph scope,
        // including descendant eval, rather than the importer's environment.
        if (target_sym.kind == .variable_let or target_sym.kind == .variable_var) {
            if (target_sym.scope_id.isNone() or target_sym.scope_id.toIndex() >= lookup.sem.scopes.len) continue;
            if (lookup.sem.scopes[target_sym.scope_id.toIndex()].blocksMangling()) continue;
        }
        // The cached local SID is linker-derived. If it is absent, preserve
        // this fact under the exact scanner-owned source identity without
        // publishing a repaired ImportBinding field or consulting a name map.
        const local_sym = crossModuleConstImportLocalSemanticIndex(m, &sem, ib) orelse continue;
        try const_values.put(self.allocator, local_sym, cv);
        // (#4557 B-precise, [1][2]) 이 const 의 re-export 체인 전체(중간 barrel 포함)를 diskPath 로
        // 수집. canon 까지 clean named `.re_export` 로 못 따라가면 incomplete → 소비자 crude-b 폴백.
        if (collector) |c| {
            const complete = collectConstProviderChain(self, rec.resolved, ib.imported_name, canon.module_index, &c.paths) catch false;
            if (!complete) c.incomplete = true;
        }
    }
    return const_values;
}

/// (#4557 B-precise, [1][2]) 소비자가 import 하는 const 의 re-export 체인을 `start`(직접 import
/// 대상)에서 `canon_mi`(canonical origin)까지 따라가며 **방문 모든 모듈의 diskPath**(query strip,
/// changed_files 도메인 일치)를 `out` 에 넣는다. clean named `.re_export` forwarding 만 따라간다.
/// canon 에 확실히 도달하면 `true`(체인 전체 정확 수집). star/namespace re-export·.local 위장·cjs·
/// 깊이초과 등 정밀 추적 불가 시 `false` → caller 가 소비자를 crude-b(무조건 evict) 폴백.
/// **불변식**: `true` 를 반환하면 `out` 에 canon 을 포함한 체인 전체가 누락 없이 들어있다(over-
/// collect 도 wrong-complete 도 아님 — 실제 resolver 와 동일 edge 만 따라가고 canon 도달을 확인).
fn collectConstProviderChain(
    self: *const Linker,
    start: ModuleIndex,
    name: []const u8,
    canon_mi: ModuleIndex,
    out: *std.StringHashMapUnmanaged(void),
) !bool {
    var cur = start;
    var cur_name = name;
    var depth: u32 = 0;
    while (depth <= 100) : (depth += 1) { // linker max_chain_depth 와 동형 상한
        const cm = self.graph.getModule(cur) orelse return false;
        try out.put(self.allocator, cm.diskPath(), {});
        if (@backingInt(cur) == @backingInt(canon_mi)) return true; // origin 도달 → 완전
        const entry = self.export_map.get(.{ .module_index = @intCast(@backingInt(cur)), .name = cur_name }) orelse return false;
        if (entry.binding.kind != .re_export) return false; // .local(위장 re-export 포함)/star/ns → 추적 불가
        const rec_idx = entry.binding.import_record_index orelse return false;
        if (std.mem.eql(u8, entry.binding.local_name, "*")) return false; // namespace re-export
        if (rec_idx >= cm.import_records.len) return false;
        const next = cm.import_records[rec_idx].resolved;
        if (next.isNone()) return false;
        cur = next;
        cur_name = entry.binding.local_name;
    }
    return false; // 깊이 초과 → 폴백
}

/// namespace 리스트의 소유권을 이동하고, namespace preamble을 CJS preamble과 합친다.
/// ns_rewrite_list와 ns_inline_list는 이 함수 호출 후 deinit된다.
pub fn finalizeNamespaceData(
    allocator: std.mem.Allocator,
    ns_rewrite_list: *std.ArrayList(LinkingMetadata.NsMemberRewrites.Entry),
    ns_inline_list: *std.ArrayList(LinkingMetadata.NsInlineObjects.Entry),
    cjs_import_preamble: ?[]const u8,
    /// A wrapped module declares the variables outside of its factory.
    assign_only: bool,
) !struct {
    rewrites: LinkingMetadata.NsMemberRewrites,
    inlines: LinkingMetadata.NsInlineObjects,
    combined_preamble: ?[]const u8,
} {
    const ns_rewrites: LinkingMetadata.NsMemberRewrites = if (ns_rewrite_list.items.len > 0)
        .{ .entries = try allocator.dupe(LinkingMetadata.NsMemberRewrites.Entry, ns_rewrite_list.items) }
    else
        .{};
    ns_rewrite_list.deinit(allocator);

    const ns_inlines: LinkingMetadata.NsInlineObjects = if (ns_inline_list.items.len > 0)
        .{ .entries = try allocator.dupe(LinkingMetadata.NsInlineObjects.Entry, ns_inline_list.items) }
    else
        .{};
    ns_inline_list.deinit(allocator);

    // namespace 변수 선언을 preamble에 추가: var gql = {parse: parse, ...};
    var ns_preamble = PreambleWriter.init(allocator);
    defer ns_preamble.deinit();
    for (ns_inlines.entries) |entry| {
        if (entry.object_literal.len == 0) continue;
        try ns_preamble.writeNamespaceObject(entry.var_name, entry.object_literal, assign_only);
    }
    const combined_preamble = try ns_preamble.concatWith(cjs_import_preamble);

    return .{
        .rewrites = ns_rewrites,
        .inlines = ns_inlines,
        .combined_preamble = combined_preamble,
    };
}

/// Dev mode용 LinkingMetadata를 생성한다.
///
/// 프로덕션 buildMetadataForAst와의 차이:
///   - renames: named import에 한해 namespace 접근 패턴 renames 생성
///   - cjs_import_preamble: `__ns_N = __zntc_require("./path")` 형태 (namespace 할당)
///   - final_exports: 모든 모듈에 `exports.x = x;` 형태 (entry만이 아닌 전체)
pub fn buildDevMetadataForAst(
    self: *const Linker,
    ast: *const Ast,
    module_index: u32,
) !LinkingMetadata {
    const m_opt = self.getModule(module_index);
    if (m_opt == null) {
        return .{
            .skip_nodes = try std.DynamicBitSet.initEmpty(self.allocator, 0),
            .renames = .empty,
            .final_exports = null,
            .symbol_ids = &.{},
            .allocator = self.allocator,
        };
    }

    const m = m_opt.?;
    try self.prepareEsmInteropRuntimeNamesIfNeeded();
    try @constCast(self).ensureHmrRuntimeInternalNames();

    // CJS 래핑 모듈은 dev mode에서도 기존대로 유지
    if (m.wrap_kind == .cjs) {
        const node_count = ast.nodes.items.len;
        return .{
            .skip_nodes = try std.DynamicBitSet.initEmpty(self.allocator, node_count),
            .renames = .empty,
            .final_exports = null,
            .symbol_ids = if (m.semantic) |sem| sem.symbol_ids else &.{},
            .cjs_import_preamble = null,
            .allocator = self.allocator,
        };
    }

    var skip_nodes = try buildSkipNodes(self.allocator, ast, true);
    errdefer skip_nodes.deinit();

    // 2. __zntc_require preamble 생성
    var dev_preamble = PreambleWriter.init(self.allocator);
    defer dev_preamble.deinit();
    dev_preamble.minify = self.minify_whitespace;
    dev_preamble.to_esm_name = (try self.currentEsmInteropRuntimeNames()).get(.to_esm);

    // bindings를 import_record_index별로 분류
    const RecordInfo = struct {
        default_local: ?[]const u8 = null,
        namespace_local: ?[]const u8 = null,
        named_start: u32 = 0,
        named_count: u32 = 0,
    };
    const record_infos = try self.allocator.alloc(RecordInfo, m.import_records.len);
    defer self.allocator.free(record_infos);
    @memset(record_infos, RecordInfo{});

    var total_named: u32 = 0;
    for (m.import_bindings) |ib| {
        if (ib.import_record_index >= m.import_records.len) continue;
        const info = &record_infos[ib.import_record_index];
        switch (ib.kind) {
            .default => info.default_local = ib.local_name,
            .namespace => info.namespace_local = ib.local_name,
            .named => {
                info.named_count += 1;
                total_named += 1;
            },
        }
    }

    // prefix sum + write cursor 리셋을 한 패스로
    var prefix: u32 = 0;
    for (record_infos) |*info| {
        info.named_start = prefix;
        prefix += info.named_count;
        info.named_count = 0;
    }

    const named_bindings = try self.allocator.alloc(PreambleWriter.NamePair, total_named);
    defer self.allocator.free(named_bindings);

    for (m.import_bindings) |ib| {
        if (ib.import_record_index >= m.import_records.len) continue;
        if (ib.kind != .named) continue;
        const info = &record_infos[ib.import_record_index];
        named_bindings[info.named_start + info.named_count] = .{ .local = ib.local_name, .imported = ib.imported_name };
        info.named_count += 1;
    }

    // namespace 접근 패턴: named import → namespace 변수 프로퍼티 접근.
    // 호이스팅된 함수에서 import binding을 안전하게 참조하기 위해
    // 개별 구조분해 대신 namespace 객체를 사용한다 (rolldown 방식).
    //
    // Before: var { useState } = __zntc_require("react");  (inside __esm, function-scoped)
    // After:  __ns_0 = __zntc_require("react");             (inside __esm, assign-only)
    //         var __ns_0;                                   (hoisted outside __esm)
    //         → codegen: useState → __ns_0.useState

    // record별 namespace 변수명 생성
    var ns_record_count: u32 = 0;
    for (record_infos[0..m.import_records.len]) |info_r| {
        if (info_r.named_count > 0) ns_record_count += 1;
    }

    var dev_ns_vars: ?[][]const u8 = null;
    const ns_var_for_record = try self.allocator.alloc(?[]const u8, m.import_records.len);
    defer self.allocator.free(ns_var_for_record);
    @memset(ns_var_for_record, null);

    if (ns_record_count > 0) {
        const vars = try self.allocator.alloc([]const u8, ns_record_count);
        var vi: u32 = 0;
        for (record_infos[0..m.import_records.len], 0..) |info_r, ri| {
            if (info_r.named_count > 0) {
                vars[vi] = try std.fmt.allocPrint(self.allocator, NS_VAR_PREFIX ++ "{d}_{d}", .{ module_index, vi });
                ns_var_for_record[ri] = vars[vi];
                vi += 1;
            }
        }
        dev_ns_vars = vars;
    }
    errdefer if (dev_ns_vars) |vars| {
        for (vars) |v| self.allocator.free(v);
        self.allocator.free(vars);
    };

    // named binding의 symbol_id → "ns_var.imported_name" renames 등록
    var renames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    errdefer renames.deinit(self.allocator);
    var owned_rename_values: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (owned_rename_values.items) |v| self.allocator.free(v);
        owned_rename_values.deinit(self.allocator);
    }

    if (ns_record_count > 0) {
        if (m.semantic != null) {
            for (m.import_bindings) |ib| {
                if (ib.kind != .named) continue;
                if (ib.import_record_index >= m.import_records.len) continue;
                const ns_var = ns_var_for_record[ib.import_record_index] orelse continue;
                const import_identity = m.checkedImportBindingIdentity(ib) catch return error.InvalidImportLocalSymbol;
                const sym_id = import_identity.symbol.semanticIndex() orelse continue;
                const rename = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ ns_var, ib.imported_name });
                try owned_rename_values.append(self.allocator, rename);
                try renames.put(self.allocator, sym_id, rename);
            }
        }
    }

    for (m.import_records, 0..) |rec, i| {
        if (rec.resolved.isNone()) continue;
        if (rec.kind == .dynamic_import) continue;

        const info = record_infos[i];
        if (info.default_local == null and info.namespace_local == null and info.named_count == 0) continue;

        // dev_id: 번들 진입 시 한 번 계산된 모듈 ID (ID 일원화)
        const resolved_mod_ptr = self.graph.getModule(rec.resolved);
        const resolved_path = if (resolved_mod_ptr) |rmp| rmp.dev_id else rec.specifier;

        // CJS 타겟이면 __toESM 래핑 (default/namespace import에서 CJS interop 필요)
        const is_cjs_target = resolved_mod_ptr != null and resolved_mod_ptr.?.wrap_kind == .cjs;

        if (info.namespace_local) |ns_local| {
            try dev_preamble.writeDevRequireInterop(ns_local, resolved_path, null, is_cjs_target, false);
        }
        if (info.default_local) |def_local| {
            try dev_preamble.writeDevRequireInterop(def_local, resolved_path, ".default", is_cjs_target, false);
        }
        if (info.named_count > 0) {
            // namespace 접근 패턴: assign-only (var는 esm_wrap에서 호이스팅)
            if (ns_var_for_record[i]) |ns_var| {
                try dev_preamble.writeDevRequireInterop(ns_var, resolved_path, null, is_cjs_target, true);
            }
        }
    }

    const cjs_import_preamble = try dev_preamble.toOwned();

    // 3. exports 할당 생성 (모든 모듈, entry 여부 무관)
    var final_exports: ?[]const u8 = null;
    if (m.export_bindings.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);

        for (m.export_bindings) |eb| {
            if (eb.kind.isReExportAll()) continue;
            if (std.mem.eql(u8, eb.exported_name, "*")) continue;

            // exports.name = local_name;
            // re-export의 경우: exports.name = __zntc_require("./dep").name;
            if (eb.kind == .re_export) {
                if (eb.import_record_index) |iri| {
                    if (iri < m.import_records.len) {
                        const irec = m.import_records[iri];
                        if (!irec.resolved.isNone()) {
                            const re_path = if (self.graph.getModule(irec.resolved)) |re_m| re_m.dev_id else irec.specifier;
                            try buf.appendSlice(self.allocator, "exports.");
                            try buf.appendSlice(self.allocator, eb.exported_name);
                            try buf.appendSlice(self.allocator, " = __zntc_require(\"");
                            try buf.appendSlice(self.allocator, re_path);
                            try buf.appendSlice(self.allocator, "\").");
                            try buf.appendSlice(self.allocator, m.exportBindingLocalName(eb));
                            try buf.appendSlice(self.allocator, ";\n");
                            continue;
                        }
                    }
                }
            }

            try buf.appendSlice(self.allocator, "exports.");
            try buf.appendSlice(self.allocator, eb.exported_name);
            try buf.appendSlice(self.allocator, " = ");
            try buf.appendSlice(self.allocator, m.exportBindingLocalName(eb));
            try buf.appendSlice(self.allocator, ";\n");
        }

        if (buf.items.len > 0) {
            final_exports = try self.allocator.dupe(u8, buf.items);
        }
    }

    const sem = m.semantic orelse return .{
        .skip_nodes = skip_nodes,
        .renames = renames,
        .final_exports = final_exports,
        .symbol_ids = &.{},
        .cjs_import_preamble = cjs_import_preamble,
        .dev_ns_vars = dev_ns_vars,
        .owned_rename_values = owned_rename_values,
        .allocator = self.allocator,
    };

    return .{
        .skip_nodes = skip_nodes,
        .renames = renames,
        .final_exports = final_exports,
        .symbol_ids = sem.symbol_ids,
        .cjs_import_preamble = cjs_import_preamble,
        .dev_ns_vars = dev_ns_vars,
        .owned_rename_values = owned_rename_values,
        .allocator = self.allocator,
    };
}

/// 특정 모듈에 대한 LinkingMetadata를 생성한다 (원본 AST 기준, 테스트용).
pub fn buildMetadata(self: *const Linker, module_index: u32, is_entry: bool) !LinkingMetadata {
    const m_opt = self.getModule(module_index);
    if (m_opt == null) {
        return .{
            .skip_nodes = try std.DynamicBitSet.initEmpty(self.allocator, 0),
            .renames = .empty,
            .final_exports = null,
            .symbol_ids = &.{},
            .allocator = self.allocator,
        };
    }

    const m = m_opt.?;
    const ast = m.ast orelse {
        return .{
            .skip_nodes = try std.DynamicBitSet.initEmpty(self.allocator, 0),
            .renames = .empty,
            .final_exports = null,
            .symbol_ids = &.{},
            .allocator = self.allocator,
        };
    };

    const node_count = ast.nodes.items.len;
    var skip_nodes = try std.DynamicBitSet.initEmpty(self.allocator, node_count);
    errdefer skip_nodes.deinit();
    var renames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    errdefer renames.deinit(self.allocator);

    // 1. import_declaration → 전체 스킵
    for (ast.nodes.items, 0..) |node, node_idx| {
        if (node.tag == .import_declaration) {
            skip_nodes.set(node_idx);
        }
    }

    // 2. export 키워드 처리
    for (ast.nodes.items, 0..) |node, node_idx| {
        switch (node.tag) {
            .export_named_declaration => {
                const e = node.data.extra;
                if (e + 3 >= ast.extra_data.items.len) continue;
                const decl_idx_raw = ast.extra_data.items[e];
                const decl_idx: NodeIndex = @fromBackingInt(@intCast(decl_idx_raw));
                const source_idx: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[e + 3]));

                if (!decl_idx.isNone()) {
                    // export const x = 1; → export 노드 스킵, declaration은 유지
                    // codegen은 skip_nodes에 있으면 emitNode를 건너뜀.
                    // declaration을 직접 출력하기 위해 export_named_declaration을 스킵하고
                    // declaration 노드만 남김.
                    // 하지만 이렇게 하면 declaration도 스킵됨...
                    // 대신: export_named_declaration을 스킵하지 않고,
                    // codegen에서 linking 모드일 때 "export " 키워드만 생략하도록 함.
                    // → skip_nodes 대신 codegen 분기로 처리 (PR #5 codegen 수정에서)
                } else if (!source_idx.isNone()) {
                    // export { x } from './dep' — re-export: 전체 스킵
                    skip_nodes.set(node_idx);
                } else {
                    // export { x } — 로컬 export: 전체 스킵 (심볼은 이미 선언됨)
                    skip_nodes.set(node_idx);
                }
            },
            .export_default_declaration => {
                // export default expr — 비-엔트리 모듈에서는 스킵
                if (!is_entry) {
                    skip_nodes.set(node_idx);
                }
            },
            .export_all_declaration => {
                // export * from './dep' — 전체 스킵
                skip_nodes.set(node_idx);
            },
            else => {},
        }
    }

    const sem = m.semantic orelse return .{
        .skip_nodes = skip_nodes,
        .renames = renames,
        .final_exports = null,
        .symbol_ids = &.{},
        .allocator = self.allocator,
    };
    var import_binding_name_index = try buildMetadataImportBindingNameIndex(self.allocator, m.import_bindings);
    defer import_binding_name_index.deinit(self.allocator);

    // 3. import 바인딩: import된 심볼을 canonical 이름으로 치환
    // import binding의 심볼 인덱스를 모듈 스코프에서 이름으로 조회
    if (sem.scope_maps.len > 0) {
        for (m.import_bindings) |ib| {
            if (ib.import_record_index >= m.import_records.len) continue;
            const rec = m.import_records[ib.import_record_index];
            if (rec.resolved.isNone()) continue;
            const sym_idx = importBindingLocalSemanticIndex(
                self,
                ib,
                m,
                &sem,
                &sem.scope_maps[0],
                module_index,
            ) orelse continue;

            const target_name = self.getCanonicalByRef(ib.symbol) orelse ib.imported_name;
            const local_name = m.symbolName(@fromBackingInt(sym_idx)) orelse continue;

            if (!std.mem.eql(u8, local_name, target_name)) {
                try renames.put(self.allocator, sym_idx, target_name);
            }
        }
    }

    // 4. 이 모듈 자체의 top-level 심볼 리네임 (이름 충돌로 인한)
    if (sem.scope_maps.len > 0) {
        const module_scope = sem.scope_maps[0];
        var sit = module_scope.iterator();
        while (sit.next()) |scope_entry| {
            const owner_index = (try metadataRootScopeMapOwner(self, m, &sem, &import_binding_name_index, scope_entry.key_ptr.*, scope_entry.value_ptr.*)) orelse continue;
            const sym_idx = owner_index;
            const symbol_id = bundler_symbol.SymbolID.make(m.index, sym_idx);
            if (self.rename_table.get(symbol_id)) |renamed| {
                try renames.put(self.allocator, @intCast(sym_idx), renamed);
            }
        }
    }

    // 5. 엔트리 포인트: final exports
    var owned_rename_values: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (owned_rename_values.items) |v| self.allocator.free(v);
        owned_rename_values.deinit(self.allocator);
    }
    const final_export_entries = try self.buildFinalExports(
        is_entry,
        module_index,
        m.export_bindings,
        &owned_rename_values,
    );

    return .{
        .skip_nodes = skip_nodes,
        .renames = renames,
        .final_exports = null,
        .final_export_entries = final_export_entries,
        .symbol_ids = sem.symbol_ids,
        .owned_rename_values = owned_rename_values,
        .allocator = self.allocator,
    };
}
