//! ZNTC Bundler — Tree Shaker (Phase B2, 1단계)
//!
//! 미사용 export 제거: 모듈 그래프에서 실제로 import되는 export만 추적하고,
//! 사용되는 export가 없고 side_effects도 없는 모듈을 번들에서 제거한다.
//!
//! 설계:
//!   - 1단계: export 사용 추적 (모듈 수준)
//!   - 진입점 모듈의 모든 export → "사용됨"
//!   - import binding → 해당 export "사용됨" 마킹
//!   - side_effects=true인 모듈 → 번들에 남는 모듈이 import 하면 포함
//!   - 사용되는 export 없고 side_effects=false → 번들에서 제거. 그 모듈의 import 도 실행되지 않는다
//!
//! 참고:
//!   - references/rolldown/crates/rolldown/src/stages/link_stage/tree_shaking/
//!   - references/esbuild/internal/linker/linker.go (markFileLiveForTreeShaking)

const std = @import("std");
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const module_mod = @import("../graph/module.zig");
const Module = module_mod.Module;
const ModuleGraph = @import("../graph/graph.zig").ModuleGraph;
const ExportBinding = @import("../symbol/binding_scanner.zig").ExportBinding;
const ImportBinding = @import("../symbol/binding_scanner.zig").ImportBinding;
const Links = @import("../analysis/analysis_links.zig").Links;
const bundler_symbol = @import("../symbol/symbol.zig");
const ast_mod = @import("../../../parser/ast.zig");
const Ast = ast_mod.Ast;
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const Span = @import("../../../lexer/token.zig").Span;
const stmt_info_mod = @import("../analysis/stmt_info.zig");
const StmtInfos = stmt_info_mod.ModuleStmtInfos;
const runtime_helper_modules = @import("../../../runtime_helper_modules.zig");
const cjs_patterns = @import("cjs_patterns.zig");
const const_materialize = @import("const_materialize.zig");
const import_records = @import("import_records.zig");
const cross_module_purity = @import("cross_module_purity.zig");
const candidates = @import("provider_candidates.zig");
const module_effects = @import("module_effects.zig");
const purity = @import("../analysis/purity.zig");
const re_export_namespace = @import("re_export_namespace.zig");
const graph_requested_exports = @import("../graph/requested_exports.zig");
const profile = @import("../../../profile.zig");

/// `used_exports`의 all-exports-used sentinel. 모듈의 전체 export가 사용됨을 표시.
/// 일반 export 이름과 겹치지 않도록 의도적으로 JS 식별자 아닌 `"*"` 선택.
/// (export_bindings의 `exported_name == "*"`는 wildcard re-export로 의미가 다름 — 같은 문자열, 다른 공간)
pub const ALL_EXPORTS_SENTINEL = @import("../analysis/reachability.zig").ALL_EXPORTS_SENTINEL;

/// The statements of one module, read from its own tree.
const StatementBuild = struct {
    module: *const Module,
    gate_member_augment: bool,
    /// The module has statements from parsing, but they are not exact enough here.
    again: bool,

    /// The package can opt into member augmentation after parsing. The only extra
    /// rows that buildFromSemantic can produce then come from a top-level expression
    /// statement. Keep the original reference buckets when no such statement exists.
    /// Reject a stale statement list even when it happens to have the same length.
    fn unaffectedByMemberAugment(m: *const Module) bool {
        const infos = if (m.prebuilt_stmt_info) |*value| value else return false;
        const ast = if (m.ast) |*value| value else return false;
        const sem = if (m.semantic) |*value| value else return false;
        if (infos.symbol_to_stmt.len != sem.symbols.items.len) return false;
        const root = ast.program() orelse return false;
        const list = root.data.list;
        const extra = ast.extra_data.items;
        if (list.len != infos.stmts.len or list.start > extra.len or list.len > extra.len - list.start) return false;
        for (infos.stmts, extra[list.start..][0..list.len]) |stmt, raw| {
            if (stmt.node_idx != raw or raw >= ast.nodes.items.len) return false;
            const node = ast.nodes.items[raw];
            if (node.tag == .expression_statement or node.span.start != stmt.span.start or node.span.end != stmt.span.end) return false;
        }
        return true;
    }

    fn run(self: StatementBuild, allocator: std.mem.Allocator) ?StmtInfos {
        const m = self.module;
        const sem = if (m.semantic) |*value| value else return null;
        const ast = if (m.ast) |*value| value else return null;
        if (self.again) {
            if (stmt_info_mod.buildFromSemantic(
                allocator,
                ast,
                sem.symbols.items,
                sem.scopes,
                sem.references,
                &sem.unresolved_references,
                false,
                self.gate_member_augment,
            ) catch null) |rebuilt| return rebuilt;
            // The caller falls back to them.
            if (m.prebuilt_stmt_info != null) return null;
        }
        return stmt_info_mod.build(
            allocator,
            ast,
            sem.symbols.items,
            sem.scopes,
            sem.symbol_ids,
            &sem.unresolved_references,
            m.wrap_kind == .cjs,
            self.gate_member_augment,
        ) catch null;
    }
};

/// What has to be known of a module before its statements are built.
const StatementSurvey = struct {
    const Row = struct {
        /// It can have calls that another module or its own functions show to be pure.
        pure_calls: bool = false,
        initializers: bool = false,
        gate_member_augment: bool = false,
        again: bool = false,
    };

    graph: *const ModuleGraph,
    /// All rows are examined, so looking something up adds nothing.
    providers: []candidates.Provider,
    factories: *const @import("closure_factories.zig"),
    has_annotations: bool,
    rows: []Row,

    fn step(self: *const StatementSurvey, index: usize) void {
        const row = &self.rows[index];
        row.* = .{};
        const module = self.graph.getModule(.fromUsize(index)) orelse return;
        row.pure_calls = self.has_annotations and candidates.mayImport(self.graph, module, self.providers, .annotated);
        row.initializers = self.factories.mayMark(module);
        row.gate_member_augment = module.memberAugmentGate(self.graph.transform_options_base.minify_syntax);
        row.again = module.wrap_kind != .cjs and row.gate_member_augment and !StatementBuild.unaffectedByMemberAugment(module);
    }
};

const StatementBuilds = struct {
    allocator: std.mem.Allocator,
    builds: []const StatementBuild,
    /// By module.
    infos: []?StmtInfos,

    fn step(self: *const StatementBuilds, index: usize) void {
        const build = self.builds[index];
        self.infos[build.module.index.toU32()] = build.run(self.allocator);
    }
};

/// Whether the statements of one module have no effect, read from its own tree.
const PurityCheck = struct {
    module: *Module,
    pure: bool = false,

    fn step(checks: []PurityCheck, index: usize) void {
        const check = &checks[index];
        const unresolved = if (check.module.semantic) |*semantic| &semantic.unresolved_references else null;
        check.pure = module_effects.isModulePure(&check.module.ast.?, unresolved);
    }
};

