//! ESM 래퍼 (__esm) — emitEsmWrappedModule + export getter

const std = @import("std");
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const ModuleType = types.ModuleType;
const WrapKind = types.WrapKind;
const rt = @import("runtime/runtime_helpers.zig");
const rt_names = @import("../../../runtime_helper_names.zig");
const Module = @import("../graph/module.zig").Module;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const ast_mod = @import("../../../parser/ast.zig");
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const ast_walk = @import("../../../parser/ast_walk.zig");
const Transformer = @import("../../../transformer/transformer.zig").Transformer;
const RuntimeHelpers = @import("../../../transformer/runtime_helper_bits.zig").RuntimeHelpers;
const Codegen = @import("../../../codegen/codegen.zig").Codegen;
const CodegenOptions = @import("../../../codegen/codegen.zig").CodegenOptions;
const SourceMap = @import("../../../codegen/sourcemap.zig");
const text_moves = @import("../../../codegen/text_moves.zig");
const TextPosition = text_moves.TextPosition;
const cg_options = @import("../../../codegen/options.zig");
const Linker = @import("../linking/linker.zig").Linker;
const wrapped_external = @import("../linking/wrapped_external.zig");
const import_usage = @import("../analysis/import_usage.zig");
const ExportsObject = @import("unused_exports.zig").ExportsObject;
const strict_output = @import("strict_output.zig");
const LinkingMetadata = @import("../linking/linker.zig").LinkingMetadata;
const CJS_NS_EXPORT_NAME = @import("../linking/linker.zig").CJS_NS_EXPORT_NAME;
const RenameTable = @import("../symbol/symbol.zig").RenameTable;

const statement_shaker = @import("../tree_shaking/statement_shaker.zig");
const stmt_info_mod = @import("../analysis/stmt_info.zig");
const ExportBinding = @import("../symbol/binding_scanner.zig").ExportBinding;
const symbol_mod = @import("../symbol/symbol.zig");
const SymbolRef = symbol_mod.SymbolRef;
const semantic_symbol = @import("../../../semantic/symbol.zig");
const parent = @import("emitter.zig");
const EmitOptions = parent.EmitOptions;
const resolveNodeName = parent.resolveNodeName;
const needsPropertyQuote = parent.needsPropertyQuote;
const collectImportBindingNames = parent.collectImportBindingNames;
const appendRunBeforeMainCalls = parent.appendRunBeforeMainCalls;
const appendIndented = parent.appendIndented;
const appendModuleCall = parent.appendModuleCall;

/// SymbolRef가 `mod` 소유의 alias일 때 AliasId를 반환. 다른 모듈/공간이거나
/// invalid면 null. 아래 두 helper의 공통 unpack 단계.
fn localAliasId(ref: SymbolRef, mod: *const Module) ?symbol_mod.AliasId {
    return switch (ref) {
        .alias => |a| if (a.module == mod.index and !a.symbol.isNone()) a.symbol else null,
        .semantic => null,
    };
}

/// ExportBinding.symbol이 현재 모듈의 synthetic_default 심볼인지 확인.
/// 현재 모듈의 `_default = <expr>` 할당을 참조할 수 있음을 의미.
fn isSyntheticDefault(ref: SymbolRef, mod: *const Module) bool {
    return switch (ref) {
        .alias => false,
        .semantic => |s| blk: {
            if (s.module != mod.index or s.symbol.isNone()) break :blk false;
            const sem = mod.semantic orelse break :blk false;
            const idx: u32 = @backingInt(s.symbol);
            if (idx >= sem.symbols.items.len) break :blk false;
            const sk = sem.symbols.items[idx].synthetic_kind orelse break :blk false;
            break :blk sk == .default_export;
        },
    };
}

/// metadata.zig 의 동명 함수와 같은 규칙 — **`isNodeEsm`** (`isEsm` 아님, #4659).
inline fn cjsInteropMode(options: *const EmitOptions, importer: *const Module) types.Interop {
    if (options.platform == .react_native) return .babel;
    return if (importer.def_format.isNodeEsm()) .node else .babel;
}

/// synthetic default(`_default`)의 확정 이름. 충돌 시 linker/mangler 가 `_default$1` 등으로
/// 바꾼 것을 metadata 가 들고 있다(없으면 fallback `_default`). 값은 metadata 소유(borrow) —
/// hoisted_var_names 수집 시 dupe 불요(emitEsmWrappedModule 의 여러 site 가 이미 그렇게 쓴다).
fn defaultExportName(metadata: ?*const LinkingMetadata) []const u8 {
    return if (metadata) |md| md.default_export_name else "_default";
}

/// re_export_alias에 linker가 주입한 canonical_name을 반환. null이면
/// alias 심볼이 아니거나 linker가 resolve하지 못한 경우.
/// re-export 의 source 모듈을 resolve. resolved + non-self-cycle 인 정상 record 만 반환,
/// 그 외 (record_idx 누락 / out-of-range / resolved=none / self-cycle) 는 null.
/// 두 site (getter emit, init-call emit) 에서 공통 사용 (#2398). caller 는 반환 모듈의
/// `is_included` 를 검사해 tree-shake 제거 시 emit 생략.
inline fn resolvedReExportSource(l: *const Linker, m: *const Module, eb: ExportBinding) ?*const Module {
    const rec_idx = eb.import_record_index orelse return null;
    if (rec_idx >= m.import_records.len) return null;
    const src_idx = m.import_records[rec_idx].resolved;
    if (src_idx.isNone()) return null;
    if (src_idx == m.index) return null;
    return l.graph.getModule(src_idx);
}

/// re-export-like binding 판정. `.re_export` 로 정상 분류된 경우 + barrel alias
/// (`import X from './y'; export { X }`) 가 binding_scanner 에서 `.local` 로 정규화됐지만
/// `import_record_index` 가 남아있는 케이스 (#1321) 를 함께 catch. getter emit /
/// init-call emit / star getter resolution 세 site 에서 일관된 가드.
inline fn isReExportLike(eb: ExportBinding) bool {
    return eb.kind == .re_export or eb.import_record_index != null;
}

/// scope-hoisted re-export 의 target 모듈 + canonical name. tree-shake 로 제거된
/// source 또는 unresolved record 는 null (caller 가 getter 생략). 데이터만 반환해
/// `makeStarGetterValue` 의 inferred error set 재귀 cycle 을 회피.
const ReExportTarget = struct {
    mod: *const Module,
    index: u32,
    name: []const u8,
};

inline fn resolveReExportTarget(
    l: *const Linker,
    src_mod: *const Module,
    src_eb: ExportBinding,
) ?ReExportTarget {
    if (shouldSkipTreeShakenReExportSource(l, src_mod, src_eb)) return null;
    const rec_idx = src_eb.import_record_index orelse return null;
    if (rec_idx >= src_mod.import_records.len) return null;
    const target_idx = src_mod.import_records[rec_idx].resolved;
    if (target_idx.isNone() or target_idx == src_mod.index) return null;
    const target_mod = l.graph.getModule(target_idx) orelse return null;
    return .{
        .mod = target_mod,
        .index = @backingInt(target_idx),
        .name = src_mod.exportBindingLocalName(src_eb),
    };
}

inline fn shouldSkipTreeShakenReExportSource(l: *const Linker, m: *const Module, eb: ExportBinding) bool {
    if (!l.tree_shaker_active) return false;
    const rec_idx = eb.import_record_index orelse return false;
    if (rec_idx >= m.import_records.len) return false;
    const src_idx = m.import_records[rec_idx].resolved;
    if (src_idx.isNone()) return true;
    if (src_idx == m.index) return false;
    const src_mod = l.graph.getModule(src_idx) orelse return true;
    return !src_mod.is_included;
}

/// An owned re-export evaluates its dependency through real source AST.
/// Its namespace getter must read the live provider value, not a legacy
/// synthetic-default snapshot or a second initializer expression.
fn ownedLiveReExportTarget(l: *const Linker, module: *const Module, exported: ExportBinding, options: *const EmitOptions) ?ReExportTarget {
    if (!options.preserve_modules or (options.format != .esm and options.format != .cjs) or exported.has_default_export_facade or !isReExportLike(exported)) return null;
    const record_index = exported.import_record_index orelse return null;
    if (record_index >= module.import_records.len) return null;
    const record = module.import_records[record_index];
    var owned = record.kind == .re_export and record.callsite_lowered;
    var name = exported.local_name;
    if (!owned) {
        const node = exported.local_symbol_node orelse return null;
        const semantic = module.semantic orelse return null;
        if (node.isNone() or @backingInt(node) >= semantic.symbol_ids.len) return null;
        const sid = semantic.symbol_ids[@backingInt(node)] orelse return null;
        for (module.import_bindings) |binding| {
            if (binding.import_record_index != record_index or binding.kind == .namespace or !binding.guarded_eager_init_lowered) continue;
            const local = @import("../symbol/binding_scanner.zig").resolveImportLocalSymbol(binding, .{ .module_index = module.index, .ast = if (module.ast) |*ast| ast else null, .symbol_ids = semantic.symbol_ids, .symbols = semantic.symbols.items });
            if (local.semanticIndex() != @as(?u32, sid)) continue;
            owned = true;
            name = binding.imported_name;
            break;
        }
    }
    if (!owned or record.resolved.isNone() or record.resolved == module.index) return null;
    const target = l.graph.getModule(record.resolved) orelse return null;
    if (target.wrap_kind != .esm or target.in_async_cone) return null;
    return .{ .mod = target, .index = target.index.toU32(), .name = name };
}

inline fn shouldEmitSyntheticDefaultReExport(l: ?*const Linker, m: *const Module, eb: ExportBinding) bool {
    const linker = l orelse return true;
    if (!linker.tree_shaker_active) return true;
    if (shouldSkipTreeShakenReExportSource(linker, m, eb)) return false;
    const shaker = linker.reachability orelse return true;
    const module_index = m.index.toU32();
    return shaker.isExportUsed(module_index, "default") or
        shaker.isExportUsed(module_index, @import("../analysis/reachability.zig").ALL_EXPORTS_SENTINEL);
}

fn sameImportedSourceLocal(module: *const Module, exported: ExportBinding, imported: @import("../symbol/binding_scanner.zig").ImportBinding) bool {
    return @import("../symbol/canonical_export.zig").sameImportedSourceLocal(module, exported, imported);
}

/// `import { x } from "pkg"; export { x };` of an external module: the import has the variable.
fn importedFromExternal(module: *const Module, exported: ExportBinding) ?@import("../symbol/binding_scanner.zig").ImportBinding {
    for (module.import_bindings) |ib| {
        if (ib.import_record_index >= module.import_records.len) continue;
        const rec = module.import_records[ib.import_record_index];
        if (!rec.is_external or !rec.resolved.isNone() or rec.kind != .static_import) continue;
        if (exported.import_record_index) |index| if (index != ib.import_record_index) continue;
        if (sameImportedSourceLocal(module, exported, ib)) return ib;
    }
    return null;
}

/// In CommonJS output the variable of the import holds the module, and `renames` has the way to the value.
fn importedMember(module: *const Module, binding: @import("../symbol/binding_scanner.zig").ImportBinding, metadata: anytype) !?[]const u8 {
    const md = metadata orelse return null;
    const symbol = (try module.checkedImportBindingIdentity(binding)).symbol.semanticIndex() orelse return null;
    return if (md.member_imports.contains(symbol)) md.renames.get(symbol) else null;
}

/// Output names may use a scanner-owned source anchor when the cached local
/// SymbolRef is absent. A present mismatched ref and anchorless analyzed import
/// still fail closed; the ImportBinding itself is never repaired.
fn checkedImportBindingOutputName(
    module: *const Module,
    binding: @import("../symbol/binding_scanner.zig").ImportBinding,
    linker: ?*const Linker,
) error{InvalidImportLocalSymbol}![]const u8 {
    const identity = try module.checkedImportBindingIdentity(binding);
    return if (linker) |l| l.getCanonicalByRef(identity.symbol) orelse identity.name else identity.name;
}

/// Keep the graph's explicit self-cycle diagnostic as the build result. Such
/// an export has no runtime local name and must not fabricate a getter value.
fn rejectedSelfReExport(l: *const Linker, module: *const Module, exported: ExportBinding) bool {
    if (exported.kind != .re_export or std.mem.eql(u8, exported.exported_name, "default")) return false;
    const actual = l.getModule(module.index.toU32()) orelse return false;
    const binding = actual.findExportBinding(exported.exported_name) orelse return false;
    if (!std.meta.eql(binding.*, exported)) return false;
    const record = exported.import_record_index orelse return false;
    if (record >= actual.import_records.len or actual.import_records[record].resolved != actual.index) return false;
    for (l.graph.diagnostics.items) |diagnostic| {
        if (diagnostic.code == .circular_reexport and diagnostic.severity == .@"error" and
            std.mem.eql(u8, diagnostic.file_path, actual.path) and std.meta.eql(diagnostic.span, exported.local_span)) return true;
    }
    return false;
}

fn reExportAliasCanonicalName(ref: SymbolRef, mod: *const Module) ?[]const u8 {
    const id = localAliasId(ref, mod) orelse return null;
    const table = mod.alias_table orelse return null;
    if (!table.hasCanonicalName(id)) return null;
    return table.getCanonicalName(id);
}

pub const EsmEmitResult = struct {
    code: []const u8,
    mappings: ?[]SourceMap.Mapping = null,
    /// codegen builder 의 names 배열 (mangler rename 발생 시 원본 식별자 이름).
    /// `mappings[i].name_index` 가 가리키는 module-local 인덱스.
    names: []const []const u8 = &.{},
    /// `CompiledModule.entry_chain` 참조. runBeforeMain은 parent emitter가 module
    /// output 앞쪽에 직접 emit하므로 ESM-wrap 본문에는 넣지 않는다 (#3345).
    entry_chain: ?[]const u8 = null,
    exports_object: ?ExportsObject = null,
};

