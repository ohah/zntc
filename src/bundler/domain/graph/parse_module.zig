//! JavaScript-like module parsing pipeline for ModuleGraph.

const std = @import("std");
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const module_mod = @import("module.zig");
const binding_scanner = @import("../symbol/binding_scanner.zig");
const plugin_mod = @import("../../ports/plugin.zig");
const Scanner = @import("../../../lexer/scanner.zig").Scanner;
const Parser = @import("../../../parser/parser.zig").Parser;
const SemanticAnalyzer = @import("../../../semantic/analyzer.zig").SemanticAnalyzer;
const ts_auto_export = @import("../../../parser/ts_auto_export.zig");
const profile = @import("../../../profile.zig");
const transform_prepass = @import("transform_prepass.zig");
const purity = @import("../analysis/purity.zig");
const Span = @import("../../../lexer/token.zig").Span;
const graph_mod = @import("graph.zig");
const ModuleGraph = graph_mod.ModuleGraph;
const SourceHint = @import("../../ports/module_cache.zig").SourceIndex.Hint;
const graph_assets = @import("assets.zig");
const moduleReadsSourceForAsset = graph_assets.loaderReadsSource;
const graph_parse_helpers = @import("parse_helpers.zig");
const suppressRuntimeHelperInternalUnresolved = graph_parse_helpers.suppressRuntimeHelperInternalUnresolved;
const getMtime = @import("build_flow.zig").getMtime;

/// TypeScript elides an import whose binding is used only as a type. Record
/// that on each binding from the source references, before a transform
/// (constant inlining) removes its value uses (#5571).
///
/// Uses the transform adds are value uses too, as in the transformer's own
/// elision (`isImportSpecifierUnused`): the classic JSX factory/fragment head
/// (`/** @jsx h */` + `import { h }`). Transforms that rewrite code onto user
/// imports (Emotion css prop, styled-components, decorator metadata) leave the
/// judgement to the post-transform references.
pub fn markSourceTypeOnlyImports(self: *ModuleGraph, module: *module_mod.Module, ast: *const @import("../../../parser/ast.zig").Ast, arena_alloc: std.mem.Allocator) void {
    elideImportsOfTypes(self, module, ast);
    if (!module.module_type.isTypeScript()) return;
    // The pre-pass's per-module options (transform_prepass `run`).
    var base = self.transform_options_base;
    base.jsx_transform = ast.has_jsx;
    const options = base.withModuleJsxPragmas(ast);
    const is_user_code = !@import("../../../util/package_path.zig").isUnderNodeModules(module.path);
    // Decorator metadata only writes type references into code for decorated
    // members. Without decorators the graph pre-pass is skipped too, so this
    // pass must judge the imports (#5794).
    if (((self.emotion or self.styled_components) and is_user_code) or
        (options.emit_decorator_metadata and ast.has_decorator)) return;
    const verbatim_module_syntax = options.verbatim_module_syntax;
    const sem = if (module.semantic) |*s| s else return;
    if (sem.scope_maps.len == 0 or module.import_bindings.len == 0) return;
    var value_used = std.DynamicBitSetUnmanaged.initEmpty(arena_alloc, sem.symbols.items.len) catch return;
    for (sem.references) |r| {
        const raw = @backingInt(r.symbol_id);
        if (raw < sem.symbols.items.len and r.isValueUse()) value_used.set(raw);
    }
    const classic_jsx = ast.has_jsx and options.shouldLowerJsx() and options.jsx_runtime == .classic;
    for (module.import_bindings) |*ib| {
        if (ib.is_helper) continue;
        if (classic_jsx and (std.mem.eql(u8, ib.local_name, options.jsxClassicFactoryHead()) or
            std.mem.eql(u8, ib.local_name, options.jsxClassicFragmentHead())))
        {
            ib.source_type_only = false;
            continue;
        }
        const local_symbol = binding_scanner.resolveImportLocalSymbol(ib.*, .{
            .module_index = module.index,
            .ast = ast,
            .symbol_ids = sem.symbol_ids,
            .symbols = sem.symbols.items,
        });
        const sym_idx = local_symbol.semanticIndex() orelse continue;
        ib.source_type_only = !value_used.isSet(sym_idx);
    }
    // An import whose every binding is a type alone is dropped whole: its
    // module is not loaded (#5581) — default and namespace bindings too
    // (#5595); the classic JSX factory head above keeps an implicit
    // `React` use (#1793). Keep the source-level classification even when
    // verbatimModuleSyntax preserves the emitted import; tree shaking uses it
    // to avoid re-scanning every binding for each import record.
    const RecordBindingSummary = struct {
        count: usize = 0,
        all_type_only: bool = true,
    };
    var inline_summaries: [8]RecordBindingSummary = undefined;
    const summaries: []RecordBindingSummary = if (module.import_records.len <= inline_summaries.len)
        inline_summaries[0..module.import_records.len]
    else
        self.allocator.alloc(RecordBindingSummary, module.import_records.len) catch return;
    defer {
        if (module.import_records.len > inline_summaries.len) self.allocator.free(summaries);
    }
    @memset(summaries, .{});
    for (module.import_bindings) |ib| {
        const rec_i: usize = @intCast(ib.import_record_index);
        if (rec_i >= summaries.len) continue;
        const summary = &summaries[rec_i];
        summary.count += 1;
        if (ib.is_helper or ib.source_type_only != true) summary.all_type_only = false;
    }
    for (module.import_records, 0..) |*rec, rec_i| {
        if (rec.kind != .static_import) continue;
        const summary = summaries[rec_i];
        const all_bindings_type_only = summary.count > 0 and summary.all_type_only;
        rec.ts_all_bindings_type_only = all_bindings_type_only;
        if (!verbatim_module_syntax) rec.ts_elided = all_bindings_type_only;
    }
}

/// `import { type T } from './t'` names types and nothing else. TypeScript drops the whole import and
/// does not load the module (#5665), unless verbatimModuleSyntax asks for what is written. Flow
/// always drops it, and has no such option. `import {} from './t'` and `import './t'` have no name
/// and stay.
///
/// This runs after both ways to read a file, with the parser and from the cache. Two answers would mean
/// that a module runs in one build and not in the next.
fn elideImportsOfTypes(self: *const ModuleGraph, module: *module_mod.Module, ast: *const @import("../../../parser/ast.zig").Ast) void {
    const module_parser = @import("../../../parser/module.zig");
    if (self.transform_options_base.verbatim_module_syntax and module.module_type.isTypeScript()) return;
    if (module.import_records.len == 0 or ast.nodes.items.len == 0) return;
    const root = ast.nodes.items[ast.nodes.items.len - 1];
    if (root.tag != .program) return;
    var statements = ast.iterateExtraList(root.data.list);
    while (statements.next()) |statement| {
        const node = ast.getNode(statement);
        if (node.tag != .import_declaration) continue;
        const x = module_parser.readImportDeclExtras(ast, node.data.extra);
        if (x.is_type_only or x.source.isNone() or !module_parser.namesOnlyTypes(ast, x)) continue;
        const source_start = ast.getNode(x.source).span.start;
        for (module.import_records) |*rec| {
            if (rec.kind == .static_import and rec.span.start == source_start) rec.ts_elided = true;
        }
    }
}

