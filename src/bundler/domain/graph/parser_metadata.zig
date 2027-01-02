//! Parser scan result materialization helpers for ModuleGraph.

const std = @import("std");
const types = @import("../types.zig");
const Module = @import("module.zig").Module;
const Ast = @import("../../../parser/ast.zig").Ast;
const Parser = @import("../../../parser/parser.zig").Parser;
const Span = @import("../../../lexer/token.zig").Span;
const ScopeId = @import("../../../semantic/scope.zig").ScopeId;
const profile = @import("../../../profile.zig");
const import_scanner = @import("../dependency/import_scanner.zig");
const local_require = @import("../dependency/local_require.zig");
const binding_scanner = @import("../symbol/binding_scanner.zig");
const graph_parse_helpers = @import("parse_helpers.zig");
const graph_synthetic_imports = @import("synthetic_imports.zig");
const ImportKind = types.ImportKind;
const ImportRecord = types.ImportRecord;

const determineExportsKind = graph_parse_helpers.determineExportsKind;
const projectExportedNames = graph_parse_helpers.projectExportedNames;
const injectFlowEnumRuntimeImport = graph_synthetic_imports.injectFlowEnumRuntimeImport;

/// Called only on the initial parser view or a freshly decoded pre-transform
/// cache view. Publishing the pointer is the final, no-fail step.
pub fn capturePublicCjsFacadeKeys(graph: *const @import("graph.zig").ModuleGraph, module: *Module, arena_alloc: std.mem.Allocator) !void {
    // Only preserve-modules emission reads the original lexical export keys.
    // A retained graph may be emitted again with different options, after
    // the transformer has already replaced the source AST.
    if (!graph.preserve_modules and !graph.record_resolution_replay) return;
    const ast = if (module.ast) |*actual| actual else return error.MissingAst;
    const registry = try @import("../symbol/cjs_public_facade_keys.zig").capture(arena_alloc, module, ast);
    try registry.validate(module);
    module.cjs_public_facade_keys = registry;
}

/// The parser records `require("./x")` before it knows whose `require` that is.
fn dropLocalRequires(allocator: std.mem.Allocator, parser: *Parser, symbol_ids: []const ?u32) !void {
    const records = &parser.scan_import_records;
    if (!local_require.hasRequire(records.items)) return;
    var calls: local_require.Calls = try .collect(allocator, &parser.ast, symbol_ids);
    defer calls.deinit(allocator);
    if (calls.arguments.count() == 0 and calls.contexts.items.len == 0) return;
    const places = try allocator.alloc(u32, records.items.len);
    defer allocator.free(places);
    var kept: u32 = 0;
    for (records.items, places) |record, *place| {
        place.* = kept;
        if (calls.contains(record)) continue;
        records.items[kept] = record;
        kept += 1;
    }
    records.shrinkRetainingCapacity(kept);
    for (parser.scan_import_bindings.items) |*binding| binding.import_record_index = places[binding.import_record_index];
    for (parser.scan_export_bindings.items) |*binding| {
        if (binding.import_record_index) |index| binding.import_record_index = places[index];
    }
    parser.scan_result.has_cjs_require = local_require.hasRequire(records.items);
}

/// The linker can rebuild a missing index. Keep escaped identifiers in
/// the module arena because decoding their names can allocate strings.
pub fn canIndexNamespaceWithoutArena(ast: *const Ast) bool {
    return std.mem.indexOfScalar(u8, ast.source, '\\') == null and
        std.mem.indexOfScalar(u8, ast.string_table.items, '\\') == null;
}

/// Identifier minification always runs the JS prepass and rebuilds the
/// index from its output. Only direct namespace imports feed source uses
/// into that rebuild. Named and default imports have no source-side data.
pub fn needsSourceNamespaceIndex(minify_identifiers: bool, module: *const Module, ast: *const Ast) bool {
    if (!minify_identifiers or !module.module_type.isJavaScriptLike()) return true;
    for (module.import_bindings) |binding| if (binding.kind == .namespace) return true;
    return module.import_bindings.len != 0 and !canIndexNamespaceWithoutArena(ast);
}