// NOTE: 본 함수의 hoisted_var_names 수집 사이트 들은 모두 `arena_alloc.dupe` 로
// `getText` (string_table slice) 와 `resolveNodeName` (metadata.renames borrowed slice)
// 을 owned 화. 둘 다 후속 처리에서 dangling 가능 (#2429: per-chunk recompute 가
// canonical_strings free).
pub fn emitEsmWrappedModule(
    allocator: std.mem.Allocator,
    arena_alloc: std.mem.Allocator,
    esm_ast: *const Ast,
    root: NodeIndex,
    module: *const Module,
    semantic_symbol_ids: []const ?u32,
    metadata: ?*const LinkingMetadata,
    linker: ?*const Linker,
    emit_options: anytype,
) !EsmEmitResult {
    var chunk_options = emit_options.*;
    if (chunk_options.preserve_modules or (chunk_options.code_splitting and !chunk_options.dev_mode))
        chunk_options.entry_error_guard = false; // `Linker.writesGuard`
    const options = &chunk_options;
    const meta_body = if (options.metafile) |r| r.start(module.index) else null;
    const worker_map = options.workerMapFor(module.path);
    // RFC #3940 L.4c-2a-ii: wrapper-name 을 build-scope rename_table 경유로. parity 로 byte-identical.
    const rename_tbl: ?*const RenameTable = if (linker) |l| &l.rename_table else null;
    const esm_factory_name = if (linker) |l|
        try l.esmFactoryRuntimeName()
    else if (options.minify_whitespace)
        rt.NAMES.ESM_FACTORY_MIN
    else
        "__esm";
    const esm_interop_names = if (linker) |l|
        try l.esmInteropRuntimeNames()
    else
        rt_names.defaultEsmInteropRuntimeNames(options.minify_whitespace);
    const hmr_names = if (linker) |l| l.currentHmrRuntimeInternalNames() else rt_names.HmrRuntimeInternalNames{};
    const rc_init_refs = try parent.requireContextInitRefs(arena_alloc, module, linker, options);
    const import_meta_hot = try parent.hotCall(arena_alloc, options, linker, module, hmr_names.make_hot);
    const dev_url = try parent.devUrl(arena_alloc, options, hmr_names);

    const init_name = try module.allocInitName(allocator, rename_tbl);
    defer allocator.free(init_name);
    const exports_name = try module.allocExportsName(allocator, rename_tbl);
    defer allocator.free(exports_name);

    // AST top-level 문장을 분류
    const root_node = esm_ast.getNode(root);
    const stmt_list = root_node.data.list;
    const all_stmts = esm_ast.extra_data.items[stmt_list.start .. stmt_list.start + stmt_list.len];

    var directive_stmts: std.ArrayList(u32) = .empty;
    defer directive_stmts.deinit(allocator);
    var in_prologue = true;
    var hoisted_stmts: std.ArrayList(u32) = .empty;
    defer hoisted_stmts.deinit(allocator);
    // #4598: TLA promise 임시변수의 리네임 반영된 이름 (없으면 null).
    var tla_var_name: ?[]const u8 = null;
    var body_stmts: std.ArrayList(u32) = .empty;
    defer body_stmts.deinit(allocator);
    // strict execution order: 함수 선언을 factory body 최상단에 배치.
    // body_stmts보다 먼저 emit되어 intra-module forward reference 보존.
    var body_func_stmts: std.ArrayList(u32) = .empty;
    defer body_func_stmts.deinit(allocator);
    var hoisted_var_names: std.ArrayList([]const u8) = .empty;
    // `var` declarations nested in top-level blocks (`if (c) { var k = 1 }`):
    // they bind module scope too, so they are hoisted out of the factory and
    // codegen writes them as assignments (esbuild alike, #4749).
    var nested_var_decls: std.AutoHashMapUnmanaged(u32, void) = .empty;
    // (#4650) top-level 로 호이스팅된 **함수 선언**의 이름.
    //
    // `function foo(){}` 선언 자체가 모듈 top-level 바인딩을 만든다. 그런데 이 이름들은
    // `hoisted_stmts` 로 가고 `hoisted_var_names` 에는 안 들어가서, 아래 dedup 이
    // **리스트 내부만** 보는 한 둘 사이의 충돌을 못 잡는다. `function clamp(){};
    // export default clamp` 이 `var clamp; function clamp(){}` 로 나가 ESM 모드에서
    // `Identifier 'clamp' has already been declared` 가 됐다.
    var hoisted_fn_names: std.ArrayList([]const u8) = .empty;
    defer hoisted_var_names.deinit(allocator);
    defer hoisted_fn_names.deinit(allocator);

    // (#4574) preserve-modules × RN downlevel: 런타임 헬퍼(`__classCallCheck` 등)를 transform 이
    // `var __classCallCheck = function(){…}` 로 인라인한 뒤, 링커가 헬퍼 모듈에서 `import
    // { __classCallCheck }` 로도 가져온다. 인라인 initializer 는 elide 되지만 hoisting 된 **이름**이
    // import 와 이중 선언(SyntaxError)이 된다. **preserve-modules 한정**으로 helper-module import
    // 로컬명을 hoisted var 에서 제외 — import 문이 그 바인딩을 선언한다(진짜 소스).
    // ⚠️ **non-preserve** 에선 helper import 가 skip 되고 assign-only preamble(`__extends = …`)로
    // 치환돼 top-level `var __extends;`(is_helper hoist)가 **필요**하므로 제외하면 안 된다(#1209 회귀).
    // 키는 `getCanonicalByRef`(rename 반영) — hoisted_var_names 가 resolveNodeName 이라 raw 로 매칭하면
    // minify/deconflict 시 놓친다(is_helper hoist 도 line 아래에서 같은 getCanonicalByRef 를 쓴다).
    var helper_import_locals: std.StringHashMapUnmanaged(void) = .empty;
    defer helper_import_locals.deinit(allocator);
    if (options.preserve_modules) {
        if (linker) |l| {
            const helper_modules = @import("../../../runtime_helper_modules.zig");
            for (module.import_bindings) |ib| {
                if (ib.import_record_index >= module.import_records.len) continue;
                const tgt = module.import_records[ib.import_record_index].resolved;
                if (tgt.isNone()) continue;
                const tm = l.graph.getModule(tgt) orelse continue;
                if (!helper_modules.isVirtualId(tm.path)) continue;
                const local = try checkedImportBindingOutputName(module, ib, l);
                try helper_import_locals.put(allocator, local, {});
            }
        }
    }

    var strict_factories: std.AutoHashMapUnmanaged(NodeIndex, @import("../linking/strict_function_context.zig").Role) = .empty;
    defer strict_factories.deinit(allocator);
    if (module.semantic) |semantic| {
        if (std.debug.runtime_safety) try @import("../linking/strict_function_context.zig").validateContext(esm_ast, semantic, arena_alloc);
        for (semantic.strict_output_context.functions) |role| {
            if (role.kind != .factory) continue;
            const slot = try strict_factories.getOrPut(allocator, role.declaration);
            if (slot.found_existing) return error.InvalidStrictFunctionRole;
            slot.value_ptr.* = role;
        }
    }

    for (all_stmts) |raw_idx| {
        const ni: NodeIndex = @fromBackingInt(@intCast(raw_idx));
        if (ni.isNone()) continue;
        const stmt_node = esm_ast.nodes.items[raw_idx];
        if (esm_ast.isTypeOnlyStatement(stmt_node)) continue;
        // The wrapper says so for the module.
        if (stmt_node.tag == .directive and strict_output.isDirective(esm_ast.getText(stmt_node.span))) continue;
        if (in_prologue and stmt_node.tag == .directive) {
            try directive_stmts.append(allocator, raw_idx);
            continue;
        }
        in_prologue = false;
        // An import statement can be left out while its names are still assigned.
        if (stmt_node.tag != .import_declaration) if (metadata) |md| if (md.skip_nodes.isSet(raw_idx)) continue;

        // export_named_declaration의 inner decl 추출 (있으면)
        const export_inner: ?NodeIndex = switch (stmt_node.tag) {
            .export_named_declaration => blk: {
                const ei = stmt_node.data.extra;
                if (ei < esm_ast.extra_data.items.len) {
                    const idx: NodeIndex = @fromBackingInt(@intCast(esm_ast.extra_data.items[ei]));
                    if (!idx.isNone()) break :blk idx;
                }
                break :blk null;
            },
            .export_default_declaration => blk: {
                const idx = stmt_node.data.unary.operand;
                if (!idx.isNone()) break :blk idx;
                break :blk null;
            },
            else => null,
        };

        const effective_tag = if (export_inner) |idx|
            esm_ast.nodes.items[@backingInt(idx)].tag
        else
            stmt_node.tag;

        const var_decl_extra: ?u32 = switch (stmt_node.tag) {
            .variable_declaration => stmt_node.data.extra,
            else => if (export_inner) |idx| blk: {
                const inner = esm_ast.nodes.items[@backingInt(idx)];
                if (inner.tag == .variable_declaration) break :blk inner.data.extra;
                break :blk null;
            } else null,
        };

        const effective_node = export_inner orelse ni;
        if (strict_factories.get(effective_node)) |role| {
            if (!module.isStatementAliveBySym(@backingInt(role.symbol))) continue;
            const raw_name = module.symbolName(role.symbol) orelse return error.InvalidStrictFunctionRole;
            const resolved = try arena_alloc.dupe(u8, resolveNodeName(metadata, @backingInt(role.binding), raw_name));
            if (options.strict_execution_order) {
                try hoisted_var_names.append(allocator, resolved);
                try body_func_stmts.append(allocator, raw_idx);
            } else {
                try hoisted_fn_names.append(allocator, resolved);
                try hoisted_stmts.append(allocator, raw_idx);
            }
            continue;
        }

        switch (effective_tag) {
            .function_declaration => {
                if (options.strict_execution_order) {
                    // strict execution order: function을 __esm factory 안에 유지하되,
                    // factory body 최상단에 배치하여 intra-module forward reference 보존.
                    // 함수명은 top-level var로 선언 (export getter 접근용).
                    // codegen이 `function foo(){}` → `foo = function(){}` 로 변환.
                    const func_node = if (export_inner) |idx|
                        esm_ast.nodes.items[@backingInt(idx)]
                    else
                        stmt_node;
                    const fn_name_idx: NodeIndex = @fromBackingInt(@intCast(esm_ast.extra_data.items[func_node.data.extra]));
                    if (!fn_name_idx.isNone()) {
                        const fn_name_node = esm_ast.nodes.items[@backingInt(fn_name_idx)];
                        if (fn_name_node.tag == .binding_identifier) {
                            const raw_name = try arena_alloc.dupe(u8, esm_ast.getText(fn_name_node.data.string_ref));
                            const resolved = try arena_alloc.dupe(u8, resolveNodeName(metadata, @backingInt(fn_name_idx), raw_name));
                            try hoisted_var_names.append(allocator, resolved);
                        }
                    } else if (stmt_node.tag == .export_default_declaration) {
                        // (#4573) 익명 `export default function(){}` — 함수명이 없어 위 분기가
                        // hoist 를 못 한다. strict 경로는 codegen 이 `_default = function(){}` 로
                        // 할당하므로(익명 class 와 동일), synthetic `_default` 를 hoist 하지 않으면
                        // `export { _default }` 가 미선언 참조(SyntaxError). RN 프리셋에서만 strict.
                        try hoisted_var_names.append(allocator, defaultExportName(metadata));
                    }
                    // body_func_stmts: factory body 최상단에 배치 → forward reference 보존
                    try body_func_stmts.append(allocator, raw_idx);
                } else {
                    // strictExecutionOrder=false: function 을 __esm factory 밖으로 호이스팅 — `function foo(){}`
                    // 선언 자체가 모듈 top-level binding 을 생성하므로 별도 `var foo` 를 추가하면 ESM 모드에서
                    // 중복 선언 에러 (bun / strict 환경). export getter 는 함수명을 직접 참조 가능.
                    //
                    // (#4650) 그 "별도 var" 는 이 분기 밖에서도 들어온다 — `export default foo`
                    // 의 else 분기가 `default_export_name` 을 무조건 var 로 추가한다. 이름을
                    // 모아 두고 emit 직전에 걸러낸다.
                    const fn_node_src = if (export_inner) |idx|
                        esm_ast.nodes.items[@backingInt(idx)]
                    else
                        stmt_node;
                    const hoisted_fn_name_idx: NodeIndex = @fromBackingInt(@intCast(esm_ast.extra_data.items[fn_node_src.data.extra]));
                    if (!hoisted_fn_name_idx.isNone()) {
                        const hoisted_fn_name_node = esm_ast.nodes.items[@backingInt(hoisted_fn_name_idx)];
                        if (hoisted_fn_name_node.tag == .binding_identifier) {
                            const raw_fn_name = try arena_alloc.dupe(u8, esm_ast.getText(hoisted_fn_name_node.data.string_ref));
                            const resolved_fn_name = try arena_alloc.dupe(u8, resolveNodeName(metadata, @backingInt(hoisted_fn_name_idx), raw_fn_name));
                            try hoisted_fn_names.append(allocator, resolved_fn_name);
                        }
                    }
                    try hoisted_stmts.append(allocator, raw_idx);
                }
            },
            .class_declaration => {
                // class는 block-scoped → var 호이스팅 + init 안에서 할당문으로 변환.
                const class_node_src = if (export_inner) |idx|
                    esm_ast.nodes.items[@backingInt(idx)]
                else
                    stmt_node;

                const class_name_idx: NodeIndex = @fromBackingInt(@intCast(esm_ast.extra_data.items[class_node_src.data.extra]));
                if (!class_name_idx.isNone()) {
                    const name_node = esm_ast.nodes.items[@backingInt(class_name_idx)];
                    if (name_node.tag == .binding_identifier) {
                        const raw_name = try arena_alloc.dupe(u8, esm_ast.getText(name_node.data.string_ref));
                        const resolved = try arena_alloc.dupe(u8, resolveNodeName(metadata, @backingInt(class_name_idx), raw_name));
                        try hoisted_var_names.append(allocator, resolved);
                    }
                } else if (stmt_node.tag == .export_default_declaration) {
                    // (#4573) 익명 `export default class {}` — 클래스 이름이 없어 위 분기가
                    // hoist 를 못 한다. codegen 은 body(`__esm` 클로저) 안에서 synthetic
                    // `_default = class {…}` 로 할당하므로, 그 `var _default;` 를 top-level 로
                    // hoist 하지 않으면 `export { _default }` 가 미선언 참조(SyntaxError)가 된다.
                    // value/arrow default 는 else 분기(effective_tag ∉ decl)가 이미 hoist 한다.
                    const def_name = defaultExportName(metadata);
                    try hoisted_var_names.append(allocator, def_name);
                }
                try body_stmts.append(allocator, raw_idx);
            },
            .import_declaration => {
                // var 선언만 호이스팅 (할당은 래퍼 안). linker skip된 import는 제외.
                const import_skipped = if (metadata) |md| md.skip_nodes.isSet(raw_idx) else false;
                if (!import_skipped) {
                    try collectImportBindingNames(esm_ast, stmt_node, metadata, allocator, arena_alloc, &hoisted_var_names);
                }
                try body_stmts.append(allocator, raw_idx);
            },
            .variable_declaration => {
                // Only the boundary producer's hidden native guards belong to
                // this factory. Source using declarations retain the existing
                // export-storage route, including mixed await-using programs.
                if (esm_ast.variableDeclarationKind(esm_ast.getNode(effective_node)) == .using and
                    std.mem.indexOfScalar(u32, esm_ast.preserve_lexical_declaration_indices.items, @backingInt(effective_node)) != null)
                {
                    try body_stmts.append(allocator, raw_idx);
                    continue;
                }
                // 변수명 수집 (래퍼 밖 var 선언용)
                const de = var_decl_extra orelse {
                    try body_stmts.append(allocator, raw_idx);
                    continue;
                };
                const dextras = esm_ast.extra_data.items[de .. de + 3];
                const decl_list_start = dextras[1];
                const decl_list_len = dextras[2];
                const declarators = esm_ast.extra_data.items[decl_list_start .. decl_list_start + decl_list_len];
                for (declarators) |decl_raw| {
                    const decl = esm_ast.nodes.items[decl_raw];
                    const de2 = decl.data.extra;
                    const name_raw: NodeIndex = @fromBackingInt(@intCast(esm_ast.extra_data.items[de2]));
                    const name_node = esm_ast.nodes.items[@backingInt(name_raw)];
                    if (name_node.tag == .binding_identifier) {
                        const raw_name = try arena_alloc.dupe(u8, esm_ast.getText(name_node.data.string_ref));
                        const resolved = try arena_alloc.dupe(u8, resolveNodeName(metadata, @backingInt(name_raw), raw_name));
                        // #4598: TLA promise 임시변수의 **리네임된** 이름을 포착한다.
                        // ⚠️ AST 원본 이름(`_a`)을 쓰면 minify 시 실제 방출명(`c`)과 어긋나
                        //    `ReferenceError` 다(적대적 검증이 잡음).
                        // The promise binding is identified by symbol, not by its
                        // statement: hoisted temps can be merged into the TLA
                        // declaration (`var _a, _b = (async () => …)()`), which
                        // replaces the statement (#5558).
                        if (module.tla_iife_stmt != null and module.matchesTlaPromiseReference(@backingInt(name_raw))) {
                            tla_var_name = resolved;
                        }
                        try hoisted_var_names.append(allocator, resolved);
                    } else {
                        var it = try ast_walk.bindingIdentifiers(allocator, esm_ast, name_raw, .{});
                        defer it.deinit();
                        while (try it.next()) |bind_idx| {
                            const bind_node = esm_ast.nodes.items[@backingInt(bind_idx)];
                            if (bind_node.tag != .binding_identifier) continue;
                            const raw_name = try arena_alloc.dupe(u8, esm_ast.getText(bind_node.data.string_ref));
                            const resolved = try arena_alloc.dupe(u8, resolveNodeName(metadata, @backingInt(bind_idx), raw_name));
                            try hoisted_var_names.append(allocator, resolved);
                        }
                    }
                }
                // body에 넣어서 할당문으로 변환
                try body_stmts.append(allocator, raw_idx);
            },
            .ts_module_declaration => {
                // TS namespace → IIFE. codegen 은 factory 안에서 `var N;` 를 생략하므로
                // (#5663) factory 밖 top-level 에 선언한다 — `__export` 의 getter 가 읽는다.
                const ns_node = if (export_inner) |idx|
                    esm_ast.nodes.items[@backingInt(idx)]
                else
                    stmt_node;
                const ns_name_idx = ns_node.data.binary.left;
                if (!ns_name_idx.isNone()) {
                    const ns_name_node = esm_ast.nodes.items[@backingInt(ns_name_idx)];
                    const raw_name = try arena_alloc.dupe(u8, esm_ast.getText(ns_name_node.span));
                    const resolved = try arena_alloc.dupe(u8, resolveNodeName(metadata, @backingInt(ns_name_idx), raw_name));
                    try hoisted_var_names.append(allocator, resolved);
                }
                try body_stmts.append(allocator, raw_idx);
            },
            .ts_enum_declaration => {
                // TS enum → IIFE. codegen이 `var Name = ((Name) => {...})(Name || {})` 출력.
                // __esm factory 밖 top-level에 var Name; 선언 필요.
                const enum_node_src = if (export_inner) |idx|
                    esm_ast.nodes.items[@backingInt(idx)]
                else
                    stmt_node;
                const enum_name_idx: NodeIndex = @fromBackingInt(@intCast(esm_ast.extra_data.items[enum_node_src.data.extra]));
                if (!enum_name_idx.isNone()) {
                    const ename_node = esm_ast.nodes.items[@backingInt(enum_name_idx)];
                    if (ename_node.tag == .binding_identifier) {
                        const raw_name = try arena_alloc.dupe(u8, esm_ast.getText(ename_node.data.string_ref));
                        const resolved = try arena_alloc.dupe(u8, resolveNodeName(metadata, @backingInt(enum_name_idx), raw_name));
                        try hoisted_var_names.append(allocator, resolved);
                    }
                }
                try body_stmts.append(allocator, raw_idx);
            },
            else => {
                // effective_tag는 내부 노드의 태그이므로 export_default_declaration은
                // 이 분기에 도달한다. stmt_node.tag로 원본 태그를 확인하여 호이스팅.
                if (stmt_node.tag == .export_default_declaration) {
                    const def_name = defaultExportName(metadata);
                    try hoisted_var_names.append(allocator, def_name);
                } else {
                    try collectNestedVarDecls(allocator, arena_alloc, esm_ast, metadata, @fromBackingInt(@intCast(raw_idx)), &nested_var_decls, &hoisted_var_names);
                }
                try body_stmts.append(allocator, raw_idx);
            },
        }
    }

    // `export { default } from './x'` 같은 순수 re-export도 body에서 `_default = <chain>`
    // 할당을 만들어내므로 hoisted_var 선언 필요. symbol table에 synthetic_default가
    // 등록돼 있으면 _default 변수가 실제로 emit된다는 뜻.
    {
        for (module.export_bindings) |eb| {
            if (eb.kind == .re_export and eb.hasSyntheticDefault(module.semanticSymbols())) {
                if (!shouldEmitSyntheticDefaultReExport(linker, module, eb)) continue;
                if (linker) |l| if (ownedLiveReExportTarget(l, module, eb, options) != null) continue;
                const def_name = defaultExportName(metadata);
                try hoisted_var_names.append(allocator, def_name);
                break;
            }
        }
    }

    // helper marker import binding (JSX runtime / runtime helper): top-level 에
    // var 선언이 필요. preamble 은 __esm init 블록 안에 삽입되므로, `var _jsxDEV = ...`
    // 형태면 호이스팅된 함수에서 접근 불가 (#1209). `var _jsxDEV;` 를 top-level 에
    // 선언하고 init 안에서 `_jsxDEV = ...` (할당만) 으로 처리.
    for (module.import_bindings) |ib| {
        const direct = if (linker) |l| l.externalImport(module, ib) else null;
        const provider_record: ?types.ImportRecord = if (direct) |import|
            import.record
        else if (ib.import_record_index < module.import_records.len)
            module.import_records[ib.import_record_index]
        else
            null;
        // The import statements of the file declare it.
        const several = if (direct) |import| import.several != null else false;
        if (provider_record) |rec| if (rec.is_external and options.format == .esm and !several) continue;
        if (!ib.is_helper and provider_record != null and (several or wrapped_external.isAssigned(module, provider_record.?, options.format))) {
            if (module.semantic) |*sem| if (linker) |l| {
                if (!l.verbatim_module_syntax and import_usage.isImportElided(module, sem, ib)) continue;
            };
            const name = try checkedImportBindingOutputName(module, ib, linker);
            try hoisted_var_names.append(allocator, try arena_alloc.dupe(u8, name));
            continue;
        }
        if (ib.is_helper) {
            // The preamble assigns the variable of a helper from a CommonJS or an external module only.
            // Any other one stays empty. It would hide the helper in the code of an update, and clash
            // with a function that has the name of the helper, as in tslib.
            if (ib.import_record_index < module.import_records.len) if (linker) |l| {
                const provider = l.graph.getModule(module.import_records[ib.import_record_index].resolved);
                if (provider) |owner| if (!owner.is_external and owner.wrap_kind != .cjs) continue;
            };
            const hoist_name = try checkedImportBindingOutputName(module, ib, linker);
            try hoisted_var_names.append(allocator, try arena_alloc.dupe(u8, hoist_name));
        }
    }

    if (options.format == .cjs) if (linker) |l| {
        for (0..module.import_records.len) |index| {
            const rec = wrapped_external.reExported(module, @intCast(index)) orelse continue;
            try hoisted_var_names.append(allocator, l.externalNamespace(rec.externalName()) orelse continue);
        }
    };

    // dev 모드 namespace 변수 호이스팅: named import를 namespace 접근 패턴으로
    // 전환할 때 __ns_N 변수를 __esm 바깥에 선언해야 호이스팅된 함수에서 접근 가능.
    if (metadata) |md| {
        if (md.dev_ns_vars) |ns_vars| {
            for (ns_vars) |ns_var| {
                try hoisted_var_names.append(allocator, ns_var);
            }
        }
    }

    // codegen 공통 옵션
    const cg_linking = if (metadata) |m| @as(?*const LinkingMetadata, m) else null;

    var wrapped: std.ArrayList(u8) = .empty;
    defer wrapped.deinit(allocator);
    var exports_object: ExportsObject = .{};

    // 1. The same namespace binding may already be initialized before CJS requires.
    // Never replace that object: a cyclic consumer can already hold its identity.
    if (options.preinitialized_esm_namespace) |identity| {
        if (!(try module.esmNamespaceSymbol()).eql(identity)) return error.InvalidEsmInitOwner;
    } else {
        try wrapped.appendSlice(allocator, "var ");
        try wrapped.appendSlice(allocator, exports_name);
        exports_object.name = .since(wrapped.items.len - exports_name.len, &wrapped);
        try wrapped.appendSlice(allocator, if (options.minify_whitespace) "={};" else " = {};\n");
        exports_object.declaration = .since(0, &wrapped);
        exports_object.definition = .since(wrapped.items.len, &wrapped);
    }

    // 2. 호이스팅된 var 선언 (중복 제거: import binding과 export default가 같은 심볼을 가리킬 수 있음)
    if (hoisted_var_names.items.len > 0) {
        var dedup_count: usize = 0;
        for (hoisted_var_names.items) |name| {
            const is_dup = for (hoisted_var_names.items[0..dedup_count]) |prev| {
                if (std.mem.eql(u8, prev, name)) break true;
            } else false;
            // (#4574) helper-module import 로컬명은 import 문이 선언 → hoisted var 중복 제거.
            // (#4650) top-level 로 호이스팅된 function 선언명도 같다 — 선언이 이미 바인딩을
            // 만들므로 `var` 를 더하면 ESM 모드에서 중복 선언이다.
            const declared_by_fn = for (hoisted_fn_names.items) |fn_name| {
                if (std.mem.eql(u8, fn_name, name)) break true;
            } else false;
            if (is_dup or declared_by_fn or helper_import_locals.contains(name)) continue;
            hoisted_var_names.items[dedup_count] = name;
            dedup_count += 1;
        }
        hoisted_var_names.shrinkRetainingCapacity(dedup_count);

        // (#4574) 필터(helper_import_locals) 후 남은 이름이 하나도 없으면 `var ;`(SyntaxError)가
        // 되므로 emit 자체를 건너뛴다. 모든 hoisted 이름이 helper-module import 인 모듈(예: class
        // side-effect 만 있는 wrap 모듈)에서 발생.
        if (hoisted_var_names.items.len > 0) {
            try wrapped.appendSlice(allocator, "var ");
            for (hoisted_var_names.items, 0..) |name, i| {
                if (i > 0) try wrapped.appendSlice(allocator, if (options.minify_whitespace) "," else ", ");
                try wrapped.appendSlice(allocator, name);
            }
            try wrapped.appendSlice(allocator, if (options.minify_whitespace) ";" else ";\n");
        }
    }

    // 3. 호이스팅된 function 선언 (rolldown 방식: canonical 변수 직접 참조)
    var hoist_mappings: ?[]const SourceMap.Mapping = null;
    var hoist_names: []const []const u8 = &.{};
    var hoist_start: TextPosition = .{};
    if (hoisted_stmts.items.len > 0) {
        var hoist_cg = Codegen.initWithOptions(arena_alloc, esm_ast, .{
            .worker_map = worker_map,
            .browser_worker_base = options.browser_worker_base,
            .compiler_literal_overrides = options.compiler_literal_overrides,
            .quote_style = options.codegenQuotes(),
            .minify_whitespace = options.minify_whitespace,
            .minify_syntax = options.minify_syntax,
            .keep_names = options.keep_names,
            .module_format = .cjs,
            .skip_cjs_exports = true,
            .use_var_for_imports = true,
            .linking_metadata = cg_linking,
            .semantic_symbol_ids = semantic_symbol_ids,
            .semantic_symbols = if (module.semantic) |sem| sem.symbols.items else &.{},
            .semantic_scope_maps = if (module.semantic) |sem| sem.scope_maps else &.{},
            .generated_iife_scope_owner_map = if (module.semantic) |*sem| &sem.scope_owner_map else null,
            .require_generated_iife_symbols = true,
            .namespace_declaration_owners = if (module.semantic) |*sem| &sem.namespace_declaration_owners else null,
            .replace_import_meta = options.format != .esm,
            .native_module_import_meta = options.hasImportMeta(),
            .import_meta_hot = import_meta_hot,
            .dev_url = dev_url,
            .lower_strict_block_functions = parent.lowersStrictBlockFunctions(options, module),
            .lower_unicode_brace = options.unsupported.unicode_brace_escape,
            .lower_arrow = options.unsupported.arrow,
            .platform = options.platform,
            .sourcemap = options.sourcemap.enable,
            .source_root = options.sourcemap.source_root orelse "",
            .sources_content = options.sourcemap.sources_content,
            .import_records = module.import_records,
            .require_context_module_id_root = options.root_dir,
            .require_context_init_refs = rc_init_refs,
            .assert_no_raw_private_syntax = options.unsupported.requiresPrivateDownlevel(),
        });
        if (options.sourcemap.enable) {
            hoist_cg.line_offsets = module.line_offsets;
            try hoist_cg.addSourceFile(parent.sourcemapSourcePath(module.path, options));
        }
        hoist_start = hoist_start.after(wrapped.items);
        const hoisted_code = try hoist_cg.generateStatements(root, hoisted_stmts.items);
        try wrapped.appendSlice(allocator, hoisted_code);
        if (meta_body) |b| b.add(module.index, wrapped.items, hoisted_code.len);
        // 호이스팅 매핑 수집
        if (hoist_cg.sm_builder) |*sm| {
            if (sm.mappings.items.len > 0) {
                hoist_mappings = sm.mappings.items;
            }
            hoist_names = sm.names.items;
        }
    }

    // 4. __export (lazy getter — 호이스팅된 변수를 참조하므로 래퍼 밖에서 안전)
    //
    // export * from 처리:
    //   re_export_all 바인딩(exported_name == "*")을 소스 모듈의 wrap_kind에 따라 확장:
    //   - wrap_kind == .none (scope-hoisted): getter가 canonical 로컬 변수를 직접 참조
    //   - wrap_kind == .esm: getter가 exports_source.name을 참조
    //   - wrap_kind == .cjs: getter가 require_source().name을 참조
    //   ESM 스펙에 따라 "default"는 제외.
    {
        // star re-export 중복 방지용
        var direct_exports: std.StringHashMapUnmanaged(void) = .empty;
        defer direct_exports.deinit(allocator);
        for (module.export_bindings) |eb| {
            if (eb.kind == .local or eb.kind == .re_export) {
                try direct_exports.put(allocator, eb.exported_name, {});
            }
        }

        // star re-export 엔트리 수집
        // getter_value: 소스 wrap_kind에 따라 다름
        //   .none  → "foo"           (canonical 로컬 변수)
        //   .esm   → "exports_x.foo" (exports 객체 프로퍼티)
        //   .cjs   → "require_x().foo"
        const StarEntry = struct { name: []const u8, getter_value: []const u8 };
        var star_entries: std.ArrayList(StarEntry) = .empty;
        defer star_entries.deinit(allocator);
        var local_entries: std.ArrayList(StarEntry) = .empty;
        defer local_entries.deinit(allocator);
        var star_owned: std.ArrayList([]const u8) = .empty;
        defer {
            for (star_owned.items) |s| allocator.free(s);
            star_owned.deinit(allocator);
        }

        if (linker) |l| {
            // seen/visited는 루프 밖에서 할당하여 재사용 (export * from이 여러 개일 때 할당 절약)
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(allocator);
            var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer visited.deinit(allocator);
            var sorted_names: std.ArrayList([]const u8) = .empty;
            defer sorted_names.deinit(allocator);

            for (module.export_bindings) |eb| {
                if (wrapped_external.reExported(module, eb.import_record_index)) |rec| {
                    // The factory copies the names of `export *`; they are only known there.
                    if (eb.kind == .re_export_star) continue;
                    const namespace = l.externalNamespace(rec.externalName()) orelse continue;
                    const access = if (eb.kind == .re_export)
                        try @import("../linking/preamble_writer.zig").allocMemberAccess(allocator, eb.local_name)
                    else
                        "";
                    defer if (access.len != 0) allocator.free(access);
                    const value = try std.fmt.allocPrint(arena_alloc, "{s}{s}", .{ namespace, access });
                    try star_entries.append(allocator, .{ .name = eb.exported_name, .getter_value = value });
                    try direct_exports.put(allocator, eb.exported_name, {});
                    continue;
                }
                if (!eb.kind.isReExportAll()) continue;
                const rec_idx = eb.import_record_index orelse continue;
                if (rec_idx >= module.import_records.len) continue;
                const source_mod_idx = module.import_records[rec_idx].resolved;
                if (source_mod_idx.isNone()) continue;
                const src_i = @backingInt(source_mod_idx);
                const src_mod = l.graph.getModule(source_mod_idx) orelse continue;

                if (std.mem.eql(u8, eb.exported_name, "*")) {
                    seen.clearRetainingCapacity();
                    visited.clearRetainingCapacity();
                    try collectStarExportNames(allocator, l, src_i, &seen, &visited);

                    // hashmap 순회는 비결정 — 사전순 정렬 후 emit 해 namespace getter 출현 순서 결정.
                    sorted_names.clearRetainingCapacity();
                    var it = seen.iterator();
                    while (it.next()) |entry| {
                        try sorted_names.append(allocator, entry.key_ptr.*);
                    }
                    std.mem.sort([]const u8, sorted_names.items, {}, types.stringLessThan);

                    for (sorted_names.items) |name| {
                        if (std.mem.eql(u8, name, "default")) continue;
                        if (direct_exports.contains(name)) continue;

                        const getter_val = (try makeStarGetterValue(allocator, l, module, src_mod, src_i, name, options)) orelse continue;
                        try star_owned.append(allocator, getter_val);
                        try star_entries.append(allocator, .{
                            .name = name,
                            .getter_value = getter_val,
                        });
                        try direct_exports.put(allocator, name, {});
                    }
                } else {
                    // export * as ns from './dep' → namespace re-export
                    // getter는 소스 모듈의 exports 객체 자체를 참조
                    const getter_val = switch (src_mod.wrap_kind) {
                        .esm => try makeNamespaceGetterValue(allocator, src_mod, options, rename_tbl, hmr_names),
                        .none => try makeHoistedNamespaceValue(allocator, l, src_mod),
                        .cjs => cjs: {
                            const call = try allocCjsRequireCall(allocator, src_mod, options, rename_tbl, hmr_names);
                            // A namespace has a default export, too.
                            defer allocator.free(call);
                            const mode = if (cjsInteropMode(options, module) == .node) ", 1" else "";
                            break :cjs try std.fmt.allocPrint(allocator, "{s}({s}{s})", .{ esm_interop_names.get(.to_esm), call, mode });
                        },
                    };
                    try star_owned.append(allocator, getter_val);
                    if (!direct_exports.contains(eb.exported_name)) {
                        try star_entries.append(allocator, .{
                            .name = eb.exported_name,
                            .getter_value = getter_val,
                        });
                        try direct_exports.put(allocator, eb.exported_name, {});
                    }
                }
            }
        }

        if (direct_exports.count() > 0 or star_entries.items.len > 0) {
            const export_name = esm_interop_names.get(.export_helper);
            const definition_start = wrapped.items.len;
            try wrapped.appendSlice(allocator, export_name);
            try wrapped.appendSlice(allocator, "(");
            try wrapped.appendSlice(allocator, exports_name);
            try wrapped.appendSlice(allocator, if (options.minify_whitespace) ",{" else ", {\n");

            for (module.export_bindings) |eb| {
                if (eb.kind == .local or eb.kind == .re_export) {
                    if (wrapped_external.reExported(module, eb.import_record_index) != null) continue;
                    if (importedFromExternal(module, eb)) |ib| {
                        const value = try importedMember(module, ib, metadata) orelse try checkedImportBindingOutputName(module, ib, linker);
                        try local_entries.append(allocator, .{ .name = eb.exported_name, .getter_value = value });
                        continue;
                    }
                    if (linker) |l| if (rejectedSelfReExport(l, module, eb)) continue;
                    // tree-shake 로 제거된 re-export source 의 getter 는 dangling reference (#2398).
                    // Tree-shaker가 사용되지 않는 re-export source를 그래프에서 제외하면
                    // import record의 resolved가 none이 될 수 있다. 이 상태에서 getter를
                    // 만들면 `export { default as X } from`의 local name인 `default`가
                    // 값 위치에 남아 Hermes release parse에서 `return default;`가 된다.
                    if (isReExportLike(eb)) skip: {
                        const l = linker orelse break :skip;
                        if (shouldSkipTreeShakenReExportSource(l, module, eb)) continue;
                    }
                    // local export 의 declaration 이 tree-shaken 이면 namespace getter
                    // skip — 안 그러면 dangling reference 가 namespace object 안에 남고,
                    // 그 binding 은 emit 안 되어 mangle 가드도 함께 long source name 으로
                    // 남게 되어 size 회귀.
                    if (eb.kind == .local and !module.isExportBindingAlive(eb)) continue;
                    try local_entries.append(allocator, .{
                        .name = eb.exported_name,
                        .getter_value = blk: {
                            // Symbol table이 단축 경로의 source of truth.
                            // binding_scanner가 `_default = <expr>`가 실제로 emit되는 default만
                            // synthetic_default로 표시하고, 나머지 re-export는 re_export_alias로
                            // 표현 → linker가 canonical_name을 채운다. barrel `export { X }`같은
                            // kind 오분류에도 영향받지 않음 (#1321 방어).
                            if (linker) |l| if (ownedLiveReExportTarget(l, module, eb, options)) |live| {
                                _ = try live.mod.esmNamespaceSymbol();
                                const namespace = live.mod.getExportsName(null) orelse return error.MissingWrapperSymbol;
                                const access = try @import("../linking/preamble_writer.zig").allocMemberAccess(allocator, live.name);
                                defer allocator.free(access);
                                const value = try std.fmt.allocPrint(allocator, "{s}{s}", .{ namespace, access });
                                star_owned.append(allocator, value) catch |err| {
                                    allocator.free(value);
                                    return err;
                                };
                                break :blk value;
                            };
                            if (isSyntheticDefault(eb.symbol, module)) {
                                break :blk defaultExportName(metadata);
                            }
                            if (linker) |l| if (try @import("../symbol/binding_scanner.zig").eagerNamespaceForExport(l.graph, module, eb)) |namespace| {
                                const owner = l.graph.getModule(namespace.module) orelse return error.MissingWrapperSymbol;
                                break :blk owner.getExportsName(null) orelse return error.MissingWrapperSymbol;
                            };
                            // direct re-export는 현재 모듈에 로컬 변수가 선언되지 않으므로
                            // source module의 getter/value를 직접 참조해야 한다 (#1425).
                            // barrel alias(`import X from './y'; export { X }`)는 binding_scanner가
                            // .re_export + local_name=ib.imported_name으로 정규화하므로(#1321),
                            // 매칭되는 import binding이 있으면 기존 경로로 폴백.
                            if (isReExportLike(eb)) re_export: {
                                const l = linker orelse break :re_export;
                                const rec_idx = eb.import_record_index orelse break :re_export;
                                if (rec_idx >= module.import_records.len) break :re_export;
                                const src_idx = module.import_records[rec_idx].resolved;
                                if (src_idx.isNone()) break :re_export;
                                // self-cycle 폴백: graph가 진단으로 거부했지만 codegen이 호출되어도
                                // 자기 참조 getter를 만들지 않도록.
                                if (src_idx == module.index) break :re_export;
                                const si = @backingInt(src_idx);
                                const src_mod = l.graph.getModule(src_idx) orelse break :re_export;

                                const local_name = module.exportBindingLocalName(eb);
                                for (module.import_bindings) |ib| {
                                    if (ib.import_record_index != rec_idx) continue;
                                    if (sameImportedSourceLocal(module, eb, ib)) {
                                        // `import Path from './Path'; export { Path };`
                                        // 형태의 alias barrel 은 RN ESM wrap 에서 현재 모듈에
                                        // 실제 local storage 를 남기지 않는다. Non-CJS source 는
                                        // source module getter/local 에서 직접 읽어야 한다. CJS
                                        // default interop 은 현재 모듈 local binding 을 만들기 때문에
                                        // 기존 경로를 유지해야 한다. CJS named import 는 읽는 자리마다
                                        // `require_x().name` 이라 getter 가 가리킬 local 이 없다.
                                        const reads_member = ib.kind == .named and !ib.importsDefault();
                                        if (src_mod.wrap_kind != .cjs or reads_member) {
                                            const getter_val = (try makeStarGetterValue(allocator, l, module, src_mod, si, ib.imported_name, options)) orelse continue;
                                            try star_owned.append(allocator, getter_val);
                                            break :blk getter_val;
                                        }
                                        break :blk try checkedImportBindingOutputName(module, ib, l);
                                    }
                                }

                                const getter_val = (try makeStarGetterValue(allocator, l, module, src_mod, si, local_name, options)) orelse continue;
                                try star_owned.append(allocator, getter_val);
                                break :blk getter_val;
                            }
                            // Some default-import alias barrels can remain `.local`
                            // because the export points at the importer-side semantic
                            // symbol. In RN ESM wrap the import declaration is still
                            // removed, so its getter must not return the importer-side
                            // renamed symbol either.
                            if (eb.kind == .local) imported_local: {
                                const l = linker orelse break :imported_local;
                                for (module.import_bindings) |ib| {
                                    if (!sameImportedSourceLocal(module, eb, ib)) continue;
                                    if (ib.kind == .namespace) {
                                        // The variable that holds the namespace has a name of its own.
                                        const identity = try module.checkedImportBindingIdentity(ib);
                                        if (metadata) |md| if (identity.symbol.semanticIndex()) |sid| {
                                            if (md.renames.get(sid)) |name| break :blk name;
                                        };
                                        break :blk try checkedImportBindingOutputName(module, ib, l);
                                    }
                                    if (ib.import_record_index >= module.import_records.len) break :imported_local;
                                    const src_idx = module.import_records[ib.import_record_index].resolved;
                                    if (src_idx.isNone() or src_idx == module.index) break :imported_local;
                                    const src_i = @backingInt(src_idx);
                                    const src_mod = l.graph.getModule(src_idx) orelse break :imported_local;
                                    if (src_mod.wrap_kind == .cjs) break :imported_local;
                                    const getter_val = (try makeStarGetterValue(allocator, l, module, src_mod, src_i, ib.imported_name, options)) orelse continue;
                                    try star_owned.append(allocator, getter_val);
                                    break :blk getter_val;
                                }
                            }
                            if (reExportAliasCanonicalName(eb.symbol, module)) |canon| {
                                break :blk canon;
                            }
                            const local_name = module.exportBindingLocalName(eb);
                            // live binding override: import binding이 canonical name으로 변경된 경우
                            if (metadata) |md| {
                                if (md.export_getter_overrides.get(local_name)) |override|
                                    break :blk override;
                            }
                            if (linker) |l| {
                                if (try @import("legacy_lexical_getter.zig").expression(allocator, l, module, eb, metadata)) |checked| {
                                    star_owned.append(allocator, checked) catch |err| {
                                        allocator.free(checked);
                                        return err;
                                    };
                                    break :blk checked;
                                }
                                const mi: u32 = module.index.toU32();
                                break :blk l.getCanonicalForExport(eb, mi) orelse return error.InvalidCrossChunkExport;
                            }
                            break :blk local_name;
                        },
                    });
                }
            }
            // Module namespace keys are sorted by code unit (ModuleNamespaceCreate);
            // `Object.keys(ns)` follows this definition order (#5633).
            try local_entries.appendSlice(allocator, star_entries.items);
            std.mem.sort(StarEntry, local_entries.items, {}, struct {
                fn lessThan(_: void, a: StarEntry, b: StarEntry) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.lessThan);
            for (local_entries.items) |entry| {
                try appendExportGetter(&wrapped, allocator, entry.name, entry.getter_value, options);
            }

            if (options.minify_whitespace and std.mem.endsWith(u8, wrapped.items, ",")) wrapped.shrinkRetainingCapacity(wrapped.items.len - 1);
            try wrapped.appendSlice(allocator, if (options.minify_whitespace) "});" else "});\n");
            exports_object.definition = .since(definition_start, &wrapped);
        }
    }

    // 5. body codegen (variable_declaration/class → 할당문만)
    // func_code의 sourcemap 매핑을 병합 단계까지 보존 (호이스팅된 함수 정의 매핑, #1315)
    var func_mappings: ?[]const SourceMap.Mapping = null;
    var func_names: []const []const u8 = &.{};
    var func_start: TextPosition = .{};
    const newline: []const u8 = if (options.minify_whitespace) "\n" else cg_options.indented_newline;
    var body_cg = Codegen.initWithOptions(arena_alloc, esm_ast, .{
        .newline = newline,
        .worker_map = worker_map,
        .browser_worker_base = options.browser_worker_base,
        .compiler_literal_overrides = options.compiler_literal_overrides,
        .quote_style = options.codegenQuotes(),
        .minify_whitespace = options.minify_whitespace,
        .minify_syntax = options.minify_syntax,
        .module_format = .cjs,
        .skip_cjs_exports = true,
        .use_var_for_imports = true,
        .esm_var_assign_only = true,
        .esm_nested_var_decls = &nested_var_decls,
        .linking_metadata = cg_linking,
        .semantic_symbol_ids = semantic_symbol_ids,
        .semantic_symbols = if (module.semantic) |sem| sem.symbols.items else &.{},
        .semantic_scope_maps = if (module.semantic) |sem| sem.scope_maps else &.{},
        .generated_iife_scope_owner_map = if (module.semantic) |*sem| &sem.scope_owner_map else null,
        .require_generated_iife_symbols = true,
        .namespace_declaration_owners = if (module.semantic) |*sem| &sem.namespace_declaration_owners else null,
        .replace_import_meta = options.format != .esm,
        .native_module_import_meta = options.hasImportMeta(),
        .import_meta_hot = import_meta_hot,
        .dev_url = dev_url,
        .lower_strict_block_functions = parent.lowersStrictBlockFunctions(options, module),
        .lower_unicode_brace = options.unsupported.unicode_brace_escape,
        .lower_arrow = options.unsupported.arrow,
        .platform = options.platform,
        .keep_names = options.keep_names,
        .sourcemap = options.sourcemap.enable,
        .source_root = options.sourcemap.source_root orelse "",
        .sources_content = options.sourcemap.sources_content,
        .import_records = module.import_records,
        .require_context_module_id_root = options.root_dir,
        .require_context_init_refs = rc_init_refs,
        .assert_no_raw_private_syntax = options.unsupported.requiresPrivateDownlevel(),
    });
    // 소스맵: 소스 파일 등록 + line_offsets 설정
    if (options.sourcemap.enable) {
        body_cg.line_offsets = module.line_offsets;
        try body_cg.addSourceFile(parent.sourcemapSourcePath(module.path, options));
    }
    // strict execution order: 함수 선언을 body 최상단에 배치 (forward reference 보존)
    var func_code: []const u8 = "";
    if (body_func_stmts.items.len > 0) {
        var func_cg = Codegen.initWithOptions(arena_alloc, esm_ast, .{
            .newline = newline,
            .worker_map = worker_map,
            .browser_worker_base = options.browser_worker_base,
            .compiler_literal_overrides = options.compiler_literal_overrides,
            .quote_style = options.codegenQuotes(),
            .minify_whitespace = options.minify_whitespace,
            .minify_syntax = options.minify_syntax,
            .module_format = .cjs,
            .skip_cjs_exports = true,
            .use_var_for_imports = true,
            .esm_var_assign_only = true,
            .linking_metadata = cg_linking,
            .semantic_symbol_ids = semantic_symbol_ids,
            .semantic_symbols = if (module.semantic) |sem| sem.symbols.items else &.{},
            .semantic_scope_maps = if (module.semantic) |sem| sem.scope_maps else &.{},
            .generated_iife_scope_owner_map = if (module.semantic) |*sem| &sem.scope_owner_map else null,
            .require_generated_iife_symbols = true,
            .namespace_declaration_owners = if (module.semantic) |*sem| &sem.namespace_declaration_owners else null,
            .replace_import_meta = options.format != .esm,
            .native_module_import_meta = options.hasImportMeta(),
            .import_meta_hot = import_meta_hot,
            .dev_url = dev_url,
            .lower_strict_block_functions = parent.lowersStrictBlockFunctions(options, module),
            .lower_unicode_brace = options.unsupported.unicode_brace_escape,
            .lower_arrow = options.unsupported.arrow,
            .platform = options.platform,
            .keep_names = options.keep_names,
            .sourcemap = options.sourcemap.enable,
            .source_root = options.sourcemap.source_root orelse "",
            .sources_content = options.sourcemap.sources_content,
            .import_records = module.import_records,
            .require_context_module_id_root = options.root_dir,
            .require_context_init_refs = rc_init_refs,
            .assert_no_raw_private_syntax = options.unsupported.requiresPrivateDownlevel(),
        });
        if (options.sourcemap.enable) {
            func_cg.line_offsets = module.line_offsets;
            try func_cg.addSourceFile(parent.sourcemapSourcePath(module.path, options));
        }
        func_code = try func_cg.generateStatements(root, body_func_stmts.items);
        if (func_cg.sm_builder) |*sm| {
            if (sm.mappings.items.len > 0) func_mappings = sm.mappings.items;
            func_names = sm.names.items;
        }
    }
    // #4598: `lowerProgram` 이 `var __zntc_tla = (async () => {…})();` 를 만들어 두었으면
    // factory 끝에 `return __zntc_tla;` 를 덧붙여 `init_X()` 가 **초기화 완료 promise** 를
    // 돌려주게 한다 — 그래야 소비자가 기다릴 대상이 생긴다.
    // ⚠️ 문장을 쪼개 `generateStatements` 를 여러 번 부르면 안 된다. codegen 이 내부
    //    버퍼에 누적해서 앞 내용이 다시 붙는다(IIFE 2회 방출 — 유닛 테스트가 잡음).
    var body_code = try body_cg.generateStatements(root, body_stmts.items);
    if (module.tla_iife_stmt != null and tla_var_name == null) return error.MissingTlaPromiseIdentity;
    if (tla_var_name) |tla_var| {
        body_code = try std.fmt.allocPrint(arena_alloc, "{s}\treturn {s};{s}", .{ body_code, tla_var, newline });
    }

    // 5.1. re-export default 할당문 생성.
    // export { default } from / export { default as X } from re-export는
    // import_bindings를 생성하지 않으므로 body codegen에서 할당문이 누락됨.
    // 소스 모듈의 wrap_kind에 따라 적절한 할당문을 직접 생성.
    var reexport_buf: std.ArrayList(u8) = .empty;
    defer reexport_buf.deinit(allocator);
    for (module.export_bindings) |eb| {
        if (eb.kind != .re_export) continue;
        if (!eb.hasSyntheticDefault(module.semanticSymbols())) continue;
        if (!shouldEmitSyntheticDefaultReExport(linker, module, eb)) continue;
        if (linker) |l| if (ownedLiveReExportTarget(l, module, eb, options) != null) continue;
        const rec_idx = eb.import_record_index orelse continue;
        if (rec_idx >= module.import_records.len) continue;
        const source_mod_idx = module.import_records[rec_idx].resolved;
        if (source_mod_idx.isNone()) continue;
        // 자기 자신을 re-export하는 경우 skip (자기참조 init 호출 방지)
        if (source_mod_idx == module.index) continue;

        const def_name = defaultExportName(metadata);
        const source_mod_i = @backingInt(source_mod_idx);

        if (linker) |l| {
            if (l.graph.getModule(source_mod_idx)) |source_mod| {
                const eq = if (options.minify_whitespace) "=" else " = ";

                try reexport_buf.appendSlice(allocator, def_name);
                try reexport_buf.appendSlice(allocator, eq);

                switch (source_mod.wrap_kind) {
                    .none => {
                        if (source_mod.findExportBinding("default")) |source_eb| {
                            const src_name = l.getCanonicalForExport(source_eb.*, @intCast(source_mod_i)) orelse return error.InvalidCrossChunkExport;
                            try reexport_buf.appendSlice(allocator, src_name);
                        } else if (l.shim_missing_exports) {
                            // Explicit missing-export shims are undefined values,
                            // never a same-spelling private `_default` binding.
                            try reexport_buf.appendSlice(allocator, "void 0");
                        } else return error.MissingDefaultExportSource;
                    },
                    .esm => {
                        if (source_mod.uses_top_level_await) {
                            try reexport_buf.appendSlice(allocator, "(await ");
                        } else {
                            try reexport_buf.appendSlice(allocator, "(");
                        }
                        // dev 레지스트리 lowering([[useDevModuleRegistry]]) — dev_split 도 글로벌
                        // 레지스트리로 크로스청크 default re-export 해석(lexical init_X/exports_X 는
                        // 정의자 청크 스코프라 크로스청크 ReferenceError).
                        if (options.useDevModuleRegistry()) {
                            const start = try source_mod.allocDevStart(allocator, hmr_names, null);
                            defer allocator.free(start);
                            const exports = try l.allocDevExports(source_mod);
                            defer l.allocator.free(exports);
                            try reexport_buf.print(allocator, "{s}, {s}({s}))", .{ start, esm_interop_names.get(.to_common_js), exports });
                        } else {
                            const iv = try source_mod.allocInitName(allocator, rename_tbl);
                            defer allocator.free(iv);
                            const ev = try source_mod.allocExportsName(allocator, rename_tbl);
                            defer allocator.free(ev);
                            const to_cjs_name = esm_interop_names.get(.to_common_js);
                            try reexport_buf.appendSlice(allocator, iv);
                            try reexport_buf.appendSlice(allocator, "(), ");
                            try reexport_buf.appendSlice(allocator, to_cjs_name);
                            try reexport_buf.appendSlice(allocator, "(");
                            try reexport_buf.appendSlice(allocator, ev);
                            try reexport_buf.appendSlice(allocator, "))");
                        }
                        try reexport_buf.appendSlice(allocator, ".default");
                    },
                    .cjs => {
                        // preamble에서 이미 __toESM으로 바인딩된 변수가 있으면
                        // 중복 require 호출 없이 해당 변수를 참조한다.
                        var found_preamble_var: ?[]const u8 = null;
                        for (module.import_bindings) |ib| {
                            if (ib.import_record_index == rec_idx and ib.importsDefault()) {
                                found_preamble_var = try checkedImportBindingOutputName(module, ib, l);
                                break;
                            }
                        }
                        if (found_preamble_var) |pv| {
                            try reexport_buf.appendSlice(allocator, pv);
                        } else {
                            const interop_mode = cjsInteropMode(options, module);
                            const to_esm_name = esm_interop_names.get(.to_esm);
                            try reexport_buf.appendSlice(allocator, to_esm_name);
                            try reexport_buf.appendSlice(allocator, "(");
                            if (options.useDevModuleRegistry()) {
                                const start = try source_mod.allocDevStart(allocator, hmr_names, null);
                                defer allocator.free(start);
                                try reexport_buf.appendSlice(allocator, start);
                            } else {
                                const rv = try source_mod.allocRequireName(allocator, rename_tbl);
                                defer allocator.free(rv);
                                try reexport_buf.appendSlice(allocator, rv);
                                try reexport_buf.appendSlice(allocator, "()");
                            }
                            if (interop_mode == .node) {
                                try reexport_buf.appendSlice(allocator, ", 1).default");
                            } else {
                                try reexport_buf.appendSlice(allocator, ").default");
                            }
                        }
                    },
                }
                try reexport_buf.appendSlice(allocator, ";\n");
            }
        }
        break; // default re-export는 모듈당 하나만 존재
    }

    // 5.3. re-export 소스 모듈 init/require 호출 생성.
    // re_export, re_export_all 모두 import_bindings를 만들지 않으므로 linker preamble에 포함되지 않는다.
    // __esm body에서 소스 모듈을 초기화해야 lazy getter가 올바른 값을 반환하고,
    // 호이스팅된 함수가 참조하는 import binding이 init 시점에 할당된다.
    var star_init_buf: std.ArrayList(u8) = .empty;
    defer star_init_buf.deinit(allocator);
    if (linker) |l| {
        // 중복 init 방지 (같은 소스 모듈에 대해 여러 re-export가 있을 수 있음)
        var re_export_inited: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer re_export_inited.deinit(allocator);
        const started = if (metadata) |md| md.starts_in_order else false;

        for (module.export_bindings) |eb| {
            if (!eb.kind.isReExportAll() and eb.kind != .re_export) continue;
            const rec_idx = eb.import_record_index orelse continue;
            if (rec_idx >= module.import_records.len) continue;
            if (module.import_records[rec_idx].callsite_lowered) continue;
            const source_mod_idx = module.import_records[rec_idx].resolved;
            if (source_mod_idx.isNone()) continue;
            const src_i = @backingInt(source_mod_idx);
            const src_mod_ptr = l.graph.getModule(source_mod_idx) orelse continue;
            if (re_export_inited.contains(src_i)) continue;
            // tree-shake 로 제거된 source 의 init 호출은 dangling reference (#2398).
            // dev_mode 등 tree-shaker 미동작 환경은 is_included 비트 신뢰 불가라
            // tree_shaker_active 게이트 (metadata.zig:408,438 동일 정책).
            if (l.tree_shaker_active and !src_mod_ptr.is_included) continue;
            re_export_inited.put(allocator, src_i, {}) catch {};
            if (started and src_mod_ptr.wrap_kind == .esm) continue;
            if (shouldLazyReExportInit(options, src_mod_ptr)) continue;

            try appendWrappedInitCall(&star_init_buf, allocator, src_mod_ptr, module, options, rename_tbl, hmr_names);
        }

        try appendExternalReExports(&star_init_buf, allocator, l, module, options, exports_name, esm_interop_names.get(.to_esm));

        // (#3975) The names of a CommonJS module are only known once it has run, so
        // `export * from './x.cjs'` copies them. That has to wait for the first use of this
        // module. The `default` that a transpiled file has does not come along.
        for (module.export_bindings) |eb| {
            if (!eb.kind.isReExportAll() or !std.mem.eql(u8, eb.exported_name, "*")) continue;
            const rec_idx = eb.import_record_index orelse continue;
            if (rec_idx >= module.import_records.len or module.import_records[rec_idx].resolved.isNone()) continue;
            const src_mod = l.graph.getModule(module.import_records[rec_idx].resolved) orelse continue;
            if (src_mod.wrap_kind != .cjs or (l.tree_shaker_active and !src_mod.is_included)) continue;
            const call = try allocCjsRequireCall(allocator, src_mod, options, rename_tbl, hmr_names);
            defer allocator.free(call);
            try star_init_buf.print(allocator, "{s}({s}, {s}, \"default\");\n", .{ esm_interop_names.get(.copy_props), exports_name, call });
        }
        const inherited = try @import("../linking/star_sources.zig").inherited(allocator, l, module);
        defer allocator.free(inherited);
        if (inherited.len > 0) {
            // An update in dev mode deletes what the module does not export any more.
            const copies = try @import("entry_exports.zig").emitStarCopies(allocator, l, inherited, exports_name, options.configurable_exports or options.dev_mode);
            defer allocator.free(copies);
            try star_init_buf.appendSlice(allocator, copies);
        }

        // Side-effect-only import (`import './x';`) → target이 ESM 래핑일 때만
        // barrel의 preamble에 init 호출을 추가한다. export_bindings에는 포함되지
        // 않아 기존 re-export loop가 건너뛰기 때문.
        // CJS 타겟은 body rewrite가 이미 `require_xxx()`를 주입하므로 제외 (중복 방지).
        // 누락 시 RN 런타임에서 target 모듈의 top-level이 실행되지 않아
        // global setup(예: Reanimated LayoutAnimationsManager) 실패 (#1193).
        for (module.import_records) |rec| {
            if (rec.kind != .side_effect or rec.callsite_lowered) continue;
            if (rec.resolved.isNone()) continue;
            var targets: std.AutoArrayHashMapUnmanaged(ModuleIndex, bool) = .empty;
            defer targets.deinit(allocator);
            try l.addBareImportTargets(allocator, rec.resolved, &targets);
            for (targets.keys(), targets.values()) |target, runs| {
                const src_i = @backingInt(target);
                const src_mod = l.graph.getModule(target) orelse continue;
                if (!runs or re_export_inited.contains(src_i)) continue;
                if (src_mod.wrap_kind != .esm and target == rec.resolved) continue;
                if (started and src_mod.wrap_kind == .esm and target == rec.resolved) continue;
                re_export_inited.put(allocator, src_i, {}) catch {};

                try appendWrappedInitCall(&star_init_buf, allocator, src_mod, module, options, rename_tbl, hmr_names);
            }
        }
    }

    var directive_codegen = Codegen.initWithOptions(arena_alloc, esm_ast, .{ .compiler_literal_overrides = options.compiler_literal_overrides, .quote_style = options.codegenQuotes(), .minify_whitespace = options.minify_whitespace });
    const own_directives = try directive_codegen.generateStatements(root, directive_stmts.items);
    const needs_directive = options.format != .esm and !options.strict_scope and strict_output.isStrict(module) == true;
    const own_directive = if (options.quotes == .single) "'use strict';\n" else strict_output.DIRECTIVE;
    const directive_code = if (needs_directive)
        try std.mem.concat(arena_alloc, u8, &.{ own_directive[0 .. own_directive.len - @intFromBool(options.minify_whitespace)], own_directives })
    else
        own_directives;

    // 6. __esm 래핑 — preamble(의존 모듈 init 호출)을 body 맨 앞에 삽입하여
    //    호이스팅된 함수가 호출되기 전에 의존 모듈이 초기화되도록 보장한다.
    const preamble_code = if (metadata) |md| md.cjs_import_preamble else null;

    // #4598 3a: cone 안(= TLA 를 동기 소비하는) 모듈의 factory 도 async 로 만든다.
    // 그래야 3b 에서 그 본문에 `await init_X()` 를 놓을 자리가 생긴다.
    // ⚠️ async 문법이 없는 타겟(es5)은 제외 — 상태머신 낮추기가 선행돼야 한다(3d).
    // 이 단계만으로는 동작이 바뀌면 안 된다: `init_X()` 반환이 undefined → promise 로
    // 바뀌지만 소비자는 아직 `(init_X(), exports_X)` 로 무시한다.
    const pm_sync_outer = (options.preserve_modules or options.deferred_module_exports != null) and options.format != .esm and
        options.unsupported.async_await and if (options.defer_async_entry_exports) |context|
        (context.pm_protocol or context.internal_module) and context.module_index == module.index.toU32()
    else
        false;
    // PM publish() already awaits its owned dependency states. On an engine
    // without async syntax this factory only returns the lowered inner promise;
    // it does not need a second, native-async environment.
    const is_async = !pm_sync_outer and module.initReturnsPromise(&options.transform_options_base);

    // entry dependency chain은 entry factory 안의 nested require로 남긴다.
    // dependency를 top-level 개별 guard로 풀면 ErrorUtils 설치 후 throw가 swallow되어
    // entry 평가가 계속 진행된다. runBeforeMain은 single-file/chunk emitter가
    // Metro append script와 같이 user module 실행 전 top-level에서 별도로 호출한다.
    const unroll_run_before_main = module.is_entry_point and options.entry_error_guard;
    var entry_chain_buf: std.ArrayList(u8) = .empty;
    errdefer entry_chain_buf.deinit(allocator);

    // React Fast Refresh: body_code에 $RefreshReg$(_c, ...) 호출이 있을 때만
    // 모듈별 save/restore + boundary accept를 주입. 비컴포넌트 모듈은 건너뜀.
    const has_refresh = options.dev_mode and options.react_refresh and module.dev_id.len > 0 and
        std.mem.indexOf(u8, body_code, "$RefreshReg$(_") != null;

    var body_start: TextPosition = .{};

    const wrapper: rt.Wrapper = .{
        .compact_callback = module.compactDependencyWrapper(options.dev_mode, options.preserve_modules),
        .variable = init_name,
        .factory = esm_factory_name,
        .is_async = is_async,
        .id = if (options.dev_mode) module.wrapperId() else null,
        .number = module.dev_number,
        .arrow = !options.unsupported.arrow,
        .shorthand = !options.unsupported.object_extensions,
        .minify = options.minify_whitespace,
    };
    try wrapper.open(&wrapped, allocator);
    if (options.minify_whitespace) {
        try wrapped.appendSlice(allocator, directive_code);
        if (meta_body) |b| b.add(module.index, wrapped.items, directive_code.len);
        if (has_refresh) {
            try appendHmrNamedTemplate(&wrapped, allocator, "var __prevRefreshReg=__zntc_g.$RefreshReg$,__prevRefreshSig=__zntc_g.$RefreshSig$;", hmr_names);
            try appendHmrNamedTemplateParts(&wrapped, allocator, &.{
                "__zntc_g.$RefreshReg$=function(type,id){var rt=__zntc_g.__ReactRefresh||__zntc_resolveRefresh();if(rt)rt.register(type,\"",
                module.dev_id,
                " \"+id)};",
            }, hmr_names);
            try appendHmrNamedTemplate(&wrapped, allocator, "__zntc_g.$RefreshSig$=function(){var rt=__zntc_g.__ReactRefresh||__zntc_resolveRefresh();if(rt)return rt.createSignatureFunctionForTransform();return function(t){return t}};", hmr_names);
        }
        if (func_code.len > 0) {
            func_start = func_start.after(wrapped.items);
            try wrapped.appendSlice(allocator, func_code);
            if (meta_body) |b| b.add(module.index, wrapped.items, func_code.len);
        }
        if (preamble_code) |p| {
            try writeChainPiece(&entry_chain_buf, &wrapped, allocator, p, false, false);
        }
        try writeChainPiece(&entry_chain_buf, &wrapped, allocator, star_init_buf.items, false, false);
        body_start = body_start.after(wrapped.items);
        try wrapped.appendSlice(allocator, body_code);
        if (meta_body) |b| b.add(module.index, wrapped.items, body_code.len);
        if (reexport_buf.items.len > 0) try wrapped.appendSlice(allocator, reexport_buf.items);
        if (has_refresh) {
            try appendHmrNamedTemplate(&wrapped, allocator, "__zntc_g.$RefreshReg$=__prevRefreshReg;__zntc_g.$RefreshSig$=__prevRefreshSig;", hmr_names);
            try appendHmrNamedTemplateParts(&wrapped, allocator, &.{
                "__zntc_make_hot(\"",
                module.dev_id,
                "\").accept(function(m){if(__zntc_isReactRefreshBoundary(m))__zntc_enqueueUpdate();else __zntc_reload()});",
            }, hmr_names);
        }
    } else {
        const directive_at = wrapped.items.len;
        try appendIndented(&wrapped, allocator, directive_code);
        if (meta_body) |b| b.add(module.index, wrapped.items, wrapped.items.len - directive_at);
        if (has_refresh) {
            try appendHmrNamedTemplate(&wrapped, allocator, "\tvar __prevRefreshReg = __zntc_g.$RefreshReg$, __prevRefreshSig = __zntc_g.$RefreshSig$;\n", hmr_names);
            try appendHmrNamedTemplate(&wrapped, allocator, "\t__zntc_g.$RefreshReg$ = function(type, id) {\n", hmr_names);
            try appendHmrNamedTemplate(&wrapped, allocator, "\t\tvar rt = __zntc_g.__ReactRefresh || __zntc_resolveRefresh();\n", hmr_names);
            try wrapped.appendSlice(allocator, "\t\tif (rt) rt.register(type, \"");
            try wrapped.appendSlice(allocator, module.dev_id);
            try wrapped.appendSlice(allocator, " \" + id);\n");
            try wrapped.appendSlice(allocator, "\t};\n");
            try appendHmrNamedTemplate(&wrapped, allocator, "\t__zntc_g.$RefreshSig$ = function() {\n", hmr_names);
            try appendHmrNamedTemplate(&wrapped, allocator, "\t\tvar rt = __zntc_g.__ReactRefresh || __zntc_resolveRefresh();\n", hmr_names);
            try wrapped.appendSlice(allocator, "\t\tif (rt) return rt.createSignatureFunctionForTransform();\n");
            try wrapped.appendSlice(allocator, "\t\treturn function(t) { return t; };\n");
            try wrapped.appendSlice(allocator, "\t};\n");
        }
        // func_code를 preamble 앞에 배치: 순환 참조에서 preamble이 의존 모듈을 init할 때
        // 이 모듈의 함수가 이미 할당된 상태여야 한다. (#1092)
        if (func_code.len > 0) {
            try wrapped.append(allocator, '\t');
            func_start = func_start.after(wrapped.items);
            try wrapped.appendSlice(allocator, func_code);
            if (meta_body) |b| b.add(module.index, wrapped.items, func_code.len);
        }
        if (preamble_code) |p| {
            try writeChainPiece(&entry_chain_buf, &wrapped, allocator, p, false, true);
        }
        try writeChainPiece(&entry_chain_buf, &wrapped, allocator, star_init_buf.items, false, true);
        if (body_code.len > 0) {
            try wrapped.append(allocator, '\t');
            body_start = body_start.after(wrapped.items);
            try wrapped.appendSlice(allocator, body_code);
            if (meta_body) |b| b.add(module.index, wrapped.items, body_code.len);
        }
        if (reexport_buf.items.len > 0) {
            try wrapped.append(allocator, '\t');
            try appendIndented(&wrapped, allocator, reexport_buf.items);
        }
        if (has_refresh) {
            try appendHmrNamedTemplate(&wrapped, allocator, "\t__zntc_g.$RefreshReg$ = __prevRefreshReg;\n", hmr_names);
            try appendHmrNamedTemplate(&wrapped, allocator, "\t__zntc_g.$RefreshSig$ = __prevRefreshSig;\n", hmr_names);
            try appendHmrNamedTemplateParts(&wrapped, allocator, &.{
                "\t__zntc_make_hot(\"",
                module.dev_id,
                "\").accept(function(m) {\n",
            }, hmr_names);
            try appendHmrNamedTemplate(&wrapped, allocator, "\t\tif (__zntc_isReactRefreshBoundary(m)) __zntc_enqueueUpdate();\n", hmr_names);
            try appendHmrNamedTemplate(&wrapped, allocator, "\t\telse __zntc_reload();\n", hmr_names);
            try wrapped.appendSlice(allocator, "\t});\n");
        }
    }
    try wrapper.close(&wrapped, allocator, if (options.dev_mode) exports_name else null);

    // 소스맵 매핑 수집: hoisted + body 매핑을 병합하여 단일 슬라이스로 할당.
    // hoist/func/body 각 codegen builder 의 names 도 concat — 각 partition 의 mapping
    // name_index 에 partition offset 을 더해 통합 names 인덱스로 재매핑.
    var mappings: ?[]SourceMap.Mapping = null;
    errdefer if (mappings) |maps| allocator.free(maps);
    var names_merged: []const []const u8 = &.{};
    {
        const hm = hoist_mappings orelse &[_]SourceMap.Mapping{};
        const fm = func_mappings orelse &[_]SourceMap.Mapping{};
        const bm = if (body_cg.sm_builder) |*sm| sm.mappings.items else &[_]SourceMap.Mapping{};
        const hn = hoist_names;
        const fn_names = func_names;
        const bn = if (body_cg.sm_builder) |*sm| sm.names.items else &[_][]const u8{};
        const indented = !options.minify_whitespace;
        const parts = [_]struct { maps: []const SourceMap.Mapping, start: TextPosition, name_offset: u32, indented: bool }{
            .{ .maps = hm, .start = hoist_start, .name_offset = 0, .indented = false },
            .{ .maps = fm, .start = func_start, .name_offset = @intCast(hn.len), .indented = indented },
            .{ .maps = bm, .start = body_start, .name_offset = @intCast(hn.len + fn_names.len), .indented = indented },
        };
        const total = hm.len + fm.len + bm.len;
        if (total > 0) {
            var merged: std.ArrayList(SourceMap.Mapping) = .empty;
            errdefer merged.deinit(allocator);
            try merged.ensureTotalCapacity(allocator, total);
            // 각 줄의 첫 매핑이 column 0이 아니면, column 0 매핑을 추가.
            // DevTools가 col 0으로 소스맵을 역참조할 때 올바른 줄을 반환하도록.
            var line: ?u32 = null;
            for (parts) |part| for (part.maps) |mapping| {
                var placed = text_moves.placeMapping(mapping, part.start, part.indented);
                if (placed.name_index) |*name| name.* += part.name_offset;
                if (line != placed.generated_line and placed.generated_column > 0) {
                    // col0 line anchor — name 없음 (line 단위 fallback 용도).
                    var anchor = placed;
                    anchor.generated_column = 0;
                    anchor.name_index = null;
                    try merged.append(allocator, anchor);
                }
                line = placed.generated_line;
                try merged.append(allocator, placed);
            };
            mappings = try merged.toOwnedSlice(allocator);
        }

        // names concat — hoist + func + body. mapping.name_index 의 partition offset 과 정합.
        const total_names = hn.len + fn_names.len + bn.len;
        if (total_names > 0) {
            const names_buf = try allocator.alloc([]const u8, total_names);
            errdefer allocator.free(names_buf);
            var filled: usize = 0;
            errdefer for (names_buf[0..filled]) |s| allocator.free(s);
            for (hn) |n| {
                names_buf[filled] = try allocator.dupe(u8, n);
                filled += 1;
            }
            for (fn_names) |n| {
                names_buf[filled] = try allocator.dupe(u8, n);
                filled += 1;
            }
            for (bn) |n| {
                names_buf[filled] = try allocator.dupe(u8, n);
                filled += 1;
            }
            names_merged = names_buf;
        }
    }

    // entry_chain: runBeforeMain unroll 모드에서 caller (emitter.zig) 에 전달.
    // 빈 buffer 면 null.
    const entry_chain_owned: ?[]const u8 = if (unroll_run_before_main and entry_chain_buf.items.len > 0)
        try allocator.dupe(u8, entry_chain_buf.items)
    else
        null;
    entry_chain_buf.deinit(allocator);

    return .{
        .code = try allocator.dupe(u8, wrapped.items),
        .mappings = mappings,
        .names = names_merged,
        .entry_chain = entry_chain_owned,
        .exports_object = if (exports_object.name.end != 0) exports_object else null,
    };
}

/// rbm / preamble / star_init chunk 를 entry chain unroll 모드면 chain_buf 에, 아니면
/// wrapped factory body 에 emit. `indent=true` 면 factory body 안에서 한 칸 들여쓰기.
fn writeChainPiece(
    chain_buf: *std.ArrayList(u8),
    wrapped: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    src: []const u8,
    unroll: bool,
    indent: bool,
) !void {
    if (src.len == 0) return;
    if (unroll) {
        try chain_buf.appendSlice(allocator, src);
        return;
    }
    if (indent) {
        try wrapped.append(allocator, '\t');
        try appendIndented(wrapped, allocator, src);
    } else {
        try wrapped.appendSlice(allocator, src);
    }
}

/// 래핑된 소스 모듈의 init/require 호출을 buffer에 추가한다.
/// re-export (`export * from`, `export { x } from`) 및 side-effect-only import
/// (`import './x';`)에서 소스 모듈 초기화 코드를 생성할 때 공용으로 쓴다.
///
/// `entry_error_guard` 활성 시 `__zntc_guarded(init_x)` 처럼 함수를 넘겨 wrap.
/// helper 의 `__zntc_in_guard` state 가 nested 호출을 자동 skip 하므로 outermost
/// (entry trigger 등) 만 실제 catch. TLA 모듈은 await 가 lambda 안에 못 들어가서 wrap 안 함.
fn appendWrappedInitCall(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    src_mod: *const Module,
    /// #4598 3b: 이 호출이 들어갈 **소비자(래핑 중인 모듈)**. `await` 는 소비자의 factory
    /// 가 async 일 때만 낼 수 있다 — 아니면 non-async 함수 본문에 await 가 떨어진다.
    importer: *const Module,
    options: *const EmitOptions,
    rename_tbl: ?*const RenameTable,
    hmr_names: rt_names.HmrRuntimeInternalNames,
) !void {
    if (src_mod.wrap_kind == .none) return;
    const guard = src_mod.shouldGuard(options.entry_error_guard);
    if (src_mod.wrap_kind == .esm and
        @import("../graph/module.zig").isAwaitableInit(src_mod, importer, &options.transform_options_base))
        try buf.appendSlice(allocator, "await ");
    // .cjs 는 require_xxx, .esm 은 init_xxx. 둘 다 인자를 받지 않으므로 guard 에 그대로 넘긴다.
    if (options.useDevModuleRegistry()) {
        const start = try src_mod.allocDevStart(allocator, hmr_names, if (guard) options.guardFunctionName() else null);
        defer allocator.free(start);
        try buf.appendSlice(allocator, start);
    } else {
        if (guard) try buf.print(allocator, "{s}(", .{options.guardFunctionName()});
        const name = if (src_mod.wrap_kind == .esm)
            try src_mod.allocInitName(allocator, rename_tbl)
        else
            try src_mod.allocRequireName(allocator, rename_tbl);
        defer allocator.free(name);
        try buf.appendSlice(allocator, name);
        try buf.appendSlice(allocator, if (guard) ")" else "()");
    }
    try buf.appendSlice(allocator, rt.INIT_CALL_END);
}

fn appendHmrNamedTemplate(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    source: []const u8,
    hmr_names: rt_names.HmrRuntimeInternalNames,
) !void {
    try rt.appendHmrInternalNameReferences(out, allocator, source, hmr_names);
}

fn appendHmrNamedTemplateParts(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    parts: []const []const u8,
    hmr_names: rt_names.HmrRuntimeInternalNames,
) !void {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    for (parts) |part| try source.appendSlice(allocator, part);
    try appendHmrNamedTemplate(out, allocator, source.items, hmr_names);
}

/// `export … from` of external modules: loads them, and copies the names of `export *`.
fn appendExternalReExports(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    linker: *const Linker,
    module: *const Module,
    options: *const EmitOptions,
    exports_name: []const u8,
    to_esm: []const u8,
) !void {
    for (module.import_records, 0..) |_, index| {
        const rec = wrapped_external.reExported(module, @intCast(index)) orelse continue;
        const namespace = linker.externalNamespace(rec.externalName()) orelse continue;
        if (options.format == .cjs) try buf.print(allocator, "{s} = {s}(require(\"{s}\"));\n", .{ namespace, to_esm, rec.externalName() });
        const star = for (module.export_bindings) |eb| {
            if (eb.kind == .re_export_star and eb.import_record_index == @as(?u32, @intCast(index))) break true;
        } else false;
        if (star) try buf.print(allocator, "Object.keys({0s}).forEach(function(key) {{ " ++
            "if (key !== \"default\" && !Object.prototype.hasOwnProperty.call({1s}, key)) " ++
            "Object.defineProperty({1s}, key, {{ enumerable: true, get: function() {{ return {0s}[key]; }} }}); }});\n", .{ namespace, exports_name });
    }
}

/// __export() 내부의 "name: () => value,\n" 한 줄을 출력한다.
/// arrow 를 쓸 수 없는 타겟(`--target=es5`)이거나 `configurable_exports`(RN/Hermes)면
/// function expression getter 를 쓴다. 전자는 **문법** 제약이고 후자는 this binding /
/// inline cache 시맨틱 차이인데, 예전엔 후자만 보고 있어 es5 산출물에 arrow 가 샜다 (#4630).
fn appendExportGetter(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    name: []const u8,
    value: []const u8,
    options: anytype,
) !void {
    const es5 = options.unsupported.arrow or options.configurable_exports;
    const min = options.minify_whitespace;
    if (!min) try buf.appendSlice(allocator, "\t");
    // `__proto__: () => v` would set the prototype (#5664); a string literal
    // name is already quoted (#4510).
    if (std.mem.eql(u8, name, "__proto__")) {
        try buf.appendSlice(allocator, "[\"__proto__\"]");
    } else if (@import("../linking/preamble_writer.zig").isQuotedName(name)) {
        try buf.appendSlice(allocator, name);
    } else if (needsPropertyQuote(name)) {
        try buf.appendSlice(allocator, "\"");
        try buf.appendSlice(allocator, name);
        try buf.appendSlice(allocator, "\"");
    } else {
        try buf.appendSlice(allocator, name);
    }
    if (es5) {
        try buf.appendSlice(allocator, if (min) ":function(){return " else ": function() { return ");
        try buf.appendSlice(allocator, value);
        try buf.appendSlice(allocator, if (min) "}," else "; },\n");
    } else {
        try buf.appendSlice(allocator, if (min) ":()=>" else ": () => ");
        try buf.appendSlice(allocator, value);
        try buf.appendSlice(allocator, if (min) "," else ",\n");
    }
}

/// export * from 체인을 따라가며 모든 export 이름을 수집한다.
/// ESM 스펙: export *는 "default"를 제외한 모든 named export를 전파한다.
/// diamond export * 패턴(A→B,C / B,C→D)에서 무한 재귀를 방지하기 위해 visited로 모듈 추적.
fn collectStarExportNames(
    allocator: std.mem.Allocator,
    l: *const Linker,
    mod_idx: u32,
    seen: *std.StringHashMapUnmanaged(void),
    visited: *std.AutoHashMapUnmanaged(u32, void),
) !void {
    const m = l.graph.getModule(ModuleIndex.fromUsize(mod_idx)) orelse return;
    if (visited.contains(mod_idx)) return;
    try visited.put(allocator, mod_idx, {});

    // 직접 선언된 export 수집 (local + re_export + named re_export_all)
    for (m.export_bindings) |eb| {
        if (eb.kind == .re_export_star) continue;
        if (!seen.contains(eb.exported_name)) {
            try seen.put(allocator, eb.exported_name, {});
        }
    }

    // export * from 재귀 — 소스 모듈의 export도 수집
    for (m.export_bindings) |eb| {
        if (!eb.kind.isReExportAll()) continue;
        if (!std.mem.eql(u8, eb.exported_name, "*")) continue;
        const rec_idx = eb.import_record_index orelse continue;
        if (rec_idx >= m.import_records.len) continue;
        const source_mod_idx = m.import_records[rec_idx].resolved;
        if (source_mod_idx.isNone()) continue;
        try collectStarExportNames(allocator, l, @backingInt(source_mod_idx), seen, visited);
    }
}

fn shouldLazyReExportInit(options: *const EmitOptions, src_mod: *const Module) bool {
    return options.platform == .react_native and
        src_mod.wrap_kind != .none and
        !(src_mod.wrap_kind == .esm and src_mod.uses_top_level_await);
}

// dev_split 에서 모듈 참조를 글로벌 레지스트리로 lowering 한다([[useDevModuleRegistry]]). lexical
// (`require_X`/`init_X`/`exports_X`)은 정의자 청크 팩토리 스코프에 갇혀 크로스청크 불가지만,
// 글로벌 `__zntc_modules` 는 청크 경계를 넘어 주소화 가능(ESM init 이 이미 쓰는 방식). 정의자
// 청크에서도 안전(레지스트리에 등록돼 있음) → dev_split 이면 same/cross 무관 레지스트리 통일.
// 비-registry(production/비-lazy splitting)는 lexical 유지 → byte-identical.

// CJS 는 모든 dev 번들이 registry 로 부른다: HMR 갱신 코드는 번들 스코프 밖에서 실행돼 `require_X` 를
// 볼 수 없고, 갱신된 모듈은 registry 에만 있다. `exports_X` 는 갱신 코드가 직접 선언하므로
// (`UpdateImports`) 단일번들 dev 는 이름 그대로 쓴다.

/// CJS require 호출식. dev: `Module.allocDevStart`, else: `require_X()`. =module.exports.
fn allocCjsRequireCall(allocator: std.mem.Allocator, mod: *const Module, options: *const EmitOptions, rename_tbl: ?*const RenameTable, hmr_names: rt_names.HmrRuntimeInternalNames) ![]const u8 {
    if (options.useDevModuleRegistry()) {
        return mod.allocDevStart(allocator, hmr_names, null);
    }
    const rv = try mod.allocRequireName(allocator, rename_tbl);
    defer allocator.free(rv);
    return std.fmt.allocPrint(allocator, "{s}()", .{rv});
}

/// ESM 네임스페이스 객체 ref. dev_split: `__zntc_modules["id"].exports`, else: `exports_X`.
fn allocEsmExportsRef(allocator: std.mem.Allocator, mod: *const Module, options: *const EmitOptions, rename_tbl: ?*const RenameTable, hmr_names: rt_names.HmrRuntimeInternalNames) ![]const u8 {
    if (options.isDevSplit()) {
        return std.fmt.allocPrint(allocator, "{s}[\"{s}\"].exports", .{ hmr_names.modules, mod.dev_id });
    }
    return mod.allocExportsName(allocator, rename_tbl);
}

fn makeLazyEsmGetterValue(
    allocator: std.mem.Allocator,
    src_mod: *const Module,
    target: []const u8,
    options: *const EmitOptions,
    rename_tbl: ?*const RenameTable,
    hmr_names: rt_names.HmrRuntimeInternalNames,
) ![]const u8 {
    if (!shouldLazyReExportInit(options, src_mod) or src_mod.wrap_kind != .esm) {
        return try allocator.dupe(u8, target);
    }

    const guard = if (src_mod.shouldGuard(options.entry_error_guard)) options.guardFunctionName() else null;
    const init_expr = if (options.dev_mode and !options.code_splitting)
        try src_mod.allocDevStart(allocator, hmr_names, guard)
    else blk: {
        const iv = try src_mod.allocInitName(allocator, rename_tbl);
        defer allocator.free(iv);
        break :blk if (guard) |name|
            try std.fmt.allocPrint(allocator, "{s}({s})", .{ name, iv })
        else
            try std.fmt.allocPrint(allocator, "{s}()", .{iv});
    };
    defer allocator.free(init_expr);

    return try std.fmt.allocPrint(allocator, "({s}, {s})", .{ init_expr, target });
}

fn makeEsmExportGetterValue(
    allocator: std.mem.Allocator,
    src_mod: *const Module,
    name: []const u8,
    options: *const EmitOptions,
    rename_tbl: ?*const RenameTable,
    hmr_names: rt_names.HmrRuntimeInternalNames,
) ![]const u8 {
    const ev = try allocEsmExportsRef(allocator, src_mod, options, rename_tbl, hmr_names);
    defer allocator.free(ev);
    const access = try @import("../linking/preamble_writer.zig").allocMemberAccess(allocator, name);
    defer allocator.free(access);
    const target = try std.mem.concat(allocator, u8, &.{ ev, access });
    defer allocator.free(target);
    return makeLazyEsmGetterValue(allocator, src_mod, target, options, rename_tbl, hmr_names);
}

fn makeNamespaceGetterValue(
    allocator: std.mem.Allocator,
    src_mod: *const Module,
    options: *const EmitOptions,
    rename_tbl: ?*const RenameTable,
    hmr_names: rt_names.HmrRuntimeInternalNames,
) ![]const u8 {
    const ev = try allocEsmExportsRef(allocator, src_mod, options, rename_tbl, hmr_names);
    defer allocator.free(ev);
    return makeLazyEsmGetterValue(allocator, src_mod, ev, options, rename_tbl, hmr_names);
}

/// A module that is not wrapped has no `exports_x`. Its namespace is the object that all of the bundle shares.
fn makeHoistedNamespaceValue(allocator: std.mem.Allocator, l: *const Linker, source: *const Module) ![]const u8 {
    if (l.use_shared_ns_preamble) return allocator.dupe(u8, try l.ensureSharedNsVar(source.index));
    const object = try l.buildNamespaceInlineObject(source.index.toU32(), source.index.toU32(), 0);
    defer l.allocator.free(object);
    return std.fmt.allocPrint(allocator, "({s})", .{object});
}

/// The imported name determines default interop, regardless of the public alias.
/// Keep the direct module.exports fast path in sync with runtime helper selection.
fn makeCjsExportGetterValue(
    allocator: std.mem.Allocator,
    l: *const Linker,
    importer: *const Module,
    source: *const Module,
    name: []const u8,
    options: *const EmitOptions,
) ![]const u8 {
    const call = try allocCjsRequireCall(allocator, source, options, &l.rename_table, l.currentHmrRuntimeInternalNames());
    if (std.mem.eql(u8, name, "default") and importer.canUseDirectCjsDefaultImport(source)) return call;
    defer allocator.free(call);
    const namespace = std.mem.eql(u8, name, CJS_NS_EXPORT_NAME);
    if (namespace or std.mem.eql(u8, name, "default")) {
        const helper = try l.esmInteropRuntimeHelperName(.to_esm);
        const mode = if (cjsInteropMode(options, importer) == .node) ", 1" else "";
        return std.fmt.allocPrint(allocator, "{s}({s}{s}){s}", .{ helper, call, mode, if (namespace) "" else ".default" });
    }
    const access = try @import("../linking/preamble_writer.zig").allocMemberAccess(allocator, name);
    defer allocator.free(access);
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ call, access });
}