/// TypeScript names with no value (#5583): top-level interfaces, type aliases
/// and `declare` declarations with no value of the same name. An import or
/// re-export resolving to one is a type and is elided, as tsc/esbuild do.
/// Judged on the source AST — the analyzer's export names leave type
/// declarations out, and the parser drops the `export` wrapper of a type-only
/// declaration (so exported and local type declarations look alike; importing
/// an unexported one is a TS error anyway).
fn markTypeOnlyExports(module: *module_mod.Module, ast: *const @import("../../../parser/ast.zig").Ast, arena_alloc: std.mem.Allocator) void {
    if (!module.module_type.isTypeScript()) return;
    const sem = if (module.semantic) |*s| s else return;
    if (sem.scope_maps.len == 0) return;
    const module_scope = sem.scope_maps[0];
    if (ast.nodes.items.len == 0) return;
    const root = ast.nodes.items[ast.nodes.items.len - 1];
    if (root.tag != .program) return;
    var it = ast.iterateExtraList(root.data.list);
    while (it.next()) |stmt_idx| {
        const node = ast.getNode(stmt_idx);
        if (node.tag != .ts_interface_declaration and node.tag != .ts_type_alias_declaration) continue;
        const name_idx: @import("../../../parser/ast.zig").NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[node.data.extra]));
        if (name_idx.isNone()) continue;
        const name = ast.getText(ast.getNode(name_idx).span);
        if (module_scope.get(name) != null) continue; // a value shares the name
        module.ts_type_export_names.put(arena_alloc, name, {}) catch return;
    }
    // `declare` declarations: the parser strips them and keeps only the names.
    var declared = ast.type_only_binding_names.keyIterator();
    while (declared.next()) |name| {
        if (module_scope.get(name.*) != null) continue;
        module.ts_type_export_names.put(arena_alloc, name.*, {}) catch return;
    }
    // `export { T as U }` of a local type exports it under another name. A name that the file does
    // not declare comes from an `import type`, which the parser drops.
    for (module.export_bindings) |eb| {
        if (eb.kind != .local or eb.source_specifier_node == null) continue;
        if (module.ts_type_export_names.contains(eb.local_name) or module_scope.get(eb.local_name) == null)
            module.ts_type_export_names.put(arena_alloc, eb.exported_name, {}) catch return;
    }
}

fn initAnalyzer(self: *const ModuleGraph, parser: *Parser, arena_alloc: std.mem.Allocator) SemanticAnalyzer {
    var analyzer = SemanticAnalyzer.init(arena_alloc, &parser.ast);
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_module = parser.is_module;
    analyzer.is_ts = parser.source_mode == .ts;
    analyzer.is_flow = parser.is_flow;
    analyzer.enable_stmt_info = true; // tree_shaker가 AST 재순회 없이 StmtInfo 사용
    // The initial analysis owns these witnesses. Later transforms retain
    // them instead of reconstructing external lookups or declarations.
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.enable_source_external_origins = true;
    // import 바인딩/namespace 멤버 변형(`ns.x = v`/`delete ns.x`) 검출 — 번들 단계만
    // (esbuild/rolldown 처럼 bundle 시 에러, single-file transform/transpile 은 통과).
    analyzer.check_import_mutation = true;
    analyzer.reject_exported_top_level_await = self.transform_options_base.unsupported.top_level_await and
        self.transform_options_base.unsupported.async_await;
    analyzer.reject_parameter_decorators = !self.transform_options_base.experimental_decorators;
    return analyzer;
}

/// Only the installed tree needs statement buckets. A successful prepass
/// publishes its own, including null when it removed every statement.
fn buildSourceStatements(module: *module_mod.Module, arena_alloc: std.mem.Allocator, source_gate: ?bool) void {
    const gate_member_augment = source_gate orelse return;
    transform_prepass.indexSourceStatements(module, arena_alloc, gate_member_augment) catch {
        module.prebuilt_stmt_info = null;
    };
}

/// The parsed arrays are all live when the module publishes its result. Let
/// the arena grow for them together instead of growing again at each array.
/// Returning the last reservation leaves its block available to relocation.
/// The bytes are uninitialized and never read or written here.
fn reserveResultStorage(arena: *std.heap.ArenaAllocator, bytes: usize) void {
    // Skip the extra allocation round trip for tiny results.
    // Leave room for the arena's growth arithmetic on 32-bit targets.
    if (bytes <= 128 or bytes > std.math.maxInt(usize) / 4) return;
    const a = arena.allocator();
    const ptr = a.rawAlloc(bytes, .of(u8), @returnAddress()) orelse return;
    a.rawFree(ptr[0..bytes], .of(u8), @returnAddress());
}

/// A single-use block for the arrays copied out of the parser. Keep subsequent
/// small allocations in the original arena, so its next growth is independent
/// of the size of the AST. No stored allocator refers to this cursor.
const ResultStorage = struct {
    block: std.heap.FixedBufferAllocator,
    overflow: std.mem.Allocator,

    fn init(owner: *std.heap.ArenaAllocator, estimate: usize) ResultStorage {
        var blocks = std.heap.ArenaAllocator.init(owner.child_allocator);
        defer @import("../../../util/relocation.zig").adopt(owner, &blocks);
        // Arena growth adds half the request. Asking for four fifths
        // leaves about 20% on top of the large arrays for smaller rows
        // and alignment. A miss simply falls through to the owner.
        reserveResultStorage(&blocks, estimate - estimate / 5);
        const buffer: []u8 = blocks.allocator().alloc(u8, blocks.queryCapacity()) catch &.{};
        return .{ .block = .init(buffer), .overflow = owner.allocator() };
    }

    fn allocator(self: *ResultStorage) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = std.mem.Allocator.noFree,
        } };
    }

    fn alloc(ctx: *anyopaque, size: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ResultStorage = @ptrCast(@alignCast(ctx));
        return self.block.allocator().rawAlloc(size, alignment, ret_addr) orelse
            self.overflow.rawAlloc(size, alignment, ret_addr);
    }
};

fn resultArrayBytes(module: *const module_mod.Module) usize {
    const ast = if (module.ast) |*tree| tree else return 0;
    const sem = if (module.semantic) |*data| data else return 0;
    var total: usize = 0;
    inline for (.{ ast.nodes.items, ast.extra_data.items, sem.symbols.items, sem.references, sem.symbol_ids, module.import_bindings, module.import_records, module.export_bindings, module.line_offsets }) |items| {
        total +|= std.mem.sliceAsBytes(items).len;
    }
    return total;
}

/// The module keeps what it holds at the end of the step. If there is no memory for a copy, it keeps
/// everything.
fn keepResult(module: *module_mod.Module, step: *std.heap.ArenaAllocator, scratch: ?*Scratch) void {
    const relocation = @import("../../../util/relocation.zig");
    const owner = module.parse_arena.?.allocator();
    // Even building the relocation index can fail. Adoption moves blocks,
    // not the allocator used by later edits to the installed tree.
    if (module.ast) |*ast| {
        if (ast.allocator.ptr == step.allocator().ptr) ast.allocator = owner;
    }
    var move = relocation.Relocation.init(step, owner) catch return relocation.adopt(module.parse_arena.?, step);
    if (scratch) |s| move.takeIndex(&s.aliases);
    defer if (scratch) |s| move.returnIndex(&s.aliases);
    var storage: ResultStorage = undefined;
    if (module.ast) |*ast| {
        if (ast.nodes.items.len != 0 and move.holds(@intFromPtr(ast.nodes.items.ptr))) {
            storage = .init(module.parse_arena.?, resultArrayBytes(module));
            // Keep move.owner pointing at the module for all subsequent edits.
            move.to = storage.allocator();
        }
    }
    module.relocate(&move) catch relocation.adopt(module.parse_arena.?, step);
}