pub const TreeShaker = struct {
    allocator: std.mem.Allocator,
    /// The threads for work on many modules. Null: all on the calling thread.
    io: ?std.Io = null,
    /// Module storage 접근 포인터 (#1779 PR #2). 기존 `[]const Module` slice
    /// 필드를 대체. `analyze` 내부에서 `module.side_effects` 를 mutate 하므로 non-const.
    graph: *ModuleGraph,
    links: Links,
    included: std.DynamicBitSet,
    /// The output phase still reads it after the analysis.
    used_exports: @import("../analysis/used_exports.zig").UsedExports,
    /// Exact folded-if/kept-assignment relations, scoped to this shake run.
    node_buffer_folded_exports: std.AutoHashMapUnmanaged(u64, cjs_patterns.FoldedNodeBufferExport) = .empty,
    entry_set: std.DynamicBitSet,
    /// markAllExportsUsed 의 re-export source 확장 방문 여부.
    /// `*` sentinel 은 다른 경로에서 먼저 찍힐 수 있으므로 recursion guard 와 분리한다.
    all_exports_expanded: std.DynamicBitSet,
    /// 모듈별 StmtInfo (심볼 기반 도달성 분석). analyze() 내 fixpoint 루프 전에 구축.
    module_stmt_infos: []?StmtInfos = &.{},
    /// 모듈별 도달성 bitset 캐시. crossModuleBFS가 채우고 같은 fixpoint 안에서
    /// seedOpaqueModule/processModuleImportsInner가 live 필터로 읽고,
    /// 수렴 후 emitter/statement_shaker가 소비한다.
    reachable_stmts: []?std.DynamicBitSet = &.{},
    /// Modules with new reachable statements since the last scan of their imports.
    pending_statements: std.DynamicBitSet,
    /// 모듈별 sym_idx → import_binding_index 맵. 크로스-모듈 BFS에서 사용.
    sym_to_ib: []?[]ImportSlot = &.{},
    import_slot_storage: std.heap.ArenaAllocator,
    /// By module, the number of its first export. Empty without `indexImports`.
    export_starts: []const u32 = &.{},
    /// The exports for which another look at an import that names them changes nothing.
    followed_exports: std.DynamicBitSetUnmanaged = .{},
    /// 모듈별 import_record_index → top-level stmt_index 맵. eval dependency 판정과
    /// require scan 이 같은 span search 를 반복하지 않도록 lazy 구축한다.
    import_record_stmt_indices: []?[]?u32 = &.{},
    /// One byte per module, valid only while scanning the fixed graph.
    fixpoint: []ModuleState = &.{},
    /// Files whose statements `runOnTheWay` has looked at.
    passed_files: ?std.DynamicBitSet = null,
    /// seedOpaqueModule 재진입 방지용 visited bitset. crossModuleBFS에서 초기화.
    opaque_visited: ?std.DynamicBitSet = null,
    /// Symbols whose long list of statements is in the queue already, see `firstTime`.
    queued_lists: std.AutoHashMapUnmanaged(QueuedList, void) = .empty,
    /// 모듈별 used export 존재 여부 (hasAnyUsedExportDirect 최적화: O(1) 조회).
    has_direct_used_export: []bool = &.{},
    /// 모듈별 sentinel 이 아닌 specific named export 가 markExportUsed 된 적이 있는지.
    /// `hasAnySpecificUsedExport` 를 O(1) 로 조회. `has_direct_used_export` 와 분리한
    /// 이유는 `markAllExportsUsed` 가 내부적으로 `markExportUsed(ALL_EXPORTS_SENTINEL)`
    /// 를 호출해 sentinel-only 마킹된 모듈도 `has_direct_used_export = true` 가 되기
    /// 때문이다.
    has_specific_used_export: []bool = &.{},
    /// prebuilt StmtInfo를 사용하는 모듈 마스크.
    /// prebuilt는 parse_arena가 소유하므로 deinit에서 해제하지 않는다.
    prebuilt_mask: ?std.DynamicBitSet = null,
    /// 모듈 인덱스가 다른 모듈의 `export * from` source 인지 표시. tryMarkReExportNsSubset
    /// 에서 chain 추적 시 O(M·E) scan 대신 O(1) 조회 (#1928).
    re_export_star_targets: ?std.DynamicBitSet = null,
    /// export source include fixpoint 에서 볼 re-export 보유 모듈 목록.
    /// fixpoint 마다 전체 module graph 를 훑지 않고 후보만 순회한다.
    re_export_modules: std.ArrayListUnmanaged(u32) = .empty,
    /// `export * as X from './src'` source lookup cache.
    /// followImport 가 named virtual namespace binding 마다 target.export_bindings 전체를
    /// 다시 훑지 않도록 module index -> exported namespace name -> source module index 를
    /// lazy 구축한다.
    re_export_namespace_sources: std.AutoHashMapUnmanaged(u32, std.StringHashMapUnmanaged(u32)) = .empty,
    /// Most files have only one requested export. Store that first visit
    /// by module index, with further names in the shared overflow table.
    /// Both borrow immutable strings only during this fixpoint.
    first_seeds: []FirstSeed = &.{},
    seeded_exports: std.HashMapUnmanaged(bundler_symbol.ExportKey, void, bundler_symbol.ExportKeyContext, 80) = .empty,
    /// numeric const fact propagation 의 DFS 스크래치. propagateNumericExportConstFacts /
    /// nodeContainsNumericConstRef 가 매 호출마다 ArrayList 를 새로 만들지 않도록 재사용.
    /// clearRetainingCapacity 로만 비운다.
    numeric_dfs_stack: std.ArrayList(NodeIndex) = .empty,
    /// Linker finalize 이후 AST mutation + semantic resync가 발생했는지.
    /// true면 old symbol id 기준 rename/mangle metadata를 재계산해야 한다.
    ast_mutated_after_link: bool = false,
    /// constant_facts.materialize 의 per-module forbidden/reachable 캐시. lazy-init —
    /// numeric pre-shake / post-pass worklist 가 같은 모듈을 다시 방문하면 매번 bitset +
    /// reachable 빌드를 재사용. AST mutation 시 해당 모듈만 invalidate.
    materialize_scratch: ?const_materialize.Scratch = null,

    const ModuleState = packed struct(u8) {
        has_require: bool = false,
        has_namespace_import: bool = false,
        has_namespace_export: bool = false,
        roots_seeded: bool = false,
        effects_seeded: bool = false,
        all_exports_used: bool = false,
        evaluation_scanned: bool = false,
        has_re_export: bool = false,
    };

    const max_fixpoint_iterations: u32 = 100;

    const FirstSeed = struct {
        text: ?[*]const u8 = null,
        len: u32 = 0,
        /// A visit can fail to resolve, or resolve to a different name.
        /// Only a published mark can answer a usage query.
        used: bool = false,

        fn matches(self: FirstSeed, name: []const u8) bool {
            const text = self.text orelse return false;
            return self.len == name.len and std.mem.eql(u8, text[0..self.len], name);
        }
    };

    const ReExportNsConsumerUsage = re_export_namespace.ConsumerUsage;

    pub fn init(allocator: std.mem.Allocator, graph: *ModuleGraph, links: Links) !TreeShaker {
        const mod_count = graph.moduleCount();
        var included = try std.DynamicBitSet.initEmpty(allocator, mod_count);
        errdefer included.deinit();
        var entry_set = try std.DynamicBitSet.initEmpty(allocator, mod_count);
        errdefer entry_set.deinit();
        var all_exports_expanded = try std.DynamicBitSet.initEmpty(allocator, mod_count);
        errdefer all_exports_expanded.deinit();
        var pending_statements = try std.DynamicBitSet.initEmpty(allocator, mod_count);
        errdefer pending_statements.deinit();
        const used_exports: @import("../analysis/used_exports.zig").UsedExports = try .init(allocator, mod_count);

        return .{
            .allocator = allocator,
            .graph = graph,
            .links = links,
            .included = included,
            .used_exports = used_exports,
            .import_slot_storage = std.heap.ArenaAllocator.init(allocator),
            .entry_set = entry_set,
            .all_exports_expanded = all_exports_expanded,
            .pending_statements = pending_statements,
        };
    }

    pub fn deinit(self: *TreeShaker) void {
        self.node_buffer_folded_exports.deinit(self.allocator);
        // Module 에 mirror 한 borrowed pointer 가 dangling 되지 않도록 먼저 null.
        for (0..self.graph.moduleCount()) |i| {
            const m = self.moduleAtMut(@intCast(i)) orelse continue;
            m.reachable_stmts = null;
            m.symbol_to_stmt = null;
        }
        self.used_exports.deinit(self.allocator);
        self.included.deinit();
        self.entry_set.deinit();
        self.all_exports_expanded.deinit();
        self.pending_statements.deinit();
        if (self.module_stmt_infos.len > 0) {
            for (self.module_stmt_infos, 0..) |*si, i| {
                if (si.*) |*infos| {
                    // prebuilt는 parse_arena가 소유하므로 여기서 해제하지 않는다.
                    if (self.prebuilt_mask) |mask| {
                        if (mask.isSet(i)) continue;
                    }
                    infos.deinit();
                }
            }
            self.allocator.free(self.module_stmt_infos);
        }
        if (self.prebuilt_mask) |*mask| mask.deinit();
        if (self.re_export_star_targets) |*mask| mask.deinit();
        if (self.passed_files) |*mask| mask.deinit();
        self.releaseAnalysisScratch();
        if (self.reachable_stmts.len > 0) {
            for (self.reachable_stmts) |*rs| {
                if (rs.*) |*bs| bs.deinit();
            }
            self.allocator.free(self.reachable_stmts);
        }
        if (self.import_record_stmt_indices.len > 0) {
            for (self.import_record_stmt_indices) |s| {
                if (s) |arr| self.allocator.free(arr);
            }
            self.allocator.free(self.import_record_stmt_indices);
        }
        if (self.has_direct_used_export.len > 0) {
            self.allocator.free(self.has_direct_used_export);
        }
        if (self.has_specific_used_export.len > 0) {
            self.allocator.free(self.has_specific_used_export);
        }
    }

    /// Emission borrows the reachability results, but not the indexes and worklists
    /// used to compute them. Drop those before allocating output and source maps.
    /// The import-record index is still used by isImportRecordLive.
    fn releaseAnalysisScratch(self: *TreeShaker) void {
        self.re_export_modules.clearAndFree(self.allocator);
        var maps = self.re_export_namespace_sources.valueIterator();
        while (maps.next()) |map| map.deinit(self.allocator);
        self.re_export_namespace_sources.clearAndFree(self.allocator);
        self.seeded_exports.clearAndFree(self.allocator);
        self.export_starts = &.{};
        self.followed_exports = .{};
        _ = self.import_slot_storage.reset(.free_all);
        self.allocator.free(self.sym_to_ib);
        self.sym_to_ib = &.{};
        self.numeric_dfs_stack.clearAndFree(self.allocator);
        if (self.materialize_scratch) |*s| s.deinit();
        self.materialize_scratch = null;
    }

    fn view(self: *const TreeShaker) @import("../analysis/reachability.zig").Reachability {
        return .{
            .graph = self.graph,
            .allocator = self.allocator,
            .included = &self.included,
            .used_exports = &self.used_exports,
            .reachable_stmts = self.reachable_stmts,
            .module_stmt_infos = self.module_stmt_infos,
        };
    }

    pub fn statementUpdates(self: *TreeShaker, graph: *const ModuleGraph) !@import("../analysis/statement_updates.zig").Updates {
        return .{
            .view = try self.reachability(graph),
            .allocator = self.allocator,
            .included = &self.included,
            .prebuilt_mask = &self.prebuilt_mask,
            .module_stmt_infos = self.module_stmt_infos,
            .reachable_stmts = self.reachable_stmts,
        };
    }

    pub fn reachability(self: *const TreeShaker, graph: *const ModuleGraph) !@import("../analysis/reachability.zig").Reachability {
        if (self.graph != graph or !self.links.belongsTo(graph)) return error.ForeignReachabilityGraph;
        return self.view();
    }

    /// 내부 단축 helper. `self.graph.getModule(ModuleIndex.fromUsize(idx))` 의 반복 방지.
    inline fn getModule(self: *const TreeShaker, idx: u32) ?*const Module {
        return self.graph.getModule(ModuleIndex.fromUsize(idx));
    }

    /// mutate 필요한 경로용.
    inline fn moduleAtMut(self: *const TreeShaker, idx: u32) ?*Module {
        return self.graph.moduleAtMut(ModuleIndex.fromUsize(idx));
    }

    /// For steps that each read one module. Few modules are not worth a thread.
    pub fn workerIo(self: *const TreeShaker) ?std.Io {
        if (self.graph.moduleCount() < 64 or self.graph.runtime.parallelism(self.graph.max_threads) < 2) return null;
        return self.io;
    }

    pub fn forEach(self: *const TreeShaker, total: usize, context: anytype, comptime step: fn (@TypeOf(context), usize) void) void {
        @import("../graph/module_workers.zig").forEach(self.workerIo(), self.graph.runtime.parallelism(self.graph.max_threads), total, context, step);
    }

    fn markAstMutated(self: *TreeShaker, m: *Module) void {
        self.ast_mutated_after_link = true;
        self.invalidateImportRecordStmtIndices(@backingInt(m.index));
        if (self.materialize_scratch) |*s| s.invalidate(@backingInt(m.index));
    }

    fn invalidateImportRecordStmtIndices(self: *TreeShaker, idx: usize) void {
        if (idx >= self.import_record_stmt_indices.len) return;
        if (self.import_record_stmt_indices[idx]) |arr| {
            self.allocator.free(arr);
            self.import_record_stmt_indices[idx] = null;
        }
    }

    /// pre-shake materialize 직후 후속 BFS 가 읽는 linker populate* 만 좁게 재실행.
    /// rename/mangling 은 numeric post-pass 가 또 mutation 할 수 있어 모든 mutation 이
    /// settle 된 뒤 bundler 의 outer finalize 에서 한 번에 (#2502). `ast_mutated_after_link`
    /// 는 sticky 유지 — outer 가 항상 발화해야 새 symbol id 의 rename 이 emit 단계에 반영됨.
    fn refreshLinkMetadataAfterPreShakeMutation(self: *TreeShaker) void {
        if (!self.ast_mutated_after_link) return;
        if (self.graph.code_splitting) return;
        self.links.refreshAfterAstMutation();
    }

    fn hasAnnotatedFunctions(self: *const TreeShaker) bool {
        var modules = self.graph.modulesIterator();
        while (modules.next()) |module| {
            const semantic = module.semantic orelse continue;
            for (semantic.symbols.items) |symbol| if (symbol.decl_flags.no_side_effects) return true;
        }
        return false;
    }

    /// An unused call of a function from another module that has no side effects can go, as long
    /// as its arguments have none either. The marks are only for the statements built from them:
    /// the tree is kept for later builds, in which the other module may have changed.
    fn markPureCalls(self: *TreeShaker, index: u32) ![]const u32 {
        const module = self.moduleAtMut(index) orelse return &.{};
        const semantic = &(module.semantic orelse return &.{});
        const ast = &(module.ast orelse return &.{});
        const calls = try cross_module_purity.mark(self.links, self.graph, module, ast, semantic.symbol_ids, self.allocator);
        for (calls) |call| {
            const arguments = ast.extra_data.items[ast.readExtra(call, 1)..][0..ast.readExtra(call, 2)];
            for (arguments) |argument| {
                if (purity.isExprPure(ast, @fromBackingInt(@intCast(argument)), &semantic.unresolved_references)) continue;
                cross_module_purity.unmark(ast, &.{call});
                break;
            }
        }
        return calls;
    }

    fn unmarkPureCalls(self: *TreeShaker, index: u32, calls: []const u32) void {
        if (calls.len == 0) return;
        cross_module_purity.unmark(&self.moduleAtMut(index).?.ast.?, calls);
        self.allocator.free(calls);
    }

    /// Tree-shaking 분석 (fixpoint 방식).
    ///
    /// 포함된 모듈의 import만 export 사용으로 카운트한다.
    /// included는 단조가 아님 — 축소(미사용 제거)와 확장(canonical/side-effect 전파)이 교차.
    /// 변경이 없을 때 수렴하며, 실제로는 2-3회 이내.
    pub fn analyze(self: *TreeShaker, entry_points: []const []const u8) !void {
        if (!self.links.belongsTo(self.graph)) return error.ForeignReachabilityGraph;
        // Linker/entry-provider construction may append legitimate runtime
        // roles after initial graph registration. Freeze the actual handoff
        // once, before source snapshots; queries then use O(1) domain receipts.
        @import("../../../semantic/output_runtime_registration.zig").refresh(self.graph, self.workerIo()) catch {
            self.graph.output_runtime_registry.clear();
        };
        // Production creates a fresh shaker per build. Keep this public entry
        // conservative for a reused graph/shaker too: no prior AST's fact may
        // authorize a statement in a new analysis run.
        self.node_buffer_folded_exports.clearRetainingCapacity();
        const mod_count = self.graph.moduleCount();

        // re_export_star_targets bitset 한 번 build — tryMarkReExportNsSubset 가 fixpoint
        // 안에서 매번 O(M·E) scan 하지 않도록.
        {
            var setup_scope = profile.begin(.shake_setup);
            defer setup_scope.end();

            var re_star_targets = try std.DynamicBitSet.initEmpty(self.allocator, mod_count);
            errdefer re_star_targets.deinit();
            var re_export_modules: std.ArrayListUnmanaged(u32) = .empty;
            errdefer re_export_modules.deinit(self.allocator);
            for (0..mod_count) |i| {
                const m = self.getModule(@intCast(i)) orelse continue;
                var has_re_export = false;
                for (m.export_bindings) |eb| {
                    if (eb.kind.isAnyReExport()) has_re_export = true;
                    if (eb.kind != .re_export_star) continue;
                    const rec_idx = eb.import_record_index orelse continue;
                    if (rec_idx >= m.import_records.len) continue;
                    const src = m.import_records[rec_idx].resolved;
                    if (src == .none) continue;
                    re_star_targets.set(@backingInt(src));
                }
                if (has_re_export) try re_export_modules.append(self.allocator, @intCast(i));
            }
            self.re_export_star_targets = re_star_targets;
            if (self.passed_files) |*mask| mask.deinit();
            self.passed_files = null;
            self.passed_files = try std.DynamicBitSet.initEmpty(self.allocator, mod_count);
            self.re_export_modules = re_export_modules;

            // entry_set 먼저 계산 (자동 순수 판별에서 진입점 제외용).
            // `runBeforeMain` modules are not output entries, but they are
            // execution roots and may be import-only prelude modules.
            for (0..mod_count) |i| {
                const m = self.getModule(@intCast(i)) orelse continue;
                for (entry_points) |ep| {
                    if (std.mem.eql(u8, m.path, ep)) {
                        self.entry_set.set(i);
                        break;
                    }
                }
                if (self.entry_set.isSet(i)) continue;
                // A preserved module keeps all its exports.
                if (self.graph.preserve_modules) for (self.graph.inject_files) |path| if (std.mem.eql(u8, m.path, path)) {
                    self.entry_set.set(i);
                };
                if (self.entry_set.isSet(i)) continue;
                for (self.graph.run_before_main_files) |rbm_path| {
                    if (std.mem.eql(u8, m.path, rbm_path)) {
                        self.entry_set.set(i);
                        break;
                    }
                }
                // plugin this.emitFile({type:'chunk'}) 로 분리 요청된 모듈 (#1880 PR7-2b). 신규
                // 모듈(코드에 import 없음)은 BFS 로 도달 불가 → entry_set 에 넣지 않으면 tree-shaking
                // 으로 제거된다(RFC §4.5(1) 생존 핵심). 이미 import 된 B-i 모듈은 이미 set 됨.
                if (self.entry_set.isSet(i)) continue;
                if (m.is_emitted_chunk_entry) self.entry_set.set(i);
            }
        }

        // Only this analysis run can reuse facts about the installed providers.
        const providers = try self.allocator.alloc(candidates.Provider, mod_count);
        defer self.allocator.free(providers);
        @memset(providers, .{});

        // Linker가 증명한 cross-module constant를 tree-shaking 전 AST에 먼저 반영한다.
        // 그래야 `if (DEV) heavy()` 같은 dead branch 안 import가 BFS seed로 번지지 않는다.
        // preserve-modules는 원본 모듈 경계가 출력 계약이므로, import edge를 제거할 수
        // 있는 materialize는 reachability 확정 뒤 numeric post-pass에서만 수행한다.
        // Transactional value optimizations preserve the registered graph.
        // Keep this producer-completion flag truthful while source witnesses
        // are captured; no full analyzer rebuild drops wrapper identities.
        {
            var const_scope = profile.begin(.shake_const_prepass);
            defer const_scope.end();

            if (!self.graph.preserve_modules) {
                if (self.graph.transform_options_base.minify_syntax) {
                    var full_scope = profile.begin(.shake_const_prepass_full_materialize);
                    defer full_scope.end();
                    _ = try const_materialize.materializeFullPrepass(self, providers);
                } else {
                    var numeric_scope = profile.begin(.shake_const_prepass_numeric_propagate);
                    defer numeric_scope.end();
                    try const_materialize.propagateNumericExportConstFacts(self, mod_count);
                }
            }

            {
                var node_buffer_scope = profile.begin(.shake_const_prepass_node_buffer);
                defer node_buffer_scope.end();
                if (self.graph.resolve_cache.platform == .node) {
                    try self.applyNodeBufferCapabilityFacts();
                    if (self.ast_mutated_after_link) @memset(providers, .{});
                }
            }
            {
                var link_refresh_scope = profile.begin(.shake_const_prepass_link_refresh);
                defer link_refresh_scope.end();
                self.refreshLinkMetadataAfterPreShakeMutation();
            }
        }

        // 자동 순수 판별: 진입점이 아닌 모듈의 top-level이 모두 순수하면 side_effects=false
        // (rolldown/esbuild 동작: package.json sideEffects 없어도 자동 감지)
        // 단, package.json sideEffects에 의해 결정된 값(user_defined)은 덮어쓰지 않는다
        // (rolldown DeterminedSideEffects::UserDefined 포팅).
        // require.context match 로 등록된 모듈 (is_context_dep) 도 건드리지 않음 —
        // runtime require 로 접근하므로 AST 상 pure 여도 제거하면 안 됨.
        {
            var purity_scope = profile.begin(.shake_purity);
            defer purity_scope.end();

            var auto_pure = try std.DynamicBitSet.initEmpty(self.allocator, mod_count);
            defer auto_pure.deinit();
            var unknown: std.ArrayList(PurityCheck) = .empty;
            defer unknown.deinit(self.allocator);
            for (0..mod_count) |i| {
                const m = self.moduleAtMut(@intCast(i)) orelse continue;
                // An injected file was asked for by name. What it does on
                // evaluation happens, no matter what its package.json says.
                for (self.graph.inject_files) |path| if (std.mem.eql(u8, m.path, path)) {
                    m.side_effects = true;
                    m.side_effects_user_defined = false;
                };
                // What such a helper does while loading, it does for the code that calls it.
                if (self.isOnlyCalledInTree(m)) m.side_effects = false;
                if (!m.side_effects) continue;
                if (m.side_effects_user_defined) continue;
                if (self.entry_set.isSet(i)) continue;
                if (m.is_context_dep) continue;
                if (m.ast != null) try unknown.append(self.allocator, .{ .module = m });
            }
            self.forEach(unknown.items.len, unknown.items, PurityCheck.step);
            for (unknown.items) |check| {
                if (!check.pure) continue;
                check.module.side_effects = false;
                auto_pure.set(check.module.index.toUsize());
            }
            try self.restoreEffectsOfPureImporters(&auto_pure);
        }

        {
            var setup_scope = profile.begin(.shake_setup);
            defer setup_scope.end();

            for (0..mod_count) |i| {
                const m = self.getModule(@intCast(i)) orelse continue;
                const is_entry = self.entry_set.isSet(i);
                if (is_entry or m.is_context_dep) self.included.set(i);
                if (!is_entry) continue;
                for (m.dependencies.items) |dep_idx| {
                    const dep = self.graph.getModule(dep_idx) orelse continue;
                    if (module_effects.hasEvaluationEffect(dep)) {
                        self.included.set(@backingInt(dep_idx));
                    }
                }
            }
        }

        // 첫 표시보다 먼저 만들어야 한다. 빠진 표시는 다시 기록되지 않고, 이름공간만 내보내는 파일이
        // 마지막에 쓰지 않는 파일로 지워진다.
        const states = try self.allocator.alloc(ModuleState, mod_count);
        defer {
            self.allocator.free(states);
            self.fixpoint = &.{};
        }
        @memset(states, .{});
        self.fixpoint = states;
        // A reused shaker may already have export marks before this run.
        if (self.used_exports.count() != 0) {
            for (self.fixpoint, 0..) |*state, i| {
                state.all_exports_used = self.view().isExportUsed(@intCast(i), ALL_EXPORTS_SENTINEL);
            }
        }
        const has_due = try self.allocator.alloc(bool, mod_count);
        @memset(has_due, false);
        self.has_direct_used_export = has_due;
        const has_specific = try self.allocator.alloc(bool, mod_count);
        @memset(has_specific, false);
        self.has_specific_used_export = has_specific;

        // dynamic import()의 target 모듈 집합. 정적 import_binding이 없어 심볼 도달성
        // 분석에서 누락되므로 별도 추적해 prune 단계에서 보호한다 (#1260).
        var dyn_import_targets = try std.DynamicBitSet.initEmpty(self.allocator, mod_count);
        defer dyn_import_targets.deinit();
        {
            var setup_scope = profile.begin(.shake_setup);
            defer setup_scope.end();

            var dyn_it = self.graph.modulesIterator();
            while (dyn_it.next()) |m| {
                for (m.import_records) |rec| {
                    if (rec.kind != .dynamic_import or rec.resolved.isNone()) continue;
                    const target = @backingInt(rec.resolved);
                    if (target < mod_count) {
                        dyn_import_targets.set(target);
                        // dynamic import는 runtime에 임의 export에 접근할 수 있으므로
                        // 모든 export를 사용으로 마킹 (entry와 동일 취급).
                        self.included.set(target);
                        try self.markAllExportsUsed(@intCast(target));
                    }
                }
            }

            // entry / context_dep 모듈의 모든 export를 사용으로 마킹 — runtime require 로
            // 접근하는 모듈은 어떤 export 가 쓰일지 정적으로 알 수 없음 (dynamic import 와 유사).
            for (0..mod_count) |i| {
                const m = self.getModule(@intCast(i)) orelse continue;
                if (self.entry_set.isSet(i) or m.is_context_dep) try self.markAllExportsUsed(@intCast(i));
            }
        }

        // StmtInfo 구축을 fixpoint 루프 전에 수행(#1558).
        // fixpoint 중에 BFS가 statement-level reachability를 사용하려면 미리 필요.
        // 모든 non-entry non-wrapped 모듈에 대해 구축 — included 여부는 이후 fixpoint에서 확장.
        var module_stmt_infos: []?StmtInfos = undefined;
        var reachable_stmts: []?std.DynamicBitSet = undefined;
        {
            var stmt_scope = profile.begin(.shake_stmt_info);
            defer stmt_scope.end();

            module_stmt_infos = try self.allocator.alloc(?StmtInfos, mod_count);
            for (module_stmt_infos) |*si| si.* = null;
            self.module_stmt_infos = module_stmt_infos;

            reachable_stmts = try self.allocator.alloc(?std.DynamicBitSet, mod_count);
            for (reachable_stmts) |*rs| rs.* = null;
            self.reachable_stmts = reachable_stmts;

            var prebuilt_mask = try std.DynamicBitSet.initEmpty(self.allocator, mod_count);
            self.prebuilt_mask = prebuilt_mask;
            var factories: @import("closure_factories.zig") = .{};
            defer factories.deinit(self.allocator);
            if (!self.graph.ignore_annotations) try factories.collect(self.allocator, self.graph, self.workerIo());
            const has_annotations = !self.graph.ignore_annotations and self.hasAnnotatedFunctions();
            if (has_annotations) candidates.inspectAll(self.graph, providers, self.workerIo());
            const survey: StatementSurvey = .{
                .graph = self.graph,
                .providers = providers,
                .factories = &factories,
                .has_annotations = has_annotations,
                .rows = try self.allocator.alloc(StatementSurvey.Row, mod_count),
            };
            defer self.allocator.free(survey.rows);
            self.forEach(mod_count, &survey, StatementSurvey.step);
            // Reading a whole module for its statements is the heavy part, and it needs no other
            // module, so the threads of the build share it.
            var builds: std.ArrayList(StatementBuild) = .empty;
            defer builds.deinit(self.allocator);
            for (survey.rows, 0..) |row, i| {
                const m = self.moduleAtMut(@intCast(i)) orelse continue;
                const pure_calls = if (row.pure_calls) try self.markPureCalls(@intCast(i)) else &.{};
                defer self.unmarkPureCalls(@intCast(i), pure_calls);
                const initializers = if (row.initializers) try factories.mark(self.allocator, self.graph, m) else &.{};
                defer self.unmarkPureCalls(@intCast(i), initializers);
                const has_marks = pure_calls.len > 0 or initializers.len > 0;
                // package sideEffects 는 transform_prepass(=prebuilt_stmt_info
                // 생성 시점) **이후**에 applySideEffectsFromPackageJson 으로
                // 적용될 수 있다. 게이트가 성립하고 영향을 받을 문장이 있으면 여기서
                // buildFromSemantic (prebuilt 과 동일 알고리즘) 으로 정확한
                // side-effect 상태 + 게이트 ON 으로 재빌드한다. build() (span 기반
                // 휴리스틱) 으로 바꾸면 down-level 된 AST (es2021 private-field 등)
                // 에서 stmt↔symbol 매핑이 어긋나 과도 shake 회귀가 난다 — 반드시
                // prebuilt 과 같은 references 기반 buildFromSemantic 을 쓴다.
                const job: StatementBuild = .{
                    .module = m,
                    .gate_member_augment = row.gate_member_augment,
                    .again = row.again or (m.wrap_kind != .cjs and has_marks),
                };
                if (m.wrap_kind != .cjs and !job.again and m.prebuilt_stmt_info != null) {
                    module_stmt_infos[i] = m.prebuilt_stmt_info;
                    prebuilt_mask.set(i);
                } else if (has_marks) {
                    // The marks in the tree are gone after this turn.
                    module_stmt_infos[i] = job.run(self.allocator);
                } else try builds.append(self.allocator, job);
            }
            const work: StatementBuilds = .{ .allocator = self.allocator, .builds = builds.items, .infos = module_stmt_infos };
            @import("../graph/module_workers.zig").forEach(self.io, self.graph.runtime.parallelism(self.graph.max_threads), builds.items.len, &work, StatementBuilds.step);
            for (module_stmt_infos, 0..) |*infos, i| {
                if (infos.* != null) continue;
                const m = self.getModule(@intCast(i)) orelse continue;
                // 재빌드 실패 → prebuilt fallback (게이트 미적용, 안전).
                if (m.wrap_kind == .cjs) continue;
                infos.* = m.prebuilt_stmt_info orelse continue;
                prebuilt_mask.set(i);
            }
            self.indexModuleEdges();
            try self.indexImports();
        }

        // --- Unified fixpoint (#1558 Step 3+4) ---
        // 매 iteration:
        //   (a) BFS: entry/"*" seed에서 statement reachability 전파, used_exports 마킹
        //   (b) processModuleImports(live_mod_idx): BFS-reachable statement 안 import만 마킹
        //   (c) re-export source include / side-effect 전파
        // used_exports 또는 included 변화 없으면 수렴. BFS만이 used_exports 진리 소스.
        // seedExport 결과는 linker graph + StmtInfo 기준으로 결정적이다.
        // fixpoint 전체에서 visited set을 유지해 두 번째 pass가 같은 export를 다시
        // resolve/enqueue 하지 않고 새로 발견된 seed만 처리하게 한다.
        self.seeded_exports.clearRetainingCapacity();
        const first_seeds: []FirstSeed = self.allocator.alloc(FirstSeed, mod_count) catch &.{};
        defer {
            self.first_seeds = &.{};
            self.allocator.free(first_seeds);
        }
        @memset(first_seeds, .{});
        self.first_seeds = first_seeds;
        self.pending_statements.unsetAll();

        var iteration: u32 = 0;
        while (iteration < max_fixpoint_iterations) : (iteration += 1) {
            var fixpoint_scope = profile.begin(.shake_fixpoint);
            defer fixpoint_scope.end();

            var changed = false;
            const used_count_before = self.used_exports.count();
            const included_count_before = self.included.count();

            try self.crossModuleBFS(module_stmt_infos, reachable_stmts);

            // Binding identities and the linker stay fixed in this loop. Only newly
            // reachable statements can add a read. A module reached before it was
            // included keeps its pending bit until we actually process its imports.
            for (0..mod_count) |i| {
                if (!self.pending_statements.isSet(i) or !self.included.isSet(i)) continue;
                const m = self.getModule(@intCast(i)) orelse continue;
                if (try self.processModuleImportsInner(m, @intCast(i))) changed = true;
                self.pending_statements.unset(i);
            }

            if (self.used_exports.count() != used_count_before) changed = true;
            if (self.included.count() != included_count_before) changed = true;

            if ((iteration == 0 or changed) and try self.includeReExportSources(true)) changed = true;

            {
                var eval_scope = profile.begin(.shake_fixpoint_eval_deps);
                defer eval_scope.end();

                for (0..mod_count) |i| {
                    // During the fixpoint the evaluation edges of this module only
                    // grow with its reachable statements and used exports. Set this
                    // before following edges so even a self-require can invalidate it.
                    if (!self.included.isSet(i) or self.fixpoint[i].evaluation_scanned) continue;
                    self.fixpoint[i].evaluation_scanned = true;
                    const m = self.getModule(@intCast(i)) orelse continue;
                    if (m.import_records.len == 0) continue;
                    const runs = self.moduleRuns(@intCast(i));
                    for (m.import_records, 0..) |rec, rec_i| {
                        if (rec.resolved.isNone()) continue;
                        if (!runs and rec.kind != .require) continue;
                        const target = @backingInt(rec.resolved);
                        const tmod = self.graph.getModule(rec.resolved) orelse continue;

                        // #2683 PR β-2: lazy require 가 RN core `module.exports = { get X() {} }`
                        // 패턴의 lazy getter body 안인 경우 — 그 getter 의 export 가 consumer 에서
                        // used 가 아니면 source 모듈 included 안 함. statement 단위 reachability 가
                        // single-statement object literal 을 분리 못 하는 한계를 cjs_export_fact
                        // (sub-statement 단위) 로 cover.
                        if (rec.kind == .require and rec.in_lazy_callback) {
                            if (!self.lazyRequireMatchedExportUsed(@intCast(i), rec.span)) continue;
                        }

                        // Only require can add export marks to a target we already
                        // included. Avoid scanning live bindings for a no-op edge.
                        if (rec.kind != .require) {
                            if (self.included.isSet(target)) continue;
                            if (rec.kind != .side_effect and rec.kind != .re_export and !module_effects.hasEvaluationEffect(tmod)) continue;
                            if (!try import_records.shouldPreserveImportRecordForEvaluation(self, m, @intCast(i), @intCast(rec_i), @intCast(i))) continue;
                        }
                        if (!self.included.isSet(target)) {
                            self.included.set(target);
                            changed = true;
                        }
                        // require() 는 namespace 접근 → 어떤 export 가 읽힐지 정적 분석 불가.
                        // 보수적으로 target 의 모든 export 를 used 로 마킹. .cjs 와 .esm wrap 둘 다
                        // (#2398: 이전엔 .esm 의 StmtInfo 가 안 만들어져 reachability 가 conservative
                        // true 라 자동 보존됐지만, 본 PR 에서 .esm StmtInfo 를 빌드하면서 명시 마킹 필요).
                        if (rec.kind == .require) {
                            try self.markAllExportsUsed(@intCast(target));
                        }
                    }
                }
            }

            if (self.used_exports.count() != used_count_before) changed = true;
            if (self.included.count() != included_count_before) changed = true;
            if (!changed) break;
        }

        try self.propagateUsedNamedReExports();

        // 미사용 sideEffects=false 모듈 제거.
        {
            var prune_scope = profile.begin(.shake_prune);
            defer prune_scope.end();

            for (0..mod_count) |i| {
                if (!self.included.isSet(i)) continue;
                const m = self.getModule(@intCast(i)) orelse continue;
                if (self.entry_set.isSet(i) or module_effects.hasEvaluationEffect(m)) continue;
                if (dyn_import_targets.isSet(i)) continue; // #1260: dynamic import target 보호
                if (m.is_context_dep) continue; // require.context match 는 runtime require 대상
                // 이름공간 전체가 쓰이는 파일은 남의 이름만 내보내도 자기 문장을 실행한다.
                if (self.isExportUsed(@intCast(i), ALL_EXPORTS_SENTINEL) and self.hasReachableOwnStmt(m, @intCast(i))) continue;
                if (!self.hasAnyUsedExport(@intCast(i)) and !self.hasAnyUsedExportDirect(@intCast(i))) {
                    self.included.unset(i);
                }
            }
        }

        // A numerical post-pass can rewrite a module. From here on use the
        // published export marks and current module edges directly.
        self.fixpoint = &.{};
        self.first_seeds = &.{};

        // Numeric chain 축약은 번들 크기/그래프 성능에 직접 영향을 주므로 `--minify` 없이도
        // 실행한다. used_exports/reachability 판정이 끝난 뒤로 미루는 건 디버그용 tree-shaker
        // 기대값 보존. 어떤 모듈도 numeric export 가 없으면 build/scan 비용 자체를 회피.
        {
            var numeric_scope = profile.begin(.shake_numeric_postpass);
            defer numeric_scope.end();

            if (const_materialize.shouldRunNumericPostPass(self) and const_materialize.anyModuleHasExportedNumberConst(self, mod_count)) {
                try const_materialize.materializeNumericConstFactsWorklist(self, mod_count);
            }
        }

        self.releaseAnalysisScratch();

        // emit-align: emitter (`emitter.zig` dead-stmt skip 경로) 는 reachable_stmts
        // 가 false 라도 ts_stmt.span 이 transformer-후 AST 에 매칭 안 되면 skip 안 set
        // → emit. 이 fallback 을 reachable_stmts 에 미리 반영해 진실의 원천을 일원화.
        // 안 그러면 mangle 이 "unreachable + transformer 가 재작성한 stmt" 의 binding 을
        // dead 로 잘못 분류해 candidate 제외 → emit 시 long source name 그대로 남음
        // (effect 라이브러리에서 1900+ binding 이 회귀했던 케이스).
        self.forEach(mod_count, self, reconcileReachableWithTransformedAst);

        // ModuleInfo `isIncluded` 노출용 — 최종 included BitSet 을 Module 에 mirror.
        // chunk gen / NAPI 가 BitSet 직접 보유 안 해도 `m.is_included` 로 조회 가능.
        // 동시에 statement-level reachability (linker.collectUnifiedInput 의 mangle
        // candidate 필터링용) 도 borrowed pointer 로 mirror — owner 는 self,
        // 수명은 tree_shaker.deinit 까지.
        {
            var mirror_scope = profile.begin(.shake_mirror);
            defer mirror_scope.end();

            self.forEach(mod_count, self, mirrorToModule);
        }
    }

    fn mirrorToModule(self: *TreeShaker, i: usize) void {
        const m = self.moduleAtMut(@intCast(i)) orelse return;
        m.is_included = self.included.isSet(i);
        m.imports_run = !m.isUserDeclaredPure() or (m.is_included and self.moduleRuns(@intCast(i)));
        m.has_own_code = self.hasReachableOwnStmt(m, @intCast(i));
        // counter$4 fix: tree_shaker_active=true mirror — isStatementAliveBySym /
        // isBindingAliveBySymbol 가 reachable_stmts=null + is_included=false 케이스를
        // *진짜 dead* 로 처리하기 위한 신호. tree_shaking=false 면 이 mirror 자체가
        // 안 일어나서 default false 유지.
        m.tree_shaker_active = true;
        m.reachable_stmts = if (i < self.reachable_stmts.len) blk: {
            if (self.reachable_stmts[i]) |*rs| break :blk rs;
            break :blk null;
        } else null;
        m.symbol_to_stmt = if (i < self.module_stmt_infos.len) blk: {
            if (self.module_stmt_infos[i]) |infos| break :blk infos.symbol_to_stmt;
            break :blk null;
        } else null;
    }

    /// 자동으로 순수 판정된 모듈이라도, 정적으로 import 하는 모듈에 평가 효과가 있으면
    /// 순수가 아니다 — import 하면 그 의존 모듈이 평가된다. 순수로 두면 상수 전파로 export
    /// 사용이 사라졌을 때 모듈이 통째로 빠지면서 의존 모듈의 부수 효과까지 사라졌다
    /// (`import { b } from './b'; export const m = b;`). rolldown 도 의존 모듈의 side effect 를
    /// 모듈 판정에 포함한다. package.json `sideEffects` 로 정해진 모듈은 건드리지 않는다.
    fn restoreEffectsOfPureImporters(self: *TreeShaker, auto_pure: *const std.DynamicBitSet) !void {
        const mod_count = auto_pure.capacity();
        if (auto_pure.count() == 0) return;

        // The pure importers of each module as a chain of rows, all in one list.
        const Edge = struct { importer: u32, next: u32 };
        const last = std.math.maxInt(u32);
        const newest = try self.allocator.alloc(u32, mod_count);
        defer self.allocator.free(newest);
        @memset(newest, last);
        var edges: std.ArrayListUnmanaged(Edge) = .empty;
        defer edges.deinit(self.allocator);
        var queue: std.ArrayListUnmanaged(u32) = .empty;
        defer queue.deinit(self.allocator);

        for (0..mod_count) |i| {
            const m = self.getModule(@intCast(i)) orelse continue;
            if (module_effects.hasEvaluationEffect(m)) try queue.append(self.allocator, @intCast(i));
            if (!auto_pure.isSet(i)) continue;
            for (m.import_records) |rec| {
                if (rec.resolved.isNone()) continue;
                if (!rec.kind.isEagerEvalDependency() and rec.kind != .require) continue;
                const target = @backingInt(rec.resolved);
                if (target >= mod_count or target == i) continue;
                try edges.append(self.allocator, .{ .importer = @intCast(i), .next = newest[target] });
                newest[target] = @intCast(edges.items.len - 1);
            }
        }

        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            var row = newest[queue.items[head]];
            while (row != last) {
                const importer = edges.items[row].importer;
                row = edges.items[row].next;
                const m = self.moduleAtMut(importer) orelse continue;
                if (m.side_effects) continue;
                m.side_effects = true;
                try queue.append(self.allocator, importer);
            }
        }
    }

    pub fn isStmtReachable(self: *const TreeShaker, module_index: u32, stmt_idx: u32) bool {
        return self.view().isStmtReachable(module_index, stmt_idx);
    }

    fn propagateUsedNamedReExports(self: *TreeShaker) !void {
        var changed = true;
        while (changed) {
            changed = false;
            const used_count_before = self.used_exports.count();
            const included_count_before = self.included.count();

            for (self.re_export_modules.items) |i| {
                if (!self.included.isSet(i)) continue;
                const m = self.getModule(@intCast(i)) orelse continue;
                const all_exports_used = self.isExportUsed(@intCast(i), ALL_EXPORTS_SENTINEL);

                for (m.export_bindings) |eb| {
                    if (eb.kind != .re_export) continue;
                    if (!all_exports_used and !self.isExportUsed(@intCast(i), eb.exported_name)) continue;

                    const rec_idx = eb.import_record_index orelse continue;
                    if (rec_idx >= m.import_records.len) continue;
                    const src_idx = m.import_records[rec_idx].resolved;
                    const src = @backingInt(src_idx);
                    if (self.graph.getModule(src_idx) == null) continue;

                    if (!self.included.isSet(src)) self.included.set(src);
                    // namespace/require 관찰로 상위 getter가 live가 된 경우, direct source의
                    // getter도 같이 live여야 한다. canonical 끝점만으로는 중간 barrel이 빠진다.
                    try self.markExportUsed(@intCast(src), m.exportBindingLocalName(eb));
                }
            }

            if (self.used_exports.count() != used_count_before) changed = true;
            if (self.included.count() != included_count_before) changed = true;
        }
    }

    /// reachable_stmts 가 emit 와 어긋나는 케이스를 해소 — emit dead-stmt skip
    /// (emitter.zig) 은 unreachable 이라도 transformer-후 AST 에 매칭 안 되면 skip 안
    /// set 한다. 그런 stmt 는 실제로 emit 되므로 reachable 로 보정해 mangle/emit 의
    /// 진실의 원천을 일원화. analyze() 끝에서 호출.
    fn reconcileReachableWithTransformedAst(self: *TreeShaker, i: usize) void {
        if (i >= self.reachable_stmts.len or i >= self.module_stmt_infos.len) return;
        const reachable_opt: ?*std.DynamicBitSet = if (self.reachable_stmts[i]) |*rs| rs else null;
        const reachable = reachable_opt orelse return;
        const ts_infos = self.module_stmt_infos[i] orelse return;
        const m = self.getModule(@intCast(i)) orelse return;
        const ast = if (m.ast) |*value| value else return;
        const root = ast.program() orelse return;
        const list = root.data.list;
        if (list.start + list.len > ast.extra_data.items.len) return;
        const stmt_indices = ast.extra_data.items[list.start .. list.start + list.len];
        for (ts_infos.stmts, 0..) |ts_stmt, si| {
            if (si >= reachable.capacity()) break;
            if (reachable.isSet(si)) continue;
            // Usually the statement is still at the same position, including in a
            // large barrel. Keep the full search for reordered or replaced rows.
            if (si < stmt_indices.len and stmt_indices[si] < ast.nodes.items.len) {
                const span = ast.nodes.items[stmt_indices[si]].span;
                if (span.start == ts_stmt.span.start and span.end == ts_stmt.span.end) continue;
            }
            var matched = false;
            for (stmt_indices) |raw_ni| {
                const ni = @as(usize, raw_ni);
                if (ni >= ast.nodes.items.len) continue;
                const new_node = ast.nodes.items[ni];
                if (new_node.span.start == ts_stmt.span.start and
                    new_node.span.end == ts_stmt.span.end)
                {
                    matched = true;
                    break;
                }
            }
            // matched + unreachable → emitter sets skip_nodes (emit X)
            // unmatched (transformer 가 변경/제거) → emitter 가 skip 안 set (emit O)
            if (!matched) reachable.set(si);
        }
    }

    pub fn getModuleStmtInfos(self: *const TreeShaker, module_index: u32) ?StmtInfos {
        return self.view().getModuleStmtInfos(module_index);
    }

    pub fn isIncluded(self: *const TreeShaker, module_index: u32) bool {
        return self.view().isIncluded(module_index);
    }

    pub fn isExportUsed(self: *const TreeShaker, module_index: u32, export_name: []const u8) bool {
        if (module_index < self.fixpoint.len and std.mem.eql(u8, export_name, ALL_EXPORTS_SENTINEL))
            return self.fixpoint[module_index].all_exports_used;
        if (module_index < self.first_seeds.len) {
            const first = self.first_seeds[module_index];
            if (first.used and first.matches(export_name)) return true;
        }
        return self.view().isExportUsed(module_index, export_name);
    }

    /// lazy require 의 source span 이 module 의 cjs_export_fact (lazy getter property) 의
    /// method body 안인지 매핑 + 그 fact 의 export_name 이 consumer 에서 used 인지 확인.
    /// matched fact 없으면 보수적으로 true (retain) — non-RN-core 패턴의 lazy callback 등.
    /// (#2683 PR β-2) RN core `module.exports = { get DevSettings() { require('./X') } }`
    /// 같은 single-statement object literal 의 sub-unit 단위 reachability.
    fn lazyRequireMatchedExportUsed(self: *const TreeShaker, mod_idx: u32, rec_span: Span) bool {
        // `require("./cjs")` returns the whole CJS namespace. If that namespace is
        // marked live with the "*" sentinel, every lazy getter is observable even
        // when no individual getter export was recorded as used yet.
        if (self.isExportUsed(mod_idx, ALL_EXPORTS_SENTINEL)) return true;

        const m = self.getModule(mod_idx) orelse return true;
        const ast = &(m.ast orelse return true);
        if (mod_idx >= self.module_stmt_infos.len) return true;
        const infos = self.module_stmt_infos[mod_idx] orelse return true;
        for (infos.cjs_export_facts) |fact| {
            const prop_n = fact.property_node orelse continue;
            if (prop_n >= ast.nodes.items.len) continue;
            const prop = ast.nodes.items[prop_n];
            if (prop.tag != .method_definition) continue;
            const body_idx = ast.functionBodyBlock(prop) orelse continue;
            if (@backingInt(body_idx) >= ast.nodes.items.len) continue;
            const body_span = ast.getNode(body_idx).span;
            if (!body_span.contains(rec_span)) continue;
            return self.isExportUsed(mod_idx, fact.export_name);
        }
        return true;
    }

    fn markSeedExportVisited(self: *TreeShaker, module_index: u32, export_name: []const u8) !bool {
        if (module_index < self.first_seeds.len and export_name.len <= std.math.maxInt(u32)) {
            const first = &self.first_seeds[module_index];
            if (first.text == null) {
                first.* = .{ .text = export_name.ptr, .len = @intCast(export_name.len) };
                return true;
            }
            if (first.matches(export_name)) return false;
        }
        const entry = try self.seeded_exports.getOrPut(self.allocator, .{ .module_index = module_index, .name = export_name });
        return !entry.found_existing;
    }

    pub fn isImportRecordLive(self: *TreeShaker, module_index: u32, record_index: u32) !bool {
        return import_records.isImportRecordLive(self, module_index, record_index);
    }

    /// Check an import's authoritative local SID, without a spelling roundtrip.
    pub fn isImportSymbolLive(self: *const TreeShaker, module_index: u32, local: bundler_symbol.SymbolRef) bool {
        return self.view().isImportSymbolLive(module_index, local);
    }

    fn importBindingSemanticIndex(
        self: *const TreeShaker,
        module: *const Module,
        semantic: *const module_mod.ModuleSemanticData,
        binding: ImportBinding,
    ) ?u32 {
        const usage = @import("../analysis/import_usage.zig");
        if (binding.local_symbol.isValid() or binding.local_symbol_node != null)
            return usage.sourceSemanticIndex(module, semantic, binding);
        if (module.ast != null) return null;
        if (semantic.scope_maps.len == 0) return null;
        const index = semantic.scope_maps[0].get(binding.local_name) orelse return null;
        self.links.validateMetadataScopeMapOwnerIdentity(module, semantic, binding.local_name, 0, index) catch return null;
        if (!usage.importBindingHasExpectedKind(binding, semantic, index)) return null;
        return @intCast(index);
    }

    pub fn isImportBindingLive(self: *const TreeShaker, module_index: u32, binding: ImportBinding) bool {
        const module = self.getModule(module_index) orelse return true;
        const semantic = module.semantic orelse return true;
        const index = self.importBindingSemanticIndex(module, &semantic, binding) orelse return true;
        return self.isImportSymbolLive(module_index, bundler_symbol.SymbolRef.makeSemantic(module.index, index));
    }

    // ============================================================
    // Internal
    // ============================================================

    /// A value is valid for just one checked source binding in the immutable fixpoint.
    const ImportSlot = struct {
        row: u32 = 0,
        /// For an import that only names an export of another ES module: that module and the place
        /// of the export in `export_starts`. Otherwise the import itself has to be looked at.
        target: u32 = 0,
        exported: u32 = unnamed,
        state: enum { absent, indexed, followed } = .absent,

        const unnamed = std.math.maxInt(u32);
    };

    /// Imports usually occupy just the first few symbol slots. A valid cached
    /// SID bounds the slot but never authorizes the edge. sourceSemanticIndex
    /// verifies its agreement with the declaration before the slot is filled.
    /// An absent SID can still be recovered from an anchor or metadata.
    fn importSlotCount(bindings: []const ImportBinding, symbol_count: usize) usize {
        var len: usize = 0;
        for (bindings) |binding| {
            const local = binding.local_symbol;
            if (!local.isValid()) return symbol_count;
            const index = local.semanticIndex() orelse return symbol_count;
            if (index < symbol_count) len = @max(len, @as(usize, index) + 1);
        }
        return len;
    }

    /// Only a live, non-import statement with references needs this lookup.
    fn importSlots(self: *TreeShaker, mod_idx: u32, mod: *const Module) ![]ImportSlot {
        if (mod.import_bindings.len == 0) return &.{};
        if (self.sym_to_ib.len == 0) {
            const maps = try self.allocator.alloc(?[]ImportSlot, self.graph.moduleCount());
            @memset(maps, null);
            self.sym_to_ib = maps;
        }
        if (self.sym_to_ib[mod_idx]) |slots| return slots;
        const sem = if (mod.semantic) |*semantic| semantic else return &.{};
        if (sem.scope_maps.len == 0) return &.{};
        var scope = profile.begin(.shake_fixpoint_sym_to_ib);
        defer scope.end();
        // These small arrays all expire together after the last BFS.
        const slots = try self.import_slot_storage.allocator().alloc(ImportSlot, importSlotCount(mod.import_bindings, sem.symbols.items.len));
        self.fillImportSlots(mod_idx, mod, sem, slots);
        self.sym_to_ib[mod_idx] = slots;
        return slots;
    }

    fn fillImportSlots(self: *const TreeShaker, mod_idx: u32, mod: *const Module, sem: *const module_mod.ModuleSemanticData, slots: []ImportSlot) void {
        @memset(slots, .{});
        for (mod.import_bindings, 0..) |ib, ib_idx| {
            // The retained namespace metadata is for linker compatibility;
            // its real tree-shaker edge is the typed exact provider callsite.
            if (ib.kind == .namespace and self.canSkipCompletedForeignNamespace(mod_idx, ib_idx)) continue;
            const sym_idx = self.importBindingSemanticIndex(mod, sem, ib) orelse continue;
            if (sym_idx < slots.len) slots[sym_idx] = .{ .row = @intCast(ib_idx), .state = .indexed };
        }
    }

    /// The slots of all files, each checked against its own tree by one of the threads. Most files
    /// of a build are reached, and the search itself cannot be shared.
    const ImportSlots = struct {
        shaker: *const TreeShaker,
        slots: []?[]ImportSlot,
        /// By module, the number of its slots.
        counts: []u32,

        fn measure(self: *const ImportSlots, index: usize) void {
            self.counts[index] = 0;
            const module = self.shaker.getModule(@intCast(index)) orelse return;
            const semantic = if (module.semantic) |*value| value else return;
            if (module.import_bindings.len == 0 or semantic.scope_maps.len == 0) return;
            self.counts[index] = @intCast(importSlotCount(module.import_bindings, semantic.symbols.items.len));
        }

        fn fill(self: *const ImportSlots, index: usize) void {
            const slots = self.slots[index] orelse return;
            const module = self.shaker.getModule(@intCast(index)).?;
            self.shaker.fillImportSlots(@intCast(index), module, &module.semantic.?, slots);
            for (slots) |*slot| {
                if (slot.state != .indexed) continue;
                const binding = &module.import_bindings[slot.row];
                if (binding.callsite_target != null or binding.kind == .namespace or binding.namespace_used_properties != null) continue;
                const target = resolvedRecord(module, binding.import_record_index) orelse continue;
                const provider = self.shaker.graph.getModule(target) orelse continue;
                if (provider.wrap_kind == .cjs) continue;
                const exported = provider.findExportBinding(binding.imported_name) orelse continue;
                slot.target = target.toU32();
                slot.exported = self.shaker.export_starts[slot.target] + @as(u32, @intCast(exported - provider.export_bindings.ptr));
            }
        }
    };

    fn indexImports(self: *TreeShaker) !void {
        if (self.workerIo() == null) return;
        const count = self.graph.moduleCount();
        const counts = try self.allocator.alloc(u32, count);
        defer self.allocator.free(counts);
        const maps = try self.allocator.alloc(?[]ImportSlot, count);
        @memset(maps, null);
        self.sym_to_ib = maps;
        // The fixpoint does not change any export, so a number can stand for each.
        const starts = try self.import_slot_storage.allocator().alloc(u32, count);
        var exports: u32 = 0;
        for (starts, 0..) |*start, i| {
            start.* = exports;
            const module = self.getModule(@intCast(i)) orelse continue;
            exports = std.math.add(u32, exports, @intCast(module.export_bindings.len)) catch return error.OutOfMemory;
        }
        self.export_starts = starts;
        self.followed_exports = try .initEmpty(self.import_slot_storage.allocator(), exports);
        const work: ImportSlots = .{ .shaker = self, .slots = maps, .counts = counts };
        self.forEach(count, &work, ImportSlots.measure);
        var total: usize = 0;
        for (counts) |size| total += size;
        var rest = try self.import_slot_storage.allocator().alloc(ImportSlot, total);
        for (maps, counts) |*slots, size| {
            if (size == 0) continue;
            slots.* = rest[0..size];
            rest = rest[size..];
        }
        self.forEach(count, &work, ImportSlots.fill);
    }

    const BfsItem = struct { mod: u32, stmt: u32 };

    /// 크로스-모듈 BFS: import binding → resolveExportChain → 타겟 statement로 점프.
    fn crossModuleBFS(
        self: *TreeShaker,
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        var scope = profile.begin(.shake_fixpoint_bfs);
        defer scope.end();

        var queue: std.ArrayListUnmanaged(BfsItem) = .empty;
        defer queue.deinit(self.allocator);

        const mod_count = self.graph.moduleCount();
        var ov = try std.DynamicBitSet.initEmpty(self.allocator, mod_count);
        defer ov.deinit();
        self.opaque_visited = ov;
        defer self.opaque_visited = null;
        self.queued_lists.clearRetainingCapacity();
        defer self.queued_lists.clearAndFree(self.allocator);

        // 시드 1: entry module의 export 선언 statement + side-effect statement
        {
            var seed_scope = profile.begin(.shake_fixpoint_bfs_seed);
            defer seed_scope.end();

            for (0..mod_count) |i| {
                const m = self.getModule(@intCast(i)) orelse continue;
                const infos = module_stmt_infos[i] orelse {
                    // StmtInfo 없는 포함 모듈 (entry, CJS): import를 직접 시드
                    if (self.included.isSet(i) and (self.entry_set.isSet(i) or m.wrap_kind.isWrapped())) {
                        try self.seedOpaqueModule(@intCast(i), &queue, module_stmt_infos, reachable_stmts);
                    }
                    continue;
                };
                if (!self.included.isSet(i)) continue;

                // Root scope and top-level evaluation are stable. Another pass may
                // still introduce a namespace or a newly read CommonJS property.
                const state = &self.fixpoint[i];
                if (state.roots_seeded and !state.all_exports_used and m.wrap_kind != .cjs and
                    !self.graph.preserve_modules and !self.entry_set.isSet(i)) continue;
                state.roots_seeded = true;
                // reachable bitset 초기화
                if (reachable_stmts[i] == null) {
                    reachable_stmts[i] = try std.DynamicBitSet.initEmpty(self.allocator, infos.stmts.len);
                }

                // A direct eval can read any lexical binding visible from its
                // scope, including bindings whose only use is inside the eval
                // string. `with` also makes lookup depend on a runtime object.
                // Keep every top-level declaration in a module with a dynamic
                // root; declared symbols' writer edges retain split initializers
                // and duplicate var/function declarations. Missing scope data
                // cannot prove a narrower set, so preserve all statements.
                const has_exact_root_scope = if (m.semantic) |semantic| semantic.scopes.len > 0 else false;
                const has_dynamic_root_scope = if (m.semantic) |semantic|
                    semantic.scopes.len == 0 or semantic.scopes[0].blocksMangling()
                else
                    true;
                if (has_dynamic_root_scope) {
                    for (infos.stmts, 0..) |stmt, si| {
                        if (!has_exact_root_scope) {
                            try self.enqueue(@intCast(i), @intCast(si), reachable_stmts, &queue);
                            continue;
                        }
                        for (stmt.declared_symbols) |symbol| {
                            try self.enqueue(@intCast(i), @intCast(si), reachable_stmts, &queue);
                            // A dynamic read observes the value after preceding
                            // assignments too, even though its identifier is
                            // hidden in source text. Preserve exact writer rows.
                            try self.enqueueWriters(@intCast(i), symbol, infos.writerStmts(symbol), reachable_stmts, &queue);
                        }
                    }
                }

                // entry는 번들 진입점이지만 pure local declaration은 실행 의미가 없다.
                // side-effect statement와 entry export seed만 살리고, local-only pure statement는
                // BFS dependency로 필요할 때만 도달시킨다.
                // 그 외 included 모듈은 side-effect stmt 만 시드 — sideEffects:false 라도
                // ESM 의미상 included module 의 top-level body 는 실행되어야 하므로
                // 관찰 가능한 mutation (예: `lodash.uniq = uniq;`) 은 보존돼야 한다.
                if (self.entry_set.isSet(i)) {
                    var has_entry_side_effect_stmt = false;
                    for (infos.stmts) |stmt| {
                        if (stmt.has_side_effects) {
                            has_entry_side_effect_stmt = true;
                            break;
                        }
                    }
                    const prune_pure_entry_locals = self.graph.transform_options_base.minify_syntax and
                        (has_entry_side_effect_stmt or m.export_bindings.len > 0);
                    for (infos.stmts, 0..) |stmt, si| {
                        if (!prune_pure_entry_locals or stmt.has_side_effects) {
                            try self.enqueue(@intCast(i), @intCast(si), reachable_stmts, &queue);
                        }
                    }
                    state.effects_seeded = true;
                } else if (m.side_effects or graph_requested_exports.isWrapperBarrel(self.graph, m)) {
                    // wrapper-barrel pattern (`import x; export default x;` + body mutate)
                    // 은 body 의 mutation 이 보존돼야 BFS 가 reference 따라 imports 까지
                    // 도달 가능. 일반 lazy barrel / user_def=false 모듈은 isWrapperBarrel
                    // 첫 검사 (isLazyBarrelCandidate) 에서 false → 영향 없음.
                    // lodash-es lodash.default.js 의 `lodash.uniq = uniq;` 같은 mutation 시드.
                    for (infos.stmts, 0..) |stmt, si| {
                        if (stmt.has_side_effects) {
                            try self.enqueue(@intCast(i), @intCast(si), reachable_stmts, &queue);
                        }
                    }
                    state.effects_seeded = true;
                }

                // used export 선언 statement 시드. 시드 대상:
                //   (1) entry: 번들 외부 사용자가 접근 가능 — 모든 export live.
                //   (2) ALL_EXPORTS_SENTINEL 마킹된 모듈: dynamic import target(#1260) 또는 export * 전파 대상.
                // non-entry·sentinel 없음: followImport만으로 도달해야 가짜 used 확산을 막는다.
                const has_specific_cjs_exports = m.wrap_kind == .cjs and self.hasAnySpecificUsedExport(@intCast(i));
                const is_bfs_seed = self.entry_set.isSet(i) or
                    self.isExportUsed(@intCast(i), ALL_EXPORTS_SENTINEL) or
                    has_specific_cjs_exports;
                if (is_bfs_seed) {
                    if (m.wrap_kind == .cjs) {
                        // A file that is used runs, also in a package without side effects.
                        try self.seedSideEffectStmts(@intCast(i), infos, &queue, reachable_stmts);
                        // `import()` can read every name, whatever a static import reads.
                        if (self.entry_set.isSet(i) or m.dynamic_importers.items.len != 0 or !has_specific_cjs_exports) {
                            try self.seedAllCjsExportFacts(@intCast(i), infos, &queue, reachable_stmts);
                        } else {
                            var names = try self.collectDirectUsedExportNames(@intCast(i));
                            defer names.deinit(self.allocator);
                            for (names.items) |name| {
                                try self.seedCjsExportOrAll(@intCast(i), name, &queue, module_stmt_infos, reachable_stmts);
                            }
                        }
                        continue;
                    }
                    // A file that is used runs, also in a package without side effects. A file without exports
                    // is not used by the `export *` that marked it, but `import()` runs that one, too.
                    if (m.export_bindings.len != 0 or m.dynamic_importers.items.len != 0 or m.is_context_dep)
                        try self.seedSideEffectStmts(@intCast(i), infos, &queue, reachable_stmts);

                    try self.seedAllExports(@intCast(i), infos, &queue, module_stmt_infos, reachable_stmts);
                } else if (self.graph.preserve_modules and m.wrap_kind != .cjs) {
                    // 보존된 파일은 번들 안에서 안 쓰는 이름까지 자기 export 를 모두 내보낸다.
                    // 그 선언과 그것이 읽는 import 도 출력에 있어야 한다.
                    for (m.export_bindings) |eb| {
                        if (eb.kind != .local and eb.kind != .re_export_namespace) continue;
                        try self.seedExport(@intCast(i), eb.exported_name, &queue, module_stmt_infos, reachable_stmts);
                    }
                }
            }
        }

        // BFS 루프
        {
            var queue_scope = profile.begin(.shake_fixpoint_bfs_queue);
            defer queue_scope.end();

            var head: u32 = 0;
            while (head < queue.items.len) : (head += 1) {
                const item = queue.items[head];
                const infos = module_stmt_infos[item.mod] orelse continue;
                if (item.stmt >= infos.stmts.len) continue;

                // item 단위 invariant — referenced_symbols 루프 밖으로 한 번만 계산.
                const owner = self.getModule(item.mod);
                const references = infos.stmts[item.stmt].referenced_symbols;
                const slots: []ImportSlot = if (references.len > 0 and owner != null and
                    !@import("../analysis/import_usage.zig").isImportDeclarationStmt(owner.?, infos, item.stmt))
                    try self.importSlots(item.mod, owner.?)
                else
                    &.{};

                for (references) |ref_sym| {
                    // (1) 로컬 심볼: 같은 모듈의 종속 statement
                    if (infos.declaredStmtBySymbol(ref_sym)) |dep_stmt| {
                        try self.enqueue(item.mod, dep_stmt, reachable_stmts, &queue);
                    }

                    // (1b) 같은 심볼에 대한 비선언 writer (예: TS 가 emit 하는 `var _a; ... _a = AST;`).
                    // declare 경로로는 var-only 선언만 살아남고 실제 값을 채우는 후속 할당이 누락되어
                    // `_a is not a constructor` 류 회귀가 발생한다.
                    try self.enqueueWriters(item.mod, ref_sym, infos.writerStmts(ref_sym), reachable_stmts, &queue);

                    // (2) import binding: 타겟 모듈로 점프
                    if (ref_sym < slots.len and slots[ref_sym].state == .indexed) {
                        try self.followImport(item.mod, &slots[ref_sym], item.stmt, &queue, module_stmt_infos, reachable_stmts);
                    }
                }

                if (self.fixpoint[item.mod].has_require) {
                    if (owner) |o| {
                        var require_scope = profile.begin(.shake_fixpoint_bfs_require_scan);
                        defer require_scope.end();

                        for (o.import_records, 0..) |rec, rec_i| {
                            if (rec.kind != .require) continue;
                            if (rec.resolved.isNone()) continue;
                            if (!try import_records.importRecordBelongsToStmt(self, @intCast(item.mod), infos, @intCast(item.stmt), @intCast(rec_i))) continue;
                            const target_mod_idx = @backingInt(rec.resolved);
                            const target_module = self.graph.getModule(rec.resolved) orelse continue;
                            if (target_module.wrap_kind == .cjs) {
                                if (!self.isExportUsed(item.mod, ALL_EXPORTS_SENTINEL) and
                                    !self.isExportUsed(@intCast(target_mod_idx), ALL_EXPORTS_SENTINEL) and
                                    self.hasAnyUsedExportDirect(@intCast(target_mod_idx)) and
                                    cjs_patterns.moduleExportsRequireProxyMatches(o, infos, @intCast(item.stmt), rec.resolved))
                                {
                                    const target_infos = module_stmt_infos[target_mod_idx] orelse {
                                        try self.markAndSeedAllStmts(@intCast(target_mod_idx), &queue, module_stmt_infos, reachable_stmts);
                                        continue;
                                    };
                                    try self.seedSideEffectStmts(@intCast(target_mod_idx), target_infos, &queue, reachable_stmts);
                                    continue;
                                }
                            }
                            try self.seedRequiredModule(target_module, &queue, module_stmt_infos, reachable_stmts);
                        }
                    }
                }
            }
        }

        // BFS 후: reachable statement 기반 used_exports 추가 마킹
        // BFS 중 markExportUsed로 마킹된 것은 유지 (clearUsedExports 하지 않음)
        {
            var final_scope = profile.begin(.shake_fixpoint_bfs_final_mark_exports);
            defer final_scope.end();

            var pending = self.pending_statements.iterator(.{});
            while (pending.next()) |i| {
                const m = self.getModule(@intCast(i)) orelse continue;
                const infos = module_stmt_infos[i] orelse continue;
                for (m.export_bindings) |eb| {
                    if (eb.kind.isReExportAll()) continue;
                    const needs_local_identity = eb.kind == .local or eb.symbol.semanticIndex() != null;
                    if (!needs_local_identity) continue;
                    const sym_idx = m.exportBindingLocalNodeSemanticIndex(eb) orelse continue;
                    const statement = if (std.mem.eql(u8, eb.exported_name, "default")) infos.default_name_stmt else null;
                    if (statement orelse infos.declaredStmtBySymbol(sym_idx)) |stmt_idx| {
                        if (reachable_stmts[i] != null and reachable_stmts[i].?.isSet(stmt_idx)) {
                            try self.markExportUsed(@intCast(i), eb.exported_name);
                        }
                    }
                }
            }
        }
    }

    const QueuedList = struct { kind: enum { writers, side_effects }, mod: u32, symbol: u32 };

    /// Whether this list still has to be put in the queue. In `n += f(1); n += f(2); …` every
    /// statement leads to all the others. Short lists are not worth remembering.
    fn firstTime(self: *TreeShaker, key: QueuedList, list: []const u32) std.mem.Allocator.Error!bool {
        if (list.len <= 8) return true;
        return !(try self.queued_lists.getOrPut(self.allocator, key)).found_existing;
    }

    /// All additions during the fixpoint go through here, including CommonJS facts
    /// that make a statement live without following all its dependencies.
    fn markStatementReachable(self: *TreeShaker, mod: u32, stmt: u32, reachable: []?std.DynamicBitSet) bool {
        if (reachable[mod].?.isSet(stmt)) return false;
        reachable[mod].?.set(stmt);
        self.pending_statements.set(mod);
        self.fixpoint[mod].evaluation_scanned = false;
        return true;
    }

    fn enqueue(self: *TreeShaker, mod: u32, stmt: u32, reachable: []?std.DynamicBitSet, queue: *std.ArrayListUnmanaged(BfsItem)) std.mem.Allocator.Error!void {
        if (mod >= reachable.len) return;
        if (reachable[mod] == null) return;
        if (!self.markStatementReachable(mod, stmt, reachable)) return;
        try queue.append(self.allocator, .{ .mod = mod, .stmt = stmt });

        // 새 심볼이 reachable이 되면, 같은 모듈의 side-effect statement 중
        // 해당 심볼을 참조하는 것을 lazy 시드.
        // 예: Object3D가 reachable → Object3D.DEFAULT_UP = ... 도 시드
        // 역인덱스 활용: O(D×K) where K = avg side-effect refs per symbol
        if (mod < self.module_stmt_infos.len) {
            var side_effect_scope = profile.begin(.shake_fixpoint_bfs_enqueue_side_effects);
            defer side_effect_scope.end();

            if (self.module_stmt_infos[mod]) |infos| {
                if (stmt < infos.stmts.len) {
                    for (infos.stmts[stmt].declared_symbols) |declared_sym| {
                        const list = infos.sideEffectStmts(declared_sym);
                        if (!try self.firstTime(.{ .kind = .side_effects, .mod = mod, .symbol = declared_sym }, list)) continue;
                        for (list) |si| {
                            if (self.markStatementReachable(mod, si, reachable)) {
                                try queue.append(self.allocator, .{ .mod = @intCast(mod), .stmt = @intCast(si) });
                            }
                        }
                    }
                }
            }
        }
    }

    /// The statements that the export `name` with the symbol `sym_idx` needs.
    fn enqueueExportStatements(
        self: *TreeShaker,
        mod: u32,
        infos: StmtInfos,
        name: []const u8,
        sym_idx: u32,
        reachable: []?std.DynamicBitSet,
        queue: *std.ArrayListUnmanaged(BfsItem),
    ) std.mem.Allocator.Error!void {
        try self.enqueueSymbolLiveStatements(mod, infos, sym_idx, reachable, queue);
        if (std.mem.eql(u8, name, "default")) if (infos.default_name_stmt) |statement|
            try self.enqueue(mod, statement, reachable, queue);
    }

    fn enqueueSymbolLiveStatements(
        self: *TreeShaker,
        mod: u32,
        infos: StmtInfos,
        sym_idx: u32,
        reachable: []?std.DynamicBitSet,
        queue: *std.ArrayListUnmanaged(BfsItem),
    ) std.mem.Allocator.Error!void {
        if (mod >= reachable.len) return;
        if (reachable[mod] == null) {
            reachable[mod] = try std.DynamicBitSet.initEmpty(self.allocator, infos.stmts.len);
        }
        if (infos.declaredStmtBySymbol(sym_idx)) |stmt_idx| {
            try self.enqueue(mod, stmt_idx, reachable, queue);
        }
        try self.enqueueWriters(mod, sym_idx, infos.writerStmts(sym_idx), reachable, queue);
    }

    /// References and different re-export paths can lead to the same long
    /// writer list. The owning symbol and statements are fixed for this BFS.
    fn enqueueWriters(
        self: *TreeShaker,
        mod: u32,
        symbol: u32,
        writers: []const u32,
        reachable: []?std.DynamicBitSet,
        queue: *std.ArrayListUnmanaged(BfsItem),
    ) std.mem.Allocator.Error!void {
        if (!try self.firstTime(.{ .kind = .writers, .mod = mod, .symbol = symbol }, writers)) return;
        for (writers) |writer_stmt| try self.enqueue(mod, writer_stmt, reachable, queue);
    }

    /// import binding을 따라 타겟 모듈의 export statement를 시드.
    fn ensureReExportNamespaceSourceMap(
        self: *TreeShaker,
        mod_idx: u32,
    ) std.mem.Allocator.Error!?*std.StringHashMapUnmanaged(u32) {
        if (mod_idx >= self.fixpoint.len or !self.fixpoint[mod_idx].has_namespace_export) return null;
        // Only modules with a live namespace re-export need a table.
        const entry = try self.re_export_namespace_sources.getOrPut(self.allocator, mod_idx);
        if (entry.found_existing) return entry.value_ptr;
        const map = entry.value_ptr;
        map.* = .empty;
        const target_module = self.getModule(mod_idx) orelse return map;
        for (target_module.export_bindings) |eb| {
            if (eb.kind != .re_export_namespace) continue;
            const rec_idx = eb.import_record_index orelse continue;
            if (rec_idx >= target_module.import_records.len) continue;
            const resolved = target_module.import_records[rec_idx].resolved;
            if (self.graph.getModule(resolved) == null) continue;
            const source = try map.getOrPut(self.allocator, eb.exported_name);
            if (!source.found_existing) source.value_ptr.* = @backingInt(resolved);
        }
        return map;
    }

    /// Skip the retained namespace import only while a graph-local completion
    /// plan proves the exact generated provider-value edge that replaces it.
    fn canSkipCompletedForeignNamespace(self: *const TreeShaker, mod_idx: u32, ib_idx: usize) bool {
        const consumer = self.graph.getModule(ModuleIndex.fromUsize(@intCast(mod_idx))) orelse return false;
        if (ib_idx >= consumer.import_bindings.len) return false;
        const binding = consumer.import_bindings[ib_idx];
        if (binding.kind != .namespace or binding.local_role != .materialized_const) return false;
        const plan = self.graph.self_namespace_holders.get(mod_idx) orelse return false;
        const target = plan.foreign_target orelse return false;
        if (plan.module != consumer or target.role != .namespace_export_value) return false;
        @import("../emission/runtime/self_namespace_ast.zig").validate(self.graph, consumer) catch return false;
        for (consumer.import_bindings) |candidate| {
            const candidate_target = candidate.callsite_target orelse continue;
            if (candidate.kind == .named and candidate_target.role == .namespace_export_value and
                std.meta.eql(candidate_target, target)) return true;
        }
        return false;
    }

    /// Follow the compiler-created provider edge by its captured SymbolId.
    /// The imported name is checked as a witness, never used to recover target
    /// identity. Invalid or unavailable proof falls back to ordinary analysis.
    fn seedExactLexicalInitialization(
        self: *TreeShaker,
        importer_idx: u32,
        ib_idx: usize,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!bool {
        const importer = self.graph.getModule(ModuleIndex.fromUsize(importer_idx)) orelse return false;
        if (ib_idx >= importer.import_bindings.len) return false;
        const binding = importer.import_bindings[ib_idx];
        const target = binding.callsite_target orelse return false;
        if (target.role != .lexical_initialization_flag and target.role != .tdz_helper and target.role != .keep_names_helper) return false;
        @import("../emission/runtime/runtime_callsite_targets.zig").validateTargetRole(self.graph, target) catch return false;
        const provider = self.graph.getModule(target.symbol.module) orelse return false;
        const semantic = provider.semantic orelse return false;
        if (semantic.owner_token != target.owner or binding.import_record_index >= importer.import_records.len or
            importer.import_records[binding.import_record_index].resolved != target.symbol.module or
            !binding.symbol.eql(target.symbol.toRef())) return false;
        const provider_idx = target.symbol.module.toU32();
        if (provider_idx >= module_stmt_infos.len or module_stmt_infos[provider_idx] == null) {
            try self.markAndSeedAllStmts(provider_idx, queue, module_stmt_infos, reachable_stmts);
            return true;
        }
        const infos = module_stmt_infos[provider_idx].?;
        if (infos.declaredStmtBySymbol(@backingInt(target.symbol.inner)) == null) {
            try self.markAndSeedAllStmts(provider_idx, queue, module_stmt_infos, reachable_stmts);
            return true;
        }
        if (target.role == .tdz_helper or target.role == .keep_names_helper) {
            const builtin = (if (target.role == .tdz_helper) self.graph.lexical_tdz_builtin else self.graph.legacy_name_builtin) orelse return false;
            if (builtin.export_index >= provider.export_bindings.len) return false;
            try self.markExportUsed(provider_idx, provider.export_bindings[builtin.export_index].exported_name);
        }
        self.included.set(provider_idx);
        try self.seedSideEffectStmts(provider_idx, infos, queue, reachable_stmts);
        try self.enqueueSymbolLiveStatements(provider_idx, infos, @backingInt(target.symbol.inner), reachable_stmts, queue);
        return true;
    }

    fn seedExactNamespaceExportValue(
        self: *TreeShaker,
        importer_idx: u32,
        ib_idx: usize,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!bool {
        const importer = self.graph.getModule(ModuleIndex.fromUsize(@intCast(importer_idx))) orelse return false;
        if (ib_idx >= importer.import_bindings.len) return false;
        const binding = importer.import_bindings[ib_idx];
        const target = binding.callsite_target orelse return false;
        if (target.role != .namespace_export_value or target.owner == .unassigned or
            binding.kind != .named or binding.import_record_index >= importer.import_records.len) return false;
        const record = importer.import_records[binding.import_record_index];
        if (record.resolved != target.symbol.module) return false;
        const plan = self.graph.self_namespace_holders.get(importer_idx) orelse return false;
        if (plan.foreign_target == null or !std.meta.eql(plan.foreign_target.?, target)) return false;
        @import("../emission/runtime/self_namespace_ast.zig").validate(self.graph, importer) catch return false;
        @import("../emission/runtime/runtime_callsite_targets.zig").validateTargetRole(self.graph, target) catch return false;

        const provider = self.graph.getModule(target.symbol.module) orelse return false;
        const semantic = provider.semantic orelse return false;
        if (semantic.owner_token != target.owner) return false;
        const witness = @import("../symbol/namespace_export_witness.zig").resolveSymbol(provider, @backingInt(target.symbol.inner)) orelse return false;
        if (!std.mem.eql(u8, witness.exported_name, binding.imported_name)) return false;
        const provider_idx = @backingInt(target.symbol.module);
        if (provider_idx >= module_stmt_infos.len or module_stmt_infos[provider_idx] == null) {
            try self.markAndSeedAllStmts(provider_idx, queue, module_stmt_infos, reachable_stmts);
            return true;
        }
        const infos = module_stmt_infos[provider_idx].?;
        if (infos.declaredStmtBySymbol(@backingInt(target.symbol.inner)) == null) {
            try self.markAndSeedAllStmts(provider_idx, queue, module_stmt_infos, reachable_stmts);
            return true;
        }
        if (!try self.markSeedExportVisited(provider_idx, witness.exported_name)) return true;
        try self.markExportUsed(provider_idx, witness.exported_name);
        self.included.set(provider_idx);
        try self.seedSideEffectStmts(provider_idx, infos, queue, reachable_stmts);
        try self.enqueueSymbolLiveStatements(provider_idx, infos, @backingInt(target.symbol.inner), reachable_stmts, queue);
        return true;
    }

    fn followImport(
        self: *TreeShaker,
        mod_idx: u32,
        slot: *ImportSlot,
        /// 이 import 참조가 발생한 dispatch stmt 인덱스. null이면 gating 적용 안 함
        /// (기존 전체 seed 동작 유지 — dynamic seed 경로 등에서 사용).
        dispatch_stmt: ?u32,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        var follow_scope = profile.begin(.shake_fixpoint_bfs_follow_import);
        defer follow_scope.end();

        if (slot.exported != ImportSlot.unnamed) {
            if (!self.followed_exports.isSet(slot.exported)) {
                const name = self.getModule(slot.target).?.export_bindings[slot.exported - self.export_starts[slot.target]].exported_name;
                try self.seedExport(slot.target, name, queue, module_stmt_infos, reachable_stmts);
                if (!self.included.isSet(slot.target) or !self.isExportUsed(slot.target, name)) return;
                self.followed_exports.set(slot.exported);
            }
            slot.state = .followed;
            return;
        }

        const m = self.getModule(mod_idx) orelse return;
        const ib_idx = slot.row;
        if (ib_idx >= m.import_bindings.len) return;
        const ib = m.import_bindings[ib_idx];
        if (ib.import_record_index >= m.import_records.len) return;
        const rec = m.import_records[ib.import_record_index];
        if (rec.resolved.isNone()) return;
        const target = @backingInt(rec.resolved);
        const target_module_for_import = self.graph.getModule(rec.resolved) orelse return;

        if (ib.callsite_target != null) {
            if (try self.seedExactLexicalInitialization(mod_idx, @intCast(ib_idx), queue, module_stmt_infos, reachable_stmts)) return;
            if (try self.seedExactNamespaceExportValue(mod_idx, @intCast(ib_idx), queue, module_stmt_infos, reachable_stmts)) return;
        }

        if (ib.kind == .namespace) {
            if (target_module_for_import.wrap_kind == .cjs) {
                try self.markAndSeedAllStmts(@intCast(target), queue, module_stmt_infos, reachable_stmts);
                return;
            }
            if (if (ib.passesNamespace(dispatch_stmt)) null else ib.namespace_used_properties) |props| {
                for (props, 0..) |prop_name, pi| {
                    // per-prop stmt 정보와 dispatch_stmt가 모두 있을 때만 gating 적용.
                    // 어느 한쪽이라도 없으면 기존 전체 seed로 fallback.
                    if (dispatch_stmt) |ds| gate: {
                        const prop_stmts = ib.namespace_used_property_stmts orelse break :gate;
                        if (pi >= prop_stmts.len) break :gate;
                        if (!containsU32(prop_stmts[pi], ds)) continue;
                    }
                    try self.seedExport(target, prop_name, queue, module_stmt_infos, reachable_stmts);
                }
            } else {
                try self.markAllExportsUsed(@intCast(target));
                self.included.set(target);
                try self.seedAllStmts(@intCast(target), queue, module_stmt_infos, reachable_stmts);
            }
            return;
        }

        if (target_module_for_import.wrap_kind == .cjs and ib.kind == .default) {
            if (ib.passesNamespace(dispatch_stmt)) return self.markAndSeedAllStmts(@intCast(target), queue, module_stmt_infos, reachable_stmts);
            if (!target_module_for_import.has_esmodule_marker and ib.namespace_used_properties != null) {
                const props = ib.namespace_used_properties.?;
                if (props.len > 0) {
                    for (props, 0..) |prop_name, pi| {
                        if (dispatch_stmt) |ds| gate: {
                            const prop_stmts = ib.namespace_used_property_stmts orelse break :gate;
                            if (pi >= prop_stmts.len) break :gate;
                            if (!containsU32(prop_stmts[pi], ds)) continue;
                        }
                        try self.seedCjsExportOrAll(@intCast(target), prop_name, queue, module_stmt_infos, reachable_stmts);
                    }
                    return;
                }
            }
            try self.seedCjsExportOrAll(@intCast(target), "default", queue, module_stmt_infos, reachable_stmts);
            return;
        }

        if (target_module_for_import.wrap_kind == .cjs and ib.kind == .named) {
            try self.seedCjsExportOrAll(@intCast(target), ib.imported_name, queue, module_stmt_infos, reachable_stmts);
            return;
        }

        if (try self.seedNamespaceMembers(@intCast(target), ib, dispatch_stmt, queue, module_stmt_infos, reachable_stmts)) return;

        try self.seedExport(target, ib.imported_name, queue, module_stmt_infos, reachable_stmts);

        // For an ordinary ESM read, seedExport has already marked the canonical
        // name and included its provider. Confirm the direct edge too. Property
        // reads can differ by statement, and CommonJS, namespaces and generated
        // callsites have extra work, so they never use this shortcut.
        if (ib.callsite_target == null and ib.namespace_used_properties == null and
            self.included.isSet(target) and self.isExportUsed(@intCast(target), ib.imported_name))
            slot.state = .followed;
    }

    /// Index the installed edges after constant folding. At the same time,
    /// determine which calls pass the CommonJS exports object as a receiver.
    fn indexModuleEdges(self: *TreeShaker) void {
        const ofExport = @import("../graph/export_reads_this.zig").ofCommonJsExport;
        for (0..self.graph.moduleCount()) |i| {
            const importer = self.getModule(@intCast(i)) orelse continue;
            const state = &self.fixpoint[i];
            for (importer.import_records) |record| {
                if (record.kind != .require) continue;
                state.has_require = true;
                break;
            }
            for (importer.export_bindings) |binding| {
                if (binding.kind.isAnyReExport()) state.has_re_export = true;
                if (binding.kind == .re_export_namespace) {
                    state.has_namespace_export = true;
                    break;
                }
            }
            for (importer.import_bindings) |ib| {
                if (ib.kind == .namespace) state.has_namespace_import = true;
                if (ib.kind != .default or ib.namespace_called.len == 0) continue;
                const source = self.graph.getModule(resolvedRecord(importer, ib.import_record_index) orelse continue) orelse continue;
                if (source.wrap_kind != .cjs) continue;
                const infos = if (self.module_stmt_infos[source.index.toU32()]) |*value| value else continue;
                for (ib.namespace_called, ib.namespace_receivers) |name, *receives| receives.* = ofExport(self.graph, source, infos, name) == .yes;
            }
        }
    }

    /// The statements of a file that are needed so far, null when all may be. Wrapped and preserved files
    /// write statements that nothing needs as well.
    fn reachableOf(self: *const TreeShaker, module_index: u32) ?*const std.DynamicBitSet {
        if (module_index >= self.reachable_stmts.len or self.graph.preserve_modules) return null;
        const module = self.getModule(module_index) orelse return null;
        if (module.wrap_kind != .none) return null;
        return if (self.reachable_stmts[module_index]) |*statements| statements else null;
    }

    /// `import { ns } from "./a.js"` 의 ns 를 다른 파일이 이름공간으로 내보내고(`export * as ns`, `import * as ns;
    /// export { ns }`) 여기서 멤버만 읽으면, `statement` 가 읽는 멤버만 시드한다. 그런 import 가 아니면 false.
    fn seedNamespaceMembers(
        self: *TreeShaker,
        target: u32,
        ib: @import("../symbol/binding_scanner.zig").ImportBinding,
        statement: ?u32,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!bool {
        if (ib.kind == .namespace) return false;
        const members = ib.usedNames() orelse return false;
        const canonical = self.links.resolveExportChain(@fromBackingInt(target), ib.imported_name, 0) orelse return false;
        const source = @import("../chunk/chunk.zig").nsReExportTarget(self.graph, canonical.module_index, canonical.export_name) orelse return false;
        self.included.set(source.toU32());
        try self.runOnTheWay(target, ib.imported_name, .{ .module = canonical.module_index.toU32(), .name = canonical.export_name }, queue, module_stmt_infos, reachable_stmts);
        for (members, 0..) |member, i| {
            if (statement) |reader| if (ib.namespace_used_property_stmts) |readers| if (i < readers.len and !containsU32(readers[i], reader)) continue;
            try self.seedExport(source.toU32(), member, queue, module_stmt_infos, reachable_stmts);
        }
        // 이름공간을 내보내는 파일들도 쓰인다. includeReExportSources 의 tryMarkReExportNsSubset 이 이 표시를 읽는다.
        try self.markExportUsed(target, ib.imported_name);
        const exporter = canonical.module_index.toU32();
        if (exporter != target) {
            try self.markExportUsed(exporter, canonical.export_name);
            self.included.set(exporter);
        }
        return true;
    }

    fn seedDirectLocalExport(
        self: *TreeShaker,
        target_mod: usize,
        imported_name: []const u8,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!bool {
        const target_u32: u32 = @intCast(target_mod);
        const target_idx: types.ModuleIndex = @fromBackingInt(@intCast(target_u32));
        const target_module = self.graph.getModule(target_idx) orelse return false;
        if (target_module.wrap_kind == .cjs) return false;
        // Import-backed local exports (`import { x }; export { x }`, namespace barrels)
        // still need resolveExportChain's fallback semantics.
        if (target_module.import_records.len != 0 or target_module.import_bindings.len != 0) return false;

        const binding = target_module.findExportBinding(imported_name) orelse return false;
        if (binding.kind != .local) return false;

        const target_infos = if (target_mod < module_stmt_infos.len)
            (module_stmt_infos[target_mod] orelse return false)
        else
            return false;

        const local_name = target_module.exportBindingLocalName(binding.*);
        const target_sem = target_module.semantic orelse return false;
        const direct_sym: u32 = switch (binding.symbol) {
            .semantic => |sym| blk: {
                if (sym.module != target_idx or sym.symbol.isNone()) return false;
                const sym_idx = @backingInt(sym.symbol);
                if (sym_idx >= target_sem.symbols.items.len) return false;
                break :blk sym_idx;
            },
            .alias => blk: {
                if (target_sem.scope_maps.len == 0) {
                    try self.markAndSeedAllStmts(target_u32, queue, module_stmt_infos, reachable_stmts);
                    return true;
                }
                const mapped_sym = target_sem.scope_maps[0].get(local_name) orelse {
                    try self.markAndSeedAllStmts(target_u32, queue, module_stmt_infos, reachable_stmts);
                    return true;
                };
                self.links.validateMetadataScopeMapOwnerIdentity(target_module, &target_sem, local_name, 0, mapped_sym) catch {
                    try self.markAndSeedAllStmts(target_u32, queue, module_stmt_infos, reachable_stmts);
                    return true;
                };
                break :blk @intCast(mapped_sym);
            },
        };

        var direct_scope = profile.begin(.shake_fixpoint_bfs_seed_export_direct);
        defer direct_scope.end();

        {
            var mark_scope = profile.begin(.shake_fixpoint_bfs_seed_export_mark);
            defer mark_scope.end();

            try self.markExportUsed(target_u32, binding.exported_name);
            self.included.set(target_mod);
        }

        {
            var enqueue_scope = profile.begin(.shake_fixpoint_bfs_seed_export_enqueue_symbol);
            defer enqueue_scope.end();

            try self.seedSideEffectStmts(target_u32, target_infos, queue, reachable_stmts);
            try self.enqueueExportStatements(target_u32, target_infos, binding.exported_name, direct_sym, reachable_stmts, queue);
        }

        return true;
    }

    fn exportSeedSemanticIndex(
        self: *const TreeShaker,
        module: *const Module,
        semantic: *const module_mod.ModuleSemanticData,
        canonical: @import("../analysis/analysis_links.zig").SymbolRef,
        binding: ?*const ExportBinding,
        cached_local: ?[]const u8,
    ) ?u32 {
        if (binding) |row| {
            if (module.exportBindingSemanticIndex(row.*)) |index| return index;
        }
        if (semantic.scope_maps.len == 0) return null;
        const local_name = cached_local orelse self.links.getExportLocalName(canonical.module_index.toU32(), canonical.export_name) orelse canonical.export_name;
        const mapped_index = semantic.scope_maps[0].get(local_name) orelse return null;
        self.links.validateMetadataScopeMapOwnerIdentity(module, semantic, local_name, 0, mapped_index) catch return null;
        return @intCast(mapped_index);
    }

    const ExportStep = struct { module: u32, name: []const u8 };

    /// A re-export chain can pass through a module that says `export default
    /// imported`. That statement reads the import while its module runs, so the
    /// module is evaluated and needs its own statements and their dependencies,
    /// unlike a barrel that only forwards the name. Returns the first such export
    /// after `start`, or null when the rest of the chain only forwards.
    fn nextEvaluatedExport(self: *TreeShaker, start: u32, name: []const u8, canonical: ExportStep) ?ExportStep {
        var step: ExportStep = .{ .module = start, .name = name };
        for (0..self.graph.moduleCount()) |_| {
            step = self.nextExportStep(step, canonical) orelse return null;
            if (step.module == canonical.module) return null;
            const module = self.getModule(step.module) orelse return null;
            const binding = module.findExportBinding(step.name) orelse continue;
            if (binding.kind == .local) return step;
        }
        return null;
    }

    fn nextExportStep(self: *TreeShaker, step: ExportStep, canonical: ExportStep) ?ExportStep {
        const module = self.getModule(step.module) orelse return null;
        const binding = module.findExportBinding(step.name) orelse {
            for (module.export_bindings) |star| {
                if (star.kind != .re_export_star) continue;
                const source = resolvedRecord(module, star.import_record_index) orelse continue;
                const found = self.links.resolveExportChain(source, step.name, 0) orelse continue;
                if (found.module_index.toU32() == canonical.module and std.mem.eql(u8, found.export_name, canonical.name))
                    return .{ .module = source.toU32(), .name = step.name };
            }
            return null;
        };
        switch (binding.kind) {
            .re_export => {
                const source = resolvedRecord(module, binding.import_record_index) orelse return null;
                return .{ .module = source.toU32(), .name = binding.local_name };
            },
            .local => for (module.import_bindings) |imported| {
                if (imported.kind == .namespace or
                    !@import("../symbol/canonical_export.zig").sameImportedSourceLocal(module, binding.*, imported)) continue;
                const source = resolvedRecord(module, imported.import_record_index) orelse return null;
                return .{ .module = source.toU32(), .name = imported.imported_name };
            },
            else => {},
        }
        return null;
    }

    /// The files through which a name comes run some of their statements, also when nothing else is
    /// needed of them (passed_files.zig).
    fn runOnTheWay(
        self: *TreeShaker,
        module: u32,
        name: []const u8,
        canonical: ExportStep,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        if (@import("../symbol/namespace_path.zig").split(name)) |path| {
            const holder = self.links.resolveExportChain(@fromBackingInt(module), path.object, 0) orelse return;
            try self.runOnTheWay(module, path.object, .{ .module = holder.module_index.toU32(), .name = holder.export_name }, queue, module_stmt_infos, reachable_stmts);
            const object = @import("../chunk/chunk.zig").nsReExportTarget(self.graph, holder.module_index, holder.export_name) orelse return;
            return self.runOnTheWay(object.toU32(), path.member, canonical, queue, module_stmt_infos, reachable_stmts);
        }
        var step: ExportStep = .{ .module = module, .name = name };
        for (0..self.graph.moduleCount()) |_| {
            const file = self.getModule(step.module) orelse return;
            if (!self.passed_files.?.isSet(step.module) and self.canStayOut(file, step.module) and
                self.forwardsBinding(file, file.findExportBinding(step.name)))
            {
                self.passed_files.?.set(step.module);
                const infos = module_stmt_infos[step.module] orelse return;
                for (infos.stmts, 0..) |statement, i| {
                    if (!statement.has_side_effects or !@import("passed_files.zig").runs(file, @fromBackingInt(statement.node_idx))) continue;
                    if (reachable_stmts[step.module] == null)
                        reachable_stmts[step.module] = try std.DynamicBitSet.initEmpty(self.allocator, infos.stmts.len);
                    // The name itself is not needed here: it can stand for a namespace of which one member is read.
                    self.included.set(step.module);
                    if (step.module < self.has_direct_used_export.len) self.has_direct_used_export[step.module] = true;
                    try self.enqueue(step.module, @intCast(i), reachable_stmts, queue);
                }
            }
            if (step.module == canonical.module) return;
            step = self.nextExportStep(step, canonical) orelse return;
        }
    }

    fn resolvedRecord(module: *const Module, record: ?u32) ?types.ModuleIndex {
        const index = record orelse return null;
        if (index >= module.import_records.len or module.import_records[index].resolved.isNone()) return null;
        return module.import_records[index].resolved;
    }

    /// canonical export의 선언 statement를 BFS 큐에 추가.
    fn seedExport(
        self: *TreeShaker,
        target_mod: usize,
        imported_name: []const u8,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        if (!try self.markSeedExportVisited(@intCast(target_mod), imported_name)) return;

        var seed_scope = profile.begin(.shake_fixpoint_bfs_seed_export);
        defer seed_scope.end();

        if (try self.seedDirectLocalExport(target_mod, imported_name, queue, module_stmt_infos, reachable_stmts)) return;

        const mod_count = self.graph.moduleCount();
        const canonical = blk: {
            var resolve_scope = profile.begin(.shake_fixpoint_bfs_seed_export_resolve);
            defer resolve_scope.end();
            // #3664 P2: synthetic_named_exports 는 resolveExportChain 이 canonical(target export, 보통
            // default)로 직접 해석하므로 별도 분기 없이 그 export(및 객체 모듈)가 여기서 seed 되어
            // tree-shaking 생존한다. codegen 의 `_default.foo` 가 dead `_default` 를 참조하지 않도록.
            break :blk self.links.resolveExportChain(@fromBackingInt(@intCast(@as(u32, @intCast(target_mod)))), imported_name, 0) orelse return;
        };
        const canon_mod = canonical.module_index.toU32();
        const canon_m = self.graph.getModule(canonical.module_index) orelse return;
        try self.runOnTheWay(@intCast(target_mod), imported_name, .{ .module = canon_mod, .name = canonical.export_name }, queue, module_stmt_infos, reachable_stmts);

        {
            var mark_scope = profile.begin(.shake_fixpoint_bfs_seed_export_mark);
            defer mark_scope.end();

            try self.markExportUsed(canon_mod, canonical.export_name);
            self.included.set(canon_mod);
        }

        if (canon_m.wrap_kind == .cjs) {
            var cjs_scope = profile.begin(.shake_fixpoint_bfs_seed_export_cjs);
            defer cjs_scope.end();

            if (canon_mod != target_mod) {
                // The runtime helpers depend on what is read through this module.
                try self.markExportUsed(@intCast(target_mod), imported_name);
                try self.markAndSeedAllStmts(canon_mod, queue, module_stmt_infos, reachable_stmts);
                return;
            }
            const target_infos = module_stmt_infos[canon_mod] orelse {
                try self.markAndSeedAllStmts(canon_mod, queue, module_stmt_infos, reachable_stmts);
                return;
            };
            try self.seedSideEffectStmts(canon_mod, target_infos, queue, reachable_stmts);
            const fact = target_infos.cjsExportFactByName(canonical.export_name) orelse {
                if (try self.seedCjsExportFactsByName(canon_mod, target_infos, canonical.export_name, queue, reachable_stmts)) {
                    return;
                }
                try self.markAndSeedAllStmts(canon_mod, queue, module_stmt_infos, reachable_stmts);
                return;
            };
            try self.seedCjsExportFact(canon_mod, target_infos, fact, queue, reachable_stmts);
            try self.seedCjsEsModuleMarkerForDefault(canon_mod, target_infos, canonical.export_name, queue, reachable_stmts);
            return;
        }

        // namespace barrel re-export: canonical이 namespace import를 가리키면
        // 소스 모듈의 모든 export를 시드해야 함 (import * as z; export { z } 패턴)
        var cached_canon_local: ?[]const u8 = null;
        if (self.fixpoint[canon_mod].has_namespace_import) {
            var namespace_scope = profile.begin(.shake_fixpoint_bfs_seed_export_namespace_scan);
            defer namespace_scope.end();

            const canon_local = self.links.getExportLocalName(@intCast(canon_mod), canonical.export_name) orelse canonical.export_name;
            cached_canon_local = canon_local;
            for (canon_m.import_bindings) |cib| {
                if (cib.kind == .namespace and std.mem.eql(u8, cib.local_name, canon_local)) {
                    if (cib.import_record_index < canon_m.import_records.len) {
                        const ns_src_idx = canon_m.import_records[cib.import_record_index].resolved;
                        if (self.graph.getModule(ns_src_idx) != null) {
                            const ns_src = @backingInt(ns_src_idx);
                            try self.markAllExportsUsed(@intCast(ns_src));
                            self.included.set(ns_src);
                            try self.seedAllStmts(@intCast(ns_src), queue, module_stmt_infos, reachable_stmts);
                        }
                    }
                    break;
                }
            }
        }

        // `export * as z from "src"` (re_export_namespace): namespace 소스는
        // export_binding.import_record 에 있어 위 import_bindings 스캔이 못
        // 잡는다. 중첩 체인(`export {z} from "./mid"` → mid `export * as z
        // from "./inner"`)에서 canonical=(mid,"z") 로 풀리면 src(inner)가
        // 통째 tree-shaken → `var z_ns={}` 미바인딩 (#3368). followImport
        // 와 동일하게 캐시된 exported_name→source 맵으로 O(1) 조회.
        if (try self.ensureReExportNamespaceSourceMap(canon_mod)) |ns_map| {
            if (ns_map.get(canonical.export_name)) |ns_src|
                try self.markAndSeedAllStmts(ns_src, queue, module_stmt_infos, reachable_stmts);
        }

        if (canon_mod != target_mod and target_mod < mod_count) {
            var intermediate_scope = profile.begin(.shake_fixpoint_bfs_seed_export_intermediate);
            defer intermediate_scope.end();

            try self.markExportUsed(@intCast(target_mod), imported_name);
            self.included.set(target_mod);
            if (module_stmt_infos[target_mod]) |mid_infos| if (!self.onlyPassesOn(@intCast(target_mod), imported_name)) {
                try self.seedSideEffectStmts(@intCast(target_mod), mid_infos, queue, reachable_stmts);
            };
            if (self.nextEvaluatedExport(@intCast(target_mod), imported_name, .{ .module = canon_mod, .name = canonical.export_name })) |step|
                try self.seedExport(step.module, step.name, queue, module_stmt_infos, reachable_stmts);
            // 중간 모듈의 export 선언 statement도 reachable로 마킹
            const mid_module = self.getModule(@intCast(target_mod)).?;
            if (mid_module.semantic) |mid_sem| {
                if (mid_sem.scope_maps.len > 0) {
                    const mid_local = self.links.getExportLocalName(@intCast(target_mod), imported_name) orelse imported_name;
                    mid_owner_check: {
                        if (mid_sem.scope_maps[0].get(mid_local)) |mid_sym| {
                            self.links.validateMetadataScopeMapOwnerIdentity(mid_module, &mid_sem, mid_local, 0, mid_sym) catch {
                                try self.markAndSeedAllStmts(@intCast(target_mod), queue, module_stmt_infos, reachable_stmts);
                                break :mid_owner_check;
                            };
                            if (module_stmt_infos[target_mod]) |mid_infos| {
                                try self.enqueueExportStatements(@intCast(target_mod), mid_infos, imported_name, @intCast(mid_sym), reachable_stmts, queue);
                            } else {
                                try self.markAndSeedAllStmts(@intCast(target_mod), queue, module_stmt_infos, reachable_stmts);
                            }
                        }
                    }
                }
            }
        }

        // `export * as ns` 는 변수가 없다. ns 의 모듈은 위에서 표시했고, 이 파일에서는 실행되는 문장만 필요하다.
        // The same first matching export decides forwarding, namespace
        // handling and symbol identity. A valid SID needs no local spelling.
        const canon_binding = canon_m.findExportBinding(canonical.export_name);
        const passed_on = self.needsReason(canon_m, canon_mod) and self.forwardsBinding(canon_m, canon_binding);
        if (canon_binding) |binding| if (binding.kind == .re_export_namespace) {
            if (passed_on) return;
            if (module_stmt_infos[canon_mod]) |infos|
                try self.seedSideEffectStmts(@intCast(canon_mod), infos, queue, reachable_stmts)
            else
                try self.seedOpaqueModule(@intCast(canon_mod), queue, module_stmt_infos, reachable_stmts);
            return;
        };

        const target_module = canon_m;
        var semantic_scope = profile.begin(.shake_fixpoint_bfs_seed_export_semantic_lookup);
        const target_sem = target_module.semantic orelse {
            semantic_scope.end();
            var opaque_scope = profile.begin(.shake_fixpoint_bfs_seed_export_opaque);
            defer opaque_scope.end();
            try self.seedOpaqueModule(@intCast(canon_mod), queue, module_stmt_infos, reachable_stmts);
            return;
        };
        const sym_idx = self.exportSeedSemanticIndex(target_module, &target_sem, canonical, canon_binding, cached_canon_local) orelse {
            semantic_scope.end();
            try self.markAndSeedAllStmts(@intCast(canon_mod), queue, module_stmt_infos, reachable_stmts);
            return;
        };
        const target_infos = module_stmt_infos[canon_mod] orelse {
            semantic_scope.end();
            var opaque_scope = profile.begin(.shake_fixpoint_bfs_seed_export_opaque);
            defer opaque_scope.end();
            try self.seedOpaqueModule(@intCast(canon_mod), queue, module_stmt_infos, reachable_stmts);
            return;
        };
        semantic_scope.end();

        {
            var enqueue_scope = profile.begin(.shake_fixpoint_bfs_seed_export_enqueue_symbol);
            defer enqueue_scope.end();

            // A live ESM export means this module is evaluated. `sideEffects:false`
            // can drop unused modules, but it must not remove observable
            // top-level initialization inside an evaluated module.
            if (!passed_on) try self.seedSideEffectStmts(@intCast(canon_mod), target_infos, queue, reachable_stmts);
            try self.enqueueExportStatements(@intCast(canon_mod), target_infos, canonical.export_name, @intCast(sym_idx), reachable_stmts, queue);
        }

        // Symbol-attached side-effect statements are also lazily seeded by enqueue().
    }

    fn seedCjsExportOrAll(
        self: *TreeShaker,
        mod_idx: u32,
        export_name: []const u8,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        try self.markExportUsed(mod_idx, export_name);
        self.included.set(mod_idx);
        // Without the marker the default is `module.exports`, even if that has a `default`.
        if (std.mem.eql(u8, export_name, "default")) if (self.getModule(mod_idx)) |m| if (!m.has_esmodule_marker)
            return self.markAndSeedAllStmts(mod_idx, queue, module_stmt_infos, reachable_stmts);
        const infos = if (mod_idx < module_stmt_infos.len) module_stmt_infos[mod_idx] else null;
        const target_infos = infos orelse {
            try self.markAndSeedAllStmts(mod_idx, queue, module_stmt_infos, reachable_stmts);
            return;
        };
        try self.seedSideEffectStmts(mod_idx, target_infos, queue, reachable_stmts);
        const fact = target_infos.cjsExportFactByName(export_name) orelse {
            if (try self.seedNodeBufferModuleObjectExport(mod_idx, export_name, target_infos, queue, reachable_stmts)) {
                return;
            }
            if (try self.seedCjsModuleExportsRequireProxy(mod_idx, export_name, target_infos, queue, module_stmt_infos, reachable_stmts)) {
                return;
            }
            if (try self.seedCjsExportFactsByName(mod_idx, target_infos, export_name, queue, reachable_stmts)) {
                return;
            }
            try self.markAndSeedAllStmts(mod_idx, queue, module_stmt_infos, reachable_stmts);
            return;
        };
        try self.seedCjsExportFact(mod_idx, target_infos, fact, queue, reachable_stmts);
        try self.seedCjsEsModuleMarkerForDefault(mod_idx, target_infos, export_name, queue, reachable_stmts);
    }

    fn seedNodeBufferModuleObjectExport(
        self: *TreeShaker,
        mod_idx: u32,
        export_name: []const u8,
        infos: StmtInfos,
        queue: *std.ArrayListUnmanaged(BfsItem),
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!bool {
        if (self.graph.resolve_cache.platform != .node) return false;
        if (!std.mem.eql(u8, export_name, "Buffer")) return false;
        const m = self.getModule(mod_idx) orelse return false;
        const ast = &(m.ast orelse return false);

        var buffer_names: std.StringHashMapUnmanaged(void) = .empty;
        defer buffer_names.deinit(self.allocator);
        cjs_patterns.collectNodeBufferModuleObjectNames(self.allocator, ast, &buffer_names) catch return false;
        if (buffer_names.count() == 0) return false;

        var buffer_ctor_names: std.StringHashMapUnmanaged(void) = .empty;
        defer buffer_ctor_names.deinit(self.allocator);
        cjs_patterns.collectNodeBufferCtorNames(self.allocator, ast, &buffer_names, &buffer_ctor_names) catch return false;

        for (infos.stmts, 0..) |stmt, si| {
            const stmt_ni: usize = stmt.node_idx;
            if (stmt_ni >= ast.nodes.items.len) continue;
            const dynamic_root = if (m.semantic) |sem| sem.scopes.len > 0 and sem.scopes[0].blocksMangling() else false;
            // Static retained if/block exports require the producer's exact
            // module/SID fact. Only dynamic roots use the legacy folded-shape
            // consumer: their declarations and writers are all BFS seeds.
            const legacy_shape_allowed = ast.nodes.items[stmt_ni].tag == .expression_statement or dynamic_root;
            if (!legacy_shape_allowed or !cjs_patterns.isModuleExportsAssignedNodeBufferObject(
                ast,
                @fromBackingInt(@intCast(stmt_ni)),
                &buffer_names,
                &buffer_ctor_names,
            )) {
                const key = (@as(u64, mod_idx) << 32) | @as(u64, @intCast(stmt_ni));
                const fact = self.node_buffer_folded_exports.get(key) orelse continue;
                if (!cjs_patterns.foldedNodeBufferExportIsCurrent(m, ast, @fromBackingInt(@as(u32, @intCast(stmt_ni))), fact)) continue;
            }
            if (reachable_stmts[mod_idx] == null) {
                reachable_stmts[mod_idx] = try std.DynamicBitSet.initEmpty(self.allocator, infos.stmts.len);
            }
            try self.enqueue(mod_idx, @intCast(si), reachable_stmts, queue);
            return true;
        }
        return false;
    }

    fn seedCjsModuleExportsRequireProxy(
        self: *TreeShaker,
        mod_idx: u32,
        export_name: []const u8,
        infos: StmtInfos,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!bool {
        const m = self.getModule(mod_idx) orelse return false;
        const ast = &(m.ast orelse return false);

        for (infos.stmts, 0..) |stmt, si| {
            const stmt_ni: usize = stmt.node_idx;
            if (stmt_ni >= ast.nodes.items.len) continue;
            const target = cjs_patterns.moduleExportsRequireTargetAt(m, ast, @fromBackingInt(@intCast(stmt_ni))) orelse continue;
            const target_idx: u32 = @backingInt(target);
            if (target_idx == mod_idx) continue;

            if (reachable_stmts[mod_idx] == null) {
                reachable_stmts[mod_idx] = try std.DynamicBitSet.initEmpty(self.allocator, infos.stmts.len);
            }
            try self.enqueue(mod_idx, @intCast(si), reachable_stmts, queue);
            try self.seedCjsExportOrAll(target_idx, export_name, queue, module_stmt_infos, reachable_stmts);
            return true;
        }
        return false;
    }

    fn seedCjsExportFactsByName(
        self: *TreeShaker,
        mod_idx: u32,
        infos: StmtInfos,
        export_name: []const u8,
        queue: *std.ArrayListUnmanaged(BfsItem),
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!bool {
        var found = false;
        for (infos.cjs_export_facts) |fact| {
            if (!std.mem.eql(u8, fact.export_name, export_name)) continue;
            found = true;
            try self.seedCjsExportFact(mod_idx, infos, fact, queue, reachable_stmts);
        }
        return found;
    }

    fn seedCjsEsModuleMarkerForDefault(
        self: *TreeShaker,
        mod_idx: u32,
        infos: StmtInfos,
        export_name: []const u8,
        queue: *std.ArrayListUnmanaged(BfsItem),
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        if (!std.mem.eql(u8, export_name, "default")) return;
        _ = try self.seedCjsExportFactsByName(mod_idx, infos, "__esModule", queue, reachable_stmts);
    }

    fn seedAllCjsExportFacts(
        self: *TreeShaker,
        mod_idx: u32,
        infos: StmtInfos,
        queue: *std.ArrayListUnmanaged(BfsItem),
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        for (infos.cjs_export_facts) |fact| {
            if (!fact.is_safe_to_prune and fact.statement_index < infos.stmts.len) {
                if (reachable_stmts[mod_idx] == null) {
                    reachable_stmts[mod_idx] = try std.DynamicBitSet.initEmpty(self.allocator, infos.stmts.len);
                }
                try self.enqueue(mod_idx, fact.statement_index, reachable_stmts, queue);
                continue;
            }
            try self.seedCjsExportFact(mod_idx, infos, fact, queue, reachable_stmts);
        }
    }

    fn seedCjsExportFact(
        self: *TreeShaker,
        mod_idx: u32,
        infos: StmtInfos,
        fact: stmt_info_mod.CjsExportFact,
        queue: *std.ArrayListUnmanaged(BfsItem),
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        if (reachable_stmts[mod_idx] == null) {
            reachable_stmts[mod_idx] = try std.DynamicBitSet.initEmpty(self.allocator, infos.stmts.len);
        }

        if (fact.kind.seedsWholeStatement()) {
            try self.enqueue(mod_idx, fact.statement_index, reachable_stmts, queue);
            return;
        }

        if (fact.statement_index < infos.stmts.len) {
            _ = self.markStatementReachable(mod_idx, fact.statement_index, reachable_stmts);
        }

        try self.seedCjsExportFactSymbol(mod_idx, infos, fact.helper_symbol, queue, reachable_stmts);
        try self.seedCjsExportFactSymbol(mod_idx, infos, fact.target_symbol, queue, reachable_stmts);
        try self.seedCjsExportFactSymbol(mod_idx, infos, fact.rhs_symbol, queue, reachable_stmts);
    }

    fn seedCjsExportFactSymbol(
        self: *TreeShaker,
        mod_idx: u32,
        infos: StmtInfos,
        maybe_sym: ?u32,
        queue: *std.ArrayListUnmanaged(BfsItem),
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        const sym = maybe_sym orelse return;
        if (infos.declaredStmtBySymbol(sym)) |dep_stmt| {
            try self.enqueue(mod_idx, dep_stmt, reachable_stmts, queue);
        }
        try self.enqueueWriters(mod_idx, sym, infos.writerStmts(sym), reachable_stmts, queue);
    }

    /// StmtInfo 없는 모듈 (entry, CJS 등)의 import를 BFS로 전파.
    fn seedOpaqueModule(
        self: *TreeShaker,
        mod_idx: u32,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        const m = self.getModule(mod_idx) orelse return;
        if (self.opaque_visited) |ov| {
            if (ov.isSet(mod_idx)) return;
        }
        if (self.opaque_visited) |*ov| ov.set(mod_idx);

        for (m.import_bindings, 0..) |ib, ib_idx| {
            // StmtInfo/reachability가 있으면 dead statement의 import는 배제.
            // 없으면(wrapped 등) 보수적으로 모두 시드 — 모듈 전체 포함되는 경로.
            if (mod_idx < self.reachable_stmts.len and self.reachable_stmts[mod_idx] != null) {
                if (!self.isImportBindingLive(mod_idx, ib)) continue;
            } else if (self.isUnusedHelper(m, ib)) continue;
            if (ib.kind == .namespace and self.canSkipCompletedForeignNamespace(mod_idx, ib_idx)) continue;
            if (ib.import_record_index >= m.import_records.len) continue;
            const rec = m.import_records[ib.import_record_index];
            if (rec.resolved.isNone()) continue;
            const target = @backingInt(rec.resolved);
            const target_module = self.graph.getModule(rec.resolved) orelse continue;

            if (try self.seedExactLexicalInitialization(mod_idx, ib_idx, queue, module_stmt_infos, reachable_stmts)) continue;
            if (try self.seedExactNamespaceExportValue(mod_idx, ib_idx, queue, module_stmt_infos, reachable_stmts)) continue;

            if (target_module.wrap_kind == .cjs) {
                if (ib.kind == .namespace) {
                    try self.markAndSeedAllStmts(@intCast(target), queue, module_stmt_infos, reachable_stmts);
                } else if (ib.kind == .default) {
                    if (!target_module.has_esmodule_marker and ib.usedNames() != null) {
                        const props = ib.namespace_used_properties.?;
                        if (props.len > 0) {
                            for (props) |prop_name| {
                                try self.seedCjsExportOrAll(@intCast(target), prop_name, queue, module_stmt_infos, reachable_stmts);
                            }
                        } else {
                            try self.seedCjsExportOrAll(@intCast(target), "default", queue, module_stmt_infos, reachable_stmts);
                        }
                    } else {
                        try self.markAndSeedAllStmts(@intCast(target), queue, module_stmt_infos, reachable_stmts);
                    }
                } else {
                    try self.seedCjsExportOrAll(@intCast(target), ib.imported_name, queue, module_stmt_infos, reachable_stmts);
                }
                continue;
            }

            if (ib.kind == .namespace) {
                if (ib.usedNames()) |props| {
                    for (props, 0..) |p, i| if (ib.isNameRead(i, self.reachableOf(mod_idx)))
                        try self.seedExport(target, p, queue, module_stmt_infos, reachable_stmts);
                } else {
                    try self.markAllExportsUsed(@intCast(target));
                    self.included.set(target);
                    try self.seedAllStmts(@intCast(target), queue, module_stmt_infos, reachable_stmts);
                }
            } else {
                if (try self.seedNamespaceMembers(@intCast(target), ib, null, queue, module_stmt_infos, reachable_stmts)) {
                    self.included.set(target);
                    continue;
                }
                try self.seedExport(target, ib.imported_name, queue, module_stmt_infos, reachable_stmts);
            }
        }
        // re-export 처리
        for (m.export_bindings) |eb| {
            if (!eb.kind.isAnyReExport()) continue;
            if (eb.import_record_index) |rec_idx| {
                if (rec_idx < m.import_records.len) {
                    const src_idx = m.import_records[rec_idx].resolved;
                    if (self.graph.getModule(src_idx) == null) continue;
                    const src = @backingInt(src_idx);
                    if (eb.kind == .re_export_star) {
                        if (self.isExportUsed(mod_idx, ALL_EXPORTS_SENTINEL)) {
                            try self.markAndSeedAllStmts(@intCast(src), queue, module_stmt_infos, reachable_stmts);
                        } else {
                            try self.seedUsedReExportStarNames(mod_idx, @intCast(src), queue, module_stmt_infos, reachable_stmts);
                        }
                    } else if (eb.kind.isReExportAll()) {
                        // `export * as ns from` (re_export_namespace): namespace 객체 자체가 named export
                        // 라 소비자가 `ns.foo` 로 escape 가능 → 정밀화 불가, 보수적으로 markAll.
                        try self.markAndSeedAllStmts(@intCast(src), queue, module_stmt_infos, reachable_stmts);
                    } else if (self.graph.getModule(src_idx).?.wrap_kind == .cjs) {
                        // `module.exports = …` has no export of that name to follow.
                        try self.seedCjsExportOrAll(@intCast(src), m.exportBindingLocalName(eb), queue, module_stmt_infos, reachable_stmts);
                    } else {
                        try self.seedExport(src, m.exportBindingLocalName(eb), queue, module_stmt_infos, reachable_stmts);
                    }
                }
            }
        }
        // 문장 정보가 있으면 BFS 가 `require()` 를 그 문장에서 처리한다.
        if (mod_idx < module_stmt_infos.len and module_stmt_infos[mod_idx] != null) return;
        for (m.import_records) |rec| {
            if (rec.kind != .require) continue;
            const target = self.graph.getModule(rec.resolved) orelse continue;
            try self.seedRequiredModule(target, queue, module_stmt_infos, reachable_stmts);
        }
    }

    /// 모듈의 모든 statement를 BFS 큐에 추가.
    /// export * / export { x } from 're-export 대상 모듈도 재귀적으로 시드한다.
    /// (namespace escape 등으로 모듈 전체가 live인 경우, re-export 체인의
    ///  하위 모듈 statement도 reachable이어야 DCE에서 살아남는다.)
    fn seedAllStmts(
        self: *TreeShaker,
        mod_idx: u32,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        if (mod_idx >= module_stmt_infos.len) return;
        // 문장 정보가 없는 모듈은 import 를 직접 시드한다. 여기서 방문 표시만 남기면 아무도 시드하지 않는다.
        if (module_stmt_infos[mod_idx] == null) return self.seedOpaqueModule(mod_idx, queue, module_stmt_infos, reachable_stmts);
        // 순환 export * 방지: opaque_visited로 이미 처리한 모듈 skip
        if (self.opaque_visited) |ov| {
            if (ov.isSet(mod_idx)) return;
        }
        if (self.opaque_visited) |*ov| ov.set(mod_idx);

        const infos = module_stmt_infos[mod_idx] orelse return;
        if (reachable_stmts[mod_idx] == null) {
            reachable_stmts[mod_idx] = try std.DynamicBitSet.initEmpty(self.allocator, infos.stmts.len);
        }
        for (infos.stmts, 0..) |_, si| {
            try self.enqueue(mod_idx, @intCast(si), reachable_stmts, queue);
        }

        // re-export 체인 전파: export * / named re-export 대상 모듈도 시드.
        const m = self.getModule(mod_idx) orelse return;
        for (m.export_bindings) |eb| {
            if (!eb.kind.isAnyReExport()) continue;
            const rec_idx = eb.import_record_index orelse continue;
            if (rec_idx >= m.import_records.len) continue;
            const src_idx = m.import_records[rec_idx].resolved;
            if (self.graph.getModule(src_idx) == null) continue;
            const src = @backingInt(src_idx);
            if (eb.kind == .re_export_star) {
                if (self.isExportUsed(mod_idx, ALL_EXPORTS_SENTINEL)) {
                    self.included.set(src);
                    try self.seedAllStmts(@intCast(src), queue, module_stmt_infos, reachable_stmts);
                } else {
                    try self.seedUsedReExportStarNames(mod_idx, @intCast(src), queue, module_stmt_infos, reachable_stmts);
                }
            } else if (eb.kind.isReExportAll()) {
                // re_export_namespace: namespace 객체 escape 가능 — 정밀화 불가.
                // 호출자(seedAllStmts 진입자)가 markAll 처리했다고 가정하므로 여기선 included+seed 만.
                self.included.set(src);
                try self.seedAllStmts(@intCast(src), queue, module_stmt_infos, reachable_stmts);
            } else {
                try self.seedExport(src, m.exportBindingLocalName(eb), queue, module_stmt_infos, reachable_stmts);
            }
        }
        // namespace import 전파: 어떤 멤버를 읽는지 모르면 소스 모듈도 전부 시드한다. 알면 위에서 넣은 문장이
        // 읽는 멤버만 따라간다.
        for (m.import_bindings) |ib| {
            if (ib.kind != .namespace or ib.usedNames() != null) continue;
            if (ib.import_record_index >= m.import_records.len) continue;
            const rec = m.import_records[ib.import_record_index];
            if (rec.resolved.isNone()) continue;
            const target = @backingInt(rec.resolved);
            if (self.graph.getModule(rec.resolved) == null) continue;
            self.included.set(target);
            try self.seedAllStmts(@intCast(target), queue, module_stmt_infos, reachable_stmts);
        }
        // module.exports = require("./impl") proxy 전파: 호출자가 mod_idx 전체를 live 로
        // 본 이상 proxy target 도 fully include. opaque_visited 로 재진입 방어.
        try self.seedModuleExportsRequireProxyTargetsAll(mod_idx, queue, module_stmt_infos, reachable_stmts);
    }

    /// 평가되는 모듈의 top-level side-effect statement 를 seed. `export_all_declaration`
    /// 은 re-export 알고리즘이 별도 처리하므로 여기서는 제외 (CJS 컨텍스트에는 등장하지
    /// 않아 no-op).
    fn seedSideEffectStmts(
        self: *TreeShaker,
        mod_idx: u32,
        infos: StmtInfos,
        queue: *std.ArrayListUnmanaged(BfsItem),
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        self.included.set(mod_idx);
        // Every live export used to rescan the same module. A request for the
        // narrower set excluding export-all never replaces the full root scan.
        if (self.fixpoint[mod_idx].effects_seeded) return;
        self.fixpoint[mod_idx].effects_seeded = true;
        if (reachable_stmts[mod_idx] == null) {
            reachable_stmts[mod_idx] = try std.DynamicBitSet.initEmpty(self.allocator, infos.stmts.len);
        }

        const m = self.getModule(mod_idx);
        const ast = if (m) |module| module.ast else null;
        for (infos.stmts, 0..) |stmt, si| {
            if (!stmt.has_side_effects) continue;
            if (ast) |module_ast| {
                const ni: usize = stmt.node_idx;
                if (ni < module_ast.nodes.items.len) {
                    switch (module_ast.nodes.items[ni].tag) {
                        .export_all_declaration => continue,
                        else => {},
                    }
                }
            }
            try self.enqueue(mod_idx, @intCast(si), reachable_stmts, queue);
        }
    }

    fn markAndSeedAllStmts(
        self: *TreeShaker,
        mod_idx: u32,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        try self.markAllExportsUsed(mod_idx);
        self.included.set(mod_idx);
        try self.seedAllStmts(mod_idx, queue, module_stmt_infos, reachable_stmts);
        const module = self.getModule(mod_idx) orelse return;
        if (module.wrap_kind != .cjs) return;
        const infos = if (mod_idx < module_stmt_infos.len) module_stmt_infos[mod_idx] else null;
        if (infos) |target_infos| {
            try self.seedAllCjsExportFacts(mod_idx, target_infos, queue, reachable_stmts);
        }
    }

    /// The declarations behind every export of an ES module, not its other statements.
    fn seedAllExports(
        self: *TreeShaker,
        mod_idx: u32,
        infos: StmtInfos,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        const m = self.getModule(mod_idx) orelse return;
        const sem = m.semantic orelse {
            try self.markAndSeedAllStmts(mod_idx, queue, module_stmt_infos, reachable_stmts);
            return;
        };
        if (sem.scope_maps.len == 0) {
            try self.markAndSeedAllStmts(mod_idx, queue, module_stmt_infos, reachable_stmts);
            return;
        }
        var has_invalid_export_identity = false;
        for (m.export_bindings) |eb| {
            if (eb.kind.isReExportAll()) continue;
            const needs_local_identity = eb.kind == .local or eb.symbol.semanticIndex() != null;
            if (!needs_local_identity) continue;
            // `export default 1` has no name in the file.
            const sym_idx = (if (eb.has_default_export_facade) m.exportBindingSemanticIndex(eb) else m.exportBindingLocalNodeSemanticIndex(eb)) orelse {
                has_invalid_export_identity = true;
                break;
            };
            try self.enqueueExportStatements(mod_idx, infos, eb.exported_name, sym_idx, reachable_stmts, queue);
            // `import * as ns; export { ns }`: 밖에서 ns 의 어떤 이름을 읽을지 알 수 없다.
            if (sym_idx < sem.symbols.items.len and sem.symbols.items[sym_idx].decl_flags.is_namespace_import) {
                try self.seedExport(mod_idx, eb.exported_name, queue, module_stmt_infos, reachable_stmts);
                // CommonJS 모듈의 ns 는 이 파일의 변수이다. 그것을 읽는 문장이 export 뿐이어도 있어야 한다.
                if (m.ast) |*tree| for (infos.referencingStmts(sym_idx)) |statement| {
                    if (statement < infos.stmts.len and tree.nodes.items[infos.stmts[statement].node_idx].tag == .export_named_declaration)
                        try self.enqueue(mod_idx, statement, reachable_stmts, queue);
                };
            }
        }
        if (has_invalid_export_identity) {
            // An all-exports root cannot discard a declaration based
            // on a missing, foreign, or stale export SID. Preserve the
            // complete source module and its re-export dependencies.
            try self.markAndSeedAllStmts(mod_idx, queue, module_stmt_infos, reachable_stmts);
            return;
        }
        // dynamic import target도 re-export 체인 따라 transitive 모듈까지
        // 전파해야 함(#1260). seedOpaqueModule은 opaque_visited로 중복 방지.
        try self.seedOpaqueModule(mod_idx, queue, module_stmt_infos, reachable_stmts);
    }

    /// `require()` hands out the whole module.
    fn seedRequiredModule(
        self: *TreeShaker,
        target: *const Module,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        if (!target.wrap_kind.isWrapped()) return;
        const mod_idx = target.index.toU32();
        const infos = if (mod_idx < module_stmt_infos.len) module_stmt_infos[mod_idx] else null;
        if (target.wrap_kind == .esm and infos != null) {
            try self.markAllExportsUsed(mod_idx);
            self.included.set(mod_idx);
            if (reachable_stmts[mod_idx] == null)
                reachable_stmts[mod_idx] = try std.DynamicBitSet.initEmpty(self.allocator, infos.?.stmts.len);
            try self.seedAllExports(mod_idx, infos.?, queue, module_stmt_infos, reachable_stmts);
        } else try self.markAndSeedAllStmts(mod_idx, queue, module_stmt_infos, reachable_stmts);
        // For an ESM facade, the facade body alone is not enough: its re-export
        // sources contain the actual CJS export facts used by generated RN asset
        // modules such as `require(AssetRegistry).registerAsset(...)`.
        if (target.wrap_kind == .esm)
            try self.seedReExportSourcesForRequireNamespace(mod_idx, queue, module_stmt_infos, reachable_stmts);
    }

    fn seedReExportSourcesForRequireNamespace(
        self: *TreeShaker,
        mod_idx: u32,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        const m = self.getModule(mod_idx) orelse return;
        for (m.export_bindings) |eb| {
            if (!eb.kind.isAnyReExport()) continue;
            const rec_idx = eb.import_record_index orelse continue;
            if (rec_idx >= m.import_records.len) continue;
            const src_idx = m.import_records[rec_idx].resolved;
            const src_module = self.graph.getModule(src_idx) orelse continue;
            const src = @backingInt(src_idx);
            if (eb.kind.isReExportAll()) {
                try self.markAndSeedAllStmts(@intCast(src), queue, module_stmt_infos, reachable_stmts);
            } else if (src_module.wrap_kind == .cjs) {
                try self.seedCjsExportOrAll(@intCast(src), m.exportBindingLocalName(eb), queue, module_stmt_infos, reachable_stmts);
            } else {
                try self.seedExport(src, m.exportBindingLocalName(eb), queue, module_stmt_infos, reachable_stmts);
            }
        }

        // `require("./facade").name` observes the facade namespace at runtime. If
        // the facade was generated from `export { name } from "./cjs"`, the
        // re-export source must stay namespace-live too. Some CJS re-export
        // facades lower to a getter over `require(source).name`, so keeping only
        // the facade body can leave the source's `exports.name = ...` assignment
        // shaken out and make the getter return undefined.
        for (m.import_records) |rec| {
            if (rec.kind != .re_export) continue;
            if (rec.resolved.isNone()) continue;
            const src = @backingInt(rec.resolved);
            if (self.graph.getModule(rec.resolved) == null) continue;
            try self.markAndSeedAllStmts(@intCast(src), queue, module_stmt_infos, reachable_stmts);
        }
    }

    fn seedModuleExportsRequireProxyTargetsAll(
        self: *TreeShaker,
        mod_idx: u32,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        const m = self.getModule(mod_idx) orelse return;
        const infos = if (mod_idx < module_stmt_infos.len) module_stmt_infos[mod_idx] else null;
        const target_infos = infos orelse return;
        const ast = &(m.ast orelse return);
        for (target_infos.stmts) |stmt| {
            const stmt_ni = stmt.node_idx;
            if (stmt_ni >= ast.nodes.items.len) continue;
            const target = cjs_patterns.moduleExportsRequireTargetAt(m, ast, @fromBackingInt(@intCast(stmt_ni))) orelse continue;
            const target_idx: u32 = @backingInt(target);
            if (target_idx == mod_idx) continue;
            if (self.isExportUsed(target_idx, ALL_EXPORTS_SENTINEL)) continue;
            try self.markAndSeedAllStmts(target_idx, queue, module_stmt_infos, reachable_stmts);
        }
    }

    fn collectDirectUsedExportNames(self: *TreeShaker, module_index: u32) !std.ArrayListUnmanaged([]const u8) {
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer names.deinit(self.allocator);

        var used = self.used_exports.of(module_index);
        while (used.next()) |name| {
            if (std.mem.eql(u8, name, ALL_EXPORTS_SENTINEL)) continue;
            try names.append(self.allocator, name);
        }
        return names;
    }

    fn seedUsedReExportStarNames(
        self: *TreeShaker,
        reexport_mod: u32,
        src_mod: u32,
        queue: *std.ArrayListUnmanaged(BfsItem),
        module_stmt_infos: []?StmtInfos,
        reachable_stmts: []?std.DynamicBitSet,
    ) std.mem.Allocator.Error!void {
        var names = try self.collectDirectUsedExportNames(reexport_mod);
        defer names.deinit(self.allocator);
        if (names.items.len == 0) return;

        const reexport_idx: ModuleIndex = @fromBackingInt(@intCast(reexport_mod));
        const src_idx: ModuleIndex = @fromBackingInt(@intCast(src_mod));
        if (self.getModule(src_mod)) |src_module| {
            if (src_module.wrap_kind == .cjs) {
                try self.markAndSeedAllStmts(src_mod, queue, module_stmt_infos, reachable_stmts);
                return;
            }
        }
        for (names.items) |name| {
            const from_reexport = self.links.resolveExportChain(reexport_idx, name, 0) orelse continue;
            const from_src = self.links.resolveExportChain(src_idx, name, 0) orelse {
                const src_module = self.getModule(src_mod) orelse continue;
                if (from_reexport.module_index.toU32() == src_mod and
                    (src_module.wrap_kind.isWrapped() or src_module.exports_kind == .esm_with_dynamic_fallback))
                {
                    try self.markAndSeedAllStmts(src_mod, queue, module_stmt_infos, reachable_stmts);
                }
                continue;
            };
            if (from_reexport.module_index != from_src.module_index) continue;
            if (!std.mem.eql(u8, from_reexport.export_name, from_src.export_name)) continue;
            try self.seedExport(src_mod, name, queue, module_stmt_infos, reachable_stmts);
        }
    }

    fn includeReExportSources(self: *TreeShaker, check_used: bool) !bool {
        var scope = profile.begin(.shake_fixpoint_re_exports);
        defer scope.end();

        var changed = false;
        const used_count_before = self.used_exports.count();
        for (self.re_export_modules.items) |i| {
            if (!self.included.isSet(i)) continue;
            const m = self.getModule(@intCast(i)) orelse continue;
            var module_scope = profile.begin(.shake_fixpoint_re_exports_module);
            defer module_scope.end();
            var ns_usage: ReExportNsConsumerUsage = .{};
            var ns_usage_built = false;
            defer ns_usage.deinit(self.allocator);
            const runs = self.moduleRuns(@intCast(i));
            for (m.export_bindings) |eb| {
                if (!eb.kind.isAnyReExport()) continue;
                const rec_idx = eb.import_record_index orelse continue;
                if (rec_idx >= m.import_records.len) continue;
                const src_idx = m.import_records[rec_idx].resolved;
                const src_module = self.graph.getModule(src_idx) orelse continue;
                const src = @backingInt(src_idx);
                const all_exports_used = self.isExportUsed(@intCast(i), ALL_EXPORTS_SENTINEL);
                // 평가 부수효과가 없는 source 는 사용된 export 가 있을 때만 끌어옴.
                // `export *` 의 named import 는 seedExport 가 canonical source 로 직접 시드하므로,
                // 전체 namespace 가 사용되지 않는 한 unrelated star source 까지 fan out 하지 않는다.
                const reexport_is_used = all_exports_used or self.isExportUsed(@intCast(i), eb.exported_name);
                if (check_used and (!runs or !module_effects.hasEvaluationEffect(src_module))) {
                    const probe_name = if (eb.kind == .re_export_star) ALL_EXPORTS_SENTINEL else eb.exported_name;
                    if (!all_exports_used and !self.isExportUsed(@intCast(i), probe_name)) continue;
                }
                if (!self.included.isSet(src)) {
                    self.included.set(src);
                    changed = true;
                }
                // A named re-export from CJS is still observed through the CJS
                // namespace at runtime. If an ESM facade such as
                // `export { URLSearchParams } from "cjs"` is later read via
                // `require("./facade").URLSearchParams`, keeping only the
                // facade getter can leave the source-side
                // `exports.URLSearchParams = ...` assignment shaken out.
                const cjs_named_reexport = src_module.wrap_kind == .cjs and eb.kind == .re_export;
                if (cjs_named_reexport) {
                    try self.markExportUsed(@intCast(src), m.exportBindingLocalName(eb));
                } else if (eb.kind == .re_export and reexport_is_used) {
                    // canonical source만 used로 찍히면 중간 barrel의 getter가 빠질 수 있다.
                    // `root -> hook -> useEvent` 체인에서 hook.useEvent도 live로 전파한다.
                    try self.markExportUsed(@intCast(src), m.exportBindingLocalName(eb));
                } else if (all_exports_used) {
                    if (src_module.wrap_kind == .cjs or eb.kind.isReExportAll()) {
                        try self.markAllExportsUsed(@intCast(src));
                    } else {
                        try self.markExportUsed(@intCast(src), m.exportBindingLocalName(eb));
                    }
                }
                // wrapper-barrel intermediate 보존: chain 끝 canonical 까지의 intermediate
                // (lodash.default.js) 가 prune phase 에서 hasAnyUsedExport=false 로 unset
                // 되지 않도록 default 를 used 마킹. lodash-es lodash.js → lodash.default.js
                // → wrapperLodash.js chain 보존. `default as X` alias 는 line 1716 gate 에서
                // X 가 used 가 아니면 propagation 자체 차단되므로 narrow check 로 충분.
                if (eb.isDefaultDirectReExport() and
                    graph_requested_exports.isWrapperBarrel(self.graph, src_module))
                {
                    try self.markExportUsed(@intCast(src), "default");
                }
                if (src_module.wrap_kind == .cjs and eb.kind == .re_export_star) {
                    try self.markAllExportsUsed(@intCast(src));
                } else if (eb.kind == .re_export_namespace) {
                    // #1603 Phase 1b: 모든 소비자의 `namespace_used_properties`를
                    // 집계해 subset이 결정 가능하면 해당 member만 used로 마킹.
                    // 하나라도 opaque(null)이면 전체 사용 fallback.
                    if (!ns_usage_built) {
                        try self.collectReExportNsConsumerUsage(@intCast(i), &ns_usage);
                        ns_usage_built = true;
                    }
                    if (try self.tryMarkReExportNsSubset(@intCast(i), eb.exported_name, @intCast(src), &ns_usage)) continue;
                    try self.markAllExportsUsed(@intCast(src));
                } else if (!check_used) {
                    try self.markAllExportsUsed(@intCast(src));
                }
            }
        }
        if (self.used_exports.count() != used_count_before) changed = true;
        return changed;
    }

    /// #1603 Phase 1b: `export * as X from './src'` 재export에 대해 모든 소비자의 member 접근
    /// 집합을 집계. 반환값 `true`: precision 성공(또는 소비자 0명 — markAll 불필요).
    /// `false`: 적어도 한 소비자가 opaque → 호출자가 전체 fallback 적용.
    fn collectReExportNsConsumerUsage(
        self: *TreeShaker,
        reexport_mod: u32,
        usage: *ReExportNsConsumerUsage,
    ) !void {
        const reexporter = self.getModule(reexport_mod) orelse return;
        for (reexporter.importers.items) |consumer_idx| {
            const consumer = self.getModule(@backingInt(consumer_idx)) orelse continue;
            const reachable = self.reachableOf(consumer_idx.toU32());
            for (consumer.import_bindings) |ib| {
                if (ib.import_record_index >= consumer.import_records.len) continue;
                const resolved = consumer.import_records[ib.import_record_index].resolved;
                if (resolved == .none or @backingInt(resolved) != reexport_mod) continue;

                switch (ib.kind) {
                    .named => {
                        const props = ib.usedNames() orelse {
                            try usage.markOpaque(self.allocator, ib.imported_name);
                            continue;
                        };
                        for (props, 0..) |prop, i| if (ib.isNameRead(i, reachable))
                            try usage.addProps(self.allocator, ib.imported_name, &.{prop});
                    },
                    .namespace => {
                        const props = ib.usedNames() orelse {
                            usage.opaque_all = true;
                            continue;
                        };
                        // `import * as Lib from './barrel'; Lib.NsA` needs all of NsA, `Lib.NsA.used`
                        // is recorded with the member.
                        const paths = @import("../symbol/namespace_path.zig");
                        for (props, 0..) |prop, i| {
                            if (!ib.isNameRead(i, reachable)) continue;
                            if (paths.rest(prop)) |member|
                                try usage.addProps(self.allocator, paths.first(prop), &.{member})
                            else
                                try usage.markOpaque(self.allocator, prop);
                        }
                    },
                    .default => {},
                }
            }
        }
    }

    fn tryMarkReExportNsSubset(
        self: *TreeShaker,
        reexport_mod: u32,
        reexport_name: []const u8,
        src_mod: u32,
        usage: *ReExportNsConsumerUsage,
    ) !bool {
        // Chain check: reexport_mod 가 다른 모듈의 `export * from` source 면 transitive
        // consumer 가 reexport_name 을 사용할 수 있다. chain 너머의 namespace_used_properties
        // 는 추적 안 하므로 보수적으로 fallback — markAllExportsUsed (#1928).
        if (self.re_export_star_targets) |mask| {
            if (mask.isSet(reexport_mod)) return false;
        }

        if (usage.opaque_all) return false;
        const entry = usage.entries.getPtr(reexport_name) orelse return true;
        if (entry.is_opaque) return false;

        // union에 포함된 member만 source 모듈에서 used로 마킹.
        // 소비자 0명이면 entry가 없어 아무것도 마킹 안 함 — precision 성공으로 취급(markAll 불필요).
        var kit = entry.props.keyIterator();
        while (kit.next()) |key| {
            try self.markExportUsed(src_mod, key.*);
        }
        return true;
    }

    /// Whether an included file is run, and so evaluates what it imports. One with
    /// `"sideEffects": false` is run for something of its own. When it only passes on what other
    /// files export, those are used directly, and nothing else that it imports is needed:
    /// `import { mean } from 'd3'` does not run d3-transition.
    fn moduleRuns(self: *const TreeShaker, module_index: u32) bool {
        const m = self.getModule(module_index) orelse return true;
        if (!self.needsReason(m, module_index)) return true;
        // Its namespace object is used: `import()`, `require()`, `import * as ns` as a value.
        if (self.isExportUsed(module_index, ALL_EXPORTS_SENTINEL)) return true;
        for (m.export_bindings) |eb| {
            if (self.isExportUsed(module_index, eb.exported_name) and !self.passesOn(m, eb)) return true;
        }
        return self.hasReachableOwnStmt(m, module_index);
    }

    /// Whether a file is run for something of its own only.
    fn needsReason(self: *const TreeShaker, m: *const Module, module_index: u32) bool {
        return !m.wrap_kind.isWrapped() and self.canStayOut(m, module_index);
    }

    fn canStayOut(self: *const TreeShaker, m: *const Module, module_index: u32) bool {
        return m.isUserDeclaredPure() and !m.is_context_dep and !self.graph.preserve_modules and !self.entry_set.isSet(module_index);
    }

    /// Whether the use of a name is no reason to run the file that exports it. Its statements stay
    /// out then, or they would be the reason.
    fn onlyPassesOn(self: *const TreeShaker, module_index: u32, name: []const u8) bool {
        const m = self.getModule(module_index) orelse return false;
        if (!self.needsReason(m, module_index)) return false;
        return self.forwardsBinding(m, m.findExportBinding(name));
    }

    fn forwardsBinding(self: *const TreeShaker, m: *const Module, binding: ?*const ExportBinding) bool {
        // Without a binding the name comes from an `export *`.
        return self.passesOn(m, (binding orelse return true).*);
    }

    /// Whether an export belongs to another file: `export ... from`, or `export { ns }` of `import * as ns`.
    fn passesOn(self: *const TreeShaker, m: *const Module, eb: @import("../symbol/binding_scanner.zig").ExportBinding) bool {
        if (eb.kind.isAnyReExport()) return true;
        if (m.index.toU32() < self.fixpoint.len) {
            const state = self.fixpoint[m.index.toU32()];
            if (!state.has_re_export and !state.has_namespace_import) return false;
        }
        return @import("../chunk/chunk.zig").nsReExportTarget(self.graph, m.index, eb.exported_name) != null;
    }

    /// Whether anything but `import` and `export ... from` is needed in a file.
    fn hasReachableOwnStmt(self: *const TreeShaker, m: *const Module, module_index: u32) bool {
        const ast = if (m.ast) |*tree| tree else return true;
        if (module_index >= self.module_stmt_infos.len or module_index >= self.reachable_stmts.len) return true;
        const infos = self.module_stmt_infos[module_index] orelse return true;
        const reachable = self.reachable_stmts[module_index] orelse return false;
        for (infos.stmts, 0..) |stmt, i| {
            if (!reachable.isSet(i)) continue;
            const node = ast.getNode(@fromBackingInt(@intCast(stmt.node_idx)));
            switch (node.tag) {
                .import_declaration, .export_all_declaration, .empty_statement, .directive => {},
                .export_named_declaration => if (!ast.readExtraNode(node.data.extra, 0).isNone()) return true,
                // `export default x` that only gives `x` another name (default_export_alias.zig).
                .export_default_declaration => if (node.data.unary.flags & @import("../../../parser/module.zig").EXPORT_DEFAULT_NAMED_DECLARATION == 0 or
                    ast.getNode(node.data.unary.operand).tag != .identifier_reference) return true,
                else => return true,
            }
        }
        return false;
    }

    /// Whether a file imports a helper that it does not read any more: early_reads.zig takes the
    /// reads out. The writer uses other helpers without a read in the tree.
    fn isUnusedHelper(self: *const TreeShaker, module: *const Module, binding: @import("../symbol/binding_scanner.zig").ImportBinding) bool {
        if (binding.import_record_index >= module.import_records.len) return false;
        const target = self.graph.getModule(module.import_records[binding.import_record_index].resolved) orelse return false;
        if (!isReadHelper(target)) return false;
        const semantic = if (module.semantic) |*value| value else return false;
        const sid = @import("../analysis/import_usage.zig").sourceSemanticIndex(module, semantic, binding) orelse return false;
        return semantic.symbols.items[sid].reference_count == 0;
    }

    /// Whether a file needs this helper only while one of its live statements calls it.
    fn isOnlyCalledInTree(self: *const TreeShaker, helper: *const Module) bool {
        if (!runtime_helper_modules.isOnlyCalledInTree(helper.path)) return false;
        // Files of `--preserve-modules` in CommonJS are generators of their own, written after this.
        const writer_calls = self.graph.pm_generator_demanded and
            std.mem.eql(u8, helper.path, @import("../emission/runtime/pm_generator_builtin.zig").id);
        return !writer_calls;
    }

    /// A helper of which every use is a read in the tree.
    fn isReadHelper(module: *const Module) bool {
        const helper = module.runtime_helper_source orelse return false;
        return helper.catalog == .tdz or helper.catalog == .keep_names;
    }

    /// Only the exact row which populated this slot may reuse its proof.
    /// A duplicate SID, a missing SID or a skipped namespace takes the full path.
    fn indexedImport(self: *const TreeShaker, mod: u32, row: usize, binding: *const ImportBinding) ?ImportSlot {
        if (mod >= self.sym_to_ib.len) return null;
        const slots = self.sym_to_ib[mod] orelse return null;
        const sid = binding.local_symbol.semanticIndex() orelse return null;
        if (sid >= slots.len or binding.local_symbol.moduleIndex().toU32() != mod) return null;
        const slot = slots[sid];
        if (slot.state == .absent or slot.row != row) return null;
        return slot;
    }

    /// import binding → export 마킹 + canonical 모듈 포함.
    /// live_mod_idx가 non-null이면 StmtInfo 도달성 기반 추가 필터링 적용.
    fn processModuleImportsInner(self: *TreeShaker, m: *const Module, live_mod_idx: ?u32) !bool {
        var scope = profile.begin(.shake_fixpoint_process_imports);
        defer scope.end();

        // moduleHasAnyReachableStmt 는 binding 루프 내내 결과 불변 — 한 번만 검사 후
        // 도달 stmt 0 이면 어떤 binding 도 live 일 수 없으므로 즉시 종료.
        if (live_mod_idx) |idx| {
            if (!self.moduleHasAnyReachableStmt(idx)) return false;
        }
        var newly_included = false;
        for (m.import_bindings, 0..) |*ib, row| {
            const indexed = if (live_mod_idx) |idx| self.indexedImport(idx, row, ib) else null;
            if (indexed != null and indexed.?.state == .followed) continue;
            if (ib.import_record_index >= m.import_records.len) continue;
            const rec = m.import_records[ib.import_record_index];
            if (rec.resolved.isNone()) continue;
            const target_mod = @backingInt(rec.resolved);
            const target_module = self.graph.getModule(rec.resolved) orelse continue;

            if (live_mod_idx) |idx| {
                // Bundler 가 직접 이름을 쓰는 runtime helper 는 AST 에 읽는 곳이 없으므로 항상 유지한다.
                // Transformer 만 부르는 helper 는 다른 import 처럼 살아 있는 문장이 부를 때만 필요하다.
                const is_runtime_helper = runtime_helper_modules.isVirtualId(target_module.path) and
                    !self.isOnlyCalledInTree(target_module);
                if (!is_runtime_helper) {
                    const live = if (indexed != null)
                        self.isImportSymbolLive(idx, ib.local_symbol)
                    else
                        self.isImportBindingLive(idx, ib.*);
                    if (!live) continue;
                }
            } else if (self.isUnusedHelper(m, ib.*)) continue;

            if (target_module.wrap_kind == .cjs) {
                if (ib.kind == .default) {
                    if (!target_module.has_esmodule_marker and ib.usedNames() != null) {
                        const props = ib.namespace_used_properties.?;
                        if (props.len > 0) {
                            for (props) |prop_name| {
                                try self.markExportUsed(@intCast(target_mod), prop_name);
                            }
                        } else {
                            try self.markExportUsed(@intCast(target_mod), "default");
                        }
                    } else {
                        try self.markAllExportsUsed(@intCast(target_mod));
                    }
                } else if (ib.kind == .namespace) {
                    try self.markAllExportsUsed(@intCast(target_mod));
                } else {
                    try self.markExportUsed(@intCast(target_mod), ib.imported_name);
                }
                if (!self.included.isSet(target_mod)) {
                    self.included.set(target_mod);
                    newly_included = true;
                }
                continue;
            }

            const canonical = self.links.resolveExportChain(rec.resolved, ib.imported_name, 0);
            if (canonical) |c| {
                const canon_idx = c.module_index.toU32();
                if (self.graph.getModule(c.module_index) != null) {
                    try self.markExportUsed(canon_idx, c.export_name);
                    if (!self.included.isSet(canon_idx)) {
                        self.included.set(canon_idx);
                        newly_included = true;
                    }
                }
                if (canon_idx != target_mod) {
                    try self.markExportUsed(@intCast(target_mod), ib.imported_name);
                    if (!self.included.isSet(target_mod)) {
                        self.included.set(target_mod);
                        newly_included = true;
                    }
                }
            } else if (ib.kind == .namespace) {
                // namespace import: namespace_used_properties가 있으면 해당 prop만, 없으면
                // 전체 모듈을 "*" sentinel로 표시(BFS가 seedAllStmts로 전체 시드).
                // #1559에서 무조건 markAllExportsUsed했던 것을 #1558 Step 4에서 되돌려
                // 정밀도 복원 — BFS가 live statement 내의 namespace access만 따라간다.
                if (ib.namespace_used_properties) |props| {
                    for (props, 0..) |prop_name, i| {
                        if (live_mod_idx) |index| if (!ib.isNameRead(i, self.reachableOf(index))) continue;
                        if (self.links.resolveExportChain(rec.resolved, prop_name, 0)) |c| {
                            const canon_idx = c.module_index.toU32();
                            if (self.graph.getModule(c.module_index) != null) {
                                try self.markExportUsed(canon_idx, c.export_name);
                                if (!self.included.isSet(canon_idx)) {
                                    self.included.set(canon_idx);
                                    newly_included = true;
                                }
                            }
                        }
                    }
                }
            }
        }
        return newly_included;
    }

    fn markExportUsed(self: *TreeShaker, module_index: u32, export_name: []const u8) !void {
        const first = if (module_index < self.first_seeds.len and self.first_seeds[module_index].matches(export_name))
            &self.first_seeds[module_index]
        else
            null;
        if (first) |seed| if (seed.used) return;
        const is_new = try self.used_exports.add(self.allocator, module_index, export_name);
        if (first) |seed| seed.used = true;
        if (!is_new) return;
        if (module_index < self.fixpoint.len) {
            const state = &self.fixpoint[module_index];
            state.evaluation_scanned = false;
            if (std.mem.eql(u8, export_name, ALL_EXPORTS_SENTINEL)) state.all_exports_used = true;
        }

        // O(1) per-module used export 플래그 갱신
        if (module_index < self.has_direct_used_export.len) {
            self.has_direct_used_export[module_index] = true;
        }
        if (!std.mem.eql(u8, export_name, ALL_EXPORTS_SENTINEL) and
            module_index < self.has_specific_used_export.len)
        {
            self.has_specific_used_export[module_index] = true;
        }
    }

    fn applyNodeBufferCapabilityFacts(self: *TreeShaker) !void {
        const mod_count = self.graph.moduleCount();
        for (0..mod_count) |i| {
            const m = self.moduleAtMut(@intCast(i)) orelse continue;
            if (m.wrap_kind != .cjs) continue;
            // This is a value optimization, not a graph-repair requirement.
            // The typed plan owns the conservative stability proof and keeps
            // both runtime branches when eval or with can change source aliases.
            const arena = m.parse_arena orelse continue;
            const plan = (cjs_patterns.prepareNodeBufferCapabilityPlan(arena.allocator(), m) catch null) orelse continue;
            var prepared = (@import("../graph/transform_prepass.zig").prepareNodeBufferCapabilityFold(
                self.graph,
                m,
                arena.allocator(),
                &plan,
            ) catch null) orelse continue;
            defer prepared.discard();
            if (!plan.isCurrent(m)) continue;
            // Every fallible AST/graph/metadata operation has completed. Reserve
            // the reachability facts before committing the module and publish
            // them without another allocation. Rejection keeps both branches.
            self.node_buffer_folded_exports.ensureUnusedCapacity(self.allocator, @intCast(plan.exports.len)) catch continue;
            const Install = struct {
                fold: *@import("../graph/transform_prepass.zig").PreparedBufferGraph,
                module: *Module,

                fn run(context: *anyopaque) bool {
                    const install: *@This() = @ptrCast(@alignCast(context));
                    return install.fold.publish(install.module);
                }
            };
            var install = Install{ .fold = &prepared, .module = m };
            if (!(self.links.publishCanonicalModule(m, &prepared.candidate, .{ .context = &install, .install = Install.run }) catch false)) continue;
            for (plan.exports) |fact| {
                const key = (@as(u64, @intCast(i)) << 32) | @as(u64, @backingInt(fact.statement));
                self.node_buffer_folded_exports.putAssumeCapacity(key, fact);
            }
            self.markAstMutated(m);
        }
    }

    fn moduleHasAnyReachableStmt(self: *const TreeShaker, module_index: u32) bool {
        if (module_index >= self.reachable_stmts.len) return true;
        const reachable = self.reachable_stmts[module_index] orelse return false;
        return reachable.count() > 0;
    }

    fn markAllExportsUsed(self: *TreeShaker, module_index: u32) !void {
        const m = self.getModule(module_index) orelse return;
        if (!self.isExportUsed(module_index, ALL_EXPORTS_SENTINEL)) {
            try self.markExportUsed(module_index, ALL_EXPORTS_SENTINEL);
        }
        // 순환 export * 방지는 sentinel 이 아니라 source 확장 방문 여부로 판단한다.
        // sentinel 은 import/namespace 분석 경로에서 먼저 찍힐 수 있고, 그 경우에도
        // named re-export source getter는 여기서 전파해야 한다.
        if (self.all_exports_expanded.isSet(module_index)) return;
        self.all_exports_expanded.set(module_index);
        for (m.export_bindings) |eb| {
            // re-export 소스 include는 sentinel skip 전에 처리
            if (eb.kind.isAnyReExport()) {
                if (eb.import_record_index) |rec_idx| {
                    if (rec_idx < m.import_records.len) {
                        const source_idx = m.import_records[rec_idx].resolved;
                        if (self.graph.getModule(source_idx) != null) {
                            const source_mod = @backingInt(source_idx);
                            if (!self.included.isSet(source_mod)) self.included.set(source_mod);
                            if (eb.kind.isReExportAll()) {
                                try self.markAllExportsUsed(@intCast(source_mod));
                            } else {
                                // named re-export: namespace 관찰 시 direct source getter도 live다.
                                // canonical 끝점만 마킹하면 중간 barrel `__export`가 빠질 수 있다.
                                try self.markExportUsed(@intCast(source_mod), m.exportBindingLocalName(eb));
                                // named re-export: canonical 모듈도 include
                                if (self.links.resolveExportChain(
                                    source_idx,
                                    m.exportBindingLocalName(eb),
                                    0,
                                )) |canonical| {
                                    const canon_idx = canonical.module_index.toU32();
                                    if (self.graph.getModule(canonical.module_index) != null) {
                                        if (!self.included.isSet(canon_idx)) self.included.set(canon_idx);
                                        try self.markExportUsed(canon_idx, canonical.export_name);
                                    }
                                }
                            }
                        }
                    }
                }
                if (eb.kind.isReExportAll()) continue;
            }
            if (std.mem.eql(u8, eb.exported_name, "*")) continue;

            try self.markExportUsed(module_index, eb.exported_name);
        }
    }

    fn hasAnyUsedExport(self: *const TreeShaker, module_index: u32) bool {
        const m = self.getModule(module_index) orelse return false;
        for (m.export_bindings) |eb| {
            if (eb.kind.isReExportAll()) continue;
            if (std.mem.eql(u8, eb.exported_name, "*")) continue;
            if (self.isExportUsed(module_index, eb.exported_name)) return true;
        }
        return false;
    }

    /// 이 모듈에 used export가 하나라도 있는지 O(1)로 확인.
    /// markExportUsed에서 설정한 per-module boolean 배열을 조회한다.
    /// re_export_all만 있는 barrel 모듈도 canonical resolution으로 마킹된 경우 보호한다.
    fn hasAnyUsedExportDirect(self: *const TreeShaker, module_index: u32) bool {
        if (module_index < self.has_direct_used_export.len) {
            return self.has_direct_used_export[module_index];
        }
        return false;
    }

    fn hasAnySpecificUsedExport(self: *const TreeShaker, module_index: u32) bool {
        if (module_index < self.has_specific_used_export.len) {
            return self.has_specific_used_export[module_index];
        }
        return false;
    }
};

fn containsU32(slice: []const u32, target: u32) bool {
    for (slice) |v| if (v == target) return true;
    return false;
}

test "tree shaker reuses unchanged package statements through a barrel and rebuilds member writes" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "package.json", "{\"sideEffects\":false}");
    try helpers.writeFile(tmp.dir, "leaf.mjs", "export function read(x){return x.flag} export function unused(){return 13}");
    try helpers.writeFile(tmp.dir, "augment.mjs", "export function Thing() {} Thing.flag = 42;");
    try helpers.writeFile(tmp.dir, "barrel.mjs", "export { read, unused } from './leaf.mjs'; export { Thing } from './augment.mjs';");
    try helpers.writeFile(tmp.dir, "entry.mjs", "import { read, Thing } from './barrel.mjs'; console.log(read(Thing));");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer a.free(entry);
    const leaf_path = try helpers.absPath(&tmp, "leaf.mjs");
    defer a.free(leaf_path);
    const augment_path = try helpers.absPath(&tmp, "augment.mjs");
    defer a.free(augment_path);

    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = helpers.inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    graph.transform_options_base.minify_syntax = true;
    try graph.build(std.testing.io, &.{entry});
    var linker = @import("../linking/linker.zig").Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    const leaf_index = graph.path_to_module.get(leaf_path) orelse return error.MissingLeaf;
    const augment_index = graph.path_to_module.get(augment_path) orelse return error.MissingAugmentation;
    const leaf = graph.getModule(leaf_index).?;
    const augment = graph.getModule(augment_index).?;
    try std.testing.expect(leaf.memberAugmentGate(true) and augment.memberAugmentGate(true));
    try std.testing.expect(StatementBuild.unaffectedByMemberAugment(leaf));
    try std.testing.expect(!StatementBuild.unaffectedByMemberAugment(augment));

    var shaker = try TreeShaker.init(a, &graph, linker.analysisLinks());
    defer shaker.deinit();
    try shaker.analyze(&.{entry});
    try std.testing.expect(shaker.prebuilt_mask.?.isSet(leaf_index.toU32()));
    try std.testing.expect(!shaker.prebuilt_mask.?.isSet(augment_index.toU32()));
    const leaf_infos = shaker.getModuleStmtInfos(leaf_index.toU32()).?;
    try std.testing.expect(leaf_infos.stmts.ptr == leaf.prebuilt_stmt_info.?.stmts.ptr);
    try std.testing.expect(shaker.isExportUsed(leaf_index.toU32(), "read"));
    try std.testing.expect(!shaker.isExportUsed(leaf_index.toU32(), "unused"));
    const augment_infos = shaker.getModuleStmtInfos(augment_index.toU32()).?;
    const write = augment_infos.stmts.len - 1;
    try std.testing.expect(!augment_infos.stmts[write].has_side_effects);
    try std.testing.expect(shaker.isStmtReachable(augment_index.toU32(), @intCast(write)));
    try std.testing.expect(shaker.sym_to_ib.len == 0 and shaker.seeded_exports.capacity() == 0);
    try std.testing.expect(leaf.reachable_stmts.?.isSet(0));
}

test "tree shaker reschedules a CommonJS property statement only on a new read" {
    const a = std.testing.allocator;
    var shaker: TreeShaker = undefined;
    shaker.allocator = a;
    var states = [_]TreeShaker.ModuleState{.{}};
    shaker.fixpoint = &states;
    shaker.pending_statements = try std.DynamicBitSet.initEmpty(a, 1);
    defer shaker.pending_statements.deinit();
    var reachable = [_]?std.DynamicBitSet{try std.DynamicBitSet.initEmpty(a, 2)};
    defer reachable[0].?.deinit();
    var queue: std.ArrayList(TreeShaker.BfsItem) = .empty;
    defer queue.deinit(a);
    var stmts: [2]stmt_info_mod.StmtInfo = @splat(.{
        .node_idx = 0,
        .span = .{ .start = 0, .end = 1 },
        .has_side_effects = false,
        .declared_symbols = &.{},
        .referenced_symbols = &.{},
    });
    const infos: StmtInfos = .{
        .allocator = a,
        .stmts = &stmts,
        .symbol_to_stmt = &.{},
        .sym_to_side_effect_stmts = &.{},
        .sym_to_referencing_stmts = &.{},
        .sym_to_writer_stmts = &.{},
    };
    var name = [_]u8{'x'};
    var fact: stmt_info_mod.CjsExportFact = .{
        .kind = .object_property,
        .statement_index = 0,
        .export_name = &name,
        .export_assignment_node = 0,
    };
    // A property is retained without queueing every dependency of its siblings.
    for ([_]u32{ 0, 0, 1 }, [_]bool{ true, false, true }) |stmt, changed| {
        fact.statement_index = stmt;
        try shaker.seedCjsExportFact(0, infos, fact, &queue, &reachable);
        try std.testing.expectEqual(changed, shaker.pending_statements.isSet(0));
        try std.testing.expect(reachable[0].?.isSet(stmt));
        try std.testing.expect(queue.items.len == 0);
        shaker.pending_statements.unset(0);
    }
}

test "markAstMutated invalidates cached import-record statement indexes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const cached_stmt_indices = try allocator.dupe(?u32, &.{ 2, 5 });
    const per_module = try allocator.alloc(?[]?u32, 1);
    per_module[0] = cached_stmt_indices;

    var module = Module.init(@fromBackingInt(@intCast(0)), "test.cjs");
    var shaker: TreeShaker = undefined;
    shaker.allocator = allocator;
    shaker.import_record_stmt_indices = per_module;
    shaker.materialize_scratch = null;
    shaker.ast_mutated_after_link = false;

    shaker.markAstMutated(&module);

    try std.testing.expect(shaker.ast_mutated_after_link);
    try std.testing.expect(per_module[0] == null);
}

test {
    _ = @import("buffer_fallback_semantic_test.zig");
}

test "tree shaker fixpoint bounds import slots only with complete local identities" {
    var binding: ImportBinding = .{
        .kind = .named,
        .local_name = "read",
        .imported_name = "read",
        .local_span = .{ .start = 0, .end = 4 },
        .import_record_index = 0,
        .local_symbol = bundler_symbol.SymbolRef.makeSemantic(ModuleIndex.fromUsize(0), 1),
    };
    const first = binding;
    binding.local_symbol = bundler_symbol.SymbolRef.makeSemantic(ModuleIndex.fromUsize(0), 3);
    try std.testing.expectEqual(@as(usize, 4), TreeShaker.importSlotCount(&.{ binding, first }, 10000));
    // The declaration anchor can supply a later slot than the invalid cached ID.
    binding.local_symbol = bundler_symbol.SymbolRef.makeSemantic(.none, 2);
    try std.testing.expectEqual(@as(usize, 10000), TreeShaker.importSlotCount(&.{ first, binding }, 10000));
    binding.local_symbol = .invalid;
    try std.testing.expectEqual(@as(usize, 10000), TreeShaker.importSlotCount(&.{binding}, 10000));
}

test "tree shaker first seed tracks visits separately from published names" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = helpers.inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    var linker = @import("../linking/linker.zig").Linker.init(a, &graph, .esm);
    defer linker.deinit();
    var shaker = try TreeShaker.init(a, &graph, linker.analysisLinks());
    defer shaker.deinit();
    var first: [3]TreeShaker.FirstSeed = @splat(.{});
    shaker.first_seeds = &first;

    var original = [_]u8{ 'n', 's' };
    try std.testing.expect(try shaker.markSeedExportVisited(0, &original));
    try std.testing.expect(!try shaker.markSeedExportVisited(0, "ns"));
    try std.testing.expect(!shaker.isExportUsed(0, "ns"));
    try std.testing.expect(try shaker.markSeedExportVisited(1, "ns"));
    try std.testing.expect(try shaker.markSeedExportVisited(2, ""));
    try std.testing.expect(!try shaker.markSeedExportVisited(2, ""));
    try std.testing.expectEqual(0, shaker.seeded_exports.capacity());

    // Another export of the same module gets its own visited entry, even
    // when a different path has already published its usage.
    const long_name: *const [300]u8 = &@splat('q');
    try shaker.markExportUsed(0, long_name);
    try std.testing.expect(try shaker.markSeedExportVisited(0, long_name));
    try std.testing.expect(!try shaker.markSeedExportVisited(0, long_name));
    try std.testing.expectEqual(1, shaker.seeded_exports.count());
    try shaker.markExportUsed(0, &original);
    try shaker.markExportUsed(0, "ns");
    try std.testing.expect(first[0].used and !first[1].used);
    try std.testing.expect(!shaker.isExportUsed(1, "ns"));
    try std.testing.expectEqual(2, shaker.used_exports.count());

    shaker.first_seeds = &.{};
    shaker.releaseAnalysisScratch();
    original[0] = 'x';
    try std.testing.expect(shaker.isExportUsed(0, "ns"));
    try std.testing.expect(shaker.isExportUsed(0, long_name));
    try std.testing.expect(!shaker.isExportUsed(0, &original));
}

test "tree shaker first seed rolls back a failed export key copy" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = helpers.inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    var linker = @import("../linking/linker.zig").Linker.init(a, &graph, .esm);
    defer linker.deinit();
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var shaker = try TreeShaker.init(a, &graph, linker.analysisLinks());
    defer shaker.deinit();
    var first = [_]TreeShaker.FirstSeed{.{}};
    shaker.first_seeds = &first;
    try std.testing.expect(try shaker.markSeedExportVisited(0, "value"));
    shaker.used_exports.names = .init(failing.allocator());
    try std.testing.expectError(error.OutOfMemory, shaker.markExportUsed(0, "value"));
    try std.testing.expect(!first[0].used and !shaker.isExportUsed(0, "value"));
    try std.testing.expectEqual(0, shaker.used_exports.count());
    failing.fail_index = std.math.maxInt(usize);
    try shaker.markExportUsed(0, "value");
    try std.testing.expect(first[0].used and shaker.view().isExportUsed(0, "value"));
}

test "tree shaker first seed keeps distinct deep re-exports and shared writers" {
    const a = std.testing.allocator;
    const helpers = @import("../../tests/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "package.json", "{\"sideEffects\":false}");
    try helpers.writeFile(tmp.dir, "dep.mjs", "export function step(x) { return x + 1; }");
    try helpers.writeFile(tmp.dir, "leaf.mjs",
        \\import {step} from './dep.mjs';
        \\export let value = 0;
        \\value = step(value); value = step(value); value = step(value);
        \\value = step(value); value = step(value); value = step(value);
        \\value = step(value); value = step(value); value = step(value);
        \\export function other() { return 9; }
        \\export function unused() { return 37; }
    );
    try helpers.writeFile(tmp.dir, "one.mjs", "export { value as x, other as y, unused } from './leaf.mjs';");
    try helpers.writeFile(tmp.dir, "two.mjs", "export * from './one.mjs';");
    try helpers.writeFile(tmp.dir, "three.mjs", "export { x as alias, y as next, unused } from './two.mjs';");
    try helpers.writeFile(tmp.dir, "entry.mjs",
        \\import { alias, next } from './three.mjs';
        \\import { x } from './two.mjs';
        \\import { value } from './leaf.mjs';
        \\console.log(alias, x, value, next());
    );
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer a.free(entry);
    const leaf_path = try helpers.absPath(&tmp, "leaf.mjs");
    defer a.free(leaf_path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = helpers.inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(a, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{entry});
    var linker = @import("../linking/linker.zig").Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    var shaker = try TreeShaker.init(a, &graph, linker.analysisLinks());
    defer shaker.deinit();
    try shaker.analyze(&.{entry});
    const leaf = graph.findModuleByPath(leaf_path).?;
    const index = leaf.index.toU32();
    const value = leaf.findLocalExportSemanticIndex("value").?;
    const writers = shaker.getModuleStmtInfos(index).?.writerStmts(value);
    try std.testing.expect(writers.len > 8);
    for (writers) |statement| try std.testing.expect(shaker.isStmtReachable(index, statement));
    try std.testing.expectEqual(0, shaker.first_seeds.len);
    try std.testing.expectEqual(0, shaker.import_slot_storage.queryCapacity());
    try std.testing.expect(shaker.isExportUsed(index, "value") and shaker.isExportUsed(index, "other"));
    try std.testing.expect(!shaker.isExportUsed(index, "unused"));
}