/// star re-export의 getter 값을 소스 모듈 wrap_kind에 따라 생성한다.
/// - .none (scope-hoisted): canonical 로컬 변수 이름 (linker rename 반영)
/// - .esm: "exports_source.name" (exports 객체 프로퍼티 접근)
/// - .cjs: "require_source().name" (require 호출 후 프로퍼티 접근)
fn makeStarGetterValue(
    allocator: std.mem.Allocator,
    l: *const Linker,
    importer: *const Module,
    src_mod: *const Module,
    src_i: u32,
    name: []const u8,
    options: *const EmitOptions,
) !?[]const u8 {
    if (l.tree_shaker_active and !src_mod.is_included) return null;
    const hmr_names = l.currentHmrRuntimeInternalNames();
    // RFC #3940 L.4c-2a-ii: wrapper-name 을 build-scope rename_table 경유 (parity 로 byte-identical).
    const rename_tbl: ?*const RenameTable = &l.rename_table;

    switch (src_mod.wrap_kind) {
        .none => {
            // An exported namespace has no variable in the file that exports it.
            if (@import("../chunk/chunk.zig").nsReExportTarget(l.graph, src_mod.index, name)) |target| {
                const provider = l.graph.getModule(target) orelse return null;
                switch (provider.wrap_kind) {
                    .esm => return try makeNamespaceGetterValue(allocator, provider, options, rename_tbl, hmr_names),
                    .none => return try makeHoistedNamespaceValue(allocator, l, provider),
                    .cjs => {},
                }
            }
            if (l.resolveExportChain(src_mod.index, name, 0)) |resolved| if (std.mem.eql(u8, resolved.export_name, CJS_NS_EXPORT_NAME)) {
                const provider = l.graph.getModule(resolved.module_index) orelse return null;
                if (l.tree_shaker_active and !provider.is_included) return null;
                return try makeCjsExportGetterValue(allocator, l, src_mod, provider, resolved.export_name, options);
            };
            // scope-hoisted: export의 local_name을 찾아 canonical name으로 변환
            for (src_mod.export_bindings) |src_eb| {
                if (!std.mem.eql(u8, src_eb.exported_name, name)) continue;
                if (isReExportLike(src_eb)) {
                    const target = resolveReExportTarget(l, src_mod, src_eb) orelse return null;
                    return try makeStarGetterValue(allocator, l, src_mod, target.mod, target.index, target.name, options);
                }
                // A hoisted file can survive through another export while
                // the declaration this getter would read was shaken out.
                if (!src_mod.isExportBindingAlive(src_eb)) return null;
                const local = l.getCanonicalForExport(src_eb, src_i) orelse return error.InvalidCrossChunkExport;
                return try allocator.dupe(u8, local);
            }
            // 직접 export에 없으면 소스의 re_export_all 체인을 따라간다.
            // resolveExportChain으로 canonical 이름을 찾는다.
            if (l.resolveExportChain(@fromBackingInt(@intCast(src_i)), name, 0)) |resolved| {
                const canonical_mod_i = resolved.module_index.toU32();
                const canonical_mod = l.graph.getModule(resolved.module_index) orelse return null;
                if (l.tree_shaker_active and !canonical_mod.is_included) return null;
                // canonical 모듈이 래핑되어 있으면 exports_xxx.name 형태
                if (canonical_mod.wrap_kind == .esm) {
                    const ev = try allocEsmExportsRef(allocator, canonical_mod, options, rename_tbl, hmr_names);
                    defer allocator.free(ev);
                    const access = try @import("../linking/preamble_writer.zig").allocMemberAccess(allocator, resolved.export_name);
                    defer allocator.free(access);
                    return try std.mem.concat(allocator, u8, &.{ ev, access });
                }
                if (canonical_mod.wrap_kind == .cjs) {
                    return try makeCjsExportGetterValue(allocator, l, src_mod, canonical_mod, resolved.export_name, options);
                }
                // .none: canonical 로컬 변수
                for (canonical_mod.export_bindings) |ceb| {
                    if (std.mem.eql(u8, ceb.exported_name, resolved.export_name)) {
                        if (!canonical_mod.isExportBindingAlive(ceb)) return null;
                        const local = l.getCanonicalForExport(ceb, canonical_mod_i) orelse return error.InvalidCrossChunkExport;
                        return try allocator.dupe(u8, local);
                    }
                }
            }
            // No source export was available. The caller should omit this getter.
            return null;
        },
        .esm => {
            return try makeEsmExportGetterValue(allocator, src_mod, name, options, rename_tbl, hmr_names);
        },
        .cjs => return try makeCjsExportGetterValue(allocator, l, importer, src_mod, name, options),
    }
}