/// The text of such a message can lie in the memory of the step.
fn addStepDiag(
    self: *ModuleGraph,
    module: *const module_mod.Module,
    code: types.BundlerDiagnostic.ErrorCode,
    span: Span,
    step: types.BundlerDiagnostic.Step,
    message: []const u8,
) void {
    self.addOwnedDiag(code, .@"error", module.path, span, step, message, null) catch
        self.addDiag(code, .@"error", module.path, span, step, "Out of memory while reading this file", null);
}

pub fn parseModule(self: *ModuleGraph, io: std.Io, idx: ModuleIndex) void {
    return parseModuleWithScratch(self, io, idx, null);
}

pub const Scratch = @import("parse_scratch.zig").Worker;

pub fn parseModuleWithScratch(self: *ModuleGraph, io: std.Io, idx: ModuleIndex, scratch: ?*Scratch) void {
    parseInput(self, io, idx, scratch, .pending);
}

/// A read hands off only the module-owned arena header. The parser installs
/// its own scratch there. Even a zero-byte script has a successful read.
pub const Input = union(enum) { pending, loaded: *std.heap.ArenaAllocator, done };

/// Only called for fresh builds without a disk cache. Leave virtual files,
/// custom loaders and synthesized sources on their usual execution path.
pub fn readAhead(self: *ModuleGraph, io: std.Io, idx: ModuleIndex) Input {
    std.debug.assert(self.disk_cache == null and !self.incremental_mode);
    const module = self.modules.at(@backingInt(idx));
    if (!module.module_type.isJavaScriptLike() or module.loader.isAsset() or
        module.source.len != 0 or module.parse_arena != null or module.source_from_plugin or
        @import("plugins.zig").shouldRunLoad(self, module.path)) return .pending;
    var hint: ?SourceHint = null;
    var version: ?@import("../../ports/filesystem.zig").SourceVersion = null;
    const step = loadInput(self, io, idx, &hint, &version) orelse return .done;
    std.debug.assert(hint == null and version == null);
    return .{ .loaded = step };
}

fn loadInput(
    self: *ModuleGraph,
    io: std.Io,
    idx: ModuleIndex,
    source_hint: *?SourceHint,
    source_version: *?@import("../../ports/filesystem.zig").SourceVersion,
) ?*std.heap.ArenaAllocator {
    const mod_idx = @backingInt(idx);
    if (mod_idx >= self.modules.count()) return null;

    var module = self.modules.at(mod_idx);
    module.self_namespace_source_receipt = null;
    module.glob_dirs = &.{};
    module.state = .parsing;

    // Plugin runner: parseModule 내에서 load + transform 훅에 공용
    const plugin_runner: ?plugin_mod.PluginRunner = self.pluginRunnerWithBuiltins();

    // Plugin: load 훅 — 모든 module_type 분기 전에 플러그인에게 기회를 줌.
    // 플러그인이 내용을 반환하면 JS 모듈로 전환 (예: .css → JS export).
    const plugin_load_result = self.runPluginLoadForModule(module, plugin_runner);
    if (plugin_load_result == .done) return null;
    const plugin_load_applied = plugin_load_result != .skipped;

    // compiled_cache key 는 mtime 을 요구한다. 디스크 source 를 읽는 경로는
    // readModuleSourceWithMtime 가 같은 file handle 에서 source+mtime 을 채운다.
    // plugin load 는 플러그인이 생성한 source 일 수 있어 결합할 파일 read 가 없고,
    // empty/none 처럼 source read 가 없는 loader 는 기존처럼 여기서 stat 한다.
    if (module.mtime == 0) {
        const can_read_mtime_with_source = !plugin_load_applied and
            (module.module_type.isJavaScriptLike() or
                module.module_type == .json or
                (module.module_type == .css and module.loader == .css) or
                moduleReadsSourceForAsset(module.loader));
        if (!can_read_mtime_with_source) {
            module.mtime = getMtime(self.filesystem, io, module.path) catch 0;
        }
    }

    // JSON 모듈: ESM AST로 변환 → 일반 JS와 동일한 파이프라인
    if (module.module_type == .json) {
        self.parseJsonModule(io, module);
        return null;
    }

    // Vite `?worker` (#4467) — 실제 파일 내용 대신 Worker 생성 래퍼 소스를 합성하고
    // 일반 JS 파이프라인으로 흘려보낸다. 합성 소스의 `new Worker(new URL(...))` 를
    // import_scanner 가 잡아 기존 worker 기계가 별도 청크로 빌드한다.
    // 플러그인이 이미 source 를 준 경우엔 건너뛴다 (플러그인 우선).
    if (!plugin_load_applied and module.source.len == 0) {
        if (types.ViteQuery.fromPath(module.path)) |vq| {
            if (vq == .worker or vq == .shared_worker) self.parseWorkerWrapperModule(module, vq);
        }
    }

    // Asset 로더: 파일을 읽어서 fake JS 모듈로 변환 (rolldown 방식)
    // 플러그인이 이미 소스를 반환한 경우 건너뜀 (플러그인 우선)
    if (plugin_load_result == .applied_file or
        (module.loader.isAsset() and !plugin_load_applied and module.source.len == 0))
    {
        self.parseAssetModule(io, module);
        // asset_registry 모드(.file/.copy)에서만 loader를 .javascript로 전환해
        // 일반 JS 파이프라인이 source의 require()를 ImportRecord로 추출하게 한다.
        // (plugin load hook과 동일한 fall-through 신호)
        if (module.loader != .javascript) return null;
    }

    // CSS 모듈: @import 추출 → 모듈 그래프에 등록
    if (module.module_type == .css and module.loader == .css) {
        self.parseCssModule(io, module);
        return null;
    }

    if (!module.module_type.isJavaScriptLike()) {
        // loader=.none + 알 수 없는 확장자: 빌드 에러 (esbuild 호환)
        if (module.loader == .none and module.module_type != .css) {
            self.addDiag(.no_loader, .@"error", module.path, Span.EMPTY, .parse, "No loader is configured for this file type", null);
        }
        module.state = .ready;
        return null;
    }

    // 모듈별 Arena: Scanner/Parser/AST 메모리를 소유 (D061)
    // 플러그인 load 훅에서 이미 설정된 경우 건너뜀
    if (module.parse_arena == null) {
        module.parse_arena = module_mod.createParseArena(self.allocator) orelse {
            module.state = .ready;
            return null;
        };
    }
    // Reading a file takes several times the memory of what the module keeps.
    const step = module.parse_arena.?.allocator().create(std.heap.ArenaAllocator) catch {
        module.state = .ready;
        return null;
    };
    // 파일 시스템에서 읽기 (플러그인이 source를 이미 설정한 경우 건너뜀)
    {
        var read_scope = profile.begin(.graph_discover_pm_setup_read);
        defer read_scope.end();
        if (module.source.len == 0) {
            // All of this stays, so it does not have to move.
            module.source = @import("loaders.zig").readScriptSource(self, io, module, module.parse_arena.?.allocator(), source_version, source_hint) orelse return null;
        }
    }

    return step;
}