pub fn materialize(
    self: anytype,
    module: *Module,
    parser: *Parser,
    arena_alloc: std.mem.Allocator,
) bool {
    if (module.semantic) |semantic| dropLocalRequires(self.allocator, parser, semantic.symbol_ids) catch {
        module.state = .ready;
        return false;
    };

    // Parser scan records -> bundler ImportRecord.
    {
        var records_scope = profile.begin(.graph_discover_pm_post_records);
        defer records_scope.end();

        const scan_records = parser.scan_import_records.items;
        const records = arena_alloc.alloc(ImportRecord, scan_records.len) catch {
            module.state = .ready;
            return false;
        };
        for (scan_records, 0..) |sr, i| {
            const ik: ImportKind = @fromBackingInt(@intCast(@backingInt(sr.kind)));
            const ctx_mode: types.RequireContextMode = @fromBackingInt(@intCast(@backingInt(sr.context_mode)));
            records[i] = .{
                .specifier = sr.specifier,
                .kind = ik,
                .span = sr.span,
                .url_span = sr.url_span,
                .worker_module = sr.worker_module,
                .context_recursive = sr.context_recursive,
                .context_filter = sr.context_filter,
                .context_filter_flags = sr.context_filter_flags,
                .context_mode = ctx_mode,
                .context_invalid_reason = sr.context_invalid_reason,
                .dynamic_invalid_reason = sr.dynamic_invalid_reason,
                .css_url_suffix = sr.url_suffix,
                .has_attributes = sr.has_attributes,
                .attribute_type = sr.attribute_type,
                .is_deferred = sr.is_deferred,
                .call_node = sr.call_node,
                .source_node = sr.source_node,
            };
        }
        module.import_records = records;

        // Parser scan import bindings -> bundler ImportBinding.
        const scan_ibindings = parser.scan_import_bindings.items;
        if (arena_alloc.alloc(binding_scanner.ImportBinding, scan_ibindings.len)) |ibindings| {
            for (scan_ibindings, 0..) |sb, i| {
                const ib_kind: binding_scanner.ImportBinding.Kind = @fromBackingInt(@intCast(@backingInt(sb.kind)));
                ibindings[i] = .{
                    .kind = ib_kind,
                    .local_name = sb.local_name,
                    .imported_name = sb.imported_name,
                    .local_span = sb.local_span,
                    .local_symbol_node = if (sb.local_symbol_node_index) |index| @fromBackingInt(@intCast(index)) else null,
                    .source_local_symbol_node = if (sb.local_symbol_node_index) |index| @fromBackingInt(@intCast(index)) else null,
                    .source_local_declaration_node = if (sb.local_declaration_node_index) |index| @fromBackingInt(index) else null,
                    .local_declaration_node = if (sb.local_declaration_node_index) |index| @fromBackingInt(index) else null,
                    .import_record_index = sb.import_record_index,
                };
            }
            module.import_bindings = ibindings;
        } else |_| {}

        capturePublicCjsFacadeKeys(self, module, arena_alloc) catch {
            self.addDiag(.parse_error, .@"error", module.path, Span.EMPTY, .parse, "Could not read the exports of a CommonJS file", null);
            module.state = .ready;
            return false;
        };

        // Parser scan export bindings -> bundler ExportBinding.
        const scan_ebindings = parser.scan_export_bindings.items;
        if (arena_alloc.alloc(binding_scanner.ExportBinding, scan_ebindings.len)) |ebindings| {
            for (scan_ebindings, 0..) |sb, i| {
                const eb_kind: binding_scanner.ExportBinding.Kind = @fromBackingInt(@intCast(@backingInt(sb.kind)));
                ebindings[i] = .{
                    .exported_name = sb.exported_name,
                    .local_name = sb.local_name,
                    .local_span = sb.local_span,
                    .local_symbol_node = if (sb.local_symbol_node_index) |index| @fromBackingInt(@intCast(index)) else null,
                    .source_declaration_node = if (sb.source_declaration_node_index) |index| @fromBackingInt(index) else null,
                    .source_export_node = if (sb.source_export_node_index) |index| @fromBackingInt(index) else null,
                    .source_specifier_node = if (sb.source_specifier_node_index) |index| @fromBackingInt(index) else null,
                    .has_public_key_literal = sb.has_public_key_literal,
                    .public_key_binding_value = if (sb.has_public_key_literal and eb_kind == .local) sb.local_name else null,
                    .public_key_literal = if (sb.public_key_literal_node_index) |index| blk: {
                        const ast = if (module.ast) |*actual| actual else break :blk null;
                        if (index >= ast.nodes.items.len or ast.nodes.items[index].tag != .string_literal) break :blk null;
                        break :blk ast.getText(ast.nodes.items[index].span);
                    } else null,
                    .public_key_origin = if (sb.public_key_specifier_node_index) |specifier| if (sb.public_key_literal_node_index) |literal| if (module.ast) |*actual| .{
                        .ast = actual,
                        .specifier = @fromBackingInt(@intCast(specifier)),
                        .literal = @fromBackingInt(@intCast(literal)),
                    } else null else null else null,
                    .kind = eb_kind,
                    .import_record_index = sb.import_record_index,
                    .declared_via_pattern = sb.declared_via_pattern,
                    .init_is_fn_or_class = sb.init_is_fn_or_class,
                    .default_export_node = if (sb.default_export_node_index) |index| @fromBackingInt(@intCast(index)) else null,
                    .has_default_export_facade = sb.has_default_export_facade,
                };
            }
            if (module.semantic) |*sem| {
                binding_scanner.markDefaultExportFacadesFromSemantic(
                    ebindings,
                    sem.symbol_ids,
                    sem.symbols.items,
                );
            }
            module.export_bindings = ebindings;
            module.exported_names = projectExportedNames(arena_alloc, ebindings);
            // barrel 분류 캐시 (export_bindings 가 final 인 시점에 한 번 계산).
            @import("requested_exports.zig").computeBarrelFlags(module);
            @import("requested_exports.zig").populateExportIndexByName(module, self.allocator) catch {};
        } else |_| {}
    }

    // OOM 시 silent skip 하면 optional require 가 hard error 로 회귀하므로 module 을
    // ready 로 끝내고 graph 진행 중단 (1108줄 extractImports 와 동일 패턴).
    {
        var optional_scope = profile.begin(.graph_discover_pm_post_optional_requires);
        defer optional_scope.end();
        import_scanner.markPostScanFlags(arena_alloc, &(module.ast.?), module.import_records) catch {
            module.state = .ready;
            return false;
        };
    }

    if (parser.ast.has_flow_enum_declaration) {
        module.import_records = injectFlowEnumRuntimeImport(
            arena_alloc,
            module.import_records,
        ) catch module.import_records;
    }

    module.namespace_access_index = null;
    if (needsSourceNamespaceIndex(self.minify_identifiers, module, &parser.ast)) {
        var namespace_scope = profile.begin(.graph_discover_pm_post_namespace_access);
        defer namespace_scope.end();
        // PR #3738: index 를 module 에 store — linker 가 fetch (build 1회 절약).
        // transform_prepass 가 실행되면 post-transform AST 로 덮어씀. 미실행 모듈은
        // 이 1차 index 유지 (pre-transform = post-transform 동일).
        // 4 kind interest = 모든 import local (namespace 외도 linker 의 named/cjs/esm 분석).
        var extra_locals: std.ArrayListUnmanaged([]const u8) = .empty;
        defer extra_locals.deinit(arena_alloc);
        for (module.import_bindings) |ib_extra| {
            if (ib_extra.kind == .namespace) continue;
            if (ib_extra.local_name.len > 0) extra_locals.append(arena_alloc, ib_extra.local_name) catch {};
        }
        if (binding_scanner.collectNamespaceAccessesAndBuildIndex(
            arena_alloc,
            &parser.ast,
            module.import_bindings,
            extra_locals.items,
            .{ .reachable_only = false }, // linker 호환
        )) |idx| {
            module.namespace_access_index = idx;
        } else |_| {}
    }

    // Phase 1-3b (#1328): 합성 심볼 테이블 초기화 + re_export_alias 등록
    // + semantic 공간에 synthetic_default 등록.
    {
        var synthetic_scope = profile.begin(.graph_discover_pm_post_synthetic_symbols);
        defer synthetic_scope.end();
        module.ensureAliasTable(self.allocator);
        if (module.semantic) |*sem| {
            const scope0: ?std.StringHashMapUnmanaged(usize) =
                if (sem.scope_maps.len > 0) sem.scope_maps[0] else null;
            const module_scope_id: ?ScopeId = if (sem.scopes.len > 0) @fromBackingInt(@as(u32, 0)) else null;
            binding_scanner.populateSyntheticSymbolsWithOwnerScope(
                &module.alias_table.?,
                module.index,
                module.export_bindings,
                &sem.symbols,
                arena_alloc,
                scope0,
                sem.symbol_ids,
                module_scope_id,
            ) catch {
                self.addDiag(
                    .parse_error,
                    .@"error",
                    module.path,
                    Span.EMPTY,
                    .parse,
                    "Failed to bind exact default export facade SymbolId",
                    null,
                );
                module.state = .ready;
                return false;
            };
        }
    }

    var scan_result = import_scanner.ScanResult{
        .records = module.import_records,
        .has_esm_syntax = parser.ast.is_es_module,
        .has_cjs_require = parser.scan_result.has_cjs_require,
        .has_module_exports = parser.scan_result.has_module_exports,
        .has_exports_dot = parser.scan_result.has_exports_dot,
        .has_esmodule_marker = parser.scan_result.has_esmodule_marker,
    };

    if (module.semantic) |semantic| {
        scan_result = import_scanner.withSemanticCjsExports(&parser.ast, scan_result, .{
            .symbol_ids = semantic.symbol_ids,
            .symbols = semantic.symbols.items,
            .commonjs_environment = module.def_format.isCommonjs() or (!module.def_format.isEsm() and !scan_result.has_esm_syntax),
            .host_function = !module.def_format.isNodeEsm(),
            .module_parameter = if (module.cjs_wrapper_module_parameter_symbol) |id| @backingInt(id) else null,
            .exports_parameter = if (module.cjs_wrapper_exports_parameter_symbol) |id| @backingInt(id) else null,
        }) catch {
            self.addDiag(.parse_error, .@"error", module.path, Span.EMPTY, .parse, "Missing exact CommonJS export reference identity", null);
            module.state = .ready;
            return false;
        };
    }

    // #3062: JSX automatic synthetic ImportRecord/Binding inject 우회는 transformer 가
    // 정식 import_declaration AST 노드를 추가하는 새 경로로 대체됐다. 다운스트림 (resync
    // 의 import_scanner / binding_scanner) 가 일반 import 로 detect 하므로 별도 inject
    // 불필요. createJsxImportBindings 호출도 함께 제거.

    module.exports_kind = determineExportsKind(scan_result, module.path);
    module.wrap_kind = if (module.exports_kind == .commonjs) .cjs else .none;
    module.has_cjs_export_signal = scan_result.has_module_exports or scan_result.has_exports_dot;
    module.has_esmodule_marker = scan_result.has_esmodule_marker;
    module.can_skip_cjs_default_interop = Module.computeCanSkipCjsDefaultInterop(
        module.wrap_kind == .cjs,
        scan_result.has_module_exports,
        scan_result.has_exports_dot,
        scan_result.has_esmodule_marker,
    );

    return true;
}