/// Collects the `var` declarations under a top-level statement that bind the
/// module scope: nested blocks, `if`/`try`/`switch` bodies and loop heads, not
/// functions, classes or namespaces (#4749).
fn collectNestedVarDecls(
    allocator: std.mem.Allocator,
    arena_alloc: std.mem.Allocator,
    esm_ast: *const Ast,
    metadata: ?*const LinkingMetadata,
    root: NodeIndex,
    decls: *std.AutoHashMapUnmanaged(u32, void),
    names: *std.ArrayList([]const u8),
) !void {
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);
    while (stack.pop()) |idx| {
        if (idx.isNone() or @backingInt(idx) >= esm_ast.nodes.items.len) continue;
        const node = esm_ast.nodes.items[@backingInt(idx)];
        switch (node.tag) {
            .function_declaration,
            .function_expression,
            .function,
            .arrow_function_expression,
            // Of an object. It has no function node of its own.
            .method_definition,
            .class_declaration,
            .class_expression,
            .ts_module_declaration,
            => continue,
            .variable_declaration => if (!esm_ast.variableDeclarationKind(node).isLexical()) {
                try decls.put(arena_alloc, @backingInt(idx), {});
                const de = node.data.extra;
                const list_start = esm_ast.extra_data.items[de + 1];
                const list_len = esm_ast.extra_data.items[de + 2];
                var d: u32 = 0;
                while (d < list_len) : (d += 1) {
                    const decl = esm_ast.nodes.items[esm_ast.extra_data.items[list_start + d]];
                    const pattern: NodeIndex = @fromBackingInt(@intCast(esm_ast.extra_data.items[decl.data.extra]));
                    var it = try ast_walk.bindingIdentifiers(allocator, esm_ast, pattern, .{});
                    defer it.deinit();
                    while (try it.next()) |bind_idx| {
                        const bind_node = esm_ast.nodes.items[@backingInt(bind_idx)];
                        if (bind_node.tag != .binding_identifier) continue;
                        const raw_name = try arena_alloc.dupe(u8, esm_ast.getText(bind_node.data.string_ref));
                        try names.append(allocator, try arena_alloc.dupe(u8, resolveNodeName(metadata, @backingInt(bind_idx), raw_name)));
                    }
                }
                // Initializers hold no further module-scope `var`.
                continue;
            },
            else => {},
        }
        var children = ast_walk.children(esm_ast, node);
        while (children.next()) |child| try stack.append(allocator, child);
    }
}