// Keep repeated input local to a single disposable scan. All flags derived
// from the path have been set, but no module-specific analysis has run yet.
fn parseSource(graph: *const ModuleGraph, module: *const module_mod.Module, parser: *Parser, scratch: ?*Scratch, plugin_transform_applied: bool) !void {
    if (scratch) |worker| {
        if (parser.source_mode == .ts and module.source.len >= 128 and module.source.len <= 4096 and
            graph.disk_cache == null and !graph.incremental_mode and !graph.record_resolution_replay and
            graph.plugins.len == 0 and graph.inject_files.len == 0 and graph.injected_names == null and
            !plugin_transform_applied and !module.source_from_plugin)
        {
            _ = try worker.repeated.parse(graph.allocator, parser);
            return;
        }
    }
    _ = try parser.parse();
}

pub fn parseInput(self: *ModuleGraph, io: std.Io, idx: ModuleIndex, scratch: ?*Scratch, input: Input) void {
    if (input == .done) return;
    var source_hint: ?SourceHint = null;
    var source_version: ?@import("../../ports/filesystem.zig").SourceVersion = null;
    var setup_scope = profile.begin(.graph_discover_pm_setup);
    defer setup_scope.end();
    const step = if (input == .loaded) input.loaded else loadInput(self, io, idx, &source_hint, &source_version) orelse return;
    const module = self.modules.at(@backingInt(idx));
    step.* = if (scratch) |s| s.parse.take(self.allocator) else .init(self.allocator);
    defer if (scratch) |s| s.parse.release(step) else step.deinit();
    defer keepResult(module, step, scratch);
    const arena_alloc = step.allocator();
    const plugin_runner = self.pluginRunnerWithBuiltins();

    // Plugin: transform 훅 — 소스 읽기 후, 파싱 전에 호출 (Rolldown 호환).
    // 플러그인이 코드를 변환하면 변환된 소스로 파싱한다.
    // Babel 플러그인(예: react-native-reanimated/plugin)이 유저 코드를 변환할 수 있다.
    const plugin_transform_result = self.runPluginTransformForModule(module, arena_alloc, plugin_runner);
    if (plugin_transform_result == .done) return;
    const plugin_transform_applied = plugin_transform_result == .applied;

    // Scanner + Parser (arena 할당)
    var scanner: Scanner = undefined;
    var parser: Parser = undefined;
    if (!self.initParserForModule(io, module, arena_alloc, &scanner, &parser)) return;

    // #4438 디스크 캐시 무효화 키 캡처(configure 후·parse 전): load 경로가 parse 를 스킵하고
    // pre-parse 설정값으로 키를 조회하므로, store 경로도 같은 시점의 effective flags 를 써야 키가
    // 일치한다(post-parse 확정 is_module/is_strict 는 source 함수라 source_hash 에 반영됨).
    // source 는 plugin transform 까지 반영된 최종값. disk_cache 비활성이면 skip(출력·비용 0).
    // A snapshot without the scanner data needed to restore this file would
    // be serialized and rewritten on every build, but could never be used.
    const cacheable = self.disk_cache != null and !loadUnsafeSource(module.source);
    if (self.disk_cache != null) {
        // compiler_build_id == 0 은 cache_key 의 컴파일러-버전 가드를 무력화한다(로직이 바뀐
        // rebuild 후에도 같은 키 → stale). production wiring 은 build_id.current()(0→1 매핑)로
        // 항상 비0 — 0 이면 배선 실수(테스트도 실제값 사용).
        std.debug.assert(self.disk_compiler_build_id != 0);
        const cache_key_mod = @import("../cache/cache_key.zig");
        module.disk_cache_key = cache_key_mod.compute(
            SourceHint.sourceHash(&source_hint, module.source),
            cache_key_mod.parseFlagsFromParser(&parser),
            self.disk_options_hash,
            self.disk_compiler_build_id,
        );

        // load hit: 캐시에서 AST+semantic 복원 → parse/semantic/legal_comments/store 를 스킵하고
        // 메타를 재구성한다. miss/손상/load 비활성이면 false → 아래 기존 parse 경로로 계속.
        if (cacheable and tryDiskLoadHit(self, io, module, arena_alloc, plugin_transform_applied, scratch, source_hint, &scanner)) {
            if (source_version) |version| {
                self.disk_cache.?.sources.?.remember(io, module.diskPath(), version, module.disk_cache_key, module.source);
            }
            return;
        }
    }

    setup_scope.end();
    {
        var parse_scope = profile.begin(.graph_discover_pm_parse);
        defer parse_scope.end();
        parser.ast.trace = &self.runtime.trace;
        parseSource(self, module, &parser, scratch, plugin_transform_applied) catch {
            self.addDiag(.parse_error, .@"error", module.path, Span.EMPTY, .parse, "Parse failed", null);
            module.state = .ready;
            return;
        };
    }

    // #4438 ON==OFF: load hit 은 parse 전에 return 하므로 parse/semantic 단계의 진단
    // (use_strict_non_simple / assign_to_import 등)을 재발행하지 못한다. 진단을 낸 모듈을
    // store 하면 다음 빌드 load hit 이 cold 와 달리 에러를 삼킨다 → 그런 모듈은 store skip 해
    // 항상 cold parse(=진단 재발행)되게 한다(가장 보수적).
    var emitted_error_diag = false;

    if (parser.errors.items.len > 0) {
        // 파싱 에러 기록. recoverable validation 에러(use_strict_non_simple 등)는
        // AST가 정상이고 런타임도 실행하므로 모듈을 스킵하지 않는다 (#1291).
        emitted_error_diag = true;
        var has_fatal = false;
        // A module that stops here still has to say on which line it is wrong.
        module.line_offsets = parser.scanner.line_offsets.items;
        for (parser.errors.items) |err| {
            const msg = if (err.message.len > 0) err.message else "Parse error";
            addStepDiag(self, module, .parse_error, err.span, .parse, msg);
            const recoverable = if (err.code) |c| c.isRecoverable() else false;
            if (!recoverable) has_fatal = true;
        }
        if (has_fatal) {
            module.state = .ready;
            return;
        }
    }

    // TS export { X }는 X가 type-only declaration이면 value export가 아니다.
    // semantic analyzer와 parser scan metadata를 만들기 전에 함께 표시/정리해야
    // bundler가 존재하지 않는 runtime export binding을 합성하지 않는다.
    if (parser.source_mode == .ts and !parser.is_flow) {
        ts_auto_export.markAutoTypeOnlyExportSpecifiers(
            arena_alloc,
            &parser.ast,
            &parser.scan_export_bindings,
            &parser.scan_import_records,
            self.transform_options_base.verbatim_module_syntax,
        ) catch {
            self.addDiag(.parse_error, .@"error", module.path, Span.EMPTY, .parse, "Out of memory while preparing TypeScript exports", null);
            module.state = .ready;
            return;
        };
    }

    if (parser.scan_result.has_import_meta_glob) {
        @import("glob.zig").expandCalls(self, io, module, &parser, arena_alloc) catch {
            self.addDiag(.parse_error, .@"error", module.path, Span.EMPTY, .parse, "Out of memory while expanding import.meta.glob()", null);
            module.state = .ready;
            return;
        };
    }

    // Legal comments 수집
    {
        var legal_count: usize = 0;
        for (parser.scanner.comments.items) |c| {
            if (c.is_legal) legal_count += 1;
        }
        if (legal_count > 0) {
            if (arena_alloc.alloc(@import("../../../lexer/scanner.zig").Comment, legal_count)) |buf| {
                var li: usize = 0;
                for (parser.scanner.comments.items) |c| {
                    if (c.is_legal and c.start < module.source.len and c.end <= module.source.len) {
                        buf[li] = c;
                        li += 1;
                    }
                }
                module.legal_comments = buf[0..li];
            } else |_| {}
        }
    }

    // Semantic analysis — linker에 필요한 스코프/심볼/export 정보.
    // arena_alloc으로 실행: SemanticAnalyzer의 모든 데이터가 parse_arena에 할당.
    // analyzer.deinit()을 의도적으로 호출하지 않음 — arena가 일괄 해제.
    // 주의: 이후에 defer analyzer.deinit()을 추가하면 double-free 발생.
    var source_stmt_gate: ?bool = null;
    {
        var semantic_scope = profile.begin(.graph_discover_pm_semantic);
        defer semantic_scope.end();

        if (self.ignore_annotations) {
            purity.clearPureCallFlags(&parser.ast);
        } else {
            purity.markUserPureCalls(&parser.ast, self.pure);
        }

        var analyzer = initAnalyzer(self, &parser, arena_alloc);
        var analyze_ok = if (analyzer.analyze()) |_| true else |_| false;
        if (analyze_ok and analyzer.errors.items.len == 0) {
            const appended = @import("injected_imports.zig").append(self, module, &parser, &analyzer, arena_alloc) catch {
                self.addDiag(.parse_error, .@"error", module.path, Span.EMPTY, .parse, "Out of memory while importing injected files", null);
                module.state = .ready;
                return;
            };
            if (appended) {
                analyzer = initAnalyzer(self, &parser, arena_alloc);
                analyze_ok = if (analyzer.analyze()) |_| true else |_| false;
            }
        }

        // import-mutation 진단(ZNTC0805)과 early SyntaxError 를 사용자 노출 fatal 로 승격한다.
        // 재선언·중복 export·미선언 private 등은 코드가 아예 실행되지 않는 SyntaxError 라,
        // 번들이 조용히 통과시키면 의미가 바뀐 코드가 나온다 (#5807, #5820 — esbuild/rolldown/
        // webpack 도 번들에서 에러). TLA 진단만 타겟 조건부.
        var invalid_local_export = false;
        for (analyzer.errors.items) |sem_err| {
            if (sem_err.code == .export_not_defined) invalid_local_export = true;
            if (sem_err.code == .assign_to_import) {
                const m = if (sem_err.message.len > 0) sem_err.message else "Cannot assign to or delete an imported binding";
                addStepDiag(self, module, .assign_to_import, sem_err.span, .link, m);
                emitted_error_diag = true; // #4438 ON==OFF: 진단 발행 → store skip
            } else if (sem_err.code == .top_level_await_target) {
                if (!analyzer.reject_exported_top_level_await) continue;
                addStepDiag(self, module, .top_level_await_target, sem_err.span, .transform, sem_err.message);
                emitted_error_diag = true;
            } else {
                const m = if (sem_err.message.len > 0) sem_err.message else "Invalid syntax";
                addStepDiag(self, module, .parse_error, sem_err.span, .parse, m);
                emitted_error_diag = true; // #4438 ON==OFF: 진단 발행 → store skip
            }
        }

        // An undeclared local export has no binding for the linker to own.
        // Keep the source diagnostic, as for a fatal parser error, instead
        // of handing an invalid export record to cross-chunk validation.
        if (invalid_local_export) {
            module.line_offsets = scanner.line_offsets.items;
            module.state = .ready;
            return;
        }

        // OOM 시 semantic = null로 유지 (부분 데이터로 linker가 오동작하는 것 방지)
        if (analyze_ok) {
            module.semantic = .{
                .symbols = analyzer.symbols,
                .scopes = analyzer.scopes.items,
                .scope_maps = analyzer.scope_maps.items,
                .scope_owner_map = analyzer.scope_owner_map,
                .node_scope_provenance = analyzer.node_scope_provenance,
                .source_owned_retirements = analyzer.source_owned_retirements,
                .scope_history = analyzer.scope_history,
                .class_self_symbol_map = analyzer.class_self_symbol_map,
                .namespace_member_owners = analyzer.namespace_member_owners,
                .namespace_declaration_owners = analyzer.namespace_declaration_owners,
                .exported_names = analyzer.exported_names,
                .symbol_ids = analyzer.symbol_ids.items,
                .unresolved_references = analyzer.unresolved_references,
                .references = analyzer.references.items,
                .numeric_const_texts = analyzer.numeric_const_texts,
            };
            // TLA 감지: semantic analyzer가 스코프 체인을 추적하며 정확히 판별
            module.uses_top_level_await = analyzer.has_top_level_await;
            // base(self) 값 보존 — propagateTopLevelAwait 가 매 빌드 이 값으로 reset 후 전파.
            module.self_uses_top_level_await = analyzer.has_top_level_await;

            // Keep the parse-time sideEffects decision. False still needs
            // an index, null means the analyzer found no statements.
            if (analyzer.stmt_info_count > 0)
                source_stmt_gate = module.memberAugmentGate(self.transform_options_base.minify_syntax);
        }
    }

    var post_scope = profile.begin(.graph_discover_pm_post);
    defer post_scope.end();

    // The published AST may outlive the diagnostic context (watch, cache).
    parser.ast.trace = null;
    module.ast = parser.ast;
    module.line_offsets = scanner.line_offsets.items;

    // #4438 디스크 캐시 store: parse+semantic 산출물을 디스크에 영속화한다. 아래 transformer
    // pre-pass 가 module.ast 를 mutate 하므로 **pre-pass 전** AST 를 저장해야 한다 — load(후속
    // PR)는 이 산출물을 복원한 뒤 materialize/pre-pass 를 재실행하므로, store/load 가 같은 시점
    // (parse 직후) AST 여야 정합한다. best-effort: 쓰기 실패는 catch 로 흘려 캐시가 no-cache 보다
    // 빌드를 더 깨뜨리지 않게 한다(disk full 등). semantic 이 OOM 으로 null 이면 skip(부분 데이터
    // 저장 방지). 키는 parse 직전 동일 게이트에서 이미 캡처됐다.
    // load hit 은 위에서 이 parse-time AST+semantic 을 복원한 뒤 같은 transformer pre-pass 를
    // 다시 실행한다. store/load 가 모두 pre-pass 전 snapshot 을 사용해야 cold/warm 이 정합한다.
    // self.allocator 는 worker 동시 호출에 안전(release=mimalloc / debug=DebugAllocator).
    if (cacheable) {
        const dc = self.disk_cache.?;
        // #4438 ON==OFF: 진단을 낸 모듈은 store skip — load hit 이 parse 를 스킵해 그 진단을
        // 재발행 못 하므로, 캐시되면 다음 빌드에서 에러가 사라진다(cold≠load).
        if (!emitted_error_diag) {
            if (module.ast) |*ast| {
                if (module.semantic) |*sem| {
                    if (dc.store(io, self.allocator, module.disk_cache_key, ast, sem)) {
                        if (source_version) |version| {
                            dc.sources.?.remember(io, module.diskPath(), version, module.disk_cache_key, module.source);
                        }
                    } else |_| {}
                }
            }
        }
    }

    if (!self.materializeParserMetadata(module, &parser, arena_alloc)) {
        buildSourceStatements(module, arena_alloc, source_stmt_gate);
        return;
    }
    markSourceTypeOnlyImports(self, module, &parser.ast, arena_alloc);
    markTypeOnlyExports(module, &parser.ast, arena_alloc);

    // #1961/#1913: transformer pre-pass. helper module 을 graph 의 1급 모듈로
    // 분배하려면 helper import 가 link 단계 전에 import_records 에 등록되어야 한다.
    // transformer pre-pass 는 prepared candidate 의 AST 와 기존 semantic graph 를
    // 함께 갱신하고 import/export/module metadata 를 동기화한다. StmtInfo 는 유지된
    // graph 에서 만든다. exact output proof 를 통과한 candidate 만 게시하며 semantic
    // 재분석은 하지 않는다. emitter 는 module.transform_cache hit 시 transform 을 건너뛴다.
    {
        var prepass_scope = profile.begin(.graph_discover_pm_prepass);
        defer prepass_scope.end();
        const run_prepass = blk: {
            var decision_scope = profile.begin(.graph_discover_pm_prepass_decision);
            defer decision_scope.end();
            break :blk self.shouldRunTransformerPrePass(module, plugin_transform_applied);
        };
        if (run_prepass) {
            var run_scope = profile.begin(.graph_discover_pm_prepass_run);
            defer run_scope.end();
            transform_prepass.run(self, module, arena_alloc, if (scratch) |s| &s.transform else null);
        } else {
            module.transform_cache = null;
        }
        // Preparing a candidate never reads the source index. If publication
        // failed, the original AST and semantic graph are still installed.
        if (module.transform_cache == null) buildSourceStatements(module, arena_alloc, source_stmt_gate);
        if (!run_prepass) {
            // PR #3738: prepass 미실행 — parser_metadata.zig:111 의 1차 index 가 module.
            // namespace_access_index 에 이미 store 됨. pre-transform AST = post-transform AST
            // (no mutation) → 그대로 linker 가 fetch.
            suppressRuntimeHelperInternalUnresolved(module);
        }
    }

    module.state = .parsed;
}

/// #4438 store/load 안전성 게이트 — load 가 cold parse 와 출력이 달라지는 두 패턴이 source 에 있으면
/// 보수적으로 store/load OFF(cold parse 로 정확성 유지). 둘 다 load 가 scanner 산출물을 근사하지 못하는
/// 데서 비롯한다:
///  1) **string/template 안 U+2028/U+2029** — scanner 는 토큰 내부의 이 문자를 line break 로
///     기록하지 않지만(content) `computeLineOffsets` 는 무조건 기록 → load 시 line_offsets 가
///     어긋나 sourcemap line/col 이 cold 와 달라진다. 토큰 사이의 U+2028 은 일치하나 이 문자
///     자체가 드물어 통째 게이트한다.
///  2) **legal comment(`@license`/`@preserve`/`/*!`/`//!`)** — 출력에 나가는 `module.legal_comments` 를
///     load 는 빈 채로 둔다 → 라이선스 누락. `isLegalComment`(scanner.zig)
///     의 마커를 보수적으로 검출한다(false positive=load OFF 안전, false negative 없음).
fn loadUnsafeSource(source: []const u8) bool {
    // Look for the rare bytes, including the *last* byte of /*! and //!.
    // A path with many '/' characters should not need a check per separator.
    var at: usize = 0;
    if ((std.simd.suggestVectorLength(u8) orelse 0) >= 16) {
        const Vec = @Vector(16, u8);
        while (source.len - at >= 16) {
            const chunk: Vec = source[at..][0..16].*;
            if (@reduce(.Or, chunk == @as(Vec, @splat(0xe2))) or
                @reduce(.Or, chunk == @as(Vec, @splat('@'))) or
                @reduce(.Or, chunk == @as(Vec, @splat('!'))))
            {
                // Check against the whole source, even across block edges.
                for (at..at + 16) |i| if (unsafeMarker(source, i)) return true;
            }
            at += 16;
        }
    }
    while (at < source.len) : (at += 1) if (unsafeMarker(source, at)) return true;
    return false;
}