test "ESM wrapper import-name resolver uses exact source anchor when cached SID is missing" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "import { jsx as selected, jsxs as second } from 'react/jsx-runtime'; export const element = selected('div', {});";
    var scanner = try @import("../../../lexer/scanner.zig").Scanner.init(alloc, source);
    scanner.is_module = true;
    var parser = @import("../../../parser/parser.zig").Parser.init(alloc, &scanner);
    parser.is_module = true;
    _ = try parser.parse();
    var analyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer.init(alloc, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();

    const records = try @import("../dependency/import_scanner.zig").extractImports(alloc, &parser.ast);
    const bindings = try @import("../symbol/binding_scanner.zig").extractImportBindings(alloc, &parser.ast, records, null);
    try std.testing.expectEqual(@as(usize, 2), bindings.len);
    const scanner_mod = @import("../symbol/binding_scanner.zig");
    for (bindings) |*binding| {
        binding.local_symbol = scanner_mod.resolveImportLocalSymbol(binding.*, .{
            .module_index = .fromUsize(0),
            .ast = &parser.ast,
            .symbol_ids = analyzer.symbol_ids.items,
            .symbols = analyzer.symbols.items,
        });
    }
    bindings[0].is_helper = true;

    var module = Module.init(.fromUsize(0), "entry.mjs");
    module.source = source;
    module.ast = parser.ast;
    module.semantic = .{
        .symbols = analyzer.symbols,
        .scopes = analyzer.scopes.items,
        .scope_maps = analyzer.scope_maps.items,
        .exported_names = analyzer.exported_names,
        .symbol_ids = analyzer.symbol_ids.items,
        .unresolved_references = analyzer.unresolved_references,
    };
    module.import_records = records;
    module.import_bindings = bindings;
    const selected_sid = bindings[0].local_symbol.semanticIndex() orelse return error.MissingSelectedSID;
    const second_sid = bindings[1].local_symbol.semanticIndex() orelse return error.MissingSecondSID;
    try std.testing.expect(selected_sid != second_sid);

    // The source anchor, not the poisoned map row, selects the helper's source
    // name. The stored cache field remains absent.
    try analyzer.scope_maps.items[0].put(alloc, "selected", second_sid);
    bindings[0].local_symbol = .invalid;
    try std.testing.expectEqualStrings("selected", try checkedImportBindingOutputName(&module, bindings[0], null));
    try std.testing.expect(!bindings[0].local_symbol.isValid());

    // A valid same-kind SID for the other import is not accepted.
    bindings[0].local_symbol = SymbolRef.makeSemantic(module.index, second_sid);
    try std.testing.expectError(error.InvalidImportLocalSymbol, checkedImportBindingOutputName(&module, bindings[0], null));

    // An anchorless import remains invalid even if its root spelling map is
    // restored to the original SID.
    bindings[0].local_symbol = .invalid;
    const selected_anchor = bindings[0].local_symbol_node.?;
    bindings[0].local_symbol_node = null;
    try analyzer.scope_maps.items[0].put(alloc, "selected", selected_sid);
    try std.testing.expectError(error.InvalidImportLocalSymbol, checkedImportBindingOutputName(&module, bindings[0], null));
    bindings[0].local_symbol_node = selected_anchor;
}