inline fn unsafeMarker(source: []const u8, i: usize) bool {
    return switch (source[i]) {
        0xe2 => source.len - i >= 3 and source[i + 1] == 0x80 and
            (source[i + 2] == 0xa8 or source[i + 2] == 0xa9),
        '@' => std.mem.startsWith(u8, source[i..], "@license") or
            std.mem.startsWith(u8, source[i..], "@preserve"),
        '!' => i >= 2 and source[i - 2] == '/' and (source[i - 1] == '*' or source[i - 1] == '/'),
        else => false,
    };
}

/// Parser setup has already reserved the scanner's offsets and recorded
/// its initial BOM-aware position. On a hit no tokens will be consumed.
/// loadUnsafeSource excludes U+2028/2029, leaving only CR and LF.
fn cachedLineOffsets(scanner: *Scanner) std.mem.Allocator.Error![]const u32 {
    const source = scanner.source;
    const offsets = &scanner.line_offsets;
    std.debug.assert(offsets.items.len == 1);
    var at: usize = offsets.items[0];
    // Record the LF of CRLF, even when the pair crosses a vector boundary.
    if (@import("builtin").cpu.arch.endian() == .little and (std.simd.suggestVectorLength(u8) orelse 0) >= 16) {
        const Vec = @Vector(16, u8);
        while (source.len - at >= 16) : (at += 16) {
            const chunk: Vec = source[at..][0..16].*;
            const cr: u16 = @bitCast(chunk == @as(Vec, @splat('\r')));
            const lf: u16 = @bitCast(chunk == @as(Vec, @splat('\n')));
            var breaks = lf | (cr & ~(lf >> 1));
            if (cr & 0x8000 != 0 and at + 16 < source.len and source[at + 16] == '\n') breaks &= 0x7fff;
            while (breaks != 0) : (breaks &= breaks - 1) {
                try offsets.append(scanner.allocator, @intCast(at + @ctz(breaks) + 1));
            }
        }
    }
    while (at < source.len) : (at += 1) {
        if (source[at] == '\n' or (source[at] == '\r' and (at + 1 == source.len or source[at + 1] != '\n')))
            try offsets.append(scanner.allocator, @intCast(at + 1));
    }
    return offsets.items;
}

/// #4438 디스크 캐시 load hit — parse/semantic 을 스킵하고 캐시에서 복원+재구성한다. 키 캡처
/// 직후·parse 전에 호출. hit 처리 시 true(caller 는 parse 스킵 후 return), miss/손상/비활성이면
/// false(기존 parse 계속).
///
/// cold 경로(parse→semantic→materialize→pre-pass)와 **동일 최종 module 상태**에 도달:
///  - `load`: AST(pre-transform) + semantic 복원
///  - `line_offsets`: 초기화된 scanner 의 버퍼에 줄 위치만 채운다.
///  - `prepareCachedAst`: 복원 semantic graph를 유지하며 import_records/bindings/exports_kind 등 재구성
///  - transformer pre-pass: cold(parse_module 286-301)와 동일 분기로 transform_cache + post-transform
///    AST 재생성(pre-pass 가 끝에 resync 재호출해 materialize 결과를 덮어쓰는 것도 cold 동일)
///
/// `legal_comments`/`mtime`/`uses_top_level_await` 등은: legal=주석이 없는 모듈만 load,
/// uses_tla=resync 가 재설정, mtime=source read 시 설정. (graph 통합 3 PR②)
fn tryDiskLoadHit(
    self: *ModuleGraph,
    io: std.Io,
    module: *module_mod.Module,
    arena_alloc: std.mem.Allocator,
    plugin_transform_applied: bool,
    scratch: ?*Scratch,
    hint: ?SourceHint,
    scanner: *Scanner,
) bool {
    if (!self.disk_load_enabled) return false;
    const dc = self.disk_cache orelse return false;
    var restored = (dc.loadIndexed(io, self.allocator, arena_alloc, module.disk_cache_key, module.source, hint) catch return false) orelse return false;

    module.runtime_helper_cache_source = null;
    module.self_namespace_source_receipt = null;
    module.ast = restored.ast;
    module.semantic = restored.semantic;
    // The winning virtual-helper load producer validates the untouched decoder
    // pair before assigning its installed owner. Preserve that owner below.
    _ = @import("../../../transformer/virtual_helper_provider_certificate.zig").recordInstalledDiskSource(module, &restored, self.helper_plugin_opts);
    // Decode intentionally drops process-local ownership. Assign it at this
    // actual source installation, before either installed-pair receipt borrows
    // that semantic header. Later registration preserves this exact owner.
    restored.semantic.owner_token = module.semantic.?.captureOwnerToken();
    @import("../emission/runtime/self_namespace_ast.zig").captureInstalledDiskSource(module, &restored);
    module.line_offsets = cachedLineOffsets(scanner) catch {
        // OOM — 캐시 무관 자원고갈. 부분 복원이라 parse 로 degrade 불가 → 모듈만 비우고 진행.
        module.state = .ready;
        return true;
    };

    transform_prepass.prepareCachedAst(self, module, arena_alloc) catch {
        self.addDiag(.parse_error, .@"error", module.path, Span.EMPTY, .parse, "Could not read a file from the disk cache", null);
        module.state = .ready;
        return true;
    };
    const source_gate = module.memberAugmentGate(self.transform_options_base.minify_syntax);
    // The cached AST is the parse AST, as in a cold parse.
    markSourceTypeOnlyImports(self, module, &module.ast.?, arena_alloc);
    markTypeOnlyExports(module, &module.ast.?, arena_alloc);

    {
        const run_prepass = self.shouldRunTransformerPrePass(module, plugin_transform_applied);
        if (run_prepass) {
            module.self_namespace_source_receipt = null;
            transform_prepass.run(self, module, arena_alloc, if (scratch) |s| &s.transform else null);
        } else {
            module.transform_cache = null;
        }
        // A rejected transform leaves the source installed. A published
        // transform owns its own index, including null for an empty program.
        if (module.transform_cache == null) {
            transform_prepass.indexSourceStatements(module, arena_alloc, source_gate) catch {
                self.addDiag(.parse_error, .@"error", module.path, Span.EMPTY, .parse, "Could not read a file from the disk cache", null);
                module.state = .ready;
                return true;
            };
        }
        if (!run_prepass) suppressRuntimeHelperInternalUnresolved(module);
    }

    module.state = .parsed;
    _ = self.disk_load_hits.fetchAdd(1, .monotonic);
    return true;
}

// This test calls the private reserveResultStorage helper directly.
test "module result storage reuses reserved bytes and tolerates a failed reservation" {
    var backing: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&backing);
    var arena = std.heap.ArenaAllocator.init(fixed.allocator());
    defer arena.deinit();
    const previous = try arena.allocator().dupe(u8, "retained source");
    reserveResultStorage(&arena, 3072);
    const capacity = arena.queryCapacity();
    try std.testing.expect(capacity >= 3072);
    const nodes = try arena.allocator().alloc(u32, 512);
    const rows = try arena.allocator().alloc(u32, 256);
    @memset(nodes, 42);
    @memset(rows, 19);
    try std.testing.expectEqual(capacity, arena.queryCapacity());
    reserveResultStorage(&arena, 65536);
    reserveResultStorage(&arena, std.math.maxInt(usize));
    try std.testing.expectEqualStrings("retained source", previous);
    try std.testing.expectEqual(42, nodes[nodes.len - 1]);
    try std.testing.expectEqual(19, rows[0]);
}

test "disk cache markers agree with literal searches across every block edge" {
    const markers = [_][]const u8{ "\xE2\x80\xA8", "\xE2\x80\xA9", "@license", "@preserve", "/*!", "//!" };
    for (markers) |marker| {
        for (0..33) |offset| {
            var input: [64]u8 = @splat('x');
            @memcpy(input[offset..][0..marker.len], marker);
            for (0..marker.len + 1) |len| {
                try std.testing.expectEqual(len == marker.len, loadUnsafeSource(input[0 .. offset + len]));
            }
            try std.testing.expect(loadUnsafeSource(&input));
        }
    }
    // Include adjacent candidates, partial markers, and non-text bytes.
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    const alphabet = "!!/*@\xe2\x80\xa8\xa9lp\x00";
    var input: [97]u8 = undefined;
    for (0..512) |_| {
        const source = input[0..random.uintLessThan(usize, input.len + 1)];
        for (source) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const expected = for (markers) |m| {
            if (std.mem.indexOf(u8, source, m) != null) break true;
        } else false;
        try std.testing.expectEqual(expected, loadUnsafeSource(source));
    }
}

test "disk cache offsets reuse the scanner and match BOM, CRLF and vector boundaries" {
    const a = std.testing.allocator;
    try std.testing.expect(loadUnsafeSource("a\xE2\x80\xA8b"));
    try std.testing.expect(loadUnsafeSource("a\xE2\x80\xA9b"));
    const suffix = "\r\n\n\r!\r\n\n\r\r\n\n\n\r\n\r\n\n\r";
    for ([_][]const u8{ "", "\xEF\xBB\xBF" }) |prefix| {
        for (0..34) |padding| {
            var buf: [96]u8 = @splat('x');
            @memcpy(buf[0..prefix.len], prefix);
            const end = prefix.len + padding;
            @memcpy(buf[end..][0..suffix.len], suffix);
            for ([_][]const u8{ buf[0..end], buf[0 .. end + suffix.len] }) |source| {
                var scanner = try Scanner.init(a, source);
                defer scanner.deinit();
                const expected = try Scanner.computeLineOffsets(a, source);
                defer a.free(expected);
                const previous = scanner.line_offsets;
                const got = try cachedLineOffsets(&scanner);
                if (got.len <= previous.capacity) try std.testing.expect(got.ptr == previous.items.ptr);
                try std.testing.expect(got.ptr == scanner.line_offsets.items.ptr);
                try std.testing.expectEqualSlices(u32, expected, got);
            }
        }
    }
}

test "cold parse and disk cache index the installed statements after skipped, published and rejected prepasses" {
    const ResolveCache = @import("../dependency/resolve_cache.zig").ResolveCache;
    const Case = enum { plain, minified, rejected };
    for ([_]Case{ .plain, .minified, .rejected }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(path);
        var store = try @import("../../adapters/cache/disk_module_store.zig").DiskModuleStore.init(std.testing.allocator, path);
        defer store.deinit();
        const Mode = enum { uncached, cold, warm };
        for ([_]Mode{ .uncached, .cold, .warm }) |mode| {
            var cache = ResolveCache.init(std.testing.allocator, .{
                .inputs = @import("../../tests/test_helpers.zig").inputs,
                .platform = .node,
            });
            defer cache.deinit();
            var graph = ModuleGraph.init(std.testing.allocator, &cache);
            defer graph.deinit();
            if (mode != .uncached) {
                graph.bindModuleCache(&store);
                graph.disk_load_enabled = true;
                graph.disk_compiler_build_id = 0xABCD;
            }
            const index = try graph.addModule(std.testing.io, "/input.mjs");
            const module = graph.moduleAtMut(index).?;
            module.source = "function read(value) {\r\n  return value + (2 * 3);\n}";
            switch (case) {
                .plain => {},
                .minified => {
                    graph.minify_identifiers = true;
                    graph.transform_options_base.minify_syntax = true;
                },
                .rejected => {
                    // Moving this eval out of the static initializer is unsafe.
                    module.source = "class Box { static read = () => eval(code); }";
                    graph.transform_options_base.unsupported = @import("../../../transformer/compat.zig").fromESTarget(.es2015);
                },
            }
            graph.parseModule(std.testing.io, index);
            try std.testing.expectEqual(@as(usize, @intFromBool(mode == .warm)), graph.disk_load_hits.load(.monotonic));
            try std.testing.expectEqual(case == .minified, module.transform_cache != null);
            const expected_offsets = try Scanner.computeLineOffsets(std.testing.allocator, module.source);
            defer std.testing.allocator.free(expected_offsets);
            try std.testing.expectEqualSlices(u32, expected_offsets, module.line_offsets);
            var rejected = false;
            for (graph.diagnostics.items) |diagnostic| {
                if (diagnostic.code == .static_initializer_dynamic_scope) rejected = true;
            }
            try std.testing.expectEqual(case == .rejected, rejected);
            const ast = &module.ast.?;
            const list = ast.getNode(ast.programIndex().?).data.list;
            const infos = module.prebuilt_stmt_info orelse return error.MissingStatementInfo;
            try std.testing.expectEqual(@as(usize, list.len), infos.stmts.len);
            for (infos.stmts, 0..) |stmt, i| {
                try std.testing.expectEqual(@as(u32, @intCast(ast.extra_data.items[list.start + i])), stmt.node_idx);
            }
        }
    }
}

test "parse result storage can grow its string table after alias index allocation fails" {
    var child = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = child.allocator();
    var scratch: Scratch = .{};
    defer scratch.deinit(a);
    var owner = std.heap.ArenaAllocator.init(a);
    defer owner.deinit();
    var step = scratch.parse.take(a);
    defer step.deinit();
    // Both arenas have room. Only the independent index needs to grow.
    for ([_]*std.heap.ArenaAllocator{ &owner, &step }) |arena| {
        _ = try arena.allocator().alloc(u8, 4096);
        try std.testing.expect(arena.reset(.retain_capacity));
    }
    var module = module_mod.Module.init(.fromUsize(0), "/entry.js");
    module.parse_arena = &owner;
    module.ast = .init(step.allocator(), "");
    const ast = &module.ast.?;
    try ast.string_table.ensureTotalCapacity(step.allocator(), 64);
    const first = try ast.addString("first");
    const original = ast.string_table.items.ptr;
    child.fail_index = child.alloc_index;
    keepResult(&module, &step, &scratch);
    try std.testing.expect(child.has_induced_failure);
    child.fail_index = std.math.maxInt(usize);
    scratch.parse.release(&step);
    try std.testing.expect(ast.allocator.ptr == owner.allocator().ptr);
    try std.testing.expect(ast.string_table.items.ptr == original or ast.string_table.capacity == ast.string_table.items.len);
    try std.testing.expectEqual(first, try ast.addString("first"));
    const span = try ast.addString("next");
    try std.testing.expectEqualStrings("next", ast.getText(span));
    try std.testing.expectEqualStrings("first", ast.string_table.items[0..5]);
}

test "parse result storage spills to the owner and keeps the parser allocator out of published values" {
    const relocation = @import("../../../util/relocation.zig");
    const a = std.testing.allocator;
    var owner = std.heap.ArenaAllocator.init(a);
    defer owner.deinit();
    const source = try owner.allocator().dupe(u8, "retained source");
    const initial = owner.state.used_list;
    var published: struct { allocator: std.mem.Allocator, numbers: []u64, alias: []u64, overflow: []u8 } = undefined;
    {
        var step = std.heap.ArenaAllocator.init(a);
        defer step.deinit();
        const numbers = try step.allocator().alloc(u64, 256);
        @memset(numbers, 123);
        const extra = try step.allocator().alloc(u8, 8192);
        @memset(extra, 'z');
        published = .{ .allocator = step.allocator(), .numbers = numbers, .alias = numbers, .overflow = extra };
        var storage = ResultStorage.init(&owner, 3072);
        try std.testing.expect(owner.state.used_list == initial);
        var move = try relocation.Relocation.init(&step, owner.allocator());
        move.to = storage.allocator();
        try move.value(&published);
        try std.testing.expect(storage.block.ownsPtr(@ptrCast(published.numbers.ptr)));
        try std.testing.expect(!storage.block.ownsPtr(published.overflow.ptr));
    }
    try std.testing.expect(published.allocator.ptr == owner.allocator().ptr);
    try std.testing.expect(published.numbers.ptr == published.alias.ptr);
    try std.testing.expectEqual(123, published.alias[255]);
    try std.testing.expectEqual('z', published.overflow[8191]);
    try std.testing.expectEqualStrings("retained source", source);
    const more = try published.allocator.dupe(u8, "published");
    try std.testing.expectEqualStrings("published", more);
}

test "parse result storage tolerates an unavailable block and a failed spill" {
    var buf: [512]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    var owner = std.heap.ArenaAllocator.init(fixed.allocator());
    defer owner.deinit();
    var storage = ResultStorage.init(&owner, 4096);
    try std.testing.expectEqual(0, storage.block.buffer.len);
    const alias = try storage.allocator().dupe(u8, "a");
    try std.testing.expectError(error.OutOfMemory, storage.allocator().alloc(u8, 4096));
    try std.testing.expectEqualStrings("a", alias);
}
