//! ZNTC Semantic Analyzer
//!
//! AST를 순회하면서 스코프 트리를 구축하고 심볼(변수/함수/클래스 선언)을 수집한다.
//! 수집된 정보로 재선언 에러 등을 검증한다.
//!
//! 설계 (D038, D051):
//!   - 파서와 분리된 별도 패스 (oxc 방식)
//!   - Switch 기반 visitor (D042)
//!   - 파서가 이미 처리한 것: strict mode, break/continue/return 검증
//!   - 이 모듈이 처리하는 것: 스코프/심볼 수집, 재선언 검증

const std = @import("std");
const ast_mod = @import("../parser/ast.zig");
const ast_walk = @import("../parser/ast_walk.zig");
const module_parser = @import("../parser/module.zig");
const Node = ast_mod.Node;
const Tag = Node.Tag;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const Ast = ast_mod.Ast;
const VariableDeclarationKind = ast_mod.VariableDeclarationKind;
const token = @import("../lexer/token.zig");
const Scanner = @import("../lexer/scanner.zig").Scanner;
const Span = token.Span;
const scope_mod = @import("scope.zig");
const ScopeId = scope_mod.ScopeId;
const ScopeKind = scope_mod.ScopeKind;
const Scope = scope_mod.Scope;
const symbol_mod = @import("symbol.zig");
const SymbolId = symbol_mod.SymbolId;
const SymbolKind = symbol_mod.SymbolKind;
const Symbol = symbol_mod.Symbol;
const checker = @import("checker.zig");
const diagnostic = @import("../diagnostic.zig");
pub const Diagnostic = diagnostic.Diagnostic;
const ErrorCode = @import("../error_codes.zig").Code;
const runtime_helper_modules = @import("../runtime_helper_modules.zig");

const AllocError = std.mem.Allocator.Error;

fn isDirectEvalIdentifier(ast: *const Ast, node: Node) bool {
    const raw_name = ast.identifierNameText(node);
    if (std.mem.eql(u8, raw_name, "eval")) return true;
    if (std.mem.indexOfScalar(u8, raw_name, '\\') == null) return false;

    // Identifier escapes are semantically decoded before name resolution. Use
    // the same decoder here so `\\u0065val()` also marks its scope dynamic.
    var decode_buffer: [64]u8 = undefined;
    const decoded_name = Scanner.decodeIdentifierEscapesInto(raw_name, &decode_buffer) orelse return false;
    return std.mem.eql(u8, decoded_name, "eval");
}

fn isDirectEvalCallee(ast: *const Ast, source: NodeIndex) bool {
    var idx = source;
    while (!idx.isNone() and @backingInt(idx) < ast.nodes.items.len) {
        const node = ast.getNode(idx);
        if (node.tag == .parenthesized_expression or ast_mod.Node.Tag.isTransparentTypeWrapper(node.tag)) {
            idx = node.data.unary.operand;
            continue;
        }
        return node.tag == .identifier_reference and isDirectEvalIdentifier(ast, node);
    }
    return false;
}

const NamespaceMemberGroup = struct {
    owner_symbol: u32,
    members: std.StringHashMapUnmanaged(u32) = .empty,
};

/// Semantic Analyzer.
///
/// 사용법:
/// ```zig
/// var analyzer = SemanticAnalyzer.init(allocator, &ast);
/// defer analyzer.deinit();
/// analyzer.analyze();
/// // analyzer.errors에 에러가 있으면 출력
/// ```
pub const SemanticAnalyzer = struct {
    pub const NamespaceIifeParameterNames = std.AutoHashMapUnmanaged(u32, []const u8);

    /// 분석 대상 AST. @__NO_SIDE_EFFECTS__ 자동 전파에서 CallFlags 수정이 필요하므로 mutable.
    ast: *Ast,

    /// 스코프 배열 (플랫, D052)
    scopes: std.ArrayList(Scope),

    /// 심볼 배열 (플랫, D053)
    symbols: std.ArrayList(Symbol),

    /// 수집된 에러 목록
    errors: std.ArrayList(Diagnostic),

    /// 현재 스코프 (스코프 스택 대신 인덱스 하나로 추적)
    current_scope: ScopeId = .none,

    /// Simple ordinary functions lazily materialize their engine binding at
    /// the first source reference, before resolving any enclosing arguments.
    implicit_arguments_owners: std.AutoHashMapUnmanaged(ScopeId, NodeIndex) = .empty,

    /// strict mode 여부 (파서에서 전달받음, 스코프 진입 시 전파)
    is_strict_mode: bool = false,

    /// module 모드 여부 (파서에서 전달받음)
    is_module: bool = false,

    /// TypeScript 모드 여부 (.ts/.tsx/.mts 파일)
    /// TS에서는 function overload, duplicate export 등이 합법
    is_ts: bool = false,

    /// Flow 모드 여부 (.js/.jsx + @flow pragma, .js.flow, 또는 --flow CLI)
    is_flow: bool = false,

    /// Top-Level Await 감지 결과. 모듈의 top-level에서 await가 사용되면 true.
    /// 함수/arrow 내부의 await는 포함하지 않음.
    has_top_level_await: bool = false,

    /// ES 타겟 (--target 옵션). null이면 에러 메시지에서 타겟 이름 생략.
    /// 진단 트리거 자체는 `unsupported` 비트로 판단 — WASM/NAPI 경로에도 적용된다.
    es_target: ?@import("../transformer/compat.zig").ESTarget = null,

    /// 타겟에서 미지원 feature 비트. `top_level_await` 비트가 set이면 ZNTC0001 발생.
    /// CLI/WASM/NAPI 모두 동일한 비트마스크로 타겟 정보를 전달하므로,
    /// 이 필드를 기준으로 진단하면 모든 진입점에서 일관된 동작 보장.
    unsupported: @import("../transformer/compat.zig").UnsupportedFeatures = .{},

    /// 메모리 할당자
    allocator: std.mem.Allocator,

    /// module의 exported name 추적 (중복 export 검사).
    /// key: 내보낸 이름 (default 포함), value: 첫 선언의 span.
    exported_names: std.StringHashMapUnmanaged(Span) = .empty,

    /// numeric const symbol 의 원본 텍스트 사이드테이블 (#2505).
    /// Symbol 에 16B slice 를 박지 않으려고 분리. 보통 numeric const 는 전체 심볼의 극소수.
    /// `setSymbolConstValue` / default-export 경로에서 kind == .number 일 때만 fill.
    numeric_const_texts: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,

    /// class private name 스택 (중첩 class 지원, oxc 방식).
    /// 각 항목은 해당 class body에서 선언된 private name 집합.
    class_private_declared: std.ArrayList(std.StringHashMapUnmanaged(PrivateNameInfo)),

    /// class private name 참조 스택.
    /// 각 항목은 해당 class body에서 참조된 private name 목록 (검증 대기).
    class_private_refs: std.ArrayList(std.ArrayList(PrivateRef)),

    /// label 스택. labeled statement 진입 시 push, 퇴장 시 pop.
    /// 함수 경계에서 saved_label_len으로 저장/복원 (label은 함수를 넘지 못함).
    labels: std.ArrayList(LabelEntry) = undefined,
    /// label fence: 함수 경계에서 외부 label을 숨기기 위한 인덱스.
    /// findLabel은 fence 이후의 label만 검색한다.
    label_fence: usize = 0,
    /// Analyzer-owned stable/decode/private names; map and symbol slices borrow these.
    resolved_names: std.ArrayList([]const u8) = undefined,

    /// per-scope 심볼 검색용 HashMap 배열 (O(1) 조회).
    /// scopes 배열과 같은 인덱스를 공유: scope_maps.items[scope_id] = 해당 스코프의 이름→심볼인덱스 맵.
    /// Keys borrow source or analyzer-owned stable names; value is a symbol index.
    scope_maps: std.ArrayList(std.StringHashMapUnmanaged(usize)),

    /// 원본 AST에서 새 어휘 스코프를 연 노드 → ScopeId. 변환기의 스코프 커서용.
    /// 한 노드가 두 스코프를 열면 안쪽 스코프를 기록한다.
    scope_owner_map: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Lexical use context of an expression; never claims ownership of a scope.
    node_scope_provenance: @import("node_scope_provenance.zig").Map = .empty,
    with_environment_depth: u32 = 0,
    /// A class name syntax node can denote both the outer declaration and the
    /// immutable self binding. Anchor the latter to the class node itself.
    class_self_symbol_map: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    current_visit_node: NodeIndex = .none,
    /// Identifier being visited as the object of a static member expression in
    /// an enum initializer. Parentheses and computed access stop recognition.
    enum_object_base_node: NodeIndex = .none,
    /// Runtime TypeScript namespace bodies execute inside their emitted IIFE.
    /// Their `export` declarations describe namespace properties, not module exports.
    namespace_depth: u32 = 0,
    /// Property symbols shared by multiple declarations of one namespace.
    /// They are not inserted into scope_maps: source locals keep lexical priority.
    namespace_member_groups: std.ArrayList(NamespaceMemberGroup) = .empty,
    /// Exact generated bindings that are local lowering temps, not exported
    /// namespace properties. The transform producer supplies this node set
    /// when reanalyzing its output; names and spans never select exclusions.
    namespace_non_member_bindings: ?*const std.AutoHashMapUnmanaged(u32, void) = null,
    namespace_scope_owners: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Proxy SymbolId -> namespace object SymbolId, consumed by codegen.
    source_owned_retirements: @import("source_owned_retirement.zig").Map = .empty,
    scope_history: @import("scope_frame_history.zig").History = .{},
    namespace_member_owners: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Source nested namespace binding SID -> shared merged member SID.
    namespace_declaration_owners: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Active virtual namespace IIFE parameters, used to prevent nested frames
    /// from choosing the same codegen-visible name. Owns active candidate
    /// buffers; stable symbol names belong to resolved_names instead.
    namespace_iife_param_names: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Borrowed declaration NodeIndex -> parameter spelling from the previous
    /// graph. Lowered namespace member accesses already use these spellings;
    /// reanalysis must bind them to fresh symbols in the same lexical IIFE.
    preserved_namespace_iife_parameter_names: ?*const NamespaceIifeParameterNames = null,
    /// Active virtual enum IIFE parameters, used to avoid capturing an enclosing
    /// generated parameter while visiting nested initializer expressions.
    enum_iife_param_names: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Stable copies stored on virtual enum parameter symbols.
    enum_iife_param_stable_names: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Stable decoded names stored on virtual enum-member symbols.
    enum_member_stable_names: std.ArrayList([]u8) = .empty,
    /// Bare references to preceding members inside an enum initializer resolve
    /// to virtual property symbols owned by the generated enum IIFE scope.
    enum_member_contexts: std.ArrayList(EnumMemberContext) = .empty,
    enum_outer_bindings: std.AutoHashMapUnmanaged(u32, void) = .empty,
    namespace_outer_bindings: std.AutoHashMapUnmanaged(u32, void) = .empty,

    /// 미해결 참조 (unresolved references). resolveIdentifier에서 스코프 체인을 다 올라가도
    /// 선언을 찾지 못한 이름. 번들러 linker가 scope hoisting 시 이 이름들을 예약하여
    /// 모듈 top-level 변수가 글로벌을 shadowing하지 않도록 한다 (Rolldown 방식).
    /// key는 소스 코드 슬라이스 (zero-copy).
    unresolved_references: std.StringHashMapUnmanaged(void) = .empty,
    /// Exact source nodes that resolve to an undeclared global/host name.
    /// Coverage diagnostics must not infer external status from spelling alone.
    unresolved_reference_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Exact unresolved source nodes used as assignment/update targets. Kept
    /// separately so narrow retained-graph proofs can distinguish a read from
    /// a same-spelled write, including shorthand destructuring targets whose
    /// AST leaf still has the `identifier_reference` tag.
    unresolved_reference_write_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Set only by the exact symbol-coverage integration gate; ordinary transpiles
    /// retain the existing name-only unresolved-global representation.
    collect_unresolved_reference_nodes: bool = false,

    /// Forward reference 지원을 위한 pre-declaration 스코프.
    /// visitProgram에서 첫 번째 패스로 top-level 바인딩 이름을 미리 등록한 후,
    /// 두 번째 패스(본 순회)에서 이 스코프의 variable_declaration은 registerBinding을 건너뛴다.
    /// (이미 등록된 이름을 다시 등록하면 재선언 에러가 발생하므로)
    predeclared_scope: ScopeId = .none,

    /// 노드 인덱스 → 심볼 인덱스 매핑. 번들러 linker가 codegen에서 식별자 리네임에 사용.
    /// 식별자 참조/선언 노드만 유효한 값을 가지고, 나머지는 null.
    /// resolveIdentifier/declareSymbol에서 채워진다.
    symbol_ids: std.ArrayList(?u32),

    /// #2869 transformer pre-pass 가 emit 한 runtime helper identifier_reference 노드
    /// 인덱스 (sorted, ascending). caller (transform_prepass) 가 hydrate. 비어있으면
    /// helper-aware path 비활성 — 단일 파일 transpile 등에서는 helper marker 자체가
    /// 없으므로 기존 scope-walk 동작.
    helper_ref_nodes: []const u32 = &.{},
    /// Transform-generated globals that must remain external across graph resync.
    /// Sorted NodeIndex sidecar produced by the bundler transform prepass.
    explicit_global_ref_nodes: []const u32 = &.{},

    /// #2869 helper import_specifier 의 import_binding symbol 을 user scope_maps[0]
    /// 와 격리하는 별도 풀. key = helper local name (e.g. `__extends`, `$eX`), value
    /// = symbols 배열의 인덱스. resolveIdentifier 가 helper marker 노드를 처리할 때
    /// scope_maps 가 아닌 이 풀에서만 lookup.
    helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty,

    /// Initial var-instantiation handoff, keyed by the exact source declaration.
    /// The lexical pass consumes this target into Symbol.annex_b_alias.
    annex_b_variable_targets: std.AutoHashMapUnmanaged(NodeIndex, AnnexBVariableTarget) = .empty,
    parameter_environments: std.AutoHashMapUnmanaged(ScopeId, ScopeId) = .empty,
    function_parameter_names: std.AutoHashMapUnmanaged(ScopeId, std.StringHashMapUnmanaged(SymbolId)) = .empty,
    annex_b_barriers: std.StringHashMapUnmanaged(AnnexBLexicalBarrier) = .empty,

    /// per-reference 배열. resolveIdentifier에서 symbol resolve 성공 시 기록.
    /// mangler liveness 및 위치 기반 최적화(dead store, single-use inline 등) consumer의 입력.
    references: std.ArrayList(symbol_mod.Reference),

    /// OOM 표면화 플래그. void 반환 visitor 내부의 allocation 실패(symbol/reference/const
    /// 기록)는 signature cascade 없이 이 플래그로 잡고, `analyze()` 끝에서
    /// error.OutOfMemory 로 변환한다. 과거엔 그 실패를 조용히 삼켜 symbol/reference 가
    /// 누락된 채 성공 반환 → import elision / mangler liveness 가 잘못된 입력으로
    /// silent miscompile (사용 중 import 제거 등) 위험이 있었다.
    alloc_failed: bool = false,

    /// Annex B: if/else/labeled body에서 function declaration을 만나면
    /// var hoisting conflict check를 건너뛴다.
    /// sloppy mode에서 `if (true) function f() {}` 같은 구문이 let/const와 충돌하지 않도록 한다.
    /// ECMAScript B.3.2/B.3.3: "If replacing the FunctionDeclaration with a VariableStatement
    /// would produce an Early Error, the extension is not applied."
    in_annex_b_context: bool = false,

    /// #1791 type-context 추적. 양수이면 현재 방문 중인 식별자가 TypeScript type
    /// 문맥 (`x: T`, `interface I extends T`, `T[]` 등) 내에 있음. `resolveIdentifier` 가
    /// 생성하는 `Reference.flags` 에 `type_context=true` 로 반영되어, import binding
    /// elision (#1791 Phase D) 이 value-use 와 type-use 를 구분할 수 있게 한다.
    /// 중첩 (`A<B<C>>`) 을 위해 counter. enter/exit 을 짝으로 호출.
    type_context_depth: u16 = 0,
    /// `typeof X` / `keyof X` 처럼 **value 식별자를 type 으로 사용** 할 때 양수. 별도
    /// bit 로 관리해 isolated declarations 등 downstream 에서 구분 가능. Phase D 판정에선
    /// `type_context` 와 동일 취급.
    value_as_type_depth: u16 = 0,

    // ================================================================
    // StmtInfo 사전 수집 (번들러 최적화)
    // ================================================================
    // tree_shaker가 AST를 다시 순회하지 않도록, semantic analysis 중에
    // top-level statement별 declared/referenced 심볼을 수집한다.

    /// StmtInfo 사전 수집 활성화 여부. 번들러 모드에서만 true.
    enable_stmt_info: bool = false,
    /// Exact SymbolId coverage audit can retain declaration-node anchors
    /// without enabling statement indexing or changing optimizer inputs.
    enable_exact_declaration_anchors: bool = false,
    /// Capture actual initial unresolved lookups for post-edit normal form.
    /// It is distinct from a compiler-created explicit global marker.
    enable_source_external_origins: bool = false,
    /// `var` 선언 노드는 문자열 테이블에서 같은 이름의 Span을 공유할 수 있다.
    /// 그런 AST에서는 Span 시작점으로 첫 선언과 재선언을 구분할 수 없으므로,
    /// 방문한 첫 binding NodeIndex를 SymbolId별로 보관한다.
    var_redeclaration_first_nodes: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// import 바인딩/namespace 멤버 변형(`marker = v`/`ns.x = v`/`delete ns.x`) 검출 활성화.
    /// 번들 단계(parse_module)에서만 true — esbuild/rolldown 처럼 *bundle* 시에만 에러
    /// (single-file transpile/transform 은 통과). false 면 checkImportMutation no-op.
    check_import_mutation: bool = false,
    /// Bundling lowers top-level await into an async wrapper, but an export
    /// declaration initialized by `await` can be deferred only with native
    /// async functions. Set when the target supports neither: such an await
    /// is reported as ZNTC0001 instead of leaking a top-level `yield` (#5564).
    reject_exported_top_level_await: bool = false,
    export_declaration_depth: u32 = 0,
    /// 현재 순회 중인 top-level statement 인덱스. visitProgram 2nd pass 에서만 설정되고
    /// 함수/블록 진입 후에도 유지 — 내부 참조를 enclosing top-level stmt 로 귀속시키는 용도.
    /// tree-shaker `stmt_info` 의 referenced_symbols 분배에 사용된다.
    current_top_stmt_idx: ?u32 = null,
    /// #1669: 현재 순회 중인 statement 인덱스 — per-scope 기준 (0부터).
    /// program / function body / block 각각 자체 카운터를 가지며 `visitStmtList` 가
    /// save → per-stmt set → restore 로 관리. `NO_STMT` = stmt list 순회 밖.
    /// single-use inline 등 scope 내부 adjacency 판단 용.
    current_stmt_idx: u32 = symbol_mod.Reference.NO_STMT,
    /// top-level statement 개수 (초기화 완료 후 유효). bundler stmt_info bucket 크기.
    stmt_info_count: u32 = 0,

    const PrivateRef = struct {
        name: []const u8,
        span: Span,
    };

    /// private name의 종류 (중복 검사에서 getter+setter 쌍을 허용하기 위해 구분).
    const PrivateNameKind = enum {
        field,
        method,
        getter,
        setter,
        accessor_pair, // getter+setter 쌍 — read/write 모두 허용
    };

    /// private name 선언 정보 (span + kind).
    const PrivateNameInfo = struct {
        span: Span,
        kind: PrivateNameKind,
    };

    const LabelEntry = struct {
        name: []const u8,
        span: Span,
        is_loop: bool,
    };

    const EnumMemberBinding = struct {
        name_span: Span,
        name: []const u8,
        symbol_id: ?u32 = null,
    };

    const EnumMemberName = struct {
        text: []const u8,
        owned: ?[]u8 = null,
    };

    const EnumIifeParameter = struct {
        name: []const u8,
        symbol_id: u32,
    };

    const EnumMemberContext = struct {
        scope_id: ScopeId,
        parameter_symbol_id: ?u32 = null,
        members: std.StringHashMapUnmanaged(EnumMemberBinding) = .empty,
        owned_member_names: std.ArrayList([]u8) = .empty,
    };

    const AnnexBLexicalBarrier = struct { count: u32, owned: bool };

    const AnnexBVariableTarget = struct {
        variable: SymbolId,
    };

    pub fn init(allocator: std.mem.Allocator, ast: *Ast) SemanticAnalyzer {
        return .{
            .ast = ast,
            .scopes = .empty,
            .symbols = .empty,
            .exported_names = .empty,
            .class_private_declared = .empty,
            .class_private_refs = .empty,
            .labels = .empty,
            .resolved_names = .empty,
            .scope_maps = .empty,
            .scope_owner_map = .empty,
            .class_self_symbol_map = .empty,
            .unresolved_references = .empty,
            .unresolved_reference_nodes = .empty,
            .symbol_ids = .empty,
            .references = .empty,
            .errors = .empty,
            .allocator = allocator,
        };
    }

    /// 변환 패스가 사용할 append-only 의미 정보 편집기를 만든다.
    pub fn beginEdit(self: *SemanticAnalyzer) @import("editor.zig").Error!@import("editor.zig").SemanticEditor {
        var editor = try @import("editor.zig").SemanticEditor.init(
            self.allocator,
            self.ast,
            self.symbols.items,
            self.scopes.items,
            self.scope_maps.items,
            self.scope_owner_map,
            self.references.items,
            self.symbol_ids.items,
            self.helper_scope_map,
        );
        errdefer editor.deinit();
        try editor.importScopeHistory(self.scope_history);
        try editor.importNodeScopeProvenance(self.node_scope_provenance);
        try editor.importSourceOwnedRetirements(self.source_owned_retirements);
        return editor;
    }

    /// 트랜스포머가 갱신한 배열을 받는다. 이전 배열도 같은 모듈 arena가 소유한다.
    /// 개별 deinit은 하지 않고 arena가 변환 종료 시 일괄 해제한다.
    pub fn applyEdit(self: *SemanticAnalyzer, result: @import("editor.zig").SemanticEditor.Result) void {
        self.symbols = result.symbols;
        self.source_owned_retirements = result.source_owned_retirements;
        self.scope_history = result.scope_history;
        self.scopes = std.ArrayList(Scope).fromOwnedSlice(result.scopes);
        self.scope_maps = std.ArrayList(std.StringHashMapUnmanaged(usize)).fromOwnedSlice(result.scope_maps);
        self.scope_owner_map = result.scope_owner_map;
        self.node_scope_provenance = result.node_scope_provenance;
        self.helper_scope_map = result.helper_scope_map;
        self.references = std.ArrayList(symbol_mod.Reference).fromOwnedSlice(result.references);
        self.symbol_ids = std.ArrayList(?u32).fromOwnedSlice(result.symbol_ids);
    }

    pub fn deinit(self: *SemanticAnalyzer) void {
        // allocPrint으로 할당된 에러 메시지/힌트 해제
        for (self.errors.items) |err| {
            self.allocator.free(err.message);
            if (err.hint) |hint| self.allocator.free(hint);
            if (err.labels.len > 0) self.allocator.free(err.labels);
        }
        self.scopes.deinit(self.allocator);
        self.symbols.deinit(self.allocator);
        for (self.scope_maps.items) |*m| m.deinit(self.allocator);
        self.scope_maps.deinit(self.allocator);
        self.scope_owner_map.deinit(self.allocator);
        self.allocator.free(self.scope_history.source_scopes);
        self.allocator.free(self.scope_history.source_owners);
        self.allocator.free(self.scope_history.source_initializers);
        self.allocator.free(self.scope_history.source_computed_awaits);
        self.allocator.free(self.scope_history.source_class_keys);
        self.allocator.free(self.scope_history.worklet_class_creators);
        self.allocator.free(self.scope_history.lowered_worklet_classes);
        self.allocator.free(self.scope_history.source_dropped_statements);
        self.allocator.free(self.scope_history.source_drop_edges);
        self.allocator.free(self.scope_history.events);
        self.implicit_arguments_owners.deinit(self.allocator);
        self.annex_b_variable_targets.deinit(self.allocator);
        self.parameter_environments.deinit(self.allocator);
        var parameter_maps = self.function_parameter_names.valueIterator();
        while (parameter_maps.next()) |map| map.deinit(self.allocator);
        self.function_parameter_names.deinit(self.allocator);
        self.annex_b_barriers.deinit(self.allocator);
        self.node_scope_provenance.deinit(self.allocator);
        self.class_self_symbol_map.deinit(self.allocator);
        for (self.namespace_member_groups.items) |*group| group.members.deinit(self.allocator);
        self.namespace_member_groups.deinit(self.allocator);
        self.namespace_scope_owners.deinit(self.allocator);
        self.namespace_member_owners.deinit(self.allocator);
        self.source_owned_retirements.deinit(self.allocator);
        self.namespace_declaration_owners.deinit(self.allocator);
        self.namespace_iife_param_names.deinit(self.allocator);
        self.enum_iife_param_names.deinit(self.allocator);
        for (self.enum_iife_param_stable_names.items) |name| self.allocator.free(name);
        self.enum_iife_param_stable_names.deinit(self.allocator);
        for (self.enum_member_stable_names.items) |name| self.allocator.free(name);
        self.enum_member_stable_names.deinit(self.allocator);
        for (self.enum_member_contexts.items) |*context| {
            context.members.deinit(self.allocator);
            for (context.owned_member_names.items) |name| self.allocator.free(name);
            context.owned_member_names.deinit(self.allocator);
        }
        self.enum_member_contexts.deinit(self.allocator);
        self.enum_outer_bindings.deinit(self.allocator);
        self.namespace_outer_bindings.deinit(self.allocator);
        self.exported_names.deinit(self.allocator);
        // #4221: 키는 전부 dupe 사본 (소유) — 함께 해제.
        var unres_it = self.unresolved_references.keyIterator();
        while (unres_it.next()) |k| self.allocator.free(k.*);
        self.unresolved_references.deinit(self.allocator);
        self.unresolved_reference_nodes.deinit(self.allocator);
        self.unresolved_reference_write_nodes.deinit(self.allocator);
        self.labels.deinit(self.allocator);
        // Stable declaration and private names share one owner.
        for (self.resolved_names.items) |name| {
            self.allocator.free(name);
        }
        self.resolved_names.deinit(self.allocator);
        self.errors.deinit(self.allocator);
        self.symbol_ids.deinit(self.allocator);
        self.helper_scope_map.deinit(self.allocator);
        self.var_redeclaration_first_nodes.deinit(self.allocator);
        self.references.deinit(self.allocator);
        self.numeric_const_texts.deinit(self.allocator);
        for (self.class_private_declared.items) |*map| map.deinit(self.allocator);
        self.class_private_declared.deinit(self.allocator);
        for (self.class_private_refs.items) |*list| list.deinit(self.allocator);
        self.class_private_refs.deinit(self.allocator);
    }

    // ================================================================
    // 공개 API
    // ================================================================

    /// 분석을 실행한다. AST의 루트(마지막 노드 = program)부터 시작.
    pub fn analyze(self: *SemanticAnalyzer) AllocError!void {
        var scope = @import("../profile.zig").begin(.semantic);
        defer scope.end();

        if (self.ast.nodes.items.len == 0) return;

        // symbol_ids 배열 초기화: 노드 수만큼 null로 채움
        try self.symbol_ids.ensureTotalCapacity(self.allocator, self.ast.nodes.items.len);
        self.symbol_ids.items.len = self.ast.nodes.items.len;
        @memset(self.symbol_ids.items, null);

        // references capacity hint: 경험적으로 참조는 노드 수의 ~25% 정도.
        // 하한을 미리 확보해 growth realloc 횟수를 줄인다 (measured ~11회 → ~2회).
        try self.references.ensureTotalCapacity(self.allocator, self.ast.nodes.items.len / 4);

        const root_idx: NodeIndex = self.ast.transformed_root orelse
            @as(NodeIndex, @fromBackingInt(@intCast(@as(u32, @intCast(self.ast.nodes.items.len - 1)))));
        try self.visitNode(root_idx);

        // void visitor 내부에서 삼킨 allocation 실패를 여기서 표면화 — symbol/reference 가
        // 누락된 분석 결과가 transform/codegen 으로 흘러가 silent miscompile 되는 것 방지.
        if (self.alloc_failed) return error.OutOfMemory;
        if (self.enable_source_external_origins) {
            var origins = self.node_scope_provenance.valueIterator();
            while (origins.next()) |entry| {
                if (entry.source_external) |*origin| {
                    if (origin.source_scope.isNone() or origin.source_scope.toIndex() >= self.scopes.items.len) std.debug.panic("initial external lookup lost its birth scope", .{});
                    origin.source_frame = self.scopes.items[origin.source_scope.toIndex()];
                    const execution = @import("scope.zig").enclosingExecUnit(self.scopes.items, origin.source_scope) orelse
                        std.debug.panic("initial external lookup has no execution scope", .{});
                    origin.execution_scope = @fromBackingInt(execution);
                    origin.execution_frame = self.scopes.items[execution];
                }
            }
            // Seal the baseline at initial-analysis completion, before any
            // lowerer can create a frame or retag an existing owner node.
            var history = @import("scope_frame_history.zig").Recorder.init(self.allocator, self.ast, self.scopes.items, &self.scope_owner_map) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                std.debug.panic("invalid initial scope history: {s}", .{@errorName(err)});
            };
            errdefer history.deinit(self.allocator);
            self.scope_history = history.finish(self.allocator) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                std.debug.panic("invalid initial scope history publication: {s}", .{@errorName(err)});
            };
        }
    }

    // ================================================================
    // 스코프 관리
    // ================================================================

    /// 현재 스코프부터 root까지 각 Scope의 bool 필드(`field_offset`에 해당)를 true로 set.
    /// rolldown/oxc 방식: direct eval / with은 포함 스코프와 모든 상위 스코프의
    /// 바인딩을 동적으로 참조할 수 있으므로 mangling 대상에서 제외되어야 한다.
    fn markScopeFieldToRoot(self: *SemanticAnalyzer, comptime field: []const u8) void {
        var cur = self.current_scope;
        while (!cur.isNone()) {
            const idx = cur.toIndex();
            if (idx >= self.scopes.items.len) break;
            const ptr = &@field(self.scopes.items[idx], field);
            if (ptr.*) break; // 이미 전파됨
            ptr.* = true;
            cur = self.scopes.items[idx].parent;
        }
    }

    /// 새 스코프를 생성하고 진입한다. 반환값: 이전 스코프 ID (나갈 때 복원용).
    ///
    /// strict mode 는 하향 sticky 다(ECMAScript): 부모 스코프가 strict 면 자식도
    /// strict. 호출부는 모듈-전역 플래그(`self.is_strict_mode`)만 넘기므로, class
    /// body(항상 strict, 10.2.1) 안의 메서드/블록이 strict 를 잃지 않도록 여기서
    /// 부모의 `is_strict` 를 OR 한다.
    fn enterScope(self: *SemanticAnalyzer, kind: ScopeKind, is_strict: bool) AllocError!ScopeId {
        const parent = self.current_scope;
        const parent_strict = if (!parent.isNone())
            self.scopes.items[parent.toIndex()].is_strict
        else
            false;
        const intrinsically_strict = kind == .module or kind == .class_body or kind == .class_static_block;
        const new_id: ScopeId = @fromBackingInt(@intCast(@as(u32, @intCast(self.scopes.items.len))));
        try self.scopes.append(self.allocator, .{
            .parent = parent,
            .kind = kind,
            .is_strict = is_strict or parent_strict or intrinsically_strict,
        });
        // scope_maps는 scopes와 동일 인덱스를 공유 — 빈 HashMap 추가
        try self.scope_maps.append(self.allocator, .empty);
        if (!self.current_visit_node.isNone()) {
            try self.scope_owner_map.put(self.allocator, @backingInt(self.current_visit_node), @backingInt(new_id));
        }
        self.current_scope = new_id;
        return parent;
    }

    // ================================================================
    // Label 관리
    // ================================================================

    /// label 스택의 현재 길이를 저장한다. 함수 경계에서 복원용.
    fn saveLabelLen(self: *SemanticAnalyzer) usize {
        const saved = self.label_fence;
        // 함수 경계에서 label fence를 현재 위치로 설정.
        // findLabel은 fence 이후의 label만 검색한다.
        self.label_fence = self.labels.items.len;
        return saved;
    }

    /// label fence를 복원하고, 함수 내부에서 추가된 label을 제거한다.
    fn restoreLabelLen(self: *SemanticAnalyzer, saved: usize) void {
        self.labels.shrinkRetainingCapacity(self.label_fence);
        self.label_fence = saved;
    }

    /// label 이름으로 검색한다. 없으면 null.
    /// 이름은 원문 슬라이스라 `l\u0061b` 와 `lab` 이 같은 label 이 되도록 escape 를 풀어 비교한다 (#5825).
    fn findLabel(self: *const SemanticAnalyzer, name: []const u8) ?LabelEntry {
        var i = self.labels.items.len;
        // label_fence 이후의 label만 검색 (함수 경계 외부 label 숨김)
        while (i > self.label_fence) {
            i -= 1;
            if (Scanner.identifierNamesEqual(self.labels.items[i].name, name)) {
                return self.labels.items[i];
            }
        }
        return null;
    }

    /// top-level await가 타겟에서 미지원일 때 진단을 발생시킨다.
    /// `unsupported.top_level_await` 비트 기반 — CLI/WASM/NAPI 모두 동일 경로로 트리거.
    /// es_target이 명시됐으면 메시지에 이름 포함, 없으면 일반 문구.
    fn emitTopLevelAwaitDiag(self: *SemanticAnalyzer, span: Span) !void {
        if (!self.unsupported.top_level_await) return;

        const msg = if (self.es_target) |t|
            try std.fmt.allocPrint(self.allocator, "Top-level await is not available in the configured target environment ({s})", .{@tagName(t)})
        else
            try self.allocator.dupe(u8, "Top-level await is not available in the configured target environment");

        try self.errors.append(self.allocator, .{
            .span = span,
            .message = msg,
            .kind = .semantic,
            .code = .top_level_await_target,
        });
    }

    fn isInsideFunctionScope(self: *const SemanticAnalyzer) bool {
        return scope_mod.anyAncestor(self.scopes.items, self.current_scope, struct {
            fn pred(sc: scope_mod.Scope) bool {
                return sc.kind == .function;
            }
        }.pred);
    }

    /// `if (x) function f() {}` 처럼 if/else 본문이 곧 함수 선언인지 (Annex B.3.4).
    fn isFunctionDeclarationNode(self: *const SemanticAnalyzer, idx: NodeIndex) bool {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return false;
        return self.ast.getNode(idx).tag == .function_declaration;
    }

    /// 현재 스코프가 strict mode인지 확인한다.
    fn isCurrentStrict(self: *const SemanticAnalyzer) bool {
        if (self.is_strict_mode or self.is_module) return true;
        if (!self.current_scope.isNone()) {
            return self.scopes.items[self.current_scope.toIndex()].is_strict;
        }
        return false;
    }

    /// 스코프에서 나간다. enterScope의 반환값을 전달.
    fn exitScope(self: *SemanticAnalyzer, saved_scope: ScopeId) void {
        self.current_scope = saved_scope;
    }

    // ================================================================
    // Class Private Name 추적 (oxc 방식)
    // ================================================================

    /// class body 진입 시 private name 스코프를 push한다.
    fn pushClassScope(self: *SemanticAnalyzer) AllocError!void {
        try self.class_private_declared.append(self.allocator, .empty);
        try self.class_private_refs.append(self.allocator, .empty);
    }

    /// class body 퇴장 시 private name 참조를 검증하고 pop한다.
    fn popClassScope(self: *SemanticAnalyzer) AllocError!void {
        if (self.class_private_declared.items.len == 0) return;

        var declared = self.class_private_declared.pop() orelse return;
        defer declared.deinit(self.allocator);
        var refs = self.class_private_refs.pop() orelse return;
        defer refs.deinit(self.allocator);

        // 참조된 private name 이 현재 class 혹은 외부 class 에 선언되었는지 확인.
        // 선언 kind (method/getter/setter) 와 read/write 정합성은 런타임 검사 사항이라
        // static 에서는 다루지 않는다 (ECMA §7.3.30 PrivateSet / §7.3.29 PrivateGet).
        for (refs.items) |ref| {
            if (declared.contains(ref.name)) continue;
            var found = false;
            for (self.class_private_declared.items) |outer| {
                if (outer.contains(ref.name)) {
                    found = true;
                    break;
                }
            }
            if (!found) try self.addPrivateNameError(ref.span, ref.name);
        }
    }

    /// private name을 현재 class scope에 선언 등록한다.
    fn declarePrivateName(self: *SemanticAnalyzer, name: []const u8, span: Span, kind: PrivateNameKind) AllocError!void {
        if (self.class_private_declared.items.len == 0) return;
        var current = &self.class_private_declared.items[self.class_private_declared.items.len - 1];

        if (current.get(name)) |existing| {
            // getter+setter 쌍은 허용 (순서 무관) — accessor_pair로 업그레이드
            const is_accessor_pair = (existing.kind == .getter and kind == .setter) or
                (existing.kind == .setter and kind == .getter);
            if (!is_accessor_pair) {
                const msg = try std.fmt.allocPrint(self.allocator, "Private field '{s}' has already been declared", .{name});
                try self.addErrorMsgCodeWithPrevious(span, msg, .private_redeclared, existing.span);
                return;
            }
            // getter+setter 쌍 확인됨 → accessor_pair로 업데이트
            try current.put(self.allocator, name, .{ .span = span, .kind = .accessor_pair });
            return;
        }
        try current.put(self.allocator, name, .{ .span = span, .kind = kind });
    }

    // Takes one allocator-backed allocation, including on append failure.
    // Borrowed source and names already registered must never enter here.
    fn registerOwnedName(self: *SemanticAnalyzer, name: []const u8) AllocError!void {
        self.resolved_names.append(self.allocator, name) catch |err| {
            self.allocator.free(name);
            return err;
        };
    }

    /// identifier 텍스트에서 unicode escape sequence를 해석하여 StringValue를 반환한다.
    /// ECMAScript 사양에 따르면 private name 비교는 StringValue 기준이므로
    /// `#\u{6F}`와 `#o`는 같은 이름이다.
    /// escape가 없으면 원본 슬라이스를 그대로 반환 (할당 없음).
    /// escape가 있으면 allocator로 새 문자열을 할당하여 반환한다.
    fn resolvePrivateName(self: *SemanticAnalyzer, raw: []const u8) AllocError![]const u8 {
        // escape가 없으면 그대로 반환
        if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw;

        // escape가 포함된 경우: 디코딩하여 새 문자열 생성
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        var i: usize = 0;

        while (i < raw.len) {
            if (raw[i] == '\\' and i + 1 < raw.len and raw[i + 1] == 'u') {
                i += 2; // skip \u
                var codepoint: u32 = 0;
                if (i < raw.len and raw[i] == '{') {
                    // \u{XXXX} 형식 (가변 길이)
                    i += 1; // skip {
                    while (i < raw.len and raw[i] != '}') {
                        const digit = std.fmt.charToDigit(raw[i], 16) catch return raw;
                        codepoint = codepoint * 16 + digit;
                        i += 1;
                    }
                    if (i < raw.len) i += 1; // skip }
                } else {
                    // \uXXXX 형식 (4자리 고정)
                    var j: usize = 0;
                    while (j < 4 and i < raw.len) : (j += 1) {
                        const digit = std.fmt.charToDigit(raw[i], 16) catch return raw;
                        codepoint = codepoint * 16 + digit;
                        i += 1;
                    }
                }
                // 유효 범위 검증 후 UTF-8로 인코딩
                if (codepoint > 0x10FFFF) return raw;
                var encode_buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(@intCast(codepoint), &encode_buf) catch return raw;
                try buf.appendSlice(self.allocator, encode_buf[0..len]);
            } else {
                try buf.append(self.allocator, raw[i]);
                i += 1;
            }
        }

        const result = try self.allocator.dupe(u8, buf.items);
        // 할당된 문자열을 추적하여 deinit에서 해제
        try self.registerOwnedName(result);
        return result;
    }

    /// private name 참조를 기록한다 (class body 퇴장 시 검증).
    fn usePrivateName(self: *SemanticAnalyzer, name: []const u8, span: Span) AllocError!void {
        if (self.class_private_refs.items.len == 0) {
            // class 밖에서 private name 참조 → 즉시 에러
            try self.addPrivateNameError(span, name);
            return;
        }
        var current = &self.class_private_refs.items[self.class_private_refs.items.len - 1];
        try current.append(self.allocator, .{ .name = name, .span = span });
    }

    /// 현재 class scope 안에 있는지 (private name 참조 가능 여부).
    fn inClassScope(self: *const SemanticAnalyzer) bool {
        return self.class_private_declared.items.len > 0;
    }

    /// private_field_expression 노드에서 private name을 추출하고 참조를 기록한다.
    /// read / write (assignment LHS, update_expression) 진입 모두에서 동일하게 사용.
    fn visitPrivateFieldExpr(self: *SemanticAnalyzer, extra: u32, recognize_enum_object: bool) AllocError!void {
        if (self.ast.hasExtra(extra, 1)) {
            const prop_idx = self.ast.readExtraNode(extra, 1);
            if (!prop_idx.isNone() and @backingInt(prop_idx) < self.ast.nodes.items.len) {
                const prop_node = self.ast.getNode(prop_idx);
                if (prop_node.tag == .private_identifier) {
                    const raw = self.ast.getText(prop_node.span);
                    const name = try self.resolvePrivateName(raw);
                    try self.usePrivateName(name, prop_node.span);
                }
            }
        }
        try self.visitMemberObject(extra, recognize_enum_object);
    }

    /// Visit a member's object while optionally marking its bare identifier.
    /// Only static access opts in; TS wrappers erase, parentheses remain a boundary.
    fn visitMemberObject(self: *SemanticAnalyzer, extra: u32, recognize_enum_object: bool) AllocError!void {
        if (!self.ast.hasExtra(extra, 0)) return;
        const object_idx = self.ast.readExtraNode(extra, 0);
        var candidate = object_idx;
        var guard: u8 = 0;
        while (!candidate.isNone() and @backingInt(candidate) < self.ast.nodes.items.len and guard < 64) : (guard += 1) {
            const node = self.ast.getNode(candidate);
            if (!ast_mod.Node.Tag.isTransparentTypeWrapper(node.tag)) break;
            candidate = node.data.unary.operand;
        }
        const saved_object_base = self.enum_object_base_node;
        self.enum_object_base_node = if (recognize_enum_object and !candidate.isNone() and @backingInt(candidate) < self.ast.nodes.items.len and
            self.ast.getNode(candidate).tag == .identifier_reference)
            candidate
        else
            .none;
        defer self.enum_object_base_node = saved_object_base;
        try self.visitNode(object_idx);
    }

    // ================================================================
    // 심볼 등록 + 재선언 검증
    // ================================================================

    /// 심볼을 현재 스코프에 등록한다.
    /// var는 가장 가까운 var scope(function/global/module)에 등록.
    /// let/const/class는 현재 블록 스코프에 등록.
    /// 중복 선언이면 에러를 추가한다.
    fn declareSymbol(self: *SemanticAnalyzer, name_span: Span, kind: SymbolKind, decl_span: Span) AllocError!void {
        return self.declareSymbolWithNode(name_span, kind, decl_span, null);
    }

    fn declareSymbolWithNode(self: *SemanticAnalyzer, name_span: Span, kind: SymbolKind, decl_span: Span, node_idx: ?u32) AllocError!void {
        const is_synthetic_name = name_span.start & ast_mod.Ast.STRING_TABLE_BIT != 0;
        // transformer 가 `addString` 으로 만든 이름(string_table span)은 owned 복사 — symbol
        // `synthetic_name` / scope_map 키로 raw 슬라이스를 들고 가면 dangling (#3100).
        const raw_name_text = try self.ast.getTextStable(self.allocator, name_span);
        if (is_synthetic_name) try self.registerOwnedName(raw_name_text);
        var name_text = raw_name_text;
        if (!is_synthetic_name) {
            name_text = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, raw_name_text);
            if (name_text.ptr != raw_name_text.ptr) try self.registerOwnedName(name_text);
        }

        // function-like 선언의 스코핑 규칙:
        // - var scope(global/function/module) 안에서 직접 선언: var scope에 등록 (호이스팅)
        // - 블록 스코프 안에서 선언: 블록 스코프에 등록 (ECMAScript B.3.2, 13.2.14)
        //   블록 안의 function/generator/async function은 LexicallyDeclaredNames에 포함
        const target_scope = if (kind == .variable_var)
            self.findVarScope()
        else if (kind.isFunctionLike()) blk: {
            // 현재 스코프가 var scope이면 그대로, 아니면 현재 블록 스코프에 등록
            if (!self.current_scope.isNone()) {
                const current = self.scopes.items[self.current_scope.toIndex()];
                if (!current.kind.isVarScope()) {
                    break :blk self.current_scope;
                }
            }
            break :blk self.findVarScope();
        } else self.current_scope;

        // Annex B 예외: if/else body의 function declaration은 sloppy mode에서
        // 모든 재선언/호이스팅 충돌 검사를 건너뛴다.
        // ECMAScript B.3.2/B.3.3: "If replacing the FunctionDeclaration with a VariableStatement
        // would produce an Early Error, the extension is not applied" — 에러가 아니라 무시.
        const is_function_expression_name = if (!self.current_visit_node.isNone() and node_idx != null) blk: {
            const owner = self.ast.getNode(self.current_visit_node);
            break :blk owner.tag == .function_expression and
                @backingInt(self.ast.readExtraNode(owner.data.extra, ast_mod.FunctionExtra.name)) == node_idx.?;
        } else false;
        const is_annex_b_fn = !is_function_expression_name and self.in_annex_b_context and kind.isFunctionLike();
        if (is_annex_b_fn) {
            if (self.findSymbolInScope(target_scope, name_text)) |existing| {
                if (existing.kind.isBlockScoped() or existing.kind.isFunctionLike()) {
                    return;
                }
            }
        }

        // 재선언 검증: 같은 스코프에서 같은 이름의 심볼이 있는지 확인
        if (!is_annex_b_fn) {
            if (self.findSymbolInScope(target_scope, name_text)) |existing| {
                if (!self.canRedeclare(existing.kind, kind, target_scope)) {
                    try self.addRedeclarationError(decl_span, name_text, existing.declaration_span);
                    return;
                }
                // JS spec: 매개변수 + 같은 이름 var 는 동일 binding (var hoisting). 새 symbol
                // 만들면 mangler 가 두 binding 으로 처리해 \`function f(fn){var fn=...}\` 의
                // 매개변수가 reference 와 다르게 mangle 됨 (#2976 express \`Router.use(fn)\`).
                // var 스코프에서 같은 이름의 함수 선언 여럿, 또는 var 와 함수 선언도 바인딩 하나다. 새 심볼을
                // 만들면 앞 심볼이 스코프 맵에서 밀려나 선언도 참조도 없는 고아가 되고, 그 심볼에 쓰는
                // `var f = …` 문장은 번들 tree shaker 가 지운다 (#5803). 먼저 선언된 종류를 유지한다.
                if (!self.isCurrentStrict() and kind == .function_decl and existing.kind == .function_decl and
                    !target_scope.isNone() and !self.scopes.items[target_scope.toIndex()].kind.isVarScope())
                {
                    const existing_id = self.findSymbolIndexInScope(target_scope, name_text).?;
                    if (node_idx) |ni| if (ni < self.symbol_ids.items.len) {
                        self.symbol_ids.items[ni] = @intCast(existing_id);
                    };
                    self.recordDeclareRef(@intCast(existing_id), target_scope, node_idx);
                    return;
                }
                const same_var_scope_function = (kind.isFunctionLike() or kind == .variable_var) and
                    (existing.kind.isFunctionLike() or existing.kind == .variable_var) and
                    (kind.isFunctionLike() or existing.kind.isFunctionLike()) and
                    !target_scope.isNone() and self.scopes.items[target_scope.toIndex()].kind.isVarScope();
                // A simple-parameter function declaration initializes that same
                // function-environment binding (including mapped arguments).
                // Non-simple parameters live in a different scope and cannot
                // enter this exact current-scope reuse path.
                const same_parameter_function = !is_function_expression_name and kind.isFunctionLike() and
                    existing.kind == .parameter and !target_scope.isNone() and
                    self.scopes.items[target_scope.toIndex()].kind.isVarScope();
                // 느슨한 모드의 `function f(a, a) {}` 는 바인딩이 하나이고 마지막 인자가 값이 된다.
                const same_parameter = kind == .parameter and existing.kind == .parameter;
                if ((kind == .variable_var and (existing.kind == .parameter or existing.kind == .variable_var)) or
                    same_var_scope_function or same_parameter_function or same_parameter)
                {
                    if (self.findSymbolIndexInScope(target_scope, name_text)) |existing_sym_idx| {
                        if (node_idx) |ni| {
                            if (ni < self.symbol_ids.items.len) {
                                self.symbol_ids.items[ni] = @intCast(existing_sym_idx);
                            }
                        }
                        // 함수 선언 문장은 쓰기 참조가 없으므로 선언 행을 남겨야 번들 tree shaker 가
                        // 그 문장을 이 심볼의 선언으로 보고 지우지 않는다(마지막 선언이 값).
                        // 노드 없는 1st pass 병합은 행을 남기지 않는다 — 방문 때 노드와 함께 남긴다.
                        if ((same_var_scope_function or same_parameter_function) and kind.isFunctionLike() and node_idx != null)
                            self.recordDeclareRef(@intCast(existing_sym_idx), target_scope, node_idx);
                        return;
                    }
                }
            }
        }

        // var/function-like의 경우 블록 스코프 체인에서도 충돌 체크
        // let x; { var x; } → 에러 (var가 호이스팅되어 let과 같은 스코프에 도달)
        if (!is_annex_b_fn and (kind == .variable_var or kind.isFunctionLike())) {
            if (try self.checkVarHoistingConflict(target_scope, name_text, decl_span)) return;
        }

        // 역방향: let/const/class/function-like 선언 시,
        // 같은 block 경로에서 선언된 var가 있으면 충돌 (LexicallyDeclaredNames ∩ VarDeclaredNames)
        // { var f; let f; } → 에러, but { let f; } 밖의 var f → 충돌 아님
        if (!is_annex_b_fn and (kind.isBlockScoped() or (kind.isFunctionLike() and !target_scope.isNone() and
            !self.scopes.items[target_scope.toIndex()].kind.isVarScope())))
        {
            if (try self.checkLexicalVarConflict(target_scope, name_text, decl_span)) return;
        }

        var parameter_copy: symbol_mod.ParameterBodyVarCopy = .{};
        if (kind == .variable_var) {
            if (self.parameter_environments.get(target_scope)) |parameter_scope| {
                if (self.findSymbolIndexInScope(parameter_scope, name_text)) |parameter| {
                    if (self.symbols.items[parameter].kind == .parameter)
                        parameter_copy.parameter_source = @fromBackingInt(@as(u32, @intCast(parameter)));
                }
            }
        }
        const sym_index = self.symbols.items.len;
        var decl_flags = kind.declFlags();
        if (is_annex_b_fn) decl_flags.is_annex_b_function = true;
        try self.symbols.append(self.allocator, .{
            .name = name_span,
            .scope_id = target_scope,
            .kind = kind,
            .decl_flags = decl_flags,
            .declaration_span = decl_span,
            .origin_scope = self.current_scope,
            .synthetic_name = if (is_synthetic_name) name_text else "",
            .parameter_copy = parameter_copy,
            .binding_instantiation = .{ .parameter_copy = !parameter_copy.parameter_source.isNone() },
        });

        // symbol_ids에 선언 노드 기록
        if (node_idx) |ni| {
            if (ni < self.symbol_ids.items.len) {
                self.symbol_ids.items[ni] = @intCast(sym_index);
            }
        }

        // per-scope HashMap에도 등록 (O(1) 검색용)
        if (!target_scope.isNone()) {
            self.scopes.items[target_scope.toIndex()].symbol_count += 1;
            const target_map = &self.scope_maps.items[target_scope.toIndex()];
            try target_map.put(self.allocator, name_text, sym_index);
            // Keep the original source spelling for graph/linker consumers while
            // making canonical references resolve through the same O(1) key.
            if (!std.mem.eql(u8, raw_name_text, name_text)) {
                try target_map.put(self.allocator, raw_name_text, sym_index);
            }
        }

        // StmtInfo 사전 수집: 선언 위치를 references 에 declare 플래그로 기록. #1669 부터 모든 scope.
        // top-level (scope_id==0) 은 bundler stmt_info bucket 분배, 함수/블록 내부는
        // per-scope stmt index 로 optimizer pass (single-use inline 등) 가 소비.
        self.recordDeclareRef(@intCast(sym_index), target_scope, node_idx);
    }

    /// The inner class self binding is immutable and is visible in heritage
    /// and body. A declaration's one name syntax node keeps the outer SymbolId;
    /// its inner SymbolId is anchored by class_self_symbol_map.
    fn declareClassInnerName(self: *SemanticAnalyzer, name_span: Span, node_idx: ?u32) AllocError!u32 {
        const before_len = self.symbols.items.len;
        try self.declareSymbolWithNode(name_span, .class_decl, name_span, node_idx);
        if (self.symbols.items.len == before_len) std.debug.panic("class self binding was not declared", .{});
        self.symbols.items[before_len].decl_flags.is_const = true;
        self.symbols.items[before_len].decl_flags.preserve_class_name = true;
        return @intCast(before_len);
    }

    /// 선언을 `references` 배열에 `flags.declare` 로 기록. #1669.
    /// 번들러 stmt_info 또는 exact coverage audit 중 하나가 활성화된 경우 기록.
    /// `scope_id` 는 선언 대상 scope — top-level 판별은 buildFromSemantic 에서 수행.
    /// `stmt_idx` (enclosing top-level) 는 bundler bucket 분배용, `scope_stmt_idx` 는 per-scope
    /// adjacency 검사용 — 둘 다 저장한다.
    fn recordDeclareRef(self: *SemanticAnalyzer, sym_index: u32, scope_id: ScopeId, declaration_node_index: ?u32) void {
        if (!self.enable_stmt_info and !self.enable_exact_declaration_anchors) return;
        if (!self.enable_exact_declaration_anchors and self.enable_stmt_info and self.current_stmt_idx == symbol_mod.Reference.NO_STMT) return;
        self.references.append(self.allocator, .{
            .node_index = .none,
            .declaration_node_index = if (declaration_node_index) |raw| @fromBackingInt(@intCast(raw)) else .none,
            .scope_id = scope_id,
            .symbol_id = @fromBackingInt(@intCast(sym_index)),
            .stmt_idx = if (self.enable_stmt_info) self.current_top_stmt_idx orelse symbol_mod.Reference.NO_STMT else symbol_mod.Reference.NO_STMT,
            .scope_stmt_idx = if (self.enable_stmt_info) self.current_stmt_idx else symbol_mod.Reference.NO_STMT,
            .flags = .{ .declare = true },
        }) catch {
            self.alloc_failed = true;
        };
    }

    /// 가장 가까운 var scope(function/global/module)를 찾는다.
    fn findVarScope(self: *const SemanticAnalyzer) ScopeId {
        var scope_id = self.current_scope;
        while (!scope_id.isNone()) {
            const scope = self.scopes.items[scope_id.toIndex()];
            if (scope.kind.isVarScope()) return scope_id;
            scope_id = scope.parent;
        }
        return self.current_scope; // fallback (shouldn't happen)
    }

    /// 특정 스코프에서 이름으로 심볼 인덱스를 찾는다. 경계/.none/empty 매핑은 null.
    fn findSymbolIndexInScope(self: *SemanticAnalyzer, scope_id: ScopeId, name: []const u8) ?usize {
        if (scope_id.isNone()) return null;
        const idx = scope_id.toIndex();
        if (idx >= self.scope_maps.items.len) return null;
        const scope_map = &self.scope_maps.items[idx];
        if (scope_map.get(name)) |sym_idx| {
            if (sym_idx < self.symbols.items.len) return sym_idx;
            return null;
        }
        const decoded_name = Scanner.decodeIdentifierEscapesAlloc(self.allocator, name) catch {
            self.alloc_failed = true;
            return null;
        };
        defer if (decoded_name.ptr != name.ptr) self.allocator.free(decoded_name);
        if (std.mem.eql(u8, decoded_name, name)) return null;
        const sym_idx = scope_map.get(decoded_name) orelse return null;
        if (sym_idx >= self.symbols.items.len) return null;
        return sym_idx;
    }

    /// 특정 스코프에서 이름으로 심볼을 찾는다.
    /// per-scope HashMap으로 O(1) 조회 (이전: O(N) 선형 스캔).
    fn findSymbolInScope(self: *SemanticAnalyzer, scope_id: ScopeId, name: []const u8) ?Symbol {
        const sym_idx = self.findSymbolIndexInScope(scope_id, name) orelse return null;
        return self.symbols.items[sym_idx];
    }

    /// var 호이스팅이 블록 스코프의 let/const와 충돌하는지 체크.
    /// 예: let x = 1; { var x = 2; } → 에러 (var x가 함수 스코프로 호이스팅되면서 let x와 충돌)
    fn checkVarHoistingConflict(self: *SemanticAnalyzer, var_scope: ScopeId, name: []const u8, decl_span: Span) AllocError!bool {
        // current_scope부터 var_scope까지의 중간 블록 스코프에서 let/const 선언을 찾는다
        var scope_id = self.current_scope;
        while (!scope_id.isNone() and @backingInt(scope_id) != @backingInt(var_scope)) {
            if (self.findSymbolInScope(scope_id, name)) |existing| {
                // block scope의 let/const/class와 충돌하거나,
                // block scope의 function-like 선언과도 충돌
                if (existing.kind.isBlockScoped() or existing.kind.isFunctionLike()) {
                    try self.addRedeclarationError(decl_span, name, existing.declaration_span);
                    return true;
                }
            }
            scope_id = self.scopes.items[scope_id.toIndex()].parent;
        }
        return false;
    }

    /// 두 심볼 종류의 재선언 가능 여부를 판단한다.
    /// target_scope: 심볼이 등록되는 대상 스코프 (block/var scope 구분에 필요)
    /// let/const/class/function-like 선언 시, 같은 block 경로에서 선언된 var가 있으면 충돌.
    /// origin_scope를 사용하여 var가 실제로 현재 scope 경로에서 선언되었는지 확인.
    /// ECMAScript: "LexicallyDeclaredNames ∩ VarDeclaredNames of StatementList"
    fn checkLexicalVarConflict(self: *SemanticAnalyzer, lexical_scope: ScopeId, name: []const u8, decl_span: Span) AllocError!bool {
        const var_scope = self.findVarScope();
        // scope_maps O(1) 조회로 var scope에서 같은 이름의 심볼을 찾는다
        const sym = self.findSymbolInScope(var_scope, name) orelse return false;
        if (sym.kind != .variable_var) return false;

        // var의 origin_scope가 현재 lexical_scope의 ancestor 경로에 있는지 확인
        // { var f; let f; } → var의 origin=block, let의 scope=block → 같으므로 충돌
        // { { var f; } let f; } → var의 origin=inner, let의 scope=outer → inner는 outer의 자식이므로 충돌
        // { let f; } 밖의 var f → var의 origin=global, let의 scope=block → 충돌 아님
        if (self.isScopeDescendantOf(sym.origin_scope, lexical_scope)) {
            try self.addRedeclarationError(decl_span, name, sym.declaration_span);
            return true;
        }
        return false;
    }

    /// child_scope가 parent_scope와 같거나 그 자손인지 확인한다.
    /// child가 parent와 같거나 그 자손인지 확인한다 (scope chain 순회).
    fn isScopeDescendantOf(self: *const SemanticAnalyzer, child: ScopeId, parent: ScopeId) bool {
        var scope_id = child;
        while (!scope_id.isNone()) {
            if (@backingInt(scope_id) == @backingInt(parent)) return true;
            scope_id = self.scopes.items[scope_id.toIndex()].parent;
        }
        return false;
    }

    /// 두 심볼 종류의 재선언 가능 여부를 판단한다.
    /// DeclFlags.excludes() 비트마스크를 사용하여 O(1) 판단 후, 특수 규칙만 추가 체크.
    fn canRedeclare(self: *const SemanticAnalyzer, existing: SymbolKind, new: SymbolKind, target_scope: ScopeId) bool {
        const existing_flags = existing.declFlags();
        const new_flags = new.declFlags();

        // TS function overload: module scope에서 function + function 허용 (TS 전용)
        // JS에서는 module scope function이 lexical이므로 재선언 불가 (ECMAScript 스펙)
        // excludes 체크보다 먼저 해야 block_scoped generator/async가 걸리지 않음
        if (self.is_ts and self.is_module and existing.isFunctionLike() and new.isFunctionLike() and !target_scope.isNone()) {
            const scope = self.scopes.items[target_scope.toIndex()];
            if (scope.kind == .module) return true;
        }

        // 기본 규칙: 비트플래그 excludes로 충돌 판단
        // existing의 flags가 new의 excludes와 겹치면 재선언 불가
        if (existing_flags.intersects(new_flags.excludes())) {
            // 특수 케이스: parameter + parameter → non-strict에서 허용 (function f(a, a) {})
            // isCurrentStrict() 로 판단해야 sloppy .js 의 class 메서드(항상 strict) 안
            // 중복 파라미터가 올바르게 거부된다.
            if (existing == .parameter and new == .parameter and !self.isCurrentStrict()) {
                return true;
            }
            // 함수 본문과 스크립트 최상위의 함수 선언은 var 처럼 취급한다(TopLevelVarDeclaredNames).
            // async/generator 도 같고 strict 여부와 무관하므로 매개변수·var·함수와 이름이 겹쳐도 된다.
            // 모듈 최상위의 함수 선언만 lexical 이다.
            const existing_var_like = existing.isFunctionLike() or existing == .variable_var or existing == .parameter;
            const new_var_like = new.isFunctionLike() or new == .variable_var;
            if (existing_var_like and new_var_like and !target_scope.isNone()) {
                const kind = self.scopes.items[target_scope.toIndex()].kind;
                if (kind.isVarScope() and kind != .module) return true;
            }
            return false;
        }

        // module scope에서의 특별 규칙:
        // ECMAScript: "At the top level of a Module, function declarations are treated
        // like lexical declarations rather than like var declarations."
        // → function + function 재선언 불가 (JS)
        // → var + function, function + var 충돌
        // TS 의 function overload 는 본 함수 상단에서 is_ts 분기로 이미 허용되어 여기 도달하지 않는다.
        if (self.is_module and !target_scope.isNone()) {
            const scope = self.scopes.items[target_scope.toIndex()];
            if (scope.kind == .module) {
                if (existing.isFunctionLike() and new.isFunctionLike()) return false;
                if (existing.isFunctionLike() and new == .variable_var) return false;
                if (existing == .variable_var and new.isFunctionLike()) return false;
            }
        }

        // block scope에서의 특별 규칙:
        // function + function → sloppy mode block에서만 허용 (ECMAScript B.3.2)
        // strict mode block에서는 duplicate lexical → 에러
        const in_block_scope = if (!target_scope.isNone()) blk: {
            break :blk !self.scopes.items[target_scope.toIndex()].kind.isVarScope();
        } else false;

        if (in_block_scope and existing.isFunctionLike() and new.isFunctionLike()) {
            // 양쪽 다 plain function이고 sloppy mode일 때만 허용
            if (existing == .function_decl and new == .function_decl and !self.isCurrentStrict()) {
                return true;
            }
            return false;
        }

        return true;
    }

    // ================================================================
    // 참조 추적 (Reference Tracking)
    // ================================================================

    fn isScopeAncestorOf(self: *const SemanticAnalyzer, ancestor: ScopeId, descendant: ScopeId) bool {
        var current = descendant;
        var hops: usize = 0;
        while (!current.isNone() and hops <= self.scopes.items.len) : (hops += 1) {
            if (current == ancestor) return true;
            const raw = current.toIndex();
            if (raw >= self.scopes.items.len) return false;
            current = self.scopes.items[raw].parent;
        }
        return false;
    }

    /// Resolve a bare enum member only after checking the nearest lexical
    /// binding. A local declared in an initializer closure shadows the virtual
    /// member; bindings outside the enum IIFE do not.
    fn resolveActiveEnumMember(self: *SemanticAnalyzer, name: []const u8, node_idx: NodeIndex) ?usize {
        if (self.enum_member_contexts.items.len == 0) return null;
        const value_name = Scanner.decodeIdentifierEscapesAlloc(self.allocator, name) catch {
            self.alloc_failed = true;
            return null;
        };
        defer if (value_name.ptr != name.ptr) self.allocator.free(value_name);

        var lexical_symbol: ?usize = null;
        var lexical_scope = self.current_scope;
        while (!lexical_scope.isNone()) {
            const raw_scope = lexical_scope.toIndex();
            if (raw_scope >= self.scope_maps.items.len or raw_scope >= self.scopes.items.len) break;
            if (self.scope_maps.items[raw_scope].get(value_name)) |sid| {
                lexical_symbol = sid;
                break;
            }
            lexical_scope = self.scopes.items[raw_scope].parent;
        }

        var context_index = self.enum_member_contexts.items.len;
        while (context_index > 0) {
            context_index -= 1;
            const enum_context = &self.enum_member_contexts.items[context_index];
            const context_scope = enum_context.scope_id;
            if (!self.isScopeAncestorOf(context_scope, self.current_scope)) continue;
            const binding = self.enum_member_contexts.items[context_index].members.getPtr(value_name) orelse continue;

            if (lexical_symbol) |sid| {
                const binding_scope = self.symbols.items[sid].scope_id;
                // Initializer-local bindings shadow enum members. The generated
                // enum-object parameter is the exception: it wins only when the
                // reference is the object of a property access; a bare matching
                // name denotes the preceding enum member.
                if (self.isScopeAncestorOf(context_scope, binding_scope)) {
                    const is_enum_object_parameter = binding_scope == context_scope and
                        self.symbols.items[sid].synthetic_kind == .enum_iife_parameter;
                    if (!is_enum_object_parameter or self.enum_object_base_node == node_idx) return null;
                }
            }

            if (binding.symbol_id) |sid| return sid;
            const stable_name = self.allocator.dupe(u8, binding.name) catch {
                self.alloc_failed = true;
                return null;
            };
            self.enum_member_stable_names.append(self.allocator, stable_name) catch {
                self.allocator.free(stable_name);
                self.alloc_failed = true;
                return null;
            };
            const sid = self.symbols.items.len;
            self.symbols.append(self.allocator, .{
                .name = binding.name_span,
                .scope_id = context_scope,
                .origin_scope = context_scope,
                .kind = .parameter,
                .decl_flags = SymbolKind.parameter.declFlags(),
                .declaration_span = binding.name_span,
                .synthetic_kind = .enum_iife_member,
                .synthetic_name = stable_name,
                .synthetic_owner_id = if (enum_context.parameter_symbol_id) |owner| @fromBackingInt(@intCast(owner)) else null,
            }) catch {
                self.alloc_failed = true;
                return null;
            };
            binding.symbol_id = @intCast(sid);
            return sid;
        }
        return null;
    }

    fn markJsxComponentSymbol(self: *SemanticAnalyzer, node_idx: NodeIndex) void {
        const node_raw = @backingInt(node_idx);
        if (node_raw >= self.symbol_ids.items.len) return;
        const symbol_id = self.symbol_ids.items[node_raw] orelse return;
        if (symbol_id >= self.symbols.items.len) return;
        self.symbols.items[symbol_id].requires_uppercase_first_char = true;
    }

    /// 식별자 참조를 해결한다.
    /// 현재 스코프부터 부모 체인을 따라 올라가며 scope_maps로 O(1) 조회.
    /// 심볼을 찾으면 reference_count를 증가시킨다.
    ///
    /// tree-shaking에서 reference_count == 0인 심볼은 미사용으로 판단할 수 있다.
    /// 글로벌 스코프까지 올라가도 못 찾으면 외부 참조(미선언 변수)로 무시한다.
    ///
    fn resolveIdentifier(self: *SemanticAnalyzer, name: []const u8, node_idx: NodeIndex, flags: symbol_mod.ReferenceFlags) void {
        // #1791 caller 의 flags 에 현재 type-context 상태를 얹어 per-reference 기록.
        // mangler 용 reference_count / write_count 는 영향 받지 않음 (bit 만 추가).
        var effective = flags;
        if (self.type_context_depth > 0) effective.type_context = true;
        if (self.value_as_type_depth > 0) effective.value_as_type = true;

        // Transform producers explicitly marked this node as an external global.
        // Keep it unresolved instead of rebinding it to a same-named user symbol
        // during the graph's post-transform semantic refresh.
        if (self.isExplicitGlobalRefNode(node_idx)) {
            self.recordUnresolvedReference(name, node_idx, effective);
            return;
        }

        // #2869 transformer 가 emit 한 runtime helper 식별자는 user scope chain 이 아닌
        // helper_scope_map 에서만 lookup. 사용자가 helper 와 동일 이름 local 을 선언해도
        // helper call site 가 user binding 으로 잘못 resolve 되지 않는다.
        if (self.isHelperRefNode(node_idx)) {
            if (self.helper_scope_map.get(name)) |sym_idx| {
                const is_type_only_use = effective.type_context or effective.value_as_type;
                if (!is_type_only_use) {
                    self.symbols.items[sym_idx].reference_count += 1;
                    if (flags.write) self.symbols.items[sym_idx].write_count += 1;
                }
                const ni: u32 = @backingInt(node_idx);
                if (ni < self.symbol_ids.items.len) {
                    self.symbol_ids.items[ni] = @intCast(sym_idx);
                }
                self.references.append(self.allocator, .{
                    .node_index = node_idx,
                    .scope_id = self.current_scope,
                    .symbol_id = @fromBackingInt(@intCast(sym_idx)),
                    .stmt_idx = self.current_top_stmt_idx orelse symbol_mod.Reference.NO_STMT,
                    .scope_stmt_idx = self.current_stmt_idx,
                    .flags = effective,
                }) catch {
                    self.alloc_failed = true;
                };
                return;
            }
            // helper sym 미등록 = helper import 가 prepend 되지 않은 경로 (예: graph
            // pre-pass 미사용). 이 경로에선 helper 가 inline preamble 로 같은 파일에
            // 정의되거나 (legacy 모드) helper 자체가 사용되지 않는 식이라 fallthrough
            // scope-walk 가 합리적 fallback. graph 모드 (#2869 회귀의 실 무대) 는 항상
            // helper import 가 prepend 되어 helper_scope_map 이 populated.
        }

        if (!self.isHelperRefNode(node_idx)) {
            if (self.resolveActiveEnumMember(name, node_idx)) |sym_idx| {
                const is_type_only_use = effective.type_context or effective.value_as_type;
                if (!is_type_only_use) {
                    self.symbols.items[sym_idx].reference_count += 1;
                    if (flags.write) self.symbols.items[sym_idx].write_count += 1;
                }
                const ni: u32 = @backingInt(node_idx);
                if (ni < self.symbol_ids.items.len) self.symbol_ids.items[ni] = @intCast(sym_idx);
                self.references.append(self.allocator, .{
                    .node_index = node_idx,
                    .scope_id = self.current_scope,
                    .symbol_id = @fromBackingInt(@intCast(sym_idx)),
                    .stmt_idx = self.current_top_stmt_idx orelse symbol_mod.Reference.NO_STMT,
                    .scope_stmt_idx = self.current_stmt_idx,
                    .flags = effective,
                }) catch {
                    self.alloc_failed = true;
                };
                return;
            }
        }

        var scope_id = self.current_scope;
        // 스코프 체인을 따라 올라가며 심볼 검색
        while (!scope_id.isNone()) {
            const idx = scope_id.toIndex();
            if (idx >= self.scope_maps.items.len) break;

            if (std.mem.eql(u8, name, "arguments")) {
                if (self.implicit_arguments_owners.get(scope_id)) |owner| {
                    self.declareImplicitArguments(scope_id, owner) catch {
                        self.alloc_failed = true;
                        return;
                    };
                }
            }
            if (self.findSymbolIndexInScope(scope_id, name)) |sym_idx| {
                // reference_count / write_count 는 value 참조만 집계 (#1791 호환).
                // mangler / tree-shaker 는 이 카운트를 "runtime 에 살아있는 참조 수" 로
                // 사용하므로, type 문맥 (TS type annotation 등) 의 식별자는 runtime 에
                // 존재하지 않으니 카운트에서 제외. per-reference 기록은 항상 수행.
                const is_type_only_use = effective.type_context or effective.value_as_type;
                if (!is_type_only_use) {
                    self.symbols.items[sym_idx].reference_count += 1;
                    if (flags.write) self.symbols.items[sym_idx].write_count += 1;
                }
                // symbol_ids + references 기록. node_idx 는 non-none 으로 강제 (NodeIndex
                // 타입). nullable 경로를 우회하면 mangler liveness 에 silent 누락이 생기므로
                // 타입 수준에서 차단한다.
                const ni: u32 = @backingInt(node_idx);
                if (ni < self.symbol_ids.items.len) {
                    self.symbol_ids.items[ni] = @intCast(sym_idx);
                }
                self.references.append(self.allocator, .{
                    .node_index = node_idx,
                    .scope_id = self.current_scope,
                    .symbol_id = @fromBackingInt(@intCast(sym_idx)),
                    .stmt_idx = self.current_top_stmt_idx orelse symbol_mod.Reference.NO_STMT,
                    .scope_stmt_idx = self.current_stmt_idx,
                    .flags = effective,
                }) catch {
                    self.alloc_failed = true;
                };

                return;
            }

            // A later declaration of the same namespace has a different IIFE
            // scope. Its earlier exported members live on the shared object,
            // not as lexical bindings in this IIFE or its parent scope.
            if (self.namespace_scope_owners.get(@intCast(idx))) |owner_sid| {
                for (self.namespace_member_groups.items) |group| {
                    if (group.owner_symbol != owner_sid) continue;
                    if (group.members.get(name)) |member_sid| {
                        const is_type_only_use = effective.type_context or effective.value_as_type;
                        if (!is_type_only_use) {
                            self.symbols.items[member_sid].reference_count += 1;
                            if (flags.write) self.symbols.items[member_sid].write_count += 1;
                        }
                        const ni: u32 = @backingInt(node_idx);
                        if (ni < self.symbol_ids.items.len) self.symbol_ids.items[ni] = member_sid;
                        self.references.append(self.allocator, .{
                            .node_index = node_idx,
                            .scope_id = self.current_scope,
                            .symbol_id = @fromBackingInt(@intCast(member_sid)),
                            .stmt_idx = self.current_top_stmt_idx orelse symbol_mod.Reference.NO_STMT,
                            .scope_stmt_idx = self.current_stmt_idx,
                            .flags = effective,
                        }) catch {
                            self.alloc_failed = true;
                        };
                        return;
                    }
                }
            }

            // 부모 스코프로 이동
            scope_id = self.scopes.items[idx].parent;
        }

        // 스코프 체인을 전부 올라가도 선언을 찾지 못하면 외부 참조로 남긴다.
        self.recordUnresolvedReference(name, node_idx, effective);
    }

    fn recordUnresolvedReference(
        self: *SemanticAnalyzer,
        name: []const u8,
        node_idx: NodeIndex,
        flags: symbol_mod.ReferenceFlags,
    ) void {
        if (self.enable_source_external_origins and !flags.type_context and !flags.value_as_type and
            !node_idx.isNone() and @backingInt(node_idx) < self.ast.nodes.items.len and !self.current_scope.isNone())
        {
            const node = self.ast.getNode(node_idx);
            switch (node.tag) {
                .identifier_reference, .assignment_target_identifier, .jsx_identifier => {
                    self.node_scope_provenance.put(self.allocator, node_idx, .{
                        .scope = self.current_scope,
                        .source_node = node_idx,
                        .with_environment = self.with_environment_depth != 0,
                        .source_external = .{
                            .tag = node.tag,
                            .name = node.data.string_ref,
                            .span = node.span,
                            .flags = flags,
                            .source_scope = self.current_scope,
                            .source_frame = self.scopes.items[self.current_scope.toIndex()],
                            .execution_scope = .none,
                            .execution_frame = self.scopes.items[self.current_scope.toIndex()],
                        },
                    }) catch {
                        self.alloc_failed = true;
                    };
                },
                else => {},
            }
        }
        // 번들러 linker가 이 이름들을 예약하여 scope hoisting 시 shadowing을 방지.
        // #4221: 이름이 string_table 슬라이스(합성 노드)일 수 있다 — emitter 소비
        // 시점까지 string_table 이 realloc 되면 dangling (#3100 클래스). declare
        // 쪽(getTextStable)과 대칭으로 stable 사본 키 사용. Escaped identifiers
        // also reserve their decoded spelling so generated bindings cannot capture
        // the same global name after codegen normalizes the escape.
        if (self.collect_unresolved_reference_nodes) {
            self.unresolved_reference_nodes.put(self.allocator, @backingInt(node_idx), {}) catch {
                self.alloc_failed = true;
            };
            if (flags.write) {
                self.unresolved_reference_write_nodes.put(self.allocator, @backingInt(node_idx), {}) catch {
                    self.alloc_failed = true;
                };
            }
        }
        if (self.unresolved_references.contains(name)) return;
        // OOM 으로 미해결 글로벌 이름이 누락되면 linker 가 그 이름을 예약하지 못해
        // scope hoisting 시 shadowing → silent miscompile. alloc_failed 로 표면화
        // (analyze() 끝에서 error.OutOfMemory). 다른 OOM-삼킴 catch 들과 동일 정책.
        const stable_name = self.allocator.dupe(u8, name) catch {
            self.alloc_failed = true;
            return;
        };
        self.unresolved_references.put(self.allocator, stable_name, {}) catch {
            self.allocator.free(stable_name);
            self.alloc_failed = true;
        };

        const decoded_name = Scanner.decodeIdentifierEscapesAlloc(self.allocator, name) catch {
            self.alloc_failed = true;
            return;
        };
        if (decoded_name.ptr == name.ptr or self.unresolved_references.contains(decoded_name)) {
            if (decoded_name.ptr != name.ptr) self.allocator.free(decoded_name);
            return;
        }
        self.unresolved_references.put(self.allocator, decoded_name, {}) catch {
            self.allocator.free(decoded_name);
            self.alloc_failed = true;
        };
    }

    /// 노드가 식별자 참조이면 resolveIdentifier를 호출하고 true를 반환한다.
    /// assignment_expression, update_expression 등에서 공통 사용.
    /// 식별자가 아니면 false를 반환하여 호출자가 일반 순회를 수행하도록 한다.
    /// 현재 스코프에서 이름으로 symbol을 찾아 no_side_effects 플래그를 설정.
    /// 현재 스코프에서 이름으로 심볼 인덱스를 찾는다.
    fn findSymbolInCurrentScope(self: *SemanticAnalyzer, name_span: Span) ?usize {
        return self.findSymbolIndexInScope(self.current_scope, self.ast.getText(name_span));
    }

    fn markSymbolNoSideEffects(self: *SemanticAnalyzer, name_span: Span) void {
        const sym_idx = self.findSymbolInCurrentScope(name_span) orelse return;
        self.symbols.items[sym_idx].decl_flags.no_side_effects = true;
    }

    /// AST node_idx → symbol index 역조회. `declareSymbol` 이 채워둔 `symbol_ids` 를 사용하므로
    /// var 호이스팅으로 current_scope 에 없는 심볼도 찾을 수 있다 (binding span 이 아닌 노드 기반).
    /// 경계 / `.none` / empty 매핑을 모두 null 로 통일.
    fn symbolIndexOfNode(self: *const SemanticAnalyzer, node_idx: NodeIndex) ?usize {
        if (node_idx.isNone()) return null;
        const ni: u32 = @backingInt(node_idx);
        if (ni >= self.symbol_ids.items.len) return null;
        const sym_idx = self.symbol_ids.items[ni] orelse return null;
        if (sym_idx >= self.symbols.items.len) return null;
        return sym_idx;
    }

    /// predeclared 심볼에 대해 symbol_ids[node_idx]를 설정한다.
    /// predeclare 1st pass에서 declareSymbol(node_idx=null)로 등록된 심볼은
    /// symbol_ids에 매핑이 없으므로, 2nd pass에서 skip 시 여기서 보충한다.
    const PredeclaredAnchorRole = enum { declaration, variable_redeclaration };

    fn setSymbolIdForPredeclared(self: *SemanticAnalyzer, name_span: Span, node_idx: u32, role: PredeclaredAnchorRole) void {
        const name = self.ast.getText(name_span);
        const sym_idx = self.findSymbolIndexInScope(self.current_scope, name) orelse
            self.findSymbolIndexInScope(self.findVarScope(), name) orelse return;
        if (node_idx < self.symbol_ids.items.len) {
            self.symbol_ids.items[node_idx] = @intCast(sym_idx);
        }
        // A var occurrence owns its own row. It cannot consume the pending
        // function declaration's source anchor just because the SID is shared.
        if (role == .variable_redeclaration and self.symbols.items[sym_idx].kind.isFunctionLike()) return;
        for (self.references.items) |*reference| {
            if (reference.flags.declare and @backingInt(reference.symbol_id) == sym_idx and
                reference.declaration_node_index == @as(NodeIndex, @fromBackingInt(@intCast(node_idx)))) return;
            if (reference.flags.declare and @backingInt(reference.symbol_id) == sym_idx and
                reference.declaration_node_index.isNone())
            {
                reference.declaration_node_index = @fromBackingInt(@intCast(node_idx));
                return;
            }
        }
        // A var-scope predeclaration merges the binding, not the source
        // declaration occurrences. Each visited function owns its exact row.
        if (role == .declaration and self.symbols.items[sym_idx].kind.isFunctionLike())
            self.recordDeclareRef(@intCast(sym_idx), self.symbols.items[sym_idx].scope_id, node_idx);
    }

    /// variable_declaration의 predeclared 바인딩에 대해 symbol_ids를 설정한다.
    /// 단순 식별자와 destructuring 패턴을 재귀 처리.
    /// predeclare 된 var 를 실제 선언 위치 (block) 관점에서 재검사한다.
    /// 1st pass 에서는 current_scope 가 항상 function/module scope 여서 origin_scope 가
    /// 실제 선언 블록을 반영하지 못한다. 2nd pass 에서 처음 만나는 실제 위치로 origin_scope 를
    /// 업데이트하고, 현재 블록 체인에 이미 선언된 let/const/class/function 이 있으면
    /// ECMA §sec-block-static-semantics-early-errors 에 따라 재선언 에러를 보고한다.
    fn recheckPredeclaredVar(self: *SemanticAnalyzer, binding_idx: NodeIndex) AllocError!void {
        if (binding_idx.isNone()) return;
        if (@backingInt(binding_idx) >= self.ast.nodes.items.len) return;
        const bnode = self.ast.getNode(binding_idx);
        switch (bnode.tag) {
            .binding_identifier, .assignment_target_identifier => {},
            // destructuring 은 각 leaf 로 재귀
            .array_pattern, .array_assignment_target, .object_pattern, .object_assignment_target => {
                const split = self.ast.nodeListSplitRest(bnode.data.list);
                for (split.elements) |raw| {
                    try self.recheckPredeclaredVar(@fromBackingInt(@intCast(raw)));
                }
                if (split.rest_operand) |op| {
                    try self.recheckPredeclaredVar(op);
                }
                return;
            },
            .binding_property, .assignment_target_property_property => {
                try self.recheckPredeclaredVar(bnode.data.binary.right);
                return;
            },
            .assignment_target_property_identifier => {
                try self.recheckPredeclaredVar(bnode.data.binary.left);
                return;
            },
            .assignment_pattern, .assignment_target_with_default => {
                try self.recheckPredeclaredVar(bnode.data.binary.left);
                return;
            },
            else => return,
        }

        const name = self.ast.getText(bnode.span);
        const var_scope = self.findVarScope();
        if (var_scope.isNone()) return;
        if (var_scope.toIndex() >= self.scope_maps.items.len) return;

        // 같은 이름의 var 가 여러 block 에서 나와도 최초 위치만 origin 으로 고정 —
        // 1st pass 가 origin 을 var_scope 로 세팅해 둔 경우에만 덮어쓴다.
        if (self.scope_maps.items[var_scope.toIndex()].get(name)) |sym_idx| {
            const sym = &self.symbols.items[sym_idx];
            if (sym.origin_scope == var_scope) {
                sym.origin_scope = self.current_scope;
            }
        }

        _ = try self.checkVarHoistingConflict(var_scope, name, bnode.span);
    }

    /// `var x = 1; var x = 2;` 의 뒤 선언은 1st pass 에서 앞 심볼로 합쳐져 선언 행이 없다.
    /// 그러면 번들 tree shaker 가 그 문장을 `x` 를 쓰지 않는 순수 문으로 보고 지운다 (#5847).
    /// 원래 선언 위치가 아닌 바인딩마다 선언 행을 남겨 이 문장도 `x` 의 선언으로 잇는다.
    fn recordVarRedeclarations(self: *SemanticAnalyzer, idx: NodeIndex) void {
        if (idx.isNone()) return;
        const ni = @backingInt(idx);
        if (ni >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .binding_identifier => {
                if (ni >= self.symbol_ids.items.len) return;
                const sid = self.symbol_ids.items[ni] orelse return;
                if (sid >= self.symbols.items.len) return;
                const symbol = self.symbols.items[sid];
                if (symbol.kind != .variable_var and !symbol.kind.isFunctionLike()) return;
                if (symbol.kind.isFunctionLike() or symbol.name.start != node.span.start) {
                    // Generated trees can intern equal spellings into one span.
                    // The exact variable node, not that span, owns this row.
                    // A var that took over the anchor of a hoisted block
                    // function already has it.
                    var pending: ?*symbol_mod.Reference = null;
                    for (self.references.items) |*reference| {
                        if (@backingInt(reference.symbol_id) != sid or !reference.flags.declare) continue;
                        if (reference.declaration_node_index == idx) return;
                        if (pending == null and symbol.kind == .variable_var and reference.declaration_node_index.isNone()) pending = reference;
                    }
                    if (pending) |reference| {
                        reference.declaration_node_index = idx;
                        return;
                    }
                    self.recordDeclareRef(sid, symbol.scope_id, ni);
                    return;
                }
                // Parser source spans are unique per occurrence, so the
                // declaration's name span identifies the original binding.
                // Synthetic ASTs can intern equal names to one shared span;
                // track the first visited binding node to retain each later
                // redeclaration as a separate statement declaration.
                if (node.span.start & Ast.STRING_TABLE_BIT == 0) return;
                const seen = self.var_redeclaration_first_nodes.getOrPut(self.allocator, sid) catch {
                    self.alloc_failed = true;
                    return;
                };
                if (seen.found_existing) {
                    if (seen.value_ptr.* != ni) self.recordDeclareRef(sid, symbol.scope_id, ni);
                } else {
                    seen.value_ptr.* = ni;
                }
            },
            .array_pattern, .object_pattern => {
                const split = self.ast.nodeListSplitRest(node.data.list);
                for (split.elements) |raw| self.recordVarRedeclarations(@fromBackingInt(@intCast(raw)));
                if (split.rest_operand) |op| self.recordVarRedeclarations(op);
            },
            .binding_property => self.recordVarRedeclarations(node.data.binary.right),
            .assignment_pattern => self.recordVarRedeclarations(node.data.binary.left),
            else => {},
        }
    }

    fn setSymbolIdForPredeclaredBinding(self: *SemanticAnalyzer, idx: NodeIndex) void {
        if (idx.isNone()) return;
        const ni = @backingInt(idx);
        if (ni >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .binding_identifier, .assignment_target_identifier => {
                self.setSymbolIdForPredeclared(node.span, ni, .variable_redeclaration);
            },
            .array_pattern, .array_assignment_target, .object_pattern, .object_assignment_target => {
                const split = self.ast.nodeListSplitRest(node.data.list);
                for (split.elements) |raw| {
                    self.setSymbolIdForPredeclaredBinding(@fromBackingInt(@intCast(raw)));
                }
                if (split.rest_operand) |op| {
                    self.setSymbolIdForPredeclaredBinding(op);
                }
            },
            .binding_property, .assignment_target_property_property => {
                self.setSymbolIdForPredeclaredBinding(node.data.binary.right);
            },
            .assignment_target_property_identifier => {
                self.setSymbolIdForPredeclaredBinding(node.data.binary.left);
            },
            .assignment_pattern, .assignment_target_with_default => {
                self.setSymbolIdForPredeclaredBinding(node.data.binary.left);
            },
            else => {},
        }
    }

    const ConstValue = @import("symbol.zig").ConstValue;

    fn extractConstValue(self: *const SemanticAnalyzer, node: Node) ConstValue {
        return switch (node.tag) {
            .boolean_literal => blk: {
                const text = self.ast.getText(node.span);
                break :blk .{ .kind = if (std.mem.eql(u8, text, "true")) .true_ else .false_ };
            },
            .null_literal => .{ .kind = .null_ },
            .numeric_literal => .{ .kind = .number, .number_text = self.ast.getText(node.span) },
            .identifier_reference => blk: {
                const text = self.ast.identifierNameText(node);
                if (std.mem.eql(u8, text, "undefined")) break :blk ConstValue{ .kind = .undefined_ };
                break :blk ConstValue{};
            },
            .unary_expression => blk: {
                const text = self.ast.getText(node.span);
                if (std.mem.eql(u8, text, "void 0")) break :blk ConstValue{ .kind = .undefined_ };
                break :blk ConstValue{};
            },
            else => .{},
        };
    }

    fn setSymbolConstValue(self: *SemanticAnalyzer, name_span: Span, cv: ConstValue) void {
        const sym_idx = self.findSymbolInCurrentScope(name_span) orelse return;
        self.symbols.items[sym_idx].const_kind = cv.kind;
        if (cv.kind == .number and cv.number_text.len > 0) {
            self.numeric_const_texts.put(self.allocator, @intCast(sym_idx), cv.number_text) catch {
                self.alloc_failed = true;
            };
        }
    }

    /// 노드가 @__NO_SIDE_EFFECTS__ 함수/arrow인지 확인.
    fn isFunctionWithNoSideEffects(self: *const SemanticAnalyzer, node: Node) bool {
        const e = node.data.extra;
        return switch (node.tag) {
            .function_expression, .function_declaration => self.ast.hasExtra(e, ast_mod.FunctionExtra.flags) and (self.ast.readExtra(e, ast_mod.FunctionExtra.flags) & ast_mod.FunctionFlags.no_side_effects) != 0,
            .arrow_function_expression => self.ast.hasExtra(e, ast_mod.ArrowExtra.flags) and (self.ast.readExtra(e, ast_mod.ArrowExtra.flags) & ast_mod.ArrowFlags.no_side_effects) != 0,
            else => false,
        };
    }

    /// destructuring **패턴**의 프로퍼티 key 가 computed(`[expr]`)면 그 표현식을 방문한다.
    ///
    /// 패턴의 key 는 보통 프로퍼티 이름일 뿐이라 순회하지 않는다 — 순회하면 `{k: v}` 의 `k`
    /// 가 변수 참조로 잘못 resolve 된다. 하지만 computed key 는 **런타임에 평가되는 값 표현식**
    /// 이므로 그 안의 식별자는 진짜 읽기 참조다.
    ///
    /// object_property(일반 객체 리터럴) 쪽은 이미 computed key 를 방문하고 있었는데,
    /// 패턴 쪽(binding_property / assignment_target_property_property)만 빠져 있었다. 그래서
    /// `({[k]: t = d} = o)` 의 `k` 는 참조 0 → DCE/const-inline 이 `const k` 를 지우고,
    /// codegen 은 key 를 원본 이름으로 내보내 `ReferenceError: k is not defined` (#4515).
    fn visitComputedPatternKey(self: *SemanticAnalyzer, key_idx: NodeIndex) AllocError!void {
        if (key_idx.isNone() or @backingInt(key_idx) >= self.ast.nodes.items.len) return;
        if (self.ast.getNode(key_idx).tag != .computed_property_key) return;
        try self.visitNode(key_idx);
    }

    /// Destructuring assignment target을 순회하며 leaf 식별자를 write 참조로 해결한다.
    /// 필요한 이유: 파서가 `{v}` 같은 shorthand를 `assignment_target_property_identifier`로만
    /// 태그하고 내부 식별자 노드는 `identifier_reference`로 유지하기 때문. visitNode의
    /// 일반 식별자 처리 분기에서는 이 컨텍스트를 알 수 없어 read로 취급되어 write_count가
    /// 누락된다.
    fn visitAsWriteTarget(self: *SemanticAnalyzer, idx: NodeIndex) AllocError!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .identifier_reference, .assignment_target_identifier => {
                // #4218: 합성 식별자는 이름이 string_ref 에만 있다 (span = sourcemap 용)
                const name = self.ast.identifierNameText(node);
                self.resolveIdentifier(name, idx, .{ .write = true });
            },
            .array_assignment_target, .object_assignment_target => {
                const split = self.ast.nodeListSplitRest(node.data.list);
                for (split.elements) |raw| {
                    try self.visitAsWriteTarget(@fromBackingInt(@intCast(raw)));
                }
                if (split.rest_operand) |op| {
                    try self.visitAsWriteTarget(op);
                }
            },
            .assignment_target_property_identifier => {
                // shorthand `{x}` / `{x = default}` — left = 바인딩(타겟), right = default (값으로 visit).
                try self.visitAsWriteTarget(node.data.binary.left);
                if (!node.data.binary.right.isNone()) try self.visitNode(node.data.binary.right);
            },
            .assignment_target_property_property => {
                // long-form `{key: target}` — right = target.
                // key 는 프로퍼티 이름이라 순회하지 않지만, computed key(`{[k]: t}`)의 `[k]` 는
                // **값으로 평가되는 표현식**이라 반드시 읽기 참조로 방문해야 한다 (#4515).
                // 빠뜨리면 `k` 에 참조가 안 잡혀 DCE/const-inline 이 선언을 지워버리는데
                // codegen 은 key 를 원본 이름으로 내보내 ReferenceError 가 된다.
                try self.visitComputedPatternKey(node.data.binary.left);
                try self.visitAsWriteTarget(node.data.binary.right);
            },
            .assignment_target_with_default => {
                // `[x = default]` / `{x = default}` — left = target, right = default (값으로 visit).
                try self.visitAsWriteTarget(node.data.binary.left);
                try self.visitNode(node.data.binary.right);
            },
            .assignment_target_rest => {
                try self.visitAsWriteTarget(node.data.unary.operand);
            },
            else => {
                // member expression (`a.b = ...`) 등 비-식별자 타겟은 일반 visit — read로 취급.
                try self.visitNode(idx);
            },
        }
    }

    /// 호출자는 write 컨텍스트(assignment LHS/update operand)이므로 해결된 심볼의
    /// `write_count`를 증가시킨다. 일반 read 참조에서는 `visitNode` 경유.
    /// flags 는 호출자가 compound(`x += 1`, `x++`)인지 pure write(`x = 1`)인지 구분해 전달.
    fn tryResolveNodeAsRef(self: *SemanticAnalyzer, node_idx: NodeIndex, flags: symbol_mod.ReferenceFlags) bool {
        if (node_idx.isNone() or @backingInt(node_idx) >= self.ast.nodes.items.len) return false;
        const node = self.ast.getNode(node_idx);
        if (node.tag == .identifier_reference or node.tag == .assignment_target_identifier) {
            const name = self.ast.identifierNameText(node);
            self.resolveIdentifier(name, node_idx, flags);
            return true;
        }
        return false;
    }

    /// 현재 스코프 체인을 따라 name 의 바인딩 DeclFlags 를 순수 조회(reference 미기록).
    /// shadowing 존중 — 가장 가까운(안쪽) 선언 반환. import 변형 검출용.
    fn lookupBindingFlags(self: *SemanticAnalyzer, name: []const u8) ?symbol_mod.DeclFlags {
        var scope_id = self.current_scope;
        while (!scope_id.isNone()) {
            if (self.findSymbolInScope(scope_id, name)) |sym| return sym.decl_flags;
            const i = scope_id.toIndex();
            if (i >= self.scopes.items.len) break;
            scope_id = self.scopes.items[i].parent;
        }
        return null;
    }

    /// import 바인딩/namespace 멤버 변형(assign/update/delete)을 ESM 불법으로 진단(번들 단계만).
    /// esbuild/rolldown parity: import 바인딩 read-only, namespace 객체 sealed.
    ///   - target 이 식별자고 import 바인딩(named/namespace) → 에러 (`marker = v`, `delete ns`).
    ///   - target 이 member 이고 *직접* object 가 namespace import 식별자 → 에러
    ///     (`ns.x = v`, `delete ns.x`, `ns.x++`). `ns.a.b = v`(중첩)·named import 멤버
    ///     (`obj.x = v`)는 합법이라 제외. shadowing 된 local 도 lookupBindingFlags 가 제외.
    /// parenthesized/TS-type wrapper(`(x)`, `x!`, `x as T`)를 벗겨 내부 노드 인덱스 반환.
    /// 전부 unary.operand 로 내부 표현(transparent type wrapper 는 extern union 으로 동일).
    fn unwrapTarget(self: *const SemanticAnalyzer, start: NodeIndex) NodeIndex {
        var idx = start;
        var guard: u8 = 0;
        while (guard < 64) : (guard += 1) {
            if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return idx;
            const n = self.ast.getNode(idx);
            if (!Tag.isTransparentWrapper(n.tag)) return idx;
            idx = n.data.unary.operand;
        }
        return idx;
    }

    /// `unwrapTarget` 후 노드를 안전하게 반환. 내부 노드가 없어 인덱스가 .none/범위초과면 null.
    /// getNode 직접 호출 시의 OOB panic 을 막고, 호출부마다 가드를 복붙하다 한쪽을 빠뜨리는
    /// 분기 비대칭(이 함수의 과거 OOB 버그 원인)을 구조적으로 차단한다.
    fn unwrapTargetNode(self: *const SemanticAnalyzer, start: NodeIndex) ?Node {
        const idx = self.unwrapTarget(start);
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return null;
        return self.ast.getNode(idx);
    }

    fn checkImportMutation(self: *SemanticAnalyzer, target_idx: NodeIndex, is_delete: bool) AllocError!void {
        if (!self.check_import_mutation) return;
        const t = self.unwrapTargetNode(target_idx) orelse return;
        switch (t.tag) {
            .identifier_reference, .assignment_target_identifier => {
                const flags = self.lookupBindingFlags(self.ast.identifierNameText(t)) orelse return;
                if (flags.is_import) try self.addImportMutationError(t.span, is_delete);
            },
            .static_member_expression, .computed_member_expression, .private_field_expression => {
                // object 도 wrapper 언래핑 후 *직접* namespace import 식별자인지. `ns.a.b`(중첩)·
                // named import 멤버(`obj.x`)는 object 가 namespace import 가 아니라 제외.
                // unwrapTargetNode 가 .none/범위초과를 null 로 흡수 → getNode OOB 방지.
                const obj = self.unwrapTargetNode(self.ast.readExtraNode(t.data.extra, 0)) orelse return;
                if (obj.tag != .identifier_reference) return;
                const flags = self.lookupBindingFlags(self.ast.identifierNameText(obj)) orelse return;
                if (flags.is_namespace_import) try self.addImportMutationError(t.span, is_delete);
            },
            // destructuring target — leaf 까지 재귀(visitAsWriteTarget 구조 대응). default 값
            // (read)은 제외하고 target 부분만 따라간다.
            .array_assignment_target, .object_assignment_target => {
                const split = self.ast.nodeListSplitRest(t.data.list);
                for (split.elements) |raw| try self.checkImportMutation(@fromBackingInt(@intCast(raw)), is_delete);
                if (split.rest_operand) |op| try self.checkImportMutation(op, is_delete);
            },
            .assignment_target_property_identifier => try self.checkImportMutation(t.data.binary.left, is_delete),
            .assignment_target_property_property => try self.checkImportMutation(t.data.binary.right, is_delete),
            .assignment_target_with_default => try self.checkImportMutation(t.data.binary.left, is_delete),
            .assignment_target_rest => try self.checkImportMutation(t.data.unary.operand, is_delete),
            else => {},
        }
    }

    fn addImportMutationError(self: *SemanticAnalyzer, span: Span, is_delete: bool) AllocError!void {
        const msg = try self.allocator.dupe(u8, if (is_delete)
            "Cannot delete an imported binding or namespace member"
        else
            "Cannot assign to an imported binding or namespace member");
        self.errors.append(self.allocator, .{
            .span = span,
            .message = msg,
            .kind = .semantic,
            .code = .assign_to_import,
        }) catch {
            self.allocator.free(msg);
            return error.OutOfMemory;
        };
    }

    // ================================================================
    // 에러 추가
    // ================================================================

    fn addError(self: *SemanticAnalyzer, span: Span, name: []const u8) AllocError!void {
        try self.addRedeclarationError(span, name, null);
    }

    /// ZNTC1000 identifier_redeclared — "Identifier '{name}' has already been declared" 메시지.
    fn addRedeclarationError(self: *SemanticAnalyzer, span: Span, name: []const u8, previous_span: ?Span) AllocError!void {
        const msg = try std.fmt.allocPrint(self.allocator, "Identifier '{s}' has already been declared", .{name});
        try self.addErrorMsgCodeWithPrevious(span, msg, .identifier_redeclared, previous_span);
    }

    fn hasRedeclarationDiagnosticAt(self: *const SemanticAnalyzer, name_span: Span) bool {
        for (self.errors.items) |err| {
            if (err.code != .identifier_redeclared) continue;
            if (err.span.start < name_span.end and name_span.start < err.span.end) return true;
        }
        return false;
    }

    /// 재선언 계열 에러 + "previously declared here" secondary label.
    /// previous_span이 null이면 label 없이 기본 에러.
    /// msg는 allocator 소유가 인계된다 (deinit에서 free).
    fn addErrorMsgCodeWithPrevious(self: *SemanticAnalyzer, span: Span, msg: []const u8, code: ErrorCode, previous_span: ?Span) AllocError!void {
        if (previous_span) |ex| {
            return self.addErrorMsgCodeWithLabel(span, msg, code, ex, diagnostic.PREVIOUSLY_DECLARED_HERE);
        }
        try self.errors.append(self.allocator, .{
            .span = span,
            .message = msg,
            .kind = .semantic,
            .code = code,
        });
    }

    /// 참조-정의 연결 에러에서 정의 위치에 임의 label 메시지를 단다.
    /// msg/label_msg는 호출자 책임 — label_msg는 정적 문자열 권장 (free하지 않음).
    fn addErrorMsgCodeWithLabel(self: *SemanticAnalyzer, span: Span, msg: []const u8, code: ErrorCode, label_span: Span, label_msg: []const u8) AllocError!void {
        const buf = try self.allocator.alloc(diagnostic.Label, 1);
        buf[0] = .{ .span = label_span, .message = label_msg };
        try self.errors.append(self.allocator, .{
            .span = span,
            .message = msg,
            .kind = .semantic,
            .code = code,
            .labels = buf,
        });
    }

    fn addPrivateNameError(self: *SemanticAnalyzer, span: Span, name: []const u8) AllocError!void {
        try self.addErrorMsgCode(span, try std.fmt.allocPrint(self.allocator, "Private field '{s}' must be declared in an enclosing class", .{name}), .private_undeclared);
    }

    fn addErrorMsgCode(self: *SemanticAnalyzer, span: Span, msg: []const u8, code: ErrorCode) AllocError!void {
        try self.errors.append(self.allocator, .{
            .span = span,
            .message = msg,
            .kind = .semantic,
            .code = code,
        });
    }

    // ================================================================
    // AST Visitor — switch 기반 (D042)
    // ================================================================

    /// idx 가 유효하고 binary_expression/logical_expression 인지 (좌결합 스파인 평탄화용, #4123).
    fn isBinaryOrLogical(self: *SemanticAnalyzer, idx: NodeIndex) bool {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return false;
        const tag = self.ast.getNode(idx).tag;
        return tag == .binary_expression or tag == .logical_expression;
    }

    fn visitNode(self: *SemanticAnalyzer, idx: NodeIndex) AllocError!void {
        if (idx.isNone()) return;
        // 바운드 체크: 잘못된 인덱스 방어
        if (@backingInt(idx) >= self.ast.nodes.items.len) return;
        const saved_visit_node = self.current_visit_node;
        self.current_visit_node = idx;
        defer self.current_visit_node = saved_visit_node;

        const node = self.ast.getNode(idx);
        if (node.tag == .import_expression) {
            std.debug.assert(!self.current_scope.isNone());
            try self.node_scope_provenance.put(self.allocator, idx, .{ .scope = self.current_scope, .source_node = idx, .with_environment = self.with_environment_depth != 0 });
        }
        // TS/Flow 타입 wrapper: 값(operand)만 순회, 타입 부분 스킵 (#3129 단일 source).
        // as/satisfies 는 binary(left=expr,right=type) 이나 extern union 이라
        // unary.operand == binary.left — 값 부분만 방문된다.
        if (Tag.isTransparentTypeWrapper(node.tag)) {
            try self.visitNode(node.data.unary.operand);
            return;
        }
        switch (node.tag) {
            // ---- 스코프 생성 노드 ----
            .program => try self.visitProgram(node),
            .block_statement => try self.visitBlockStatement(node),
            .function_declaration => try self.visitFunctionDeclaration(node),
            .function_expression => try self.visitFunctionExpression(node),
            .arrow_function_expression => try self.visitArrowFunction(node),
            .class_declaration => try self.visitClassDeclaration(node),
            .class_expression => try self.visitClassExpression(node),
            .for_statement => try self.visitForStatement(node),
            .for_in_statement => try self.visitForInOf(node),
            .for_of_statement => try self.visitForInOf(node),
            .for_await_of_statement => {
                // for await (... of ...) — top-level이면 TLA
                if (self.is_module and !self.has_top_level_await and !self.isInsideFunctionScope()) {
                    self.has_top_level_await = true;
                    try self.emitTopLevelAwaitDiag(node.span);
                }
                try self.visitForInOf(node);
            },
            .switch_statement => try self.visitSwitchStatement(node),
            .catch_clause => try self.visitCatchClause(node),
            .ts_module_declaration => try self.visitNamespaceDeclaration(node),
            .ts_enum_declaration => try self.visitEnumDeclaration(node),
            .flow_enum_declaration => try self.visitFlowEnumDeclaration(node),
            .ts_import_equals_declaration => try self.visitImportEqualsDeclaration(node),

            // ---- 선언 노드 ----
            .variable_declaration => try self.visitVariableDeclaration(node),
            .import_declaration => try self.visitImportDeclaration(node),

            // ---- 자식 순회만 필요한 노드 ----
            .expression_statement => try self.visitNode(node.data.unary.operand),
            .return_statement => try self.visitNode(node.data.unary.operand),
            .throw_statement => try self.visitNode(node.data.unary.operand),
            .if_statement => {
                try self.visitNode(node.data.ternary.a);
                // Annex B: if/else body에서 function declaration은 sloppy mode에서
                // var hoisting conflict check를 건너뛴다. strict 는 하향 sticky 이므로
                // class body(항상 strict) 안의 메서드 if-body 까지 반영하도록
                // isCurrentStrict() 로 판단(canRedeclare 와 동일 기준).
                // 본문이 블록이면 그 안의 함수는 평범한 블록 함수다 — 컨텍스트를 블록 안까지
                // 끌고 가면 같은 이름의 블록 함수가 바깥 함수와 별개 심볼이 되어 리네임되고,
                // 평가 때 바깥 바인딩을 갱신하는 Annex B 의미가 사라진다 (#5746).
                const saved_annex_b = self.in_annex_b_context;
                const sloppy = !self.isCurrentStrict();
                self.in_annex_b_context = sloppy and self.isFunctionDeclarationNode(node.data.ternary.b);
                try self.visitNode(node.data.ternary.b);
                self.in_annex_b_context = sloppy and self.isFunctionDeclarationNode(node.data.ternary.c);
                try self.visitNode(node.data.ternary.c);
                self.in_annex_b_context = saved_annex_b;
            },
            .while_statement, .do_while_statement => {
                try self.visitNode(node.data.binary.left);
                try self.visitNode(node.data.binary.right);
            },
            .labeled_statement => try self.visitLabeledStatement(node),
            .break_statement, .continue_statement => try self.visitBreakContinue(node),
            .with_statement => {
                // with 블록은 동적 이름 lookup을 유발하므로 현재 스코프와
                // 모든 상위 스코프의 바인딩 mangling을 차단.
                self.markScopeFieldToRoot("subtree_has_with");
                try self.visitNode(node.data.binary.left);
                self.with_environment_depth += 1;
                defer self.with_environment_depth -= 1;
                try self.visitNode(node.data.binary.right);
            },
            .switch_case => try self.visitSwitchCase(node),
            .try_statement => try self.visitTryStatement(node),
            .export_named_declaration => {
                self.export_declaration_depth += 1;
                defer self.export_declaration_depth -= 1;
                try self.visitExportNamedDeclaration(node);
            },
            .export_default_declaration => {
                self.export_declaration_depth += 1;
                defer self.export_declaration_depth -= 1;
                try self.visitExportDefaultDeclaration(node, idx);
            },
            .export_all_declaration => try self.visitExportAllDeclaration(node),
            .ts_export_assignment => try self.visitTsExportAssignment(node),

            // Flow component syntax: extra = [func_decl, const_decl]
            // func_decl의 이름/params가 합성 span이라 visitFunctionDeclaration을
            // 직접 호출할 수 없으므로, body만 함수 스코프로 방문한다.
            .flow_component_wrapper => try self.visitFlowComponentWrapper(node),
            .flow_match_expression => try self.visitFlowMatchExpression(node),
            .flow_match_arm => try self.visitFlowMatchArm(node),

            // `@expr` — decorator의 expression을 방문해 identifier_reference resolve.
            // 누락 시 import binding이 resolve 안 돼 tree-shake에서 drop됨.
            .decorator => try self.visitNode(node.data.unary.operand),

            // ---- private name 참조 ----
            .private_field_expression, .static_member_expression => {
                try self.visitPrivateFieldExpr(node.data.extra, node.tag == .static_member_expression);
            },
            .computed_member_expression => {
                // extra: [object, property, flags]
                const e = node.data.extra;
                try self.visitMemberObject(e, false);
                try self.visitNode(self.ast.readExtraNode(e, 1));
            },

            // ---- method_definition/property_definition 내부 순회 ----
            .method_definition => {
                const extra_start = node.data.extra;
                const extras = self.ast.extra_data.items;
                if (extra_start + 2 < extras.len) {
                    if (self.ast.isTypeOnlySignature(node)) return;
                    // key 순회 — computed property ([expr])만 순회한다.
                    // non-computed key는 단순한 이름이므로 순회하지 않는다.
                    // 순회하면 identifier_reference로 방문되어 namespace import 이름이
                    // 잘못 resolve되는 버그가 발생한다 (예: fiberRefs 메서드 이름이
                    // `import * as fiberRefs`의 namespace 객체로 치환됨).
                    // private_identifier key는 collectPrivateNames에서 이미 선언 등록했으므로
                    // 여기서 방문하면 usePrivateName(.read)가 잘못 호출된다.
                    const key_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start + ast_mod.MethodExtra.key]));
                    const key_node = self.ast.getNode(key_idx);
                    if (key_node.tag == .computed_property_key) {
                        try self.visitNode(key_idx);
                    }

                    // 멤버 decorator 순회 — 누락 시 import binding이 resolve 안 돼 tree-shake로 drop (#1504 follow-up).
                    if (extra_start + 5 < extras.len) {
                        try self.visitNodeList(.{
                            .start = extras[extra_start + ast_mod.MethodExtra.deco_start],
                            .len = extras[extra_start + ast_mod.MethodExtra.deco_len],
                        });
                    }

                    // Parameter decorators are evaluated in the surrounding class scope,
                    // before method parameters can shadow names used by decorator expressions.
                    const params_list = self.ast.functionParamsList(node);
                    try self.visitParameterDecorators(params_list);

                    // getter/setter 파라미터 개수 검증
                    try checker.checkGetterSetterParams(self.ast, node, &self.errors, self.allocator);

                    const body_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start + ast_mod.MethodExtra.body]));
                    const has_parameter_expressions = try paramsHaveExpressions(self, params_list);
                    const function_scopes = try self.enterFunctionScopesWithParams(
                        functionParamsNode(self, node),
                        params_list,
                        has_parameter_expressions,
                        body_idx,
                    );
                    // 메서드는 항상 UniqueFormalParameters — 중복 금지
                    try checker.checkDuplicateParams(self.ast, params_list, &self.errors, self.allocator);
                    try self.visitFunctionBodyInner(body_idx);
                    self.exitFunctionScopes(function_scopes);
                }
            },
            .property_definition, .accessor_property => {
                // key는 computed property([expr])일 때만 순회.
                // private_identifier key는 collectPrivateNames에서 이미 선언 등록했으므로
                // 여기서 방문하면 usePrivateName(.read)가 잘못 호출된다.
                // non-computed key는 단순 이름이므로 순회하면 namespace import가
                // 잘못 resolve되는 버그가 발생한다.
                const e = node.data.extra;
                const extras_p = self.ast.extra_data.items;
                if (e + 1 < extras_p.len) {
                    const key_idx: NodeIndex = @fromBackingInt(@intCast(extras_p[e + ast_mod.PropertyExtra.key]));
                    const key_node = self.ast.getNode(key_idx);
                    if (key_node.tag == .computed_property_key) {
                        try self.visitNode(key_idx);
                    }
                    try self.visitNode(@fromBackingInt(@intCast(extras_p[e + ast_mod.PropertyExtra.init])));
                }
                // 필드/accessor decorator 순회 — 누락 시 import binding tree-shake로 drop.
                if (e + 4 < extras_p.len) {
                    try self.visitNodeList(.{ .start = extras_p[e + 3], .len = extras_p[e + 4] });
                }
            },
            .static_block => {
                // static block은 함수와 같은 경계 — label은 넘지 못함
                const saved_labels = self.saveLabelLen();
                defer self.restoreLabelLen(saved_labels);
                const saved_scope = try self.enterScope(.class_static_block, true);
                defer self.current_scope = saved_scope;
                const body = node.data.unary.operand;
                if (!body.isNone() and self.ast.getNode(body).tag == .block_statement) {
                    try self.scope_owner_map.put(self.allocator, @backingInt(body), @backingInt(self.current_scope));
                    try self.visitFunctionBodyInner(body);
                } else try self.visitNode(body);
            },

            // ---- 식별자 참조 추적 ----
            .identifier_reference, .assignment_target_identifier => {
                const name = self.ast.identifierNameText(node);
                // assignment_target_identifier 는 parser 가 LHS 로 확정한 pure write 위치
                // (for-in/of LHS 등 assignment_expression 상위 분기를 거치지 않는 target).
                // compound/update 는 각각의 분기에서 tryResolveNodeAsRef 로 flags 를 직접 지정.
                const flags: symbol_mod.ReferenceFlags = if (node.tag == .assignment_target_identifier)
                    .{ .write = true }
                else
                    .{ .read = true };
                self.resolveIdentifier(name, idx, flags);
            },

            // 단독 JSX 태그가 **intrinsic 문자열이 아니면** 변수 참조다 (e.g. `<Header />`).
            //
            // ⚠️ 판정은 "대문자로 시작" 이 아니라 "**소문자로 시작하지 않음**" 이다 (#4599).
            // JSX 관례(babel·tsc·esbuild 공통)에서 intrinsic 은 소문자로 시작하는 태그뿐이고,
            // `_ns` / `$x` 처럼 밑줄·달러로 시작하는 태그는 식별자다. `isUpper` 로만 보면
            // 그런 태그의 참조가 안 잡혀 대상 import 가 통째로 tree-shake 되고, 선언 없는
            // `<_ns/>` 가 방출된다 (esbuild 는 살려서 `<Ns_exports />` 로 재작성).
            .jsx_identifier => {
                const name = self.ast.getSourceText(node.span);
                if (name.len > 0 and !std.ascii.isLower(name[0])) {
                    self.resolveIdentifier(name, idx, .{ .read = true });
                    self.markJsxComponentSymbol(idx);
                }
            },
            // <Foo.Bar> / <foo.bar>: root 식별자는 항상 변수 reference (대소문자 무관).
            // 위 .jsx_identifier 분기는 단독 태그(<x>)의 intrinsic 구별을 위해 대문자만
            // resolve 하므로 member context 에서는 별도로 처리. 누락 시 lowerJSXMemberExpr 의
            // propagateSymbolId 가 null 을 복사 → 번들러 rename 미적용으로 ReferenceError
            // (예: `<react_native_safe_area_context_1.SafeAreaProvider>`).
            .jsx_member_expression => {
                var cur_idx = node.data.binary.left;
                while (self.ast.getNode(cur_idx).tag == .jsx_member_expression) {
                    cur_idx = self.ast.getNode(cur_idx).data.binary.left;
                }
                const root = self.ast.getNode(cur_idx);
                std.debug.assert(root.tag == .jsx_identifier);
                self.resolveIdentifier(self.ast.getSourceText(root.span), cur_idx, .{ .read = true });
            },

            // ---- 일반 표현식 순회 (private name 참조 등을 위해) ----
            .assignment_expression => {
                const lhs_idx = node.data.binary.left;
                // ESM(번들): import 바인딩/namespace 멤버 대입 불가 (esbuild/rolldown parity).
                try self.checkImportMutation(lhs_idx, false);
                // operator 토큰은 binary.flags 에 저장. compound 면 LHS 는 read+write, 아니면 pure write.
                const op_kind: token.Kind = @fromBackingInt(@intCast(node.data.binary.flags));
                const lhs_flags: symbol_mod.ReferenceFlags = if (op_kind.isCompoundAssignment())
                    .{ .read = true, .write = true }
                else
                    .{ .write = true };
                if (!self.tryResolveNodeAsRef(lhs_idx, lhs_flags)) {
                    if (!lhs_idx.isNone() and @backingInt(lhs_idx) < self.ast.nodes.items.len and
                        self.ast.getNode(lhs_idx).tag == .private_field_expression)
                    {
                        try self.visitPrivateFieldExpr(self.ast.getNode(lhs_idx).data.extra, false);
                    } else {
                        try self.visitNode(lhs_idx);
                    }
                }
                try self.visitNode(node.data.binary.right);
            },
            .binary_expression,
            .logical_expression,
            => {
                const left0 = node.data.binary.left;
                if (!self.isBinaryOrLogical(left0)) {
                    // 빠른 경로(depth 1, 대부분의 `a OP b`): 좌→우 그대로, 할당 없음.
                    try self.visitNode(left0);
                    try self.visitNode(node.data.binary.right);
                } else {
                    // 깊은 좌결합 체인(a+b+c+…)은 좌 스파인을 재귀로 내려가면 스택 오버플로우
                    // (#4123). 스파인을 명시적 스택으로 평탄화해 반복 순회한다. 방문 순서는
                    // 재귀판과 동일(최좌단 leaf → 각 노드의 right 를 bottom-up = 소스순 a,b,c,d)
                    // 이라 ref 수집 결과 불변.
                    var spine: std.ArrayListUnmanaged(NodeIndex) = .empty;
                    defer spine.deinit(self.allocator);
                    var cur_idx = idx;
                    while (true) {
                        try spine.append(self.allocator, cur_idx);
                        const left = self.ast.getNode(cur_idx).data.binary.left;
                        if (self.isBinaryOrLogical(left)) {
                            cur_idx = left;
                        } else break;
                    }
                    // 최좌단 leaf(최하단 스파인 노드의 left) 먼저.
                    try self.visitNode(self.ast.getNode(spine.items[spine.items.len - 1]).data.binary.left);
                    // 그다음 각 스파인 노드의 right 를 bottom→top(소스순) 으로.
                    var i = spine.items.len;
                    while (i > 0) : (i -= 1) {
                        try self.visitNode(self.ast.getNode(spine.items[i - 1]).data.binary.right);
                    }
                }
            },
            .conditional_expression => {
                // ternary: { a = condition, b = consequent, c = alternate }
                try self.visitNode(node.data.ternary.a);
                try self.visitNode(node.data.ternary.b);
                try self.visitNode(node.data.ternary.c);
            },
            .update_expression => {
                // ++x, x++ — read+write. extra: [operand, operator_and_flags]
                const e = node.data.extra;
                const extras = self.ast.extra_data.items;
                if (e < extras.len) {
                    const operand_idx: NodeIndex = @fromBackingInt(@intCast(extras[e]));
                    // ESM(번들): import 바인딩/namespace 멤버 update(`ns.x++`) 불가.
                    try self.checkImportMutation(operand_idx, false);
                    if (!self.tryResolveNodeAsRef(operand_idx, .{ .read = true, .write = true })) {
                        if (!operand_idx.isNone() and @backingInt(operand_idx) < self.ast.nodes.items.len and
                            self.ast.getNode(operand_idx).tag == .private_field_expression)
                        {
                            try self.visitPrivateFieldExpr(self.ast.getNode(operand_idx).data.extra, false);
                        } else {
                            try self.visitNode(operand_idx);
                        }
                    }
                }
            },
            .unary_expression => {
                // extra: [operand, operator_and_flags]
                const e = node.data.extra;
                if (e + 1 < self.ast.extra_data.items.len) {
                    const operand_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
                    // ESM(번들): `delete ns.x`(namespace 멤버)·`delete importedBinding` 불가.
                    const op: token.Kind = @fromBackingInt(@intCast(@as(u8, @truncate(self.ast.extra_data.items[e + 1]))));
                    if (op == .kw_delete) try self.checkImportMutation(operand_idx, true);
                    try self.visitNode(operand_idx);
                } else if (e < self.ast.extra_data.items.len) {
                    try self.visitNode(@fromBackingInt(@intCast(self.ast.extra_data.items[e])));
                }
            },
            .yield_expression,
            .parenthesized_expression,
            .spread_element,
            => {
                try self.visitNode(node.data.unary.operand);
            },
            .await_expression => {
                // TLA 감지: module top-level에서 await가 사용되면 플래그 세팅.
                // 현재 스코프 체인에 function 스코프가 없으면 top-level.
                if (self.is_module and !self.has_top_level_await and !self.isInsideFunctionScope()) {
                    self.has_top_level_await = true;
                    try self.emitTopLevelAwaitDiag(node.span);
                }
                if (self.reject_exported_top_level_await and self.export_declaration_depth > 0 and
                    self.is_module and !self.isInsideFunctionScope())
                {
                    try self.errors.append(self.allocator, .{
                        .span = node.span,
                        .message = try self.allocator.dupe(u8, "Top-level await in an export declaration is not available in the configured target environment"),
                        .kind = .semantic,
                        .code = .top_level_await_target,
                    });
                }
                try self.visitNode(node.data.unary.operand);
            },
            // Both import() operands evaluate in the current source scope.
            // Analyze their references and nested owners before any lowering.
            .import_expression => {
                try self.visitNode(node.data.binary.left);
                try self.visitNode(node.data.binary.right);
            },
            .call_expression,
            .new_expression,
            => {
                // extra: [callee, args_start, args_len, flags]
                const e = node.data.extra;
                if (self.ast.hasExtra(e, 2)) {
                    const callee_idx = self.ast.readExtraNode(e, 0);
                    // direct eval 감지: 괄호/타입 래퍼 뒤의 callee가 단순 identifier "eval"이면
                    // 현재 스코프~루트의 변수 mangling을 차단.
                    // indirect eval ((0,eval)(...), globalThis.eval 등)은 ECMA 사양상
                    // 전역에서 평가되므로 로컬 변수에 영향 없음 → 감지 제외.
                    if (node.tag == .call_expression and !callee_idx.isNone()) {
                        if (isDirectEvalCallee(self.ast, callee_idx)) {
                            self.markScopeFieldToRoot("subtree_has_direct_eval");
                        }
                    }
                    try self.visitNode(callee_idx);
                    try self.visitNodeList(.{
                        .start = self.ast.readExtra(e, 1),
                        .len = self.ast.readExtra(e, 2),
                    });

                    // @__NO_SIDE_EFFECTS__ 자동 전파: callee symbol이 no_side_effects이면
                    // CallFlags.is_pure 자동 설정 (O(1) — resolveIdentifier가 설정한 symbol_ids 활용)
                    if (self.ast.hasExtra(e, 3) and !callee_idx.isNone()) {
                        const callee_ni = @backingInt(callee_idx);
                        if (callee_ni < self.symbol_ids.items.len) {
                            if (self.symbol_ids.items[callee_ni]) |sym_idx| {
                                if (sym_idx < self.symbols.items.len and
                                    self.symbols.items[sym_idx].decl_flags.no_side_effects)
                                {
                                    self.ast.extra_data.items[e + 3] |= ast_mod.CallFlags.is_pure;
                                }
                            }
                        }
                    }
                }
            },
            .tagged_template_expression => {
                // extra: [tag, template, flags]
                const e = node.data.extra;
                try self.visitNode(self.ast.readExtraNode(e, 0));
                try self.visitNode(self.ast.readExtraNode(e, 1));
            },
            .sequence_expression => {
                try self.visitNodeList(node.data.list);
            },
            .array_expression => {
                try self.visitNodeList(node.data.list);
            },
            .object_expression => {
                // __proto__ 중복 검사 (ECMAScript 12.2.6.1)
                try checker.checkObjectDuplicateProto(self.ast, node.data.list, &self.errors, self.allocator);
                try self.visitNodeList(node.data.list);
            },
            .object_property => {
                // binary: { left = key, right = value, flags }
                const key_idx = node.data.binary.left;
                const val_idx = node.data.binary.right;
                if (!key_idx.isNone()) {
                    const key_node = self.ast.getNode(key_idx);
                    if (val_idx.isNone()) {
                        // shorthand `{x}` — key가 변수 참조이므로 resolve 필요
                        try self.visitNode(key_idx);
                    } else if (key_node.tag == .computed_property_key) {
                        // computed `{[expr]: value}` — expr 내부 순회
                        try self.visitNode(key_idx);
                    }
                    // non-shorthand `{key: value}` — key는 property name이므로 순회하지 않음.
                    // identifier_reference 태그여도 심볼 참조가 아닌 이름일 뿐.
                }
                try self.visitNode(val_idx);
            },
            .template_literal => {
                // list: [template_element, expression, template_element, ...]
                // 표현식 내부에 private name 참조 등이 있을 수 있으므로 순회
                try self.visitNodeList(node.data.list);
            },

            // ---- private_identifier 단독 노드 ----
            // method_definition/property_definition의 key로 직접 방문될 수 있음
            // class body 안이면 collectPrivateNames가 선언을 등록했으므로 usePrivateName 통과,
            // class 밖이면 에러 보고
            .private_identifier => {
                const raw = self.ast.getText(node.span);
                const name = try self.resolvePrivateName(raw);
                try self.usePrivateName(name, node.span);
            },

            // ---- computed property key ----
            // [expr] 형태의 프로퍼티 키 — 내부 expression을 순회하여 private name 참조 검출
            .computed_property_key => {
                try self.visitNode(node.data.unary.operand);
            },

            // ---- JSX 순회 (tag name + attributes + children에서 식별자 참조 추적) ----
            .jsx_element => {
                // extra: [tag_name, attrs_start, attrs_len, children_start, children_len]
                const e = node.data.extra;
                if (self.ast.hasExtra(e, 4)) {
                    try self.visitNode(self.ast.readExtraNode(e, 0));
                    try self.visitNodeList(.{ .start = self.ast.readExtra(e, 1), .len = self.ast.readExtra(e, 2) }); // attrs
                    try self.visitNodeList(.{ .start = self.ast.readExtra(e, 3), .len = self.ast.readExtra(e, 4) }); // children
                }
            },
            .jsx_fragment => {
                // extra: [children_start, children_len] or list
                try self.visitNodeList(node.data.list);
            },
            .jsx_expression_container => {
                try self.visitNode(node.data.unary.operand);
            },
            .jsx_spread_child => {
                // `{...items}` is a runtime read in the JSX child position.
                // The JSX lowerer moves this exact source expression into a
                // generated children array, so give it its source SymbolId
                // before transforms begin.
                try self.visitNode(node.data.unary.operand);
            },
            .jsx_attribute => {
                // binary: { left=name, right=value }
                try self.visitNode(node.data.binary.right);
            },
            .jsx_spread_attribute => {
                try self.visitNode(node.data.unary.operand);
            },

            // (TS/Flow type wrapper 는 switch 진입 전 #3129 single-source 처리)

            // destructuring assignment targets — 이전에는 else 케이스로 skip되어
            // 내부 식별자의 write 참조가 카운트되지 않는 analysis gap이 있었다 (#1608 follow-up).
            // `visitAsWriteTarget` helper로 leaf 식별자를 write로 해결.
            .array_assignment_target, .object_assignment_target => {
                try self.visitAsWriteTarget(idx);
            },

            // #1791 TypeScript type 문맥 진입 — 내부 식별자를 Reference 로 기록하되
            // `type_context=true` flag 와 함께. `typeof` (ts_type_query) 는 별도
            // `value_as_type` bit 로 구분. type_context_depth / value_as_type_depth 가
            // 중첩을 지원.
            //
            // 대부분의 TS type node 는 `ast.zig` 의 `child_offsets = &.{}` 로 선언되어
            // ast_walk.children 으로는 내부 식별자에 도달할 수 없다 (런타임 워커 가정).
            // `ts_type_reference` 는 extra = [name_start, name_end, type_args] 로
            // raw span 을 저장하므로 analyzer 가 직접 name 을 resolve 한다.
            .ts_type_reference => {
                self.type_context_depth += 1;
                defer self.type_context_depth -= 1;
                try self.visitTypeReferenceNode(idx, node);
            },
            .ts_type_query => {
                // typeof X — 자식 identifier 는 value identifier 지만 type 으로 사용
                self.value_as_type_depth += 1;
                defer self.value_as_type_depth -= 1;
                try self.visitTypeContextNode(idx, node);
            },
            .ts_qualified_name,
            .ts_array_type,
            .ts_tuple_type,
            .ts_named_tuple_member,
            .ts_union_type,
            .ts_intersection_type,
            .ts_conditional_type,
            .ts_type_operator,
            .ts_optional_type,
            .ts_rest_type,
            .ts_indexed_access_type,
            .ts_type_literal,
            .ts_function_type,
            .ts_constructor_type,
            .ts_mapped_type,
            .ts_template_literal_type,
            .ts_infer_type,
            .ts_parenthesized_type,
            .ts_import_type,
            .ts_literal_type,
            .ts_type_predicate,
            .ts_type_alias_declaration,
            .ts_interface_declaration,
            .ts_interface_body,
            .ts_property_signature,
            .ts_method_signature,
            .ts_call_signature,
            .ts_construct_signature,
            .ts_index_signature,
            .ts_getter_signature,
            .ts_setter_signature,
            .ts_type_parameter,
            .ts_type_parameter_declaration,
            .ts_type_parameter_instantiation,
            .ts_class_implements,
            => {
                try self.visitTypeContextNode(idx, node);
            },

            // ---- 스킵 (TS 타입 keyword, 리터럴, 식별자 등) ----
            else => {},
        }
    }

    /// visitNode switch 의 TS type-node group(`ts_qualified_name` … `ts_class_implements`,
    /// 모두 `visitTypeContextNode` 로 위임해 자식만 descend)과 **동기 유지 필수**.
    /// visitTypeContextNode 의 worklist 가 이 group 을 만나면 visitNode 재귀(=visitTypeContextNode
    /// 재진입) 대신 자식을 직접 평탄화해 깊은 타입 중첩(#4123)에서 스택오버플로우를 막는다.
    /// 신규 ts_* type node 를 그 switch group 에 추가하면 여기에도 반드시 추가할 것: 빠지면 그
    /// 노드는 visitNode 위임 → visitNode 가 다시 visitTypeContextNode 호출(dispatch 재귀)이라
    /// 깊은 중첩에서 *깊이 안전*만 잃고(스택 재귀 재유입), **출력 의미는 동일**하다
    /// (type_context_depth 는 boolean). 이 dispatch 재귀는 새 children() 호출처가 아니라
    /// durability audit 이 못 잡고, 출력 불변이라 byte-identical 도 못 잡으므로 — 이 목록은
    /// visitNode group 과 **수동으로** 동기 유지해야 한다(자동 가드 없음).
    fn isTypeContextGenericNode(tag: Node.Tag) bool {
        return switch (tag) {
            .ts_qualified_name,
            .ts_array_type,
            .ts_tuple_type,
            .ts_named_tuple_member,
            .ts_union_type,
            .ts_intersection_type,
            .ts_conditional_type,
            .ts_type_operator,
            .ts_optional_type,
            .ts_rest_type,
            .ts_indexed_access_type,
            .ts_type_literal,
            .ts_function_type,
            .ts_constructor_type,
            .ts_mapped_type,
            .ts_template_literal_type,
            .ts_infer_type,
            .ts_parenthesized_type,
            .ts_import_type,
            .ts_literal_type,
            .ts_type_predicate,
            .ts_type_alias_declaration,
            .ts_interface_declaration,
            .ts_interface_body,
            .ts_property_signature,
            .ts_method_signature,
            .ts_call_signature,
            .ts_construct_signature,
            .ts_index_signature,
            .ts_getter_signature,
            .ts_setter_signature,
            .ts_type_parameter,
            .ts_type_parameter_declaration,
            .ts_type_parameter_instantiation,
            .ts_class_implements,
            => true,
            else => false,
        };
    }

    /// TS type node 의 children 을 `type_context_depth` 를 올린 채 순회.
    /// 내부에 도달한 `identifier_reference` 는 `resolveIdentifier` 가 type_context
    /// flag 와 함께 Reference 에 기록.
    ///
    /// 반복 worklist(#4123): 원본은 children 을 그냥 `visitNode` 로 재귀했는데, 깊게 중첩된
    /// 타입(`number[][]…[]`, `keyof keyof …`, 긴 `A|B|C…`)에서 visitNode ↔ visitTypeContextNode
    /// 상호재귀가 스택오버플로우. type_context_depth 는 line 889 에서 boolean(`>0`)으로만 쓰여
    /// 중첩 depth 값 자체가 무의미하므로, generic type-node group(isTypeContextGenericNode)은
    /// 자식을 worklist 로 평탄화하고 그 외(ts_type_reference, ts_type_query=value_as_type, 또는
    /// 타입 안의 value 식·identifier)는 visitNode 로 위임한다. 그 위임은 얕다 — value 식의 깊은
    /// 체인은 visitNode 의 binary/logical arm 이 자체 평탄화(#4123 PR-1).
    fn visitTypeContextNode(self: *SemanticAnalyzer, idx: NodeIndex, node: Node) AllocError!void {
        _ = idx;
        self.type_context_depth += 1;
        defer self.type_context_depth -= 1;

        const Push = struct {
            fn go(
                a: *Ast,
                n: Node,
                st: *std.ArrayListUnmanaged(NodeIndex),
                cb: *std.ArrayListUnmanaged(NodeIndex),
                alloc: std.mem.Allocator,
            ) AllocError!void {
                try ast_walk.collectChildrenInto(a, n, cb, alloc);
                var i = cb.items.len; // 소스 순서 보존: 역순 push → LIFO pop 이 forward
                while (i > 0) {
                    i -= 1;
                    try st.append(alloc, cb.items[i]);
                }
            }
        };

        var stack: std.ArrayListUnmanaged(NodeIndex) = .empty;
        defer stack.deinit(self.allocator);
        var child_buf: std.ArrayListUnmanaged(NodeIndex) = .empty;
        defer child_buf.deinit(self.allocator);

        try Push.go(self.ast, node, &stack, &child_buf, self.allocator);
        while (stack.pop()) |cur| {
            // children() 는 extra_data 값을 그대로 yield 하므로(범위 검증 안 함) none 외에
            // out-of-range 도 가능 → getNode 전 bounds 가드(walkPreorderIterative/scanChildren 동일).
            if (cur.isNone() or @backingInt(cur) >= self.ast.nodes.items.len) continue;
            const cnode = self.ast.getNode(cur);
            if (isTypeContextGenericNode(cnode.tag)) {
                try Push.go(self.ast, cnode, &stack, &child_buf, self.allocator);
            } else {
                try self.visitNode(cur);
            }
        }
    }

    /// `ts_type_reference` 는 `extra = [name_start, name_end, type_args_idx]` layout
    /// 으로 이름을 raw span 으로 저장 (`ast.zig` `child_offsets = &.{}`). analyzer 가
    /// 직접 source 에서 name 을 추출해 `resolveIdentifier` 로 scope 조회하고, 찾은
    /// symbol 의 Reference 에 `type_context=true` 를 기록. type arguments (generic
    /// `T<U>`) 는 재귀 방문.
    fn visitTypeReferenceNode(self: *SemanticAnalyzer, idx: NodeIndex, node: Node) AllocError!void {
        const e = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (e + 2 >= extras.len) return;
        const name_start = extras[e];
        const name_end = extras[e + 1];
        if (name_start <= name_end and name_end <= self.ast.source.len) {
            const name = self.ast.source[name_start..name_end];
            // qualified name (Foo.Bar) 은 `.` 기준으로 base segment 만 resolve —
            // `Bar` 는 `Foo` 의 property 이므로 scope 에는 없음.
            const base = if (std.mem.indexOfScalar(u8, name, '.')) |dot|
                name[0..dot]
            else
                name;
            if (base.len > 0) {
                self.resolveIdentifier(base, idx, .{ .read = true });
            }
        }
        const type_args: NodeIndex = @fromBackingInt(@intCast(extras[e + 2]));
        if (!type_args.isNone()) try self.visitNode(type_args);
    }

    fn visitNodeList(self: *SemanticAnalyzer, list: NodeList) AllocError!void {
        if (list.len == 0) return;
        if (list.start + list.len > self.ast.extra_data.items.len) return; // 바운드 방어
        const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
        for (indices) |raw_idx| {
            const idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            try self.visitNode(idx);
        }
    }

    /// stmt list 를 per-stmt `current_stmt_idx` 로 순회한다. #1669 per-scope stmt counter.
    /// program / function body / block 각각 진입 시 save, 종료 시 restore 하여 중첩 scope 간
    /// stmt_idx 오염을 방지. `enable_stmt_info == false` 이면 그냥 `visitNodeList` 위임.
    fn visitStmtList(self: *SemanticAnalyzer, list: NodeList) AllocError!void {
        if (!self.enable_stmt_info) return self.visitNodeList(list);
        if (list.len == 0) return;
        if (list.start + list.len > self.ast.extra_data.items.len) return;
        const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
        const saved = self.current_stmt_idx;
        for (indices, 0..) |raw_idx, i| {
            self.current_stmt_idx = @intCast(i);
            try self.visitNode(@fromBackingInt(@intCast(raw_idx)));
        }
        self.current_stmt_idx = saved;
    }

    // ================================================================
    // Visitor 구현 — 스코프 생성 노드
    // ================================================================

    fn visitProgram(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // module이면 module 스코프 (항상 strict), 아니면 global 스코프
        const scope_kind: ScopeKind = if (self.is_module) .module else .global;
        const saved = try self.enterScope(scope_kind, self.is_strict_mode);

        // Forward reference 지원: 2-pass 접근.
        // 1st pass — top-level 바인딩 이름만 스코프에 등록 (initializer는 순회하지 않음).
        //   예: const foo = () => bar();  // bar가 아직 스코프에 없어도
        //       const bar = () => "hello"; // 여기서 선언된 bar를 1st pass에서 미리 등록
        // 2nd pass — 기존 visitNodeList로 전체 순회 (initializer 포함).
        try self.predeclareTopLevelBindings(node.data.list, true);
        try self.predeclareNamespaceMembers(node.data.list);
        try self.predeclareNestedTopLevelVarDecls(node.data.list, true);
        self.predeclared_scope = self.current_scope;

        // StmtInfo 사전 수집: statement 개수만 기록. declared/referenced 둘 다 references 배열에서
        // buildFromSemantic 이 재구성한다.
        if (self.enable_stmt_info) {
            const list = node.data.list;
            if (list.len > 0 and list.start + list.len <= self.ast.extra_data.items.len) {
                self.stmt_info_count = list.len;
            }
        }

        // 2nd pass: top-level statement를 순회하면서 stmt_idx 추적.
        // `current_top_stmt_idx` 는 enclosing top-level (tree-shaker 의 참조-stmt 귀속용),
        // `current_stmt_idx` 는 per-scope (#1669 single-use inline adjacency 용) — 둘 다 세팅.
        {
            const list = node.data.list;
            if (list.len > 0 and list.start + list.len <= self.ast.extra_data.items.len) {
                const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
                const saved_scope_idx = self.current_stmt_idx;
                for (indices, 0..) |raw_idx, i| {
                    if (self.enable_stmt_info) {
                        self.current_top_stmt_idx = @intCast(i);
                        self.current_stmt_idx = @intCast(i);
                    }
                    try self.visitNode(@fromBackingInt(@intCast(raw_idx)));
                }
                if (self.enable_stmt_info) {
                    self.current_top_stmt_idx = null;
                    self.current_stmt_idx = saved_scope_idx;
                }
            }
        }

        self.predeclared_scope = .none;

        self.exitScope(saved);
    }

    /// Forward reference를 위한 1st pass: top-level 문(statement)에서 바인딩 이름만 추출하여
    /// 현재 스코프에 등록한다. initializer 표현식은 순회하지 않는다.
    ///
    /// 처리하는 선언:
    ///   - variable_declaration (const/let/var)
    ///   - function_declaration (이미 호이스팅되지만, 일관성을 위해)
    ///   - class_declaration
    ///   - export_named_declaration 내부의 위 선언들
    ///   - export_default_declaration 내부의 위 선언들
    /// 현재 스코프가 1st pass에서 바인딩이 미리 등록된 스코프인지 판별.
    fn isInPredeclaredScope(self: *const SemanticAnalyzer) bool {
        return self.predeclared_scope == self.current_scope;
    }

    /// var 전용: 현재 스코프의 조상이 predeclared_scope인지 확인.
    /// var는 함수 스코프까지 hoisting되므로 nested block에서도 predeclare 모드 유지.
    fn isVarPredeclared(self: *const SemanticAnalyzer) bool {
        if (self.predeclared_scope.isNone()) return false;
        var scope_id = self.current_scope;
        while (!scope_id.isNone()) {
            if (scope_id == self.predeclared_scope) return true;
            const idx = scope_id.toIndex();
            if (idx >= self.scopes.items.len) break;
            scope_id = self.scopes.items[idx].parent;
        }
        return false;
    }

    fn flowComponentConstDeclaration(self: *SemanticAnalyzer, wrapper: Node) ?Node {
        if (wrapper.tag != .flow_component_wrapper or !self.ast.hasExtra(wrapper.data.extra, 1)) return null;
        const decl_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[wrapper.data.extra + 1]));
        if (decl_idx.isNone() or @backingInt(decl_idx) >= self.ast.nodes.items.len) return null;
        const decl = self.ast.getNode(decl_idx);
        return if (decl.tag == .variable_declaration) decl else null;
    }

    fn predeclareTopLevelBindings(self: *SemanticAnalyzer, list: NodeList, program_statements: bool) AllocError!void {
        if (list.len == 0) return;
        if (list.start + list.len > self.ast.extra_data.items.len) return;

        const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
        const saved_scope_idx = self.current_stmt_idx;
        const saved_top_idx = self.current_top_stmt_idx;
        defer {
            self.current_stmt_idx = saved_scope_idx;
            self.current_top_stmt_idx = saved_top_idx;
        }
        for (indices, 0..) |raw_idx, i| {
            if (self.enable_stmt_info) {
                if (program_statements) self.current_top_stmt_idx = @intCast(i);
                self.current_stmt_idx = @intCast(i);
            }
            const idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) continue;

            const node = self.ast.getNode(idx);
            switch (node.tag) {
                .variable_declaration => try self.predeclareVarDecl(node),
                .function_declaration => try self.predeclareFuncDecl(node),
                .class_declaration => try self.predeclareClassDecl(node),
                .ts_enum_declaration => try self.predeclareEnumDecl(node),
                .flow_enum_declaration => try self.predeclareFlowEnumDecl(node),
                .flow_component_wrapper => {
                    if (self.flowComponentConstDeclaration(node)) |decl| try self.predeclareVarDecl(decl);
                },
                .ts_module_declaration => try self.predeclareNamespaceDecl(node),
                .ts_import_equals_declaration => try self.predeclareImportEqualsDecl(node),
                // RFC #3310 (D20): import 는 module top hoist — user binding 을
                // .import_binding symbol 로 1st-pass 등록 (forward export/value use).
                .import_declaration => try self.predeclareImportDecl(node),
                .export_named_declaration => {
                    // export const x = ..., export function f() {}, export class C {}
                    const extra_start = node.data.extra;
                    const extras = self.ast.extra_data.items;
                    if (extra_start + 3 >= extras.len) continue;
                    const decl_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));
                    if (decl_idx.isNone() or @backingInt(decl_idx) >= self.ast.nodes.items.len) continue;
                    const decl_node = self.ast.getNode(decl_idx);
                    switch (decl_node.tag) {
                        .variable_declaration => try self.predeclareVarDecl(decl_node),
                        .function_declaration => try self.predeclareFuncDecl(decl_node),
                        .class_declaration => try self.predeclareClassDecl(decl_node),
                        .ts_enum_declaration => try self.predeclareEnumDecl(decl_node),
                        .flow_enum_declaration => try self.predeclareFlowEnumDecl(decl_node),
                        .flow_component_wrapper => {
                            if (self.flowComponentConstDeclaration(decl_node)) |decl| try self.predeclareVarDecl(decl);
                        },
                        .ts_module_declaration => try self.predeclareNamespaceDecl(decl_node),
                        else => {},
                    }
                },
                .export_default_declaration => {
                    // export default function f() {}, export default class C {}
                    const inner_idx = node.data.unary.operand;
                    if (inner_idx.isNone() or @backingInt(inner_idx) >= self.ast.nodes.items.len) continue;
                    const inner_node = self.ast.getNode(inner_idx);
                    switch (inner_node.tag) {
                        .function_declaration => try self.predeclareFuncDecl(inner_node),
                        .class_declaration => try self.predeclareClassDecl(inner_node),
                        else => {},
                    }
                },
                else => {},
            }
        }
    }

    /// Register exported names on the shared namespace object before visiting
    /// any declaration body. The proxy is deliberately absent from scope_maps:
    /// a binding declared in this particular IIFE always wins lexical lookup.
    fn predeclareNamespaceMembers(self: *SemanticAnalyzer, list: NodeList) AllocError!void {
        const extras = self.ast.extra_data.items;
        if (list.start + list.len > extras.len) return;
        for (extras[list.start .. list.start + list.len]) |raw_idx| {
            const stmt_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (stmt_idx.isNone() or @backingInt(stmt_idx) >= self.ast.nodes.items.len) continue;
            const stmt = self.ast.getNode(stmt_idx);
            const decl_idx: NodeIndex = if (stmt.tag == .export_named_declaration) blk: {
                if (stmt.data.extra >= extras.len) continue;
                break :blk @fromBackingInt(@intCast(extras[stmt.data.extra]));
            } else stmt_idx;
            if (decl_idx.isNone() or @backingInt(decl_idx) >= self.ast.nodes.items.len) continue;
            const decl = self.ast.getNode(decl_idx);
            if (decl.tag != .ts_module_declaration or decl.data.binary.flags == 1) continue;
            const namespace_name_idx = decl.data.binary.left;
            if (namespace_name_idx.isNone() or @backingInt(namespace_name_idx) >= self.symbol_ids.items.len) continue;
            const owner_sid = self.symbol_ids.items[@backingInt(namespace_name_idx)] orelse continue;
            var declaration_count: usize = 0;
            for (extras[list.start .. list.start + list.len]) |other_raw| {
                const other_idx: NodeIndex = @fromBackingInt(@intCast(other_raw));
                if (other_idx.isNone() or @backingInt(other_idx) >= self.ast.nodes.items.len) continue;
                const other_stmt = self.ast.getNode(other_idx);
                const other_decl_idx: NodeIndex = if (other_stmt.tag == .export_named_declaration) blk: {
                    if (other_stmt.data.extra >= extras.len) continue;
                    break :blk @fromBackingInt(@intCast(extras[other_stmt.data.extra]));
                } else other_idx;
                if (other_decl_idx.isNone() or @backingInt(other_decl_idx) >= self.ast.nodes.items.len) continue;
                const other_decl = self.ast.getNode(other_decl_idx);
                if (other_decl.tag != .ts_module_declaration or other_decl.data.binary.flags == 1) continue;
                const other_name = other_decl.data.binary.left;
                if (other_name.isNone() or @backingInt(other_name) >= self.symbol_ids.items.len) continue;
                if (self.symbol_ids.items[@backingInt(other_name)] == owner_sid) declaration_count += 1;
            }
            if (declaration_count < 2) continue;
            try self.collectNamespaceMembersFromDeclaration(owner_sid, decl);
        }
    }

    fn namespaceMemberProxy(self: *const SemanticAnalyzer, owner_sid: u32, name: []const u8) ?u32 {
        for (self.namespace_member_groups.items) |group| {
            if (group.owner_symbol == owner_sid) return group.members.get(name);
        }
        return null;
    }

    fn collectNamespaceMembersFromDeclaration(self: *SemanticAnalyzer, owner_sid: u32, decl: Node) AllocError!void {
        const extras = self.ast.extra_data.items;
        const body_idx = decl.data.binary.right;
        if (body_idx.isNone() or @backingInt(body_idx) >= self.ast.nodes.items.len) return;
        const body = self.ast.getNode(body_idx);
        if (body.tag == .ts_module_declaration) {
            const nested_name = body.data.binary.left;
            try self.addNamespaceMemberBinding(owner_sid, nested_name);
            if (!nested_name.isNone() and @backingInt(nested_name) < self.ast.nodes.items.len) {
                const nested_text = self.ast.getText(self.ast.getNode(nested_name).span);
                if (self.namespaceMemberProxy(owner_sid, nested_text)) |nested_owner| {
                    try self.collectNamespaceMembersFromDeclaration(nested_owner, body);
                }
            }
            return;
        }
        if (body.tag != .block_statement) return;
        if (body.data.list.start + body.data.list.len > extras.len) return;
        for (extras[body.data.list.start .. body.data.list.start + body.data.list.len]) |raw_member_idx| {
            const member_idx: NodeIndex = @fromBackingInt(@intCast(raw_member_idx));
            if (member_idx.isNone() or @backingInt(member_idx) >= self.ast.nodes.items.len) continue;
            const member = self.ast.getNode(member_idx);
            if (member.tag != .export_named_declaration or member.data.extra >= extras.len) continue;
            const exported_idx: NodeIndex = @fromBackingInt(@intCast(extras[member.data.extra]));
            if (exported_idx.isNone() or @backingInt(exported_idx) >= self.ast.nodes.items.len) continue;
            const exported = self.ast.getNode(exported_idx);
            switch (exported.tag) {
                .variable_declaration => {
                    const e = exported.data.extra;
                    if (e + 2 >= extras.len) continue;
                    const start = extras[e + 1];
                    const len = extras[e + 2];
                    if (start + len > extras.len) continue;
                    for (extras[start .. start + len]) |raw_declarator| {
                        const declarator = self.ast.getNode(@fromBackingInt(@intCast(raw_declarator)));
                        if (declarator.tag != .variable_declarator) continue;
                        const binding_idx: NodeIndex = @fromBackingInt(@intCast(extras[declarator.data.extra]));
                        try self.addNamespaceMemberBinding(owner_sid, binding_idx);
                    }
                },
                .function_declaration, .class_declaration, .ts_enum_declaration => {
                    const e = exported.data.extra;
                    if (e >= extras.len) continue;
                    try self.addNamespaceMemberBinding(owner_sid, @fromBackingInt(@intCast(extras[e])));
                },
                .ts_module_declaration => {
                    const nested_name = exported.data.binary.left;
                    try self.addNamespaceMemberBinding(owner_sid, nested_name);
                    if (!nested_name.isNone() and @backingInt(nested_name) < self.ast.nodes.items.len) {
                        const nested_text = self.ast.getText(self.ast.getNode(nested_name).span);
                        if (self.namespaceMemberProxy(owner_sid, nested_text)) |nested_owner| {
                            try self.collectNamespaceMembersFromDeclaration(nested_owner, exported);
                        }
                    }
                },
                else => {},
            }
        }
    }

    fn addNamespaceMemberBinding(self: *SemanticAnalyzer, owner_sid: u32, binding_idx: NodeIndex) AllocError!void {
        if (binding_idx.isNone() or @backingInt(binding_idx) >= self.ast.nodes.items.len) return;
        if (self.namespace_non_member_bindings) |non_members| {
            if (non_members.contains(@backingInt(binding_idx))) return;
        }
        const binding = self.ast.getNode(binding_idx);
        switch (binding.tag) {
            .array_pattern, .object_pattern => {
                const split = self.ast.nodeListSplitRest(binding.data.list);
                for (split.elements) |raw_idx| try self.addNamespaceMemberBinding(owner_sid, @fromBackingInt(@intCast(raw_idx)));
                if (split.rest_operand) |rest| try self.addNamespaceMemberBinding(owner_sid, rest);
                return;
            },
            .binding_property => return self.addNamespaceMemberBinding(owner_sid, binding.data.binary.right),
            .assignment_pattern => return self.addNamespaceMemberBinding(owner_sid, binding.data.binary.left),
            .binding_identifier => {},
            else => return,
        }
        const name = try self.ast.getTextStable(self.allocator, binding.span);
        if ((binding.span.start & ast_mod.Ast.STRING_TABLE_BIT) != 0) try self.registerOwnedName(name);
        var group_idx: usize = 0;
        while (group_idx < self.namespace_member_groups.items.len and self.namespace_member_groups.items[group_idx].owner_symbol != owner_sid) : (group_idx += 1) {}
        if (group_idx == self.namespace_member_groups.items.len) {
            try self.namespace_member_groups.append(self.allocator, .{ .owner_symbol = owner_sid });
        }
        if (self.namespace_member_groups.items[group_idx].members.contains(name)) return;
        const proxy_sid: u32 = @intCast(self.symbols.items.len);
        try self.symbols.append(self.allocator, .{
            .name = binding.span,
            .scope_id = self.current_scope,
            .origin_scope = self.current_scope,
            .kind = .variable_var,
            .decl_flags = .{ .is_exported = true },
            .declaration_span = binding.span,
        });
        try self.namespace_member_groups.items[group_idx].members.put(self.allocator, name, proxy_sid);
        try self.namespace_member_owners.put(self.allocator, proxy_sid, owner_sid);
    }

    /// Program/module scope 에서 nested statement 안의 `var` 선언을 미리 등록한다.
    /// transformer 이후 block-scoped `let`/`const` 가 `var` 로 낮아질 수 있으므로
    /// top-level `{ var x; }` / `if (...) var x` 도 module/global var scope 에 hoist 되어야
    /// 한다. Direct top-level declarations 는 `predeclareTopLevelBindings` 가 이미 처리하므로
    /// 여기서는 중복 등록하지 않는다.
    fn predeclareNestedTopLevelVarDecls(self: *SemanticAnalyzer, list: NodeList, program_statements: bool) AllocError!void {
        if (list.len == 0) return;
        if (list.start + list.len > self.ast.extra_data.items.len) return;

        const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
        const saved_scope_idx = self.current_stmt_idx;
        const saved_top_idx = self.current_top_stmt_idx;
        defer {
            self.current_stmt_idx = saved_scope_idx;
            self.current_top_stmt_idx = saved_top_idx;
        }

        for (indices, 0..) |raw_idx, i| {
            if (self.enable_stmt_info) {
                if (program_statements) self.current_top_stmt_idx = @intCast(i);
                self.current_stmt_idx = @intCast(i);
            }
            const idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) continue;
            const node = self.ast.getNode(idx);
            switch (node.tag) {
                .variable_declaration,
                .function_declaration,
                .class_declaration,
                .ts_enum_declaration,
                .flow_enum_declaration,
                => continue,
                .export_named_declaration => {
                    const extra_start = node.data.extra;
                    const extras = self.ast.extra_data.items;
                    if (extra_start >= extras.len) continue;
                    const decl_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));
                    if (decl_idx.isNone() or @backingInt(decl_idx) >= self.ast.nodes.items.len) continue;
                    const decl_node = self.ast.getNode(decl_idx);
                    switch (decl_node.tag) {
                        .variable_declaration,
                        .function_declaration,
                        .class_declaration,
                        .ts_enum_declaration,
                        .flow_enum_declaration,
                        => continue,
                        else => try self.predeclareVarDeclsRecursive(decl_idx, false),
                    }
                },
                .export_default_declaration => continue,
                .labeled_statement => try self.predeclareVarDeclsRecursive(idx, true),
                else => try self.predeclareVarDeclsRecursive(idx, false),
            }
        }
    }

    /// variable_declaration에서 바인딩 이름만 추출하여 등록 (initializer 무시).
    fn predeclareVarDecl(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 2 >= extras.len) return;
        const kind = self.ast.variableDeclarationKind(node);
        const decl_start = extras[extra_start + 1];
        const decl_len = extras[extra_start + 2];

        const sym_kind = symbolKindFor(kind);

        if (decl_start + decl_len > extras.len) return;
        const decl_indices = extras[decl_start .. decl_start + decl_len];
        for (decl_indices) |raw_idx| {
            const decl_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (decl_idx.isNone() or @backingInt(decl_idx) >= self.ast.nodes.items.len) continue;
            const decl_node = self.ast.getNode(decl_idx);
            if (decl_node.tag == .variable_declarator) {
                const binding_idx: NodeIndex = @fromBackingInt(@intCast(extras[decl_node.data.extra]));
                // 이름만 등록 — registerBinding 대신 predeclareBindingNames를 사용하여
                // default value 표현식을 순회하지 않는다.
                try self.predeclareBindingNames(binding_idx, sym_kind);
            }
        }
    }

    /// 바인딩 패턴에서 이름만 추출하여 심볼로 등록한다 (표현식은 순회하지 않음).
    /// registerBinding과 동일한 구조이지만, assignment_pattern의 default value 등
    /// 표현식 노드를 visitNode하지 않는다. forward reference pre-declaration 전용.
    fn predeclareBindingNames(self: *SemanticAnalyzer, idx: NodeIndex, kind: SymbolKind) AllocError!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .formal_parameter => {
                const extra = node.data.extra;
                if (!self.ast.hasExtra(extra, ast_mod.FormalParameterExtra.pattern)) return;
                try self.predeclareBindingNames(@fromBackingInt(@intCast(self.ast.extra_data.items[extra + ast_mod.FormalParameterExtra.pattern])), kind);
            },
            .binding_identifier, .assignment_target_identifier => {
                try self.declareSymbolWithNode(node.span, kind, node.span, @backingInt(idx));
            },
            .array_pattern, .array_assignment_target, .object_pattern, .object_assignment_target => {
                const split = self.ast.nodeListSplitRest(node.data.list);
                for (split.elements) |raw_idx| {
                    try self.predeclareBindingNames(@fromBackingInt(@intCast(raw_idx)), kind);
                }
                if (split.rest_operand) |op| {
                    try self.predeclareBindingNames(op, kind);
                }
            },
            .binding_property, .assignment_target_property_property => {
                try self.predeclareBindingNames(node.data.binary.right, kind);
            },
            .assignment_target_property_identifier => {
                try self.predeclareBindingNames(node.data.binary.left, kind);
            },
            .assignment_pattern, .assignment_expression, .assignment_target_with_default => {
                // default value(right)는 순회하지 않고, 바인딩 이름(left)만 추출
                try self.predeclareBindingNames(node.data.binary.left, kind);
            },
            else => {},
        }
    }

    /// predeclared 스코프에서 registerBinding을 건너뛸 때, destructuring 패턴 내부의
    /// default value 표현식을 순회한다. 이름 등록은 하지 않음 (이미 pre-declared).
    /// 예: const { x = someExpr } = obj; 에서 someExpr를 visitNode한다.
    fn visitBindingPatternExpressions(self: *SemanticAnalyzer, idx: NodeIndex) AllocError!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .formal_parameter => {
                const extra = node.data.extra;
                if (!self.ast.hasExtra(extra, ast_mod.FormalParameterExtra.default)) return;
                const pattern: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[extra + ast_mod.FormalParameterExtra.pattern]));
                const default_value: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[extra + ast_mod.FormalParameterExtra.default]));
                // A whole-parameter default runs before the nested pattern's
                // computed keys and defaults.
                if (!default_value.isNone()) try self.visitNode(default_value);
                try self.visitBindingPatternExpressions(pattern);
            },
            .binding_identifier, .assignment_target_identifier => {
                // 단순 식별자 — 표현식 없음
            },
            .array_pattern, .array_assignment_target, .object_pattern, .object_assignment_target => {
                const split = self.ast.nodeListSplitRest(node.data.list);
                for (split.elements) |raw_idx| {
                    try self.visitBindingPatternExpressions(@fromBackingInt(@intCast(raw_idx)));
                }
                if (split.rest_operand) |op| {
                    try self.visitBindingPatternExpressions(op);
                }
            },
            .binding_property, .assignment_target_property_property => {
                // computed key(`const {[k]: t} = o`)의 `[k]` 도 패턴 안의 값 표현식이다 —
                // `let`/`const` 는 predeclare 경로라 registerBinding 을 안 타므로 여기서
                // 방문하지 않으면 `k` 참조가 영영 안 잡힌다 (#4515).
                try self.visitComputedPatternKey(node.data.binary.left);
                try self.visitBindingPatternExpressions(node.data.binary.right);
            },
            .assignment_target_property_identifier => {
                if (!node.data.binary.right.isNone()) {
                    try self.visitNode(node.data.binary.right);
                }
            },
            .assignment_pattern, .assignment_expression, .assignment_target_with_default => {
                // default value(right)를 순회
                try self.visitNode(node.data.binary.right);
                try self.visitBindingPatternExpressions(node.data.binary.left);
            },
            else => {},
        }
    }

    /// VariableDeclarationKind → SymbolKind 매핑.
    /// TODO(using): using/await_using은 의미상 lexical이지만 현재 분석기 구조상 var 분류 유지.
    /// 별도 처리 패스(disposal scope tracking) 도입 시 `variable_using` 등으로 분리.
    fn symbolKindFor(kind: VariableDeclarationKind) SymbolKind {
        return switch (kind) {
            .@"var", .using, .await_using => .variable_var,
            .let => .variable_let,
            .@"const" => .variable_const,
        };
    }

    /// function flags → SymbolKind 변환.
    pub fn functionSymbolKind(flags: u32) SymbolKind {
        const FnFlags = ast_mod.FunctionFlags;
        const is_async = (flags & FnFlags.is_async) != 0;
        const is_generator = (flags & FnFlags.is_generator) != 0;
        return if (is_async and is_generator)
            .async_generator_decl
        else if (is_async)
            .async_function_decl
        else if (is_generator)
            .generator_decl
        else
            .function_decl;
    }

    /// function_declaration의 이름만 등록.
    fn predeclareFuncDecl(self: *SemanticAnalyzer, node: Node) AllocError!void {
        if (self.ast.isTypeOnlySignature(node)) return;
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 4 >= extras.len) return;
        const name_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));

        if (!name_idx.isNone()) {
            const name_node = self.ast.getNode(name_idx);
            try self.declareSymbolWithNode(name_node.span, functionSymbolKind(extras[extra_start + 3]), node.span, @backingInt(name_idx));
        }
    }

    /// class_declaration의 이름만 등록.
    fn predeclareClassDecl(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 2 >= extras.len) return;
        const name_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));

        if (!name_idx.isNone()) {
            const name_node = self.ast.getNode(name_idx);
            try self.declareSymbolWithNode(name_node.span, .class_decl, node.span, @backingInt(name_idx));
        }
    }

    /// Initial enum declarations share a binding only with another enum in
    /// this exact source environment. Nested enums have lexical storage; a
    /// normal source let remains a conflicting declaration.
    fn predeclareEnumDecl(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const name_idx = self.ast.readExtraNode(node.data.extra, ast_mod.EnumExtra.name);
        if (name_idx.isNone() or self.ast.getNode(name_idx).tag != .binding_identifier) return;
        if (self.symbolIndexOfNode(name_idx) != null) return;
        const name = self.ast.getNode(name_idx);
        const raw = try self.ast.getTextStable(self.allocator, name.span);
        defer if ((name.span.start & ast_mod.Ast.STRING_TABLE_BIT) != 0) self.allocator.free(raw);
        const decoded = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, raw);
        defer if (decoded.ptr != raw.ptr) self.allocator.free(decoded);
        if (self.findSymbolIndexInScope(self.current_scope, decoded)) |existing| {
            if (self.enum_outer_bindings.contains(@intCast(existing)) or self.namespace_outer_bindings.contains(@intCast(existing))) {
                if (self.scopes.items[self.current_scope.toIndex()].kind != .global and self.scopes.items[self.current_scope.toIndex()].kind != .module) {
                    self.symbols.items[existing].kind = .variable_let;
                    self.symbols.items[existing].decl_flags.function_scoped = false;
                    self.symbols.items[existing].decl_flags.block_scoped = true;
                }
                try self.enum_outer_bindings.put(self.allocator, @intCast(existing), {});
                self.symbol_ids.items[@backingInt(name_idx)] = @intCast(existing);
                self.recordDeclareRef(@intCast(existing), self.current_scope, @backingInt(name_idx));
                return;
            }
        }
        const scope = self.scopes.items[self.current_scope.toIndex()];
        const kind: SymbolKind = if (scope.kind == .global or scope.kind == .module) .variable_var else .variable_let;
        try self.declareSymbolWithNode(name.span, kind, node.span, @backingInt(name_idx));
        if (self.symbolIndexOfNode(name_idx)) |id| try self.enum_outer_bindings.put(self.allocator, @intCast(id), {});
    }

    /// flow_enum_declaration is a lexical runtime binding emitted as a const.
    /// extra = [name, members_start, members_len, base_type].
    fn predeclareFlowEnumDecl(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 3 >= extras.len) return;
        const name_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));
        if (name_idx.isNone() or @backingInt(name_idx) >= self.ast.nodes.items.len) return;
        const name_node = self.ast.getNode(name_idx);
        if (name_node.tag != .binding_identifier) return;
        try self.declareSymbolWithNode(name_node.span, .variable_const, node.span, @backingInt(name_idx));
    }

    /// Flow enum member keys are names, not lexical references. Visit only explicit
    /// member values so their source bindings resolve in the enclosing scope.
    fn visitFlowEnumDeclaration(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const e = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (e + 2 >= extras.len) return;
        const members_start = extras[e + 1];
        const members_len = extras[e + 2];
        if (members_start + members_len > extras.len) return;
        for (extras[members_start .. members_start + members_len]) |raw_idx| {
            const member_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (member_idx.isNone() or @backingInt(member_idx) >= self.ast.nodes.items.len) continue;
            const member = self.ast.getNode(member_idx);
            if (member.tag != .flow_enum_member or member.data.binary.right.isNone()) continue;
            try self.visitNode(member.data.binary.right);
        }
    }

    /// Runtime enum initializers execute inside the generated enum IIFE. Model
    /// that function scope and its parameter even though neither has an AST
    /// binding node. Ambient enum declarations are erased by the transformer; a
    /// const enum is erased too unless it is exported (#5594), so model it as
    /// well — an erased one leaves an unreachable scope.
    fn visitEnumDeclaration(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const e = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (e + 3 >= extras.len or (extras[e + 3] & 2) != 0) return;
        const name_idx: NodeIndex = @fromBackingInt(@intCast(extras[e]));
        const members_start = extras[e + 1];
        const members_len = extras[e + 2];
        if (members_start + members_len > extras.len) return;

        // A transformed enum's outer declaration is now an actual preceding
        // AST statement. Its canonical name edge is the corresponding write,
        // evaluated in the enclosing environment before entering the IIFE.
        if (!name_idx.isNone() and self.ast.getNode(name_idx).tag == .assignment_target_identifier)
            _ = self.tryResolveNodeAsRef(name_idx, .{ .read = true, .write = true });

        const saved_scope = try self.enterScope(.function, self.is_strict_mode);
        defer self.exitScope(saved_scope);
        const enum_parameter = try self.declareEnumIifeParameter(name_idx, node, members_start, members_len);
        defer if (enum_parameter) |parameter| {
            const popped = self.enum_iife_param_names.pop() orelse unreachable;
            std.debug.assert(std.mem.eql(u8, popped, parameter.name));
            self.allocator.free(popped);
        };
        if (enum_parameter != null)
            try self.implicit_arguments_owners.put(self.allocator, self.current_scope, self.current_visit_node);

        try self.enum_member_contexts.append(self.allocator, .{
            .scope_id = self.current_scope,
            .parameter_symbol_id = if (enum_parameter) |parameter| parameter.symbol_id else null,
        });
        defer {
            var context = self.enum_member_contexts.pop() orelse unreachable;
            context.members.deinit(self.allocator);
            for (context.owned_member_names.items) |name| self.allocator.free(name);
            context.owned_member_names.deinit(self.allocator);
        }

        // Lowered enums expose the actual ordinary-IIFE prelude as a
        // canonical child. Reanalysis must visit its bindings and reads in
        // this same function environment before evaluating member actions.
        const saved_stmt = self.current_stmt_idx;
        defer self.current_stmt_idx = saved_stmt;
        const prelude = self.ast.readExtraNode(e, ast_mod.EnumExtra.runtime_prelude);
        var prefix_len: u32 = 0;
        if (!prelude.isNone()) {
            const body = self.ast.getNode(prelude);
            std.debug.assert(body.tag == .block_statement);
            try self.scope_owner_map.put(self.allocator, @backingInt(prelude), @backingInt(self.current_scope));
            prefix_len = body.data.list.len;
            try self.visitFunctionBodyInner(prelude);
        }
        for (extras[members_start .. members_start + members_len], 0..) |raw_idx, member_index| {
            if (self.enable_stmt_info) self.current_stmt_idx = prefix_len + @as(u32, @intCast(member_index));
            const member_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (member_idx.isNone() or @backingInt(member_idx) >= self.ast.nodes.items.len) continue;
            const member = self.ast.getNode(member_idx);
            if (member.tag != .ts_enum_member or member.data.binary.left.isNone()) continue;
            if (!member.data.binary.right.isNone()) try self.visitNode(member.data.binary.right);

            const member_name = (try self.enumMemberName(member.data.binary.left)) orelse continue;
            const context = &self.enum_member_contexts.items[self.enum_member_contexts.items.len - 1];
            if (member_name.owned) |owned| {
                context.owned_member_names.append(self.allocator, owned) catch {
                    self.allocator.free(owned);
                    return error.OutOfMemory;
                };
            }
            try context.members.put(
                self.allocator,
                member_name.text,
                .{ .name_span = self.ast.getNode(member.data.binary.left).span, .name = member_name.text },
            );
        }
    }

    fn enumMemberName(self: *SemanticAnalyzer, key_idx: NodeIndex) AllocError!?EnumMemberName {
        if (key_idx.isNone() or @backingInt(key_idx) >= self.ast.nodes.items.len) return null;
        const key = self.ast.getNode(key_idx);
        return switch (key.tag) {
            .identifier_reference, .binding_identifier => blk: {
                const raw = self.ast.identifierNameText(key);
                const decoded = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, raw);
                // The decoder borrows unchanged source or allocates this value.
                break :blk .{ .text = decoded, .owned = if (decoded.ptr != raw.ptr) @constCast(decoded) else null };
            },
            .string_literal => blk: {
                const raw = self.ast.getText(key.span);
                const stripped = ast_mod.Ast.stripStringQuotes(raw);
                if (std.mem.indexOfScalar(u8, stripped, '\\') == null) break :blk .{ .text = stripped };
                const decoded = (try self.ast.staticKeyName(self.allocator, key_idx)) orelse break :blk null;
                break :blk .{ .text = decoded, .owned = decoded };
            },
            else => null,
        };
    }

    /// RFC #3310 (D20) 완전 근본 해결 — top-level import 의 user binding 을 1st-pass
    /// 에서 진짜 `.import_binding` symbol 로 등록 (var/func/class predeclare 와 동일
    /// 패턴). ECMAScript: import 는 module top hoist 라 forward `export {}` / forward
    /// value use 모두 valid.
    ///
    /// helper 배제 3중 방어 (이전 11 회귀 무재발):
    ///   1. virtual-source guard: `\x00zntc:runtime/...` import declaration 통째 skip
    ///      (AST 구조적, Pass1/Pass2 불변). Pass2 helper isolation 1차 방어선.
    ///   2. per-spec helper-marker guard: `isHelperRefNode(local_idx)` 면 그 spec
    ///      skip (Pass2 marker 보강; Pass1 은 marker empty + helper AST 부재라 무영향).
    ///   3. helper 는 2nd-pass `visitImportDeclaration` 의 `declareHelperImportSpec`
    ///      정규 격리 경로 (helper_scope_map) 에 위임 — predeclare 가 user scope 에
    ///      등록하지 않으므로 canonical name / shadow 모델 무침범.
    fn predeclareImportDecl(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        // import_declaration extra: [specs_start, specs_len, source, ...]
        if (extra_start + 2 >= extras.len) return;
        const specs_start = extras[extra_start];
        const specs_len = extras[extra_start + 1];
        if (specs_len == 0) return; // side-effect import
        if (specs_start + specs_len > extras.len) return;

        // 방어선 1: helper virtual module (`\x00zntc:runtime/...`) import 통째 skip.
        // source 노드 텍스트는 따옴표 포함 (`"\x00zntc:runtime/extends"`).
        const source_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start + 2]));
        if (!source_idx.isNone() and @backingInt(source_idx) < self.ast.nodes.items.len) {
            const raw = self.ast.getText(self.ast.getNode(source_idx).span);
            const unquoted = if (raw.len >= 2 and (raw[0] == '\'' or raw[0] == '"' or raw[0] == '`'))
                raw[1 .. raw.len - 1]
            else
                raw;
            if (runtime_helper_modules.isVirtualId(unquoted)) return;
        }

        for (extras[specs_start .. specs_start + specs_len]) |raw_idx| {
            const spec_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (spec_idx.isNone()) continue;
            if (@backingInt(spec_idx) >= self.ast.nodes.items.len) continue;
            const spec_node = self.ast.getNode(spec_idx);
            // local: default/namespace 는 spec 노드 자체 (별도 name 노드 없음, 이름은
            // spec.span string_ref), named 는 binary.right (= local) 노드.
            const local_idx: NodeIndex, const name_span: Span = switch (spec_node.tag) {
                .import_default_specifier, .import_namespace_specifier => .{ spec_idx, spec_node.span },
                .import_specifier => blk: {
                    const li = spec_node.data.binary.right;
                    if (li.isNone()) continue;
                    if (@backingInt(li) >= self.ast.nodes.items.len) continue;
                    break :blk .{ li, self.ast.getNode(li).span };
                },
                else => continue,
            };
            // 방어선 2: helper marker spec skip (2nd-pass declareHelperImportSpec 위임).
            if (self.isHelperRefNode(local_idx)) continue;
            if (self.ast.getText(name_span).len == 0) continue;

            // 정공법: user import 를 진짜 import_binding symbol 로 등록.
            // checkStrictBindingName 은 2nd-pass visitImportDeclaration 가 수행
            // (predeclare* 들은 declare 만 하고 strict 검증은 visit 단계 — 일관).
            try self.declareSymbolWithNode(name_span, .import_binding, spec_node.span, @backingInt(local_idx));
            // `import * as ns` 는 namespace 바인딩 표시 — checkImportMutation 의 `ns.x = v`
            // 판정용. named import(`import {obj}`)는 표시 안 함(객체 멤버 변형은 합법).
            if (spec_node.tag == .import_namespace_specifier) self.markNamespaceImport(name_span);
        }
    }

    /// 방금 선언한 namespace import 심볼에 is_namespace_import 플래그를 set.
    fn markNamespaceImport(self: *SemanticAnalyzer, name_span: Span) void {
        const name = self.ast.getSourceText(name_span);
        if (self.findSymbolIndexInScope(self.current_scope, name)) |si| {
            self.symbols.items[si].decl_flags.is_namespace_import = true;
        }
    }

    fn visitBlockStatement(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const saved = try self.enterScope(.block, self.is_strict_mode);
        // Lexical hoisting: block 안의 let/const/class 를 현재 block scope 에 미리 등록.
        // ECMAScript 스펙상 lexical binding 은 block 진입 시 스코프에 존재한다 (TDZ 는
        // 런타임 개념). 정적 분석에서 선언 위치보다 앞선 중첩 함수가 해당 심볼을 참조할
        // 수 있으므로, statement 순회 전에 선언을 scope map 에만 등록해 둔다.
        try self.predeclareLexicalDecls(node.data.list);
        try self.visitStmtList(node.data.list);
        self.exitScope(saved);
    }

    /// Both maps are arena-owned; names borrow the previous semantic graph.
    /// Use declaration identity, since merged namespaces have separate IIFEs.
    pub fn collectNamespaceIifeParameterNames(
        arena_alloc: std.mem.Allocator,
        ast: *const Ast,
        symbols: []const Symbol,
        scope_owner_map: *const std.AutoHashMapUnmanaged(u32, u32),
    ) AllocError!NamespaceIifeParameterNames {
        var names_by_scope: NamespaceIifeParameterNames = .empty;
        for (symbols) |symbol| {
            if (symbol.synthetic_kind != .namespace_iife_parameter or symbol.scope_id.isNone()) continue;
            try names_by_scope.put(arena_alloc, @backingInt(symbol.scope_id), symbol.synthetic_name);
        }
        var names_by_declaration: NamespaceIifeParameterNames = .empty;
        if (names_by_scope.count() == 0) return names_by_declaration;
        var owners = scope_owner_map.iterator();
        while (owners.next()) |entry| {
            const raw = entry.key_ptr.*;
            if (raw >= ast.nodes.items.len) continue;
            const node = ast.nodes.items[raw];
            if (node.tag != .ts_module_declaration or node.data.binary.flags == 1) continue;
            const name = names_by_scope.get(entry.value_ptr.*) orelse continue;
            try names_by_declaration.put(arena_alloc, raw, name);
        }
        return names_by_declaration;
    }

    fn namespaceIifeParamReserved(self: *const SemanticAnalyzer, candidate: []const u8) bool {
        for (self.namespace_iife_param_names.items) |active| {
            if (std.mem.eql(u8, active, candidate)) return true;
        }
        for (self.enum_iife_param_names.items) |active| {
            if (std.mem.eql(u8, active, candidate)) return true;
        }
        if (!self.current_scope.isNone() and self.current_scope.toIndex() < self.scope_maps.items.len and
            self.scope_maps.items[self.current_scope.toIndex()].contains(candidate)) return true;
        for (self.ast.nodes.items) |node| {
            const relevant = switch (node.tag) {
                .binding_identifier,
                .identifier_reference,
                .assignment_target_identifier,
                .jsx_identifier,
                .import_default_specifier,
                .import_namespace_specifier,
                => true,
                else => false,
            };
            if (relevant and (std.mem.eql(u8, self.ast.identifierNameText(node), candidate) or
                Scanner.identifierValueEquals(self.ast.identifierNameText(node), candidate))) return true;
        }
        return false;
    }

    fn chooseNamespaceIifeParamName(self: *SemanticAnalyzer, name_idx: NodeIndex) AllocError![]const u8 {
        const raw_name = self.ast.getText(self.ast.getNode(name_idx).span);
        const source_name = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, raw_name);
        defer if (source_name.ptr != raw_name.ptr) self.allocator.free(source_name);
        var suffix: u32 = 0;
        while (true) : (suffix += 1) {
            const candidate = if (suffix == 0)
                try std.fmt.allocPrint(self.allocator, "_{s}", .{source_name})
            else
                try std.fmt.allocPrint(self.allocator, "_{s}{d}", .{ source_name, suffix });
            if (!self.namespaceIifeParamReserved(candidate)) return candidate;
            self.allocator.free(candidate);
        }
    }

    fn declareNamespaceIifeParameter(self: *SemanticAnalyzer, name_idx: NodeIndex, declaration: Node) AllocError!?[]const u8 {
        if (name_idx.isNone() or @backingInt(name_idx) >= self.ast.nodes.items.len or self.current_scope.isNone()) return null;
        const preserved_name = if (self.preserved_namespace_iife_parameter_names) |names|
            names.get(@backingInt(self.current_visit_node))
        else
            null;
        const candidate = if (preserved_name) |name|
            try self.allocator.dupe(u8, name)
        else
            try self.chooseNamespaceIifeParamName(name_idx);
        errdefer self.allocator.free(candidate);
        const name_span = try self.ast.addString(candidate);
        const before = self.symbols.items.len;
        try self.declareSymbolWithNode(name_span, .parameter, declaration.span, null);
        const sid = self.scope_maps.items[self.current_scope.toIndex()].get(candidate) orelse
            std.debug.panic("namespace IIFE parameter was not declared", .{});
        if (sid < before) std.debug.panic("namespace IIFE parameter collided with a prior binding", .{});
        self.symbols.items[sid].synthetic_kind = .namespace_iife_parameter;
        const stable_name = self.symbols.items[sid].synthetic_name;
        self.symbols.items[sid].output_name_hint = stable_name;
        try self.namespace_iife_param_names.append(self.allocator, candidate);
        return candidate;
    }

    fn declareEnumIifeParameter(
        self: *SemanticAnalyzer,
        name_idx: NodeIndex,
        declaration: Node,
        members_start: u32,
        members_len: u32,
    ) AllocError!?EnumIifeParameter {
        if (name_idx.isNone() or @backingInt(name_idx) >= self.ast.nodes.items.len or self.current_scope.isNone()) return null;
        const raw_name = self.ast.getText(self.ast.getNode(name_idx).span);
        const name_text = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, raw_name);
        defer if (name_text.ptr != raw_name.ptr) self.allocator.free(name_text);
        var needs_rename = false;
        for (self.ast.extra_data.items[members_start .. members_start + members_len]) |raw_idx| {
            const member_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (member_idx.isNone() or @backingInt(member_idx) >= self.ast.nodes.items.len) continue;
            const member = self.ast.getNode(member_idx);
            if (member.tag != .ts_enum_member or member.data.binary.left.isNone()) continue;
            const key_name = (try self.enumMemberName(member.data.binary.left)) orelse continue;
            const matches_enum_name = std.mem.eql(u8, key_name.text, name_text);
            if (key_name.owned) |owned| self.allocator.free(owned);
            if (matches_enum_name) {
                needs_rename = true;
                break;
            }
        }

        var candidate: []const u8 = undefined;
        if (needs_rename) {
            var suffix: u32 = 0;
            while (true) : (suffix += 1) {
                const proposed = if (suffix == 0)
                    try std.fmt.allocPrint(self.allocator, "_{s}", .{name_text})
                else
                    try std.fmt.allocPrint(self.allocator, "_{s}{d}", .{ name_text, suffix });
                if (!self.namespaceIifeParamReserved(proposed)) {
                    candidate = proposed;
                    break;
                }
                self.allocator.free(proposed);
            }
        } else {
            candidate = try self.allocator.dupe(u8, name_text);
        }
        errdefer self.allocator.free(candidate);

        const source_name_span = self.ast.getNode(name_idx).span;
        const before = self.symbols.items.len;
        try self.declareSymbolWithNode(source_name_span, .parameter, declaration.span, null);
        const sid = self.scope_maps.items[self.current_scope.toIndex()].get(candidate) orelse
            self.scope_maps.items[self.current_scope.toIndex()].get(name_text) orelse
            std.debug.panic("enum IIFE parameter was not declared", .{});
        if (sid < before) std.debug.panic("enum IIFE parameter collided with a prior binding", .{});
        self.symbols.items[sid].synthetic_kind = .enum_iife_parameter;
        // The lexical binding is the source enum name, while synthetic_name is
        // the emitted parameter spelling. They can differ when a member shares
        // the enum name (`enum Self { Self = 1 }`).
        const stable_name = try self.allocator.dupe(u8, candidate);
        self.symbols.items[sid].synthetic_name = stable_name;
        self.symbols.items[sid].output_name_hint = stable_name;
        var stable_name_untracked = true;
        errdefer if (stable_name_untracked) self.allocator.free(stable_name);
        try self.enum_iife_param_stable_names.append(self.allocator, stable_name);
        stable_name_untracked = false;
        try self.enum_iife_param_names.append(self.allocator, candidate);
        return .{ .name = candidate, .symbol_id = @intCast(sid) };
    }

    fn visitNamespaceDeclaration(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // Ambient namespaces have no runtime body or value references.
        if (node.data.binary.flags == 1) return;
        const name_idx = node.data.binary.left;
        if (!name_idx.isNone() and @backingInt(name_idx) < self.ast.nodes.items.len) {
            const name_node = self.ast.getNode(name_idx);
            if (name_node.tag == .binding_identifier) {
                const name = self.ast.getText(name_node.span);
                if (self.findSymbolIndexInScope(self.current_scope, name)) |sym_idx| {
                    self.symbol_ids.items[@backingInt(name_idx)] = @intCast(sym_idx);
                } else {
                    try self.declareSymbolWithNode(name_node.span, .variable_var, node.span, @backingInt(name_idx));
                }
            }
        }

        if (!name_idx.isNone() and self.ast.getNode(name_idx).tag == .assignment_target_identifier)
            _ = self.tryResolveNodeAsRef(name_idx, .{ .read = true, .write = true });

        const parent_scope = self.current_scope;
        const saved = try self.enterScope(.function, self.is_strict_mode);
        defer self.exitScope(saved);
        if (!name_idx.isNone() and @backingInt(name_idx) < self.symbol_ids.items.len) {
            if (self.symbol_ids.items[@backingInt(name_idx)]) |sid| {
                var canonical = sid;
                if (!parent_scope.isNone()) {
                    if (self.namespace_scope_owners.get(parent_scope.toIndex())) |parent_owner| {
                        const name = self.ast.getText(self.ast.getNode(name_idx).span);
                        if (self.namespaceMemberProxy(parent_owner, name)) |proxy| {
                            canonical = proxy;
                            try self.namespace_declaration_owners.put(self.allocator, sid, proxy);
                        }
                    }
                }
                try self.namespace_scope_owners.put(self.allocator, self.current_scope.toIndex(), canonical);
            }
        }
        self.namespace_depth += 1;
        defer self.namespace_depth -= 1;
        const body_idx = node.data.binary.right;
        if (body_idx.isNone() or @backingInt(body_idx) >= self.ast.nodes.items.len) return;
        const body = self.ast.getNode(body_idx);
        const namespace_iife_param_name = try self.declareNamespaceIifeParameter(name_idx, node);
        defer if (namespace_iife_param_name != null) {
            self.allocator.free(self.namespace_iife_param_names.pop() orelse unreachable);
        };
        if (namespace_iife_param_name != null)
            try self.implicit_arguments_owners.put(self.allocator, self.current_scope, self.current_visit_node);
        if (body.tag == .block_statement) {
            const saved_predeclared = self.predeclared_scope;
            self.predeclared_scope = self.current_scope;
            defer self.predeclared_scope = saved_predeclared;
            try self.predeclareTopLevelBindings(body.data.list, false);
            try self.predeclareNamespaceMembers(body.data.list);
            try self.predeclareNestedTopLevelVarDecls(body.data.list, false);
            try self.visitStmtList(body.data.list);
        } else {
            try self.visitNode(body_idx);
        }
    }

    fn predeclareNamespaceDecl(self: *SemanticAnalyzer, node: Node) AllocError!void {
        if (node.data.binary.flags == 1) return;
        const name_idx = node.data.binary.left;
        if (name_idx.isNone() or @backingInt(name_idx) >= self.ast.nodes.items.len) return;
        const name_node = self.ast.getNode(name_idx);
        if (name_node.tag != .binding_identifier) return;
        const name = self.ast.getText(name_node.span);
        if (self.findSymbolIndexInScope(self.current_scope, name)) |sym_idx| {
            self.symbol_ids.items[@backingInt(name_idx)] = @intCast(sym_idx);
        } else {
            try self.declareSymbolWithNode(name_node.span, .variable_var, node.span, @backingInt(name_idx));
            if (self.symbolIndexOfNode(name_idx)) |id| try self.namespace_outer_bindings.put(self.allocator, @intCast(id), {});
        }
    }

    /// `import X = ...` lowers to a const binding. Register that binding before
    /// visiting the statement list so forward references and transformed output
    /// share the same SymbolId.
    fn predeclareImportEqualsDecl(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const name_idx = node.data.binary.left;
        if (name_idx.isNone() or @backingInt(name_idx) >= self.ast.nodes.items.len) return;
        const name_node = self.ast.getNode(name_idx);
        if (name_node.tag != .identifier_reference) return;
        try self.declareSymbolWithNode(name_node.span, .variable_const, node.span, @backingInt(name_idx));
    }

    fn visitImportEqualsDeclaration(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const name_idx = node.data.binary.left;
        if (name_idx.isNone() or @backingInt(name_idx) >= self.ast.nodes.items.len) return;
        const name_node = self.ast.getNode(name_idx);
        if (name_node.tag != .identifier_reference) return;
        try self.checkStrictBindingName(name_node.span);
        // Program/namespace lists and lexical block lists predeclare this node.
        // Keep a direct declaration path for parser contexts outside those lists.
        if (self.symbolIndexOfNode(name_idx) == null and
            self.findSymbolIndexInScope(self.current_scope, self.ast.getText(name_node.span)) == null)
        {
            try self.declareSymbolWithNode(name_node.span, .variable_const, node.span, @backingInt(name_idx));
        }
        // The left child is the declaration name, not a read reference. The RHS
        // is an ordinary value expression (`require(...)` or a namespace alias).
        try self.visitNode(node.data.binary.right);
    }

    /// Block 스코프의 lexical 선언을 statement 순회 전에 등록한다.
    /// strict block function도 lexical 선언이며, sloppy function은 기존 Annex B 경로를 유지한다.
    fn labelledFunctionDeclaration(self: *SemanticAnalyzer, index: NodeIndex) ?NodeIndex {
        var current = index;
        while (!current.isNone() and @backingInt(current) < self.ast.nodes.items.len) {
            const node = self.ast.getNode(current);
            if (node.tag == .function_declaration) return current;
            if (node.tag != .labeled_statement) return null;
            current = node.data.binary.right;
        }
        return null;
    }

    fn predeclareLexicalDecls(self: *SemanticAnalyzer, list: NodeList) AllocError!void {
        if (list.len == 0) return;
        if (list.start + list.len > self.ast.extra_data.items.len) return;
        const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
        const saved = self.current_stmt_idx;
        defer self.current_stmt_idx = saved;
        for (indices, 0..) |raw_idx, i| {
            if (self.enable_stmt_info) self.current_stmt_idx = @intCast(i);
            const idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) continue;
            const declaration_idx = self.labelledFunctionDeclaration(idx) orelse idx;
            const stmt = self.ast.getNode(declaration_idx);
            switch (stmt.tag) {
                .variable_declaration => {
                    const kind = self.ast.variableDeclarationKind(stmt);
                    if (!kind.isLexical()) continue;
                    try self.predeclareLexicalVarDecl(stmt, symbolKindFor(kind));
                },
                .function_declaration => {
                    // Strict block functions are lexical declarations and are
                    // visible throughout the block, including before their
                    // source position. Function-body var declarations keep
                    // using the separate var prepass below.
                    if (self.current_scope.isNone() or
                        self.scopes.items[self.current_scope.toIndex()].kind.isVarScope()) continue;
                    try self.predeclareFuncDecl(stmt);
                    if (self.annex_b_variable_targets.get(declaration_idx)) |target| {
                        const name_idx = self.ast.readExtraNode(stmt.data.extra, ast_mod.FunctionExtra.name);
                        if (!name_idx.isNone()) if (self.symbol_ids.items[@backingInt(name_idx)]) |lexical| {
                            if (@as(u32, @backingInt(target.variable)) == lexical) std.debug.panic("Annex B lexical and variable identities must differ", .{});
                            const alias = &self.symbols.items[lexical].annex_b_alias;
                            if (!alias.variable.isNone() and alias.variable != target.variable)
                                std.debug.panic("one lexical function has conflicting Annex B targets", .{});
                            alias.variable = target.variable;
                            self.symbols.items[lexical].binding_instantiation.annex_b = true;
                            alias.source_assignment_count += 1;
                            // The native declaration executes V=L at its source
                            // statement. Its existing exact declare anchor owns
                            // this implicit operation; no identifier AST is made.
                            self.symbols.items[lexical].reference_count += 1;
                            self.symbols.items[@backingInt(target.variable)].reference_count += 1;
                            self.symbols.items[@backingInt(target.variable)].write_count += 1;
                        };
                    }
                },
                .class_declaration => {
                    const extra_start = stmt.data.extra;
                    const extras = self.ast.extra_data.items;
                    if (extra_start >= extras.len) continue;
                    const name_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));
                    if (name_idx.isNone() or @backingInt(name_idx) >= self.ast.nodes.items.len) continue;
                    const name_node = self.ast.getNode(name_idx);
                    if (name_node.tag != .binding_identifier) continue;
                    self.declareSymbolWithNode(name_node.span, .class_decl, stmt.span, @backingInt(name_idx)) catch {
                        self.alloc_failed = true;
                    };
                },
                .ts_enum_declaration => self.predeclareEnumDecl(stmt) catch {
                    self.alloc_failed = true;
                },
                .flow_enum_declaration => self.predeclareFlowEnumDecl(stmt) catch {
                    self.alloc_failed = true;
                },
                .flow_component_wrapper => {
                    if (self.flowComponentConstDeclaration(stmt)) |decl| {
                        self.predeclareLexicalVarDecl(decl, .variable_const) catch {
                            self.alloc_failed = true;
                        };
                    }
                },
                .ts_import_equals_declaration => self.predeclareImportEqualsDecl(stmt) catch {
                    self.alloc_failed = true;
                },
                else => {},
            }
        }
    }

    /// let/const 의 declarator 들에서 binding_identifier 를 뽑아 현재 scope 에 등록.
    /// 실제 visit 은 `visitVariableDeclaration` 이 수행하며, 2 차 방문 시 predeclared 감지로
    /// 중복 등록을 피한다.
    fn predeclareLexicalVarDecl(self: *SemanticAnalyzer, node: Node, sym_kind: SymbolKind) AllocError!void {
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 2 >= extras.len) return;
        const decl_start = extras[extra_start + 1];
        const decl_len = extras[extra_start + 2];
        if (decl_start + decl_len > extras.len) return;
        for (extras[decl_start .. decl_start + decl_len]) |raw| {
            const decl_idx: NodeIndex = @fromBackingInt(@intCast(raw));
            if (decl_idx.isNone() or @backingInt(decl_idx) >= self.ast.nodes.items.len) continue;
            const decl_node = self.ast.getNode(decl_idx);
            if (decl_node.tag != .variable_declarator) continue;
            const decl_extra = decl_node.data.extra;
            if (decl_extra >= extras.len) continue;
            const binding_idx: NodeIndex = @fromBackingInt(@intCast(extras[decl_extra]));
            try self.predeclareLexicalBinding(binding_idx, sym_kind, node.span);
        }
    }

    /// binding pattern 을 따라 leaf binding_identifier 중 하나라도 predeclare 로 symbol_id
    /// 가 박혔으면 true. destructuring pattern 에서는 최소 하나의 leaf만 확인해도 충분하다
    /// (predeclareLexicalBinding 이 동일 선언 안의 leaf 를 묶어 등록하므로).
    fn isLexicalPredeclared(self: *const SemanticAnalyzer, idx: NodeIndex) bool {
        if (idx.isNone()) return false;
        const ni = @backingInt(idx);
        if (ni >= self.ast.nodes.items.len) return false;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .binding_identifier => {
                if (ni >= self.symbol_ids.items.len) return false;
                return self.symbol_ids.items[ni] != null;
            },
            .array_pattern, .object_pattern => {
                if (node.data.list.start + node.data.list.len > self.ast.extra_data.items.len) return false;
                for (self.ast.extra_data.items[node.data.list.start .. node.data.list.start + node.data.list.len]) |raw| {
                    const child: NodeIndex = @fromBackingInt(@intCast(raw));
                    if (self.isLexicalPredeclared(child)) return true;
                }
                return false;
            },
            .binding_property, .assignment_target_property_property => return self.isLexicalPredeclared(node.data.binary.right),
            .assignment_target_property_identifier => return self.isLexicalPredeclared(node.data.binary.left),
            .assignment_pattern, .assignment_target_with_default => return self.isLexicalPredeclared(node.data.binary.left),
            .rest_element, .spread_element => return self.isLexicalPredeclared(node.data.unary.operand),
            else => return false,
        }
    }

    /// binding pattern 을 따라 내려가며 binding_identifier 를 현재 scope 에 등록.
    fn predeclareLexicalBinding(self: *SemanticAnalyzer, idx: NodeIndex, sym_kind: SymbolKind, decl_span: Span) AllocError!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const n = self.ast.getNode(idx);
        switch (n.tag) {
            .binding_identifier => {
                self.declareSymbolWithNode(n.span, sym_kind, decl_span, @backingInt(idx)) catch {
                    self.alloc_failed = true;
                };
            },
            .array_pattern, .object_pattern => {
                if (n.data.list.start + n.data.list.len > self.ast.extra_data.items.len) return;
                for (self.ast.extra_data.items[n.data.list.start .. n.data.list.start + n.data.list.len]) |raw| {
                    const child: NodeIndex = @fromBackingInt(@intCast(raw));
                    if (child.isNone() or @backingInt(child) >= self.ast.nodes.items.len) continue;
                    const cn = self.ast.getNode(child);
                    // object_pattern 의 property_property 는 value(binary.right) 에서 실제 binding.
                    // array 의 rest_element 도 operand 로 내려간다.
                    switch (cn.tag) {
                        .binding_identifier => try self.predeclareLexicalBinding(child, sym_kind, decl_span),
                        .rest_element, .spread_element => try self.predeclareLexicalBinding(cn.data.unary.operand, sym_kind, decl_span),
                        .assignment_target_with_default => try self.predeclareLexicalBinding(cn.data.binary.left, sym_kind, decl_span),
                        else => try self.predeclareLexicalBinding(child, sym_kind, decl_span),
                    }
                }
            },
            .binding_property, .assignment_target_property_property => try self.predeclareLexicalBinding(n.data.binary.right, sym_kind, decl_span),
            .assignment_target_property_identifier => try self.predeclareLexicalBinding(n.data.binary.left, sym_kind, decl_span),
            .assignment_pattern, .assignment_target_with_default => try self.predeclareLexicalBinding(n.data.binary.left, sym_kind, decl_span),
            else => {},
        }
    }

    fn visitFunctionDeclaration(self: *SemanticAnalyzer, node: Node) AllocError!void {
        if (self.ast.isTypeOnlySignature(node)) return;
        // extra: [name, params, body, flags, return_type]
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 4 >= extras.len) return;
        const name_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));
        const body_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start + 2]));
        const flags = extras[extra_start + 3];

        const symbol_kind = functionSymbolKind(flags);
        const has_no_side_effects = (flags & ast_mod.FunctionFlags.no_side_effects) != 0;

        // 함수 이름을 현재 스코프(외부)에 등록
        // predeclared_scope에서는 이미 1st pass에서 등록했으므로 건너뛴다.
        if (!name_idx.isNone()) {
            const fn_predeclared = if (self.isInPredeclaredScope() or
                self.isFunctionDeclarationPredeclaredInCurrentScope(name_idx, node.span)) true else blk: {
                // 함수 body 내 predeclare 로 이미 등록된 **같은 위치의 function-like** 심볼인지 확인.
                // `predeclareVarDeclsRecursive` 는 nested block 의 FunctionDeclaration 도 var scope 에
                // 선등록하지만, 실제 방문 시에는 block lexical 선언으로 다시 등록되어야
                // `function f() {} let f` 같은 Block early error 를 잡을 수 있다.
                // 따라서 origin_scope 가 현재 스코프인 direct predeclare 만 재사용한다.
                // var f 가 먼저 등록되어 있는 상황 ({ var f; function f() {} }) 에서는
                // predeclare 재사용이 아니라 declareSymbol 로 보내 재선언 충돌 검사를 수행해야 한다.
                const name_node = self.ast.getNode(name_idx);
                const fname = self.ast.getText(name_node.span);
                const var_scope = self.findVarScope();
                if (!var_scope.isNone() and var_scope.toIndex() < self.scope_maps.items.len) {
                    if (self.scope_maps.items[var_scope.toIndex()].get(fname)) |sym_idx| {
                        const sym = self.symbols.items[sym_idx];
                        break :blk sym.kind.isFunctionLike() and sym.origin_scope == self.current_scope;
                    }
                }
                break :blk false;
            };
            if (!fn_predeclared) {
                const name_node = self.ast.getNode(name_idx);
                try self.declareSymbolWithNode(name_node.span, symbol_kind, node.span, @backingInt(name_idx));
            } else {
                const name_node = self.ast.getNode(name_idx);
                self.setSymbolIdForPredeclared(name_node.span, @backingInt(name_idx), .declaration);
            }

            // @__NO_SIDE_EFFECTS__ → symbol에 전파 (predeclared 여부와 무관하게 항상 수행)
            if (has_no_side_effects) {
                const name_node = self.ast.getNode(name_idx);
                self.markSymbolNoSideEffects(name_node.span);
            }
        }

        // Parameters and body share a scope only for simple lists. Parameter
        // expressions get a parameter scope parented by the surrounding scope,
        // with the body function scope nested beneath it.
        const params_list = self.ast.functionParamsList(node);
        const has_parameter_expressions = try paramsHaveExpressions(self, params_list);
        const function_scopes = try self.enterFunctionScopesWithParams(
            functionParamsNode(self, node),
            params_list,
            has_parameter_expressions,
            body_idx,
        );
        const saved_labels = self.saveLabelLen(); // label은 함수 경계를 넘지 못함

        // 중복 파라미터 검증: generator/async는 항상 UniqueFormalParameters,
        // 일반 함수는 strict mode에서만 (non-strict sloppy mode는 중복 허용)
        const FnFlags = ast_mod.FunctionFlags;
        if ((flags & FnFlags.is_async) != 0 or (flags & FnFlags.is_generator) != 0 or self.isCurrentStrict()) {
            try checker.checkDuplicateParams(self.ast, params_list, &self.errors, self.allocator);
        }

        // 본문 순회
        try self.visitFunctionBodyInner(body_idx);
        self.restoreLabelLen(saved_labels);
        self.exitFunctionScopes(function_scopes);
    }

    /// Flow component syntax의 내부 function body를 방문한다.
    /// 합성 function_declaration의 이름은 string_table span이라 declareSymbol이
    /// source 접근 시 범위를 초과하므로, body + params만 함수 스코프로 방문한다.
    fn visitFlowComponentWrapper(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const e = node.data.extra;
        if (!self.ast.hasExtra(e, 1)) return;
        const func_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
        const const_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 1]));
        if (func_idx.isNone()) return;
        const func_node = self.ast.getNode(func_idx);
        if (func_node.tag != .function_declaration) return;
        const fe = func_node.data.extra;
        if (!self.ast.hasExtra(fe, 2)) return;
        const body_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[fe + 2]));
        if (body_idx.isNone()) return;

        // The wrapper is a structural function+const sequence, not a
        // lexical owner. Create P/B and the native engine on the actual
        // implementation, then restore the outer owner for forwardRef.
        {
            const saved_visit_node = self.current_visit_node;
            self.current_visit_node = func_idx;
            defer self.current_visit_node = saved_visit_node;
            const params_list = self.ast.functionParamsList(func_node);
            const has_parameter_expressions = try paramsHaveExpressions(self, params_list);
            const function_scopes = try self.enterFunctionScopesWithParams(
                functionParamsNode(self, func_node),
                params_list,
                has_parameter_expressions,
                body_idx,
            );
            try self.visitFunctionBodyInner(body_idx);
            self.exitFunctionScopes(function_scopes);
        }

        // 2) `const Name = React.forwardRef(Name_withRef)` (const_decl): 외부 스코프에서 순회해야
        //    `React` / `Name_withRef` identifier_reference 의 `symbol_ids` 가 채워지고, bundler
        //    의 `ns_member_rewrites` / `ns_inline_objects` 가 React namespace import 를 정상적으로
        //    `__ns_N_0` 로 치환할 수 있다. 누락되면 `React.forwardRef` 가 그대로 emit 되어
        //    `ReferenceError: Property 'React' doesn't exist` 로 런타임 크래시.
        if (!const_idx.isNone()) try self.visitNode(const_idx);
    }

    fn visitFlowMatchExpression(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const e = node.data.extra;
        if (!self.ast.hasExtra(e, 2)) return;
        try self.visitNode(self.ast.readExtraNode(e, 0));

        const start = self.ast.readExtra(e, 1);
        const len = self.ast.readExtra(e, 2);
        const extra = self.ast.extra_data.items;
        if (start > extra.len or len > extra.len - start) return;
        for (extra[start .. start + len]) |arm| {
            try self.visitNode(@fromBackingInt(@intCast(arm)));
        }
    }

    fn visitFlowMatchArm(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const pattern = node.data.binary.left;

        // Pattern values execute before the arm's bindings are introduced.
        // This also gives the original discriminant/pattern/body references
        // SymbolIds before Flow lowering reuses their NodeIndexes.
        try self.visitFlowMatchPatternValues(pattern);

        const saved = try self.enterScope(.block, self.is_strict_mode);
        try self.declareFlowMatchPatternBindings(pattern);
        try self.visitFlowMatchPatternGuards(pattern);
        try self.visitNode(node.data.binary.right);
        self.exitScope(saved);
    }

    fn visitFlowMatchPatternValues(self: *SemanticAnalyzer, idx: NodeIndex) AllocError!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .flow_match_binding_pattern, .flow_match_rest, .flow_match_opaque_pattern => {},
            .flow_match_as_pattern, .flow_match_guard_pattern => {
                try self.visitFlowMatchPatternValues(node.data.binary.left);
            },
            .flow_match_object_prop => {
                try self.visitFlowMatchPatternValues(node.data.binary.right);
            },
            .flow_match_instance_pattern => {
                try self.visitNode(node.data.binary.left);
                try self.visitFlowMatchPatternValues(node.data.binary.right);
            },
            .flow_match_or_pattern, .flow_match_object_pattern, .flow_match_array_pattern => {
                try self.visitFlowMatchPatternValueList(node.data.list);
            },
            .identifier_reference => {
                if (!std.mem.eql(u8, self.ast.getText(node.span), "_")) try self.visitNode(idx);
            },
            else => try self.visitNode(idx),
        }
    }

    fn visitFlowMatchPatternValueList(self: *SemanticAnalyzer, list: NodeList) AllocError!void {
        const extra = self.ast.extra_data.items;
        if (list.start > extra.len or list.len > extra.len - list.start) return;
        var i: u32 = 0;
        while (i < list.len) : (i += 1) {
            try self.visitFlowMatchPatternValues(@fromBackingInt(@intCast(extra[list.start + i])));
        }
    }

    fn declareFlowMatchPatternBindings(self: *SemanticAnalyzer, idx: NodeIndex) AllocError!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .flow_match_binding_pattern => try self.declareSymbolWithNode(node.span, .variable_let, node.span, @backingInt(idx)),
            .flow_match_rest => if (node.data.none != 0) {
                try self.declareSymbolWithNode(node.span, .variable_let, node.span, @backingInt(idx));
            },
            .flow_match_as_pattern => {
                try self.declareFlowMatchPatternBindings(node.data.binary.left);
                const binding = node.data.binary.right;
                if (!binding.isNone() and @backingInt(binding) < self.ast.nodes.items.len) {
                    const binding_node = self.ast.getNode(binding);
                    try self.declareSymbolWithNode(binding_node.span, .variable_let, binding_node.span, @backingInt(binding));
                }
            },
            .flow_match_guard_pattern => try self.declareFlowMatchPatternBindings(node.data.binary.left),
            .flow_match_object_prop => try self.declareFlowMatchPatternBindings(node.data.binary.right),
            .flow_match_instance_pattern => try self.declareFlowMatchPatternBindings(node.data.binary.right),
            .flow_match_object_pattern, .flow_match_array_pattern => try self.visitFlowMatchPatternBindingList(node.data.list),
            // The current Flow lowering deliberately drops bindings inside OR
            // alternatives, so do not create source identities that have no
            // corresponding output binding.
            .flow_match_or_pattern => {},
            else => {},
        }
    }

    fn visitFlowMatchPatternBindingList(self: *SemanticAnalyzer, list: NodeList) AllocError!void {
        const extra = self.ast.extra_data.items;
        if (list.start > extra.len or list.len > extra.len - list.start) return;
        var i: u32 = 0;
        while (i < list.len) : (i += 1) {
            const raw = extra[list.start + i];
            try self.declareFlowMatchPatternBindings(@fromBackingInt(@intCast(raw)));
        }
    }

    fn visitFlowMatchPatternGuards(self: *SemanticAnalyzer, idx: NodeIndex) AllocError!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .flow_match_guard_pattern => {
                try self.visitFlowMatchPatternGuards(node.data.binary.left);
                try self.visitNode(node.data.binary.right);
            },
            .flow_match_as_pattern => try self.visitFlowMatchPatternGuards(node.data.binary.left),
            .flow_match_object_prop => try self.visitFlowMatchPatternGuards(node.data.binary.right),
            .flow_match_instance_pattern => try self.visitFlowMatchPatternGuards(node.data.binary.right),
            .flow_match_object_pattern, .flow_match_array_pattern, .flow_match_or_pattern => {
                try self.visitFlowMatchPatternGuardList(node.data.list);
            },
            else => {},
        }
    }

    fn visitFlowMatchPatternGuardList(self: *SemanticAnalyzer, list: NodeList) AllocError!void {
        const extra = self.ast.extra_data.items;
        if (list.start > extra.len or list.len > extra.len - list.start) return;
        var i: u32 = 0;
        while (i < list.len) : (i += 1) {
            try self.visitFlowMatchPatternGuards(@fromBackingInt(@intCast(extra[list.start + i])));
        }
    }

    fn visitFunctionExpression(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // extra: [name, params, body, flags]
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 3 >= extras.len) return;
        const name_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));
        const body_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start + 2]));
        const fn_flags = extras[extra_start + 3];

        // 함수 표현식 이름은 외부 scope 에는 노출되지 않지만 parameter initializer 와
        // body 안에서는 보이는 별도 inner binding 이다. 한 겹 바깥 block scope 에 둬야
        // 같은 이름의 parameter / var / let 이 일반 lookup 으로 shadow 할 수 있다.
        const name_saved = if (!name_idx.isNone()) blk: {
            const saved = try self.enterScope(.block, self.is_strict_mode);
            const name_node = self.ast.getNode(name_idx);
            try self.declareSymbolWithNode(name_node.span, functionSymbolKind(fn_flags), name_node.span, @backingInt(name_idx));
            break :blk saved;
        } else ScopeId.none;
        defer if (!name_saved.isNone()) self.exitScope(name_saved);

        const params_list = self.ast.functionParamsList(node);
        const has_parameter_expressions = try paramsHaveExpressions(self, params_list);
        const function_scopes = try self.enterFunctionScopesWithParams(
            functionParamsNode(self, node),
            params_list,
            has_parameter_expressions,
            body_idx,
        );
        const saved_labels = self.saveLabelLen();

        // 중복 파라미터 검증: flags에서 async/generator 판별
        const FnFlags = ast_mod.FunctionFlags;
        const fn_is_async = (fn_flags & FnFlags.is_async) != 0;
        const fn_is_generator = (fn_flags & FnFlags.is_generator) != 0;
        if (fn_is_async or fn_is_generator or self.isCurrentStrict()) {
            try checker.checkDuplicateParams(self.ast, params_list, &self.errors, self.allocator);
        }

        try self.visitFunctionBodyInner(body_idx);
        self.restoreLabelLen(saved_labels);
        self.exitFunctionScopes(function_scopes);
    }

    fn visitArrowFunction(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // extra: [params, body, flags]
        const e = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (e + 2 >= extras.len) return;
        const body_idx: NodeIndex = @fromBackingInt(@intCast(extras[e + 1]));

        // left가 단일 파라미터(binding_identifier) 또는 파라미터 리스트일 수 있음
        const param_idx: NodeIndex = @fromBackingInt(@intCast(extras[e]));
        const has_parameter_expressions = if (param_idx.isNone())
            false
        else
            try parameterHasExpressions(self, param_idx);
        const function_scopes = try self.enterArrowFunctionScopes(param_idx, has_parameter_expressions, body_idx);
        const saved_labels = self.saveLabelLen();

        if (!body_idx.isNone()) {
            try self.visitFunctionBodyInner(body_idx);
        }

        self.restoreLabelLen(saved_labels);
        self.exitFunctionScopes(function_scopes);
    }

    /// arrow function의 파라미터를 재귀적으로 추출하여 심볼로 등록한다.
    /// cover grammar 변환 후 파라미터는 다양한 형태:
    /// - binding_identifier: 단일 파라미터 (x => ...)
    /// - parenthesized_expression: 괄호 형태 ((x, y) => ...)
    /// - sequence_expression: 괄호 내 여러 파라미터
    /// - assignment_pattern: 기본값 (x = 1)
    /// - identifier_reference: cover grammar에서 변환된 식별자
    /// - assignment_target_identifier: cover grammar 변환된 식별자
    fn declareArrowParams(self: *SemanticAnalyzer, idx: NodeIndex) AllocError!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .binding_identifier, .identifier_reference, .assignment_target_identifier => {
                try self.declareSymbolWithNode(node.span, .parameter, node.span, @backingInt(idx));
            },
            // 파서가 정규화한 formal_parameters list (#1283 이후 기본 형태).
            // 이 케이스가 누락되면 arrow function 파라미터가 스코프에 등록되지 않아
            // body 내부 참조가 outer top-level 바인딩으로 resolve되는 섀도잉 버그가 발생.
            .formal_parameters => {
                if (node.data.list.len == 0) return;
                if (node.data.list.start + node.data.list.len > self.ast.extra_data.items.len) return;
                const indices = self.ast.extra_data.items[node.data.list.start .. node.data.list.start + node.data.list.len];
                for (indices) |raw_idx| {
                    try self.declareArrowParams(@fromBackingInt(@intCast(raw_idx)));
                }
            },
            .formal_parameter => {
                const e = node.data.extra;
                if (!self.ast.hasExtra(e, ast_mod.FormalParameterExtra.pattern)) return;
                const pattern: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
                try self.declareArrowParams(pattern);
            },
            .parenthesized_expression => {
                try self.declareArrowParams(node.data.unary.operand);
            },
            .sequence_expression => {
                // 여러 파라미터: (a, b, c)
                const list = node.data.list;
                if (list.len == 0) return;
                if (list.start + list.len > self.ast.extra_data.items.len) return;
                const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
                for (indices) |raw_idx| {
                    try self.declareArrowParams(@fromBackingInt(@intCast(raw_idx)));
                }
            },
            .assignment_pattern, .assignment_expression, .assignment_target_with_default => {
                // Bind all parameters before visiting any initializer.
                try self.declareArrowParams(node.data.binary.left);
            },
            .spread_element, .rest_element, .assignment_target_rest => {
                // ...rest
                try self.declareArrowParams(node.data.unary.operand);
            },
            .object_pattern, .array_pattern => {
                try self.declareArrowBindingNames(idx);
            },
            .object_assignment_target, .array_assignment_target => {
                try self.declareArrowBindingNames(idx);
            },
            else => {},
        }
    }

    fn declareArrowBindingNames(self: *SemanticAnalyzer, idx: NodeIndex) AllocError!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .binding_identifier, .identifier_reference, .assignment_target_identifier => {
                try self.declareSymbolWithNode(node.span, .parameter, node.span, @backingInt(idx));
            },
            .formal_parameter => {
                const extra = node.data.extra;
                if (self.ast.hasExtra(extra, ast_mod.FormalParameterExtra.pattern))
                    try self.declareArrowBindingNames(@fromBackingInt(@intCast(self.ast.extra_data.items[extra + ast_mod.FormalParameterExtra.pattern])));
            },
            .formal_parameters, .sequence_expression, .object_pattern, .object_assignment_target, .array_pattern, .array_assignment_target => {
                const split = self.ast.nodeListSplitRest(node.data.list);
                for (split.elements) |raw| try self.declareArrowBindingNames(@fromBackingInt(@intCast(raw)));
                if (split.rest_operand) |rest| try self.declareArrowBindingNames(rest);
            },
            .parenthesized_expression => try self.declareArrowBindingNames(node.data.unary.operand),
            .binding_property, .assignment_target_property_property => try self.declareArrowBindingNames(node.data.binary.right),
            .assignment_target_property_identifier => try self.declareArrowBindingNames(node.data.binary.left),
            .assignment_pattern, .assignment_expression, .assignment_target_with_default => try self.declareArrowBindingNames(node.data.binary.left),
            .spread_element, .rest_element, .binding_rest_element, .assignment_target_rest => try self.declareArrowBindingNames(node.data.unary.operand),
            else => {},
        }
    }

    fn visitArrowParameterExpressions(self: *SemanticAnalyzer, idx: NodeIndex) AllocError!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .formal_parameters, .sequence_expression => {
                const list = node.data.list;
                if (list.start > self.ast.extra_data.items.len or list.len > self.ast.extra_data.items.len - list.start) return;
                for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw| {
                    try self.visitArrowParameterExpressions(@fromBackingInt(@intCast(raw)));
                }
            },
            .formal_parameter, .object_pattern, .object_assignment_target, .array_pattern, .array_assignment_target => try self.visitBindingPatternExpressions(idx),
            .parenthesized_expression => try self.visitArrowParameterExpressions(node.data.unary.operand),
            .assignment_pattern, .assignment_expression, .assignment_target_with_default => {
                // The outer default executes before defaults inside its binding pattern.
                try self.visitNode(node.data.binary.right);
                try self.visitBindingPatternExpressions(node.data.binary.left);
            },
            .spread_element, .rest_element, .binding_rest_element, .assignment_target_rest => try self.visitArrowParameterExpressions(node.data.unary.operand),
            else => {},
        }
    }

    /// destructuring 패턴에서 binding identifier를 재귀적으로 추출하여 parameter로 등록한다.
    fn declareBindingPattern(self: *SemanticAnalyzer, idx: NodeIndex) AllocError!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .binding_identifier, .identifier_reference, .assignment_target_identifier => {
                try self.declareSymbolWithNode(node.span, .parameter, node.span, @backingInt(idx));
            },
            .object_pattern, .object_assignment_target, .array_pattern, .array_assignment_target => {
                const split = self.ast.nodeListSplitRest(node.data.list);
                for (split.elements) |raw_idx| {
                    try self.declareBindingPattern(@fromBackingInt(@intCast(raw_idx)));
                }
                if (split.rest_operand) |op| {
                    try self.declareBindingPattern(op);
                }
            },
            .binding_property => {
                // binary: { left = key, right = value }
                try self.declareBindingPattern(node.data.binary.right);
            },
            .assignment_target_property_identifier => {
                // shorthand property: { x } 또는 { x = default }
                // left = key(바인딩), right = default value 또는 none
                // 항상 left(key)에서 바인딩을 추출하고, default value 는 값 표현식으로 방문한다.
                try self.declareBindingPattern(node.data.binary.left);
                if (!node.data.binary.right.isNone()) {
                    try self.visitNode(node.data.binary.right);
                }
            },
            .assignment_target_property_property => {
                // long-form property: { key: value }
                // right(value)에서 바인딩을 추출한다.
                try self.declareBindingPattern(node.data.binary.right);
            },
            .assignment_pattern, .assignment_expression, .assignment_target_with_default => {
                // 기본값: left가 바인딩, right는 값 표현식이다.
                try self.declareBindingPattern(node.data.binary.left);
                if (!node.data.binary.right.isNone()) {
                    try self.visitNode(node.data.binary.right);
                }
            },
            .spread_element, .rest_element, .assignment_target_rest => {
                try self.declareBindingPattern(node.data.unary.operand);
            },
            else => {},
        }
    }

    fn visitClassDeclaration(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // extra: [name, super_class, body, type_params, impl_start, impl_len, deco_start, deco_len]
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 2 >= extras.len) return;
        const name_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));

        // 클래스 decorator 순회 — outer scope에서 평가되므로 class scope push 전에.
        // 누락 시 import binding이 resolve 안 돼 tree-shake로 drop.
        if (extra_start + 7 < extras.len) {
            try self.visitNodeList(.{ .start = extras[extra_start + 6], .len = extras[extra_start + 7] });
        }

        // 클래스 이름을 현재 스코프(외부)에 등록
        // predeclared_scope (export pre-pass) 또는 block-level lexical predeclare 로 이미
        // 등록된 경우 건너뛴다. block 하위 class_declaration 은 `predeclareLexicalDecls` 에서
        // 미리 등록되므로 binding_identifier 의 symbol_id 로 구분한다.
        if (!name_idx.isNone()) {
            const already_declared = self.isInPredeclaredScope() or blk: {
                const ni = @backingInt(name_idx);
                if (ni >= self.symbol_ids.items.len) break :blk false;
                break :blk self.symbol_ids.items[ni] != null;
            };
            if (!already_declared) {
                const name_node = self.ast.getNode(name_idx);
                try self.declareSymbolWithNode(name_node.span, .class_decl, node.span, @backingInt(name_idx));
            } else {
                const name_node = self.ast.getNode(name_idx);
                self.setSymbolIdForPredeclared(name_node.span, @backingInt(name_idx), .declaration);
            }
            const name_node = self.ast.getNode(name_idx);
            const name_raw = @backingInt(name_idx);
            const outer_idx = if (name_raw < self.symbol_ids.items.len) self.symbol_ids.items[name_raw] else null;
            if (outer_idx) |idx| {
                self.symbols.items[idx].decl_flags.preserve_class_name = true;
            } else if (!self.hasRedeclarationDiagnosticAt(name_node.span)) {
                std.debug.panic("class declaration has no outer SymbolId", .{});
            }
        }

        const heritage_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start + 1]));
        try self.visitClassWithHeritage(heritage_idx, @fromBackingInt(@intCast(extras[extra_start + 2])), name_idx, true);
    }

    fn visitClassExpression(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 2 >= extras.len) return;

        if (extra_start + 7 < extras.len) {
            try self.visitNodeList(.{ .start = extras[extra_start + 6], .len = extras[extra_start + 7] });
        }

        const name_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));
        const heritage_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start + 1]));
        try self.visitClassWithHeritage(heritage_idx, @fromBackingInt(@intCast(extras[extra_start + 2])), name_idx, false);
    }

    /// class를 순회한다. heritage expression과 body를 올바른 private name 환경에서 처리.
    ///
    /// ECMAScript ClassDefinitionEvaluation (15.7.14):
    ///   5. outerPrivateEnvironment = 현재 PrivateEnvironment
    ///   6-8. classPrivateEnvironment에 ClassBody의 private name 등록
    ///   10b. NOTE: ClassHeritage 평가 시 PrivateEnvironment는 outerPrivateEnvironment
    ///
    /// 즉, heritage expression에서는 이 클래스의 private name에 접근할 수 없고,
    /// 오직 외부(부모) 클래스의 private name만 보인다.
    fn visitClassWithHeritage(
        self: *SemanticAnalyzer,
        heritage_idx: NodeIndex,
        body_idx: NodeIndex,
        class_name_idx: NodeIndex,
        is_declaration: bool,
    ) AllocError!void {
        // Lexical class environment exists before heritage evaluation. Private
        // names do not: defer the separate private-name stack until afterwards.
        const saved = try self.enterScope(.class_body, true);
        if (!class_name_idx.isNone()) {
            const name_node = self.ast.getNode(class_name_idx);
            const binding_node: ?u32 = if (is_declaration) null else @backingInt(class_name_idx);
            const inner = try self.declareClassInnerName(name_node.span, binding_node);
            try self.class_self_symbol_map.put(self.allocator, @backingInt(self.current_visit_node), inner);
        }
        if (!heritage_idx.isNone()) {
            try self.visitNode(heritage_idx);
        }

        // Private-name environment begins after heritage evaluation.
        try self.pushClassScope();

        if (!body_idx.isNone() and @backingInt(body_idx) < self.ast.nodes.items.len) {
            const body_node = self.ast.getNode(body_idx);
            if (body_node.tag == .class_body) {
                // 1차: private name 선언 수집 (멤버 순회)
                try self.collectPrivateNames(body_node.data.list);
                // early error 검증: 중복 생성자, static/instance private name 충돌
                try checker.checkDuplicateConstructors(self.ast, body_node.data.list, &self.errors, self.allocator);
                try checker.checkPrivateNameStaticConflict(self.ast, body_node.data.list, &self.errors, self.allocator);
                // 2차: 전체 순회 (참조 검증 포함)
                try self.visitNodeList(body_node.data.list);
            }
        }

        try self.popClassScope();
        self.exitScope(saved);
    }

    /// class body 멤버에서 private name 선언을 수집한다 (1차 패스).
    fn collectPrivateNames(self: *SemanticAnalyzer, list: NodeList) AllocError!void {
        if (list.len == 0) return;
        if (list.start + list.len > self.ast.extra_data.items.len) return;
        const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
        for (indices) |raw_idx| {
            const idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) continue;
            const node = self.ast.getNode(idx);
            switch (node.tag) {
                .method_definition => {
                    if (self.ast.isTypeOnlySignature(node)) continue;
                    const extra_start = node.data.extra;
                    if (extra_start >= self.ast.extra_data.items.len) continue;
                    const key_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[extra_start + ast_mod.MethodExtra.key]));
                    const kind: PrivateNameKind = blk: {
                        if (extra_start + 3 < self.ast.extra_data.items.len) {
                            const flags = self.ast.extra_data.items[extra_start + ast_mod.MethodExtra.flags];
                            if (flags & ast_mod.MethodFlags.is_getter != 0) break :blk .getter;
                            if (flags & ast_mod.MethodFlags.is_setter != 0) break :blk .setter;
                        }
                        break :blk .method;
                    };
                    try self.tryRegisterPrivateKey(key_idx, kind);
                },
                .property_definition, .accessor_property => {
                    const e = node.data.extra;
                    if (e < self.ast.extra_data.items.len) {
                        try self.tryRegisterPrivateKey(@fromBackingInt(@intCast(self.ast.extra_data.items[e + ast_mod.PropertyExtra.key])), .field);
                    }
                },
                else => {},
            }
        }
    }

    /// key가 private_identifier이면 선언 등록한다.
    fn tryRegisterPrivateKey(self: *SemanticAnalyzer, key_idx: NodeIndex, kind: PrivateNameKind) AllocError!void {
        if (key_idx.isNone() or @backingInt(key_idx) >= self.ast.nodes.items.len) return;
        const key_node = self.ast.getNode(key_idx);
        if (key_node.tag == .private_identifier) {
            const raw = self.ast.getText(key_node.span);
            const name = try self.resolvePrivateName(raw);
            try self.declarePrivateName(name, key_node.span, kind);
        }
    }

    fn visitForStatement(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // extra: [init, test, update, body]
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 3 >= extras.len) return;

        // for문은 블록 스코프를 생성 (for(let i=0; ...) 의 i가 블록 스코프)
        const saved = try self.enterScope(.block, self.is_strict_mode);
        // All lexical header bindings exist before the first initializer,
        // including references inside an earlier initializer's closure.
        const init_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));
        if (!init_idx.isNone() and self.ast.getNode(init_idx).tag == .variable_declaration) {
            const declaration = self.ast.getNode(init_idx);
            const kind = self.ast.variableDeclarationKind(declaration);
            if (kind.isLexical()) try self.predeclareLexicalVarDecl(declaration, symbolKindFor(kind));
        }
        try self.visitNode(init_idx); // initialization order stays source order
        try self.visitNode(@fromBackingInt(@intCast(extras[extra_start + 1]))); // test
        try self.visitNode(@fromBackingInt(@intCast(extras[extra_start + 2]))); // update
        try self.visitNode(@fromBackingInt(@intCast(extras[extra_start + 3]))); // body
        self.exitScope(saved);
    }

    fn visitForInOf(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // ternary: { a = left, b = right, c = body }
        const saved = try self.enterScope(.block, self.is_strict_mode);
        // The complete lexical head exists before any pattern default or
        // closure is analyzed, including the distinct RHS TDZ environment.
        const left = node.data.ternary.a;
        if (!left.isNone() and self.ast.getNode(left).tag == .variable_declaration) {
            const declaration = self.ast.getNode(left);
            const kind = self.ast.variableDeclarationKind(declaration);
            if (kind.isLexical()) try self.predeclareLexicalVarDecl(declaration, symbolKindFor(kind));
        }
        // for-in/of LHS 는 매 iteration 마다 write target — `for(ns.x in y)`/`for(marker of y)`
        // 처럼 import 바인딩/namespace 멤버를 변형하면 ESM 불법(번들). 선언 head
        // (`for(let x in y)`)는 variable_declaration 이라 checkImportMutation no-op.
        try self.checkImportMutation(node.data.ternary.a, false);
        try self.visitNode(node.data.ternary.a);
        try self.visitNode(node.data.ternary.b);
        try self.visitNode(node.data.ternary.c);
        self.exitScope(saved);
    }

    /// labeled statement: label 등록 → body 순회 → label 해제.
    fn visitLabeledStatement(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // binary: { left = label identifier, right = body }
        const label_idx = node.data.binary.left;
        const body_idx = node.data.binary.right;

        if (!label_idx.isNone()) {
            const label_node = self.ast.getNode(label_idx);
            const name = self.ast.getText(label_node.span);

            // 중복 label 체크 (같은 label 이름이 현재 스택에 있으면 에러)
            if (self.findLabel(name)) |existing| {
                const msg = try std.fmt.allocPrint(self.allocator, "Label '{s}' has already been declared", .{name});
                try self.addErrorMsgCodeWithPrevious(label_node.span, msg, .label_redeclared, existing.span);
            }

            // body가 loop인지 판별 (continue label에 필요)
            const is_loop = if (!body_idx.isNone()) blk: {
                const body_tag = self.ast.getNode(body_idx).tag;
                break :blk body_tag == .for_statement or body_tag == .for_in_statement or
                    body_tag == .for_of_statement or body_tag == .for_await_of_statement or body_tag == .while_statement or
                    body_tag == .do_while_statement;
            } else false;

            try self.labels.append(self.allocator, .{ .name = name, .span = label_node.span, .is_loop = is_loop });
            try self.visitNode(body_idx);
            _ = self.labels.pop();
        } else {
            try self.visitNode(body_idx);
        }
    }

    /// break/continue with label: label 존재 여부 + continue는 loop label만 가능.
    fn visitBreakContinue(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // unary: { operand = label identifier or none }
        const label_idx = node.data.unary.operand;
        if (label_idx.isNone()) return; // label 없는 break/continue는 파서에서 이미 검증

        const label_node = self.ast.getNode(label_idx);
        const name = self.ast.getText(label_node.span);

        if (self.findLabel(name)) |entry| {
            // continue는 loop label만 가능
            if (node.tag == .continue_statement and !entry.is_loop) {
                const msg = try std.fmt.allocPrint(self.allocator, "Cannot continue to non-loop label '{s}'", .{name});
                try self.addErrorMsgCodeWithLabel(label_node.span, msg, .continue_non_loop_label, entry.span, "label declared here (not a loop)");
            }
        } else {
            // label이 존재하지 않음
            try self.addErrorMsgCode(label_node.span, try std.fmt.allocPrint(self.allocator, "Undefined label '{s}'", .{name}), .undefined_label);
        }
    }

    fn visitSwitchStatement(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // extra: [discriminant, cases.start, cases.len]
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 2 >= extras.len) return;
        try self.visitNode(@fromBackingInt(@intCast(extras[extra_start]))); // discriminant

        // switch body는 하나의 블록 스코프 (모든 case가 같은 스코프)
        const saved = try self.enterScope(.switch_block, self.is_strict_mode);
        const cases_start = extras[extra_start + 1];
        const cases_len = extras[extra_start + 2];
        const case_list = NodeList{ .start = cases_start, .len = cases_len };
        try self.predeclareSwitchCaseLexicals(case_list);
        try self.visitNodeList(case_list);
        self.exitScope(saved);
    }

    fn predeclareSwitchCaseLexicals(self: *SemanticAnalyzer, cases: NodeList) AllocError!void {
        const extras = self.ast.extra_data.items;
        if (cases.start > extras.len or cases.len > extras.len - cases.start) return;
        for (extras[cases.start .. cases.start + cases.len]) |raw_case_idx| {
            if (raw_case_idx >= self.ast.nodes.items.len) continue;
            const switch_case = self.ast.getNode(@fromBackingInt(@intCast(raw_case_idx)));
            if (switch_case.tag != .switch_case) continue;
            const extra = switch_case.data.extra;
            if (extra > extras.len or extras.len - extra < 3) continue;
            try self.predeclareLexicalDecls(.{
                .start = extras[extra + 1],
                .len = extras[extra + 2],
            });
        }
    }

    fn isFunctionDeclarationPredeclaredInCurrentScope(
        self: *const SemanticAnalyzer,
        name_idx: NodeIndex,
        declaration_span: Span,
    ) bool {
        if (name_idx.isNone() or @backingInt(name_idx) >= self.ast.nodes.items.len or
            self.current_scope.isNone() or
            self.current_scope.toIndex() >= self.scopes.items.len) return false;
        const current_scope = self.scopes.items[self.current_scope.toIndex()];
        if (current_scope.kind.isVarScope()) return false;
        const raw_name = @backingInt(name_idx);
        if (raw_name >= self.symbol_ids.items.len) return false;
        const symbol_id = self.symbol_ids.items[raw_name] orelse return false;
        if (symbol_id >= self.symbols.items.len) return false;
        const name_node = self.ast.getNode(name_idx);
        const symbol = self.symbols.items[symbol_id];
        // A later sloppy block function can share the first declaration's SID
        // while keeping its own exact source anchor. Reuse that completed
        // predeclaration instead of recording this declaration a second time.
        if (name_node.tag == .binding_identifier and symbol.kind == .function_decl and
            symbol.scope_id == self.current_scope and symbol.origin_scope == self.current_scope)
        {
            const role = @import("annex_b_function.zig").forSymbol(self.symbols.items, @fromBackingInt(symbol_id)) catch return false;
            if (role == null or role.?.state == .native) {
                var anchors: usize = 0;
                for (self.references.items) |reference| {
                    if (@backingInt(reference.symbol_id) == symbol_id and reference.scope_id == self.current_scope and
                        reference.declaration_node_index == name_idx and reference.node_index.isNone() and
                        std.meta.eql(reference.flags, @as(symbol_mod.ReferenceFlags, .{ .declare = true }))) anchors += 1;
                }
                if (anchors == 1) return true;
            }
        }
        return symbol.kind.isFunctionLike() and symbol.scope_id == self.current_scope and
            symbol.origin_scope == self.current_scope and
            symbol.name.start == name_node.span.start and symbol.name.end == name_node.span.end and
            symbol.declaration_span.start == declaration_span.start and
            symbol.declaration_span.end == declaration_span.end;
    }

    fn visitCatchClause(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // binary: { left = param, right = body, flags }
        const saved = try self.enterScope(.catch_clause, self.is_strict_mode);
        const param_idx = node.data.binary.left;

        // catch param 이름 수집 (중복 바인딩 검사 + block body 충돌 검사용).
        // dynamic — 16+ binding 도 진단 누락 없이 처리 (#2474).
        var catch_names: std.ArrayList(Span) = .empty;
        defer catch_names.deinit(self.allocator);

        if (!param_idx.isNone()) {
            const param_node = self.ast.getNode(param_idx);
            if (param_node.tag == .binding_identifier) {
                try self.declareSymbolWithNode(param_node.span, .catch_binding, param_node.span, @backingInt(param_idx));
                try catch_names.append(self.allocator, param_node.span);
            } else {
                // Destructuring pattern — collect all binding names and check duplicates
                try self.collectAndCheckCatchBindings(param_idx, &catch_names);
            }
        }

        // All catch bindings exist before BindingInitialization evaluates
        // computed keys and lazy defaults. Record those expressions in the
        // actual catch scope, before entering the distinct body block scope.
        if (!param_idx.isNone()) try self.visitBindingPatternExpressions(param_idx);

        // Visit body (block statement) with catch param conflict checking
        const body_idx = node.data.binary.right;
        if (!body_idx.isNone()) {
            const body_node = self.ast.getNode(body_idx);
            if (body_node.tag == .block_statement and catch_names.items.len > 0) {
                // Keep the body block's scope owner separate from the catch clause owner.
                const block_saved = blk: {
                    const saved_visit_node = self.current_visit_node;
                    self.current_visit_node = body_idx;
                    defer self.current_visit_node = saved_visit_node;
                    break :blk try self.enterScope(.block, self.is_strict_mode);
                };
                // This owned body has the same lexical instantiation and
                // statement coordinates as an ordinary block.
                try self.predeclareLexicalDecls(body_node.data.list);
                try self.visitStmtList(body_node.data.list);
                // Check for catch param conflicts with lexically-declared names in the block
                try self.checkCatchBodyConflicts(catch_names.items);
                self.exitScope(block_saved);
            } else {
                try self.visitNode(body_idx);
            }
        }
        self.exitScope(saved);
    }

    /// Collect binding names from destructuring pattern and check for duplicate catch bindings.
    /// `BindingIdentifierWalker` 에 위임 — pattern tag 매트릭스를 단일 walker (single source of truth)
    /// 로 통일해 \`binding_property\` 같은 tag 누락 회귀를 구조적으로 차단한다 (#2483).
    fn collectAndCheckCatchBindings(self: *SemanticAnalyzer, idx: NodeIndex, names: *std.ArrayList(Span)) AllocError!void {
        var it = try ast_walk.bindingIdentifiers(self.allocator, self.ast, idx, .{});
        defer it.deinit();
        while (try it.next()) |leaf_idx| {
            const leaf = self.ast.getNode(leaf_idx);
            // catch destructure 는 binding context 라 cover-grammar 결과 (identifier_reference /
            // assignment_target_identifier) 가 없다. binding_identifier 만 의미 있음.
            if (leaf.tag != .binding_identifier) continue;
            const name_text = self.ast.getText(leaf.span);
            var dup_span: ?Span = null;
            for (names.items) |existing| {
                if (std.mem.eql(u8, name_text, self.ast.getText(existing))) {
                    dup_span = existing;
                    break;
                }
            }
            if (dup_span) |existing| {
                try self.addRedeclarationError(leaf.span, name_text, existing);
                continue;
            }
            try self.declareSymbolWithNode(leaf.span, .catch_binding, leaf.span, @backingInt(leaf_idx));
            try names.append(self.allocator, leaf.span);
        }
    }

    /// Check if any lexically-declared name in the catch body block conflicts with catch parameter names.
    fn checkCatchBodyConflicts(self: *SemanticAnalyzer, catch_names: []const Span) AllocError!void {
        // Check symbols declared in current scope against catch parameter names
        for (self.symbols.items) |sym| {
            if (@backingInt(sym.scope_id) != @backingInt(self.current_scope)) continue;
            // Only block-scoped (let/const/class) and function-like declarations conflict
            if (!sym.kind.isBlockScoped() and !sym.kind.isFunctionLike()) continue;
            // Annex B: if/else body의 function declaration은 catch parameter와 충돌하지 않는다.
            // ECMAScript B.3.5: var-like hoisting이 적용되는 함수는 catch parameter를 shadow 가능.
            if (sym.decl_flags.is_annex_b_function) continue;
            const sym_name = self.ast.getText(sym.name);
            for (catch_names) |catch_span| {
                const catch_name = self.ast.getText(catch_span);
                if (std.mem.eql(u8, sym_name, catch_name)) {
                    try self.addRedeclarationError(sym.declaration_span, sym_name, catch_span);
                    return;
                }
            }
        }
    }

    fn visitSwitchCase(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // extra: [test_expr, body.start, body.len]
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 2 >= extras.len) return;
        // test_expr 순회 — 식별자 참조를 포함할 수 있음 (e.g. case VAL:)
        try self.visitNode(@fromBackingInt(@intCast(extras[extra_start])));
        const body_start = extras[extra_start + 1];
        const body_len = extras[extra_start + 2];
        try self.visitNodeList(.{ .start = body_start, .len = body_len });
    }

    fn visitTryStatement(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // ternary: { a = try_block, b = catch_clause, c = finally_block }
        try self.visitNode(node.data.ternary.a);
        try self.visitNode(node.data.ternary.b);
        try self.visitNode(node.data.ternary.c);
    }

    // ================================================================
    // Visitor 구현 — 선언 노드
    // ================================================================

    fn visitVariableDeclaration(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // extra: [kind, declarators.start, declarators.len]
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 2 >= extras.len) return; // 바운드 방어
        const kind = self.ast.variableDeclarationKind(node);
        // Await-using performs an implicit Await during disposal, including a
        // null resource. Its module evaluation is asynchronous even when the
        // initializer/body contains no explicit await expression.
        if (kind == .await_using and self.is_module and !self.has_top_level_await and !self.isInsideFunctionScope()) {
            self.has_top_level_await = true;
            try self.emitTopLevelAwaitDiag(node.span);
        }
        const decl_start = extras[extra_start + 1];
        const decl_len = extras[extra_start + 2];

        const sym_kind = symbolKindFor(kind);

        // 각 declarator에서 바인딩 이름 추출
        // variable_declarator의 data는 extra: [name, type_ann, init_expr]
        // 형제 declarator-리더(predeclareVarDecl:2230 등)와 동일한 바운드 가드 — 이 함수만 누락해
        // malformed/truncated AST(error-recovery)에서 OOB panic 했다(방어적 analyzer 설계 일치).
        if (decl_start + decl_len > extras.len) return;
        const decl_indices = self.ast.extra_data.items[decl_start .. decl_start + decl_len];
        for (decl_indices) |raw_idx| {
            const decl_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (decl_idx.isNone()) continue;
            const decl_node = self.ast.getNode(decl_idx);
            if (decl_node.tag == .variable_declarator) {
                // extra: [name, type_ann, init_expr] — 3-슬롯 읽으므로 decl_extra+2 바운드 가드.
                const decl_extra = decl_node.data.extra;
                const decl_extras = self.ast.extra_data.items;
                if (decl_extra + 2 >= decl_extras.len) continue;
                const binding_idx: NodeIndex = @fromBackingInt(@intCast(decl_extras[decl_extra]));
                const init_idx: NodeIndex = @fromBackingInt(@intCast(decl_extras[decl_extra + 2]));

                // predeclared_scope에서는 이미 1st pass에서 바인딩이 등록되었으므로 건너뛴다.
                // var hoisting: 함수 body에서 predeclareVarDecls로 미리 등록된 var는
                // registerBinding 대신 setSymbolIdForPredeclaredBinding으로 기존 심볼 재사용.
                const is_predeclared = if (self.isInPredeclaredScope())
                    true
                else if (sym_kind == .variable_var) blk: {
                    // var + var 조합은 ECMA 상 재선언 합법 — 기존 심볼 재사용 (predeclare 경로).
                    // 그러나 function/let/const/class 가 먼저 등록되어 있는 경우에는 충돌 검사 필요.
                    if (!binding_idx.isNone() and @backingInt(binding_idx) < self.ast.nodes.items.len) {
                        const bnode = self.ast.getNode(binding_idx);
                        if (bnode.tag == .binding_identifier or bnode.tag == .assignment_target_identifier) {
                            const bname = self.ast.getText(bnode.span);
                            const var_scope = self.findVarScope();
                            if (!var_scope.isNone() and var_scope.toIndex() < self.scope_maps.items.len) {
                                if (self.scope_maps.items[var_scope.toIndex()].get(bname)) |existing_idx| {
                                    // var-scope 함수와 같은 이름의 var 도 1st pass 에서 그 심볼로 합쳐졌다
                                    // (#5803). 블록 충돌은 아래 recheckPredeclaredVar 가 다시 검사한다.
                                    const existing_kind = self.symbols.items[existing_idx].kind;
                                    if (existing_kind == .variable_var or existing_kind.isFunctionLike()) {
                                        break :blk true;
                                    }
                                }
                            }
                        }
                    }
                    break :blk false;
                } else if (kind.isLexical()) blk: {
                    // let/const/using: `visitBlockStatement` 의 `predeclareLexicalDecls` 로
                    // 이미 현재 block scope 에 등록됐다. binding 의 symbol_ids 가 설정돼 있으면
                    // 그 심볼을 재사용 (destructuring pattern 은 leaf 에 symbol_id 가 박힘).
                    break :blk self.isLexicalPredeclared(binding_idx);
                } else false;
                if (!is_predeclared) {
                    try self.registerBinding(binding_idx, sym_kind);
                } else {
                    // predeclared: symbol_ids에 선언 노드→심볼 매핑 설정
                    self.setSymbolIdForPredeclaredBinding(binding_idx);
                    // 1st pass 는 origin_scope 를 var scope 로 세팅하므로 2nd pass 에서
                    // 실제 위치로 정정 + block 체인 충돌 재검사 (ECMA §sec-block-static-semantics-early-errors).
                    if (sym_kind == .variable_var) {
                        try self.recheckPredeclaredVar(binding_idx);
                    }
                    // predeclared인 경우에도, destructuring 패턴 내부의 default value
                    // 표현식은 순회해야 한다 (registerBinding이 수행하던 visitNode 호출 대체).
                    try self.visitBindingPatternExpressions(binding_idx);
                }
                // Every var declarator needs its own declaration anchor for
                // tree-shaker statement ownership, whether it reused a
                // predeclared symbol or registerBinding merged it with an
                // earlier var/function declaration.
                if (sym_kind == .variable_var) self.recordVarRedeclarations(binding_idx);
                // init 표현식도 순회 (내부에 함수 표현식 등이 있을 수 있음)
                try self.visitNode(init_idx);

                if (!init_idx.isNone() and @backingInt(init_idx) < self.ast.nodes.items.len) {
                    const init_node = self.ast.getNode(init_idx);
                    // @__NO_SIDE_EFFECTS__ 전파
                    if (self.isFunctionWithNoSideEffects(init_node)) {
                        if (!binding_idx.isNone() and @backingInt(binding_idx) < self.ast.nodes.items.len) {
                            const binding_node = self.ast.getNode(binding_idx);
                            self.markSymbolNoSideEffects(binding_node.span);
                        }
                    }
                    // const/let 리터럴 → const_value 설정 (번들러 상수 인라인용).
                    // `let`은 여기서 후보로만 수집하고, 실제 인라인 시점(buildCrossModuleConstValues)
                    // 에서 `write_count == 0` 체크로 재할당 없는 경우만 통과시킨다 (const promotion).
                    // oxc/rolldown과 동일 접근.
                    if (sym_kind == .variable_const or sym_kind == .variable_let) {
                        const cv = self.extractConstValue(init_node);
                        if (cv.kind != .none) {
                            if (!binding_idx.isNone() and @backingInt(binding_idx) < self.ast.nodes.items.len) {
                                const binding_node = self.ast.getNode(binding_idx);
                                self.setSymbolConstValue(binding_node.span, cv);
                            }
                        }
                    }
                }
            }
        }
    }

    fn visitImportDeclaration(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // extra_data에서 specifiers 리스트 추출
        // side-effect import는 specs_len=0이므로 아래에서 early return.
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 2 >= extras.len) return;

        const specs_start = extras[extra_start];
        const specs_len = extras[extra_start + 1];
        if (specs_len == 0) return;
        if (specs_start + specs_len > extras.len) return;

        const spec_indices = extras[specs_start .. specs_start + specs_len];
        for (spec_indices) |raw_idx| {
            const spec_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (spec_idx.isNone()) continue;
            if (@backingInt(spec_idx) >= self.ast.nodes.items.len) continue;

            const spec_node = self.ast.getNode(spec_idx);
            switch (spec_node.tag) {
                .import_default_specifier => {
                    try self.checkStrictBindingName(spec_node.span);
                    if (self.isHelperRefNode(spec_idx)) {
                        // CSS-prop can inject a default styled-components import.
                        // predeclareImportDecl skips marked helpers, so register
                        // this binding in the isolated helper map like named helpers.
                        try self.declareHelperImportSpec(spec_node.span, spec_node.span, @backingInt(spec_idx));
                    } else {
                        // D20: predeclareImportDecl registered ordinary top-level
                        // imports in pass one. Preserve the fallback for nested imports.
                        if (self.isInPredeclaredScope()) continue;
                        try self.declareSymbolWithNode(spec_node.span, .import_binding, spec_node.span, @backingInt(spec_idx));
                    }
                },
                .import_namespace_specifier => {
                    try self.checkStrictBindingName(spec_node.span);
                    if (self.isInPredeclaredScope()) continue;
                    try self.declareSymbolWithNode(spec_node.span, .import_binding, spec_node.span, @backingInt(spec_idx));
                    self.markNamespaceImport(spec_node.span);
                },
                .import_specifier => {
                    const local_idx = spec_node.data.binary.right;
                    if (!local_idx.isNone() and @backingInt(local_idx) < self.ast.nodes.items.len) {
                        const local_node = self.ast.getNode(local_idx);
                        try self.checkStrictBindingName(local_node.span);
                        // #2869 transformer 가 marker 에 등록한 specifier 면 user scope 와
                        // 격리된 helper_scope_map 으로 등록. marker 는 transformer 의 의도
                        // 를 직접 표현하므로 source string 패턴 매칭보다 권위적 — `\x00zntc:`
                        // 가상 모듈 표기가 미래에 바뀌어도 marker 만 따라가면 정확.
                        // helper 는 predeclareImportDecl 가 skip 하므로 2nd-pass 의 이
                        // 정규 격리 경로가 helper_scope_map 등록을 전담 (D20 무침범).
                        if (self.isHelperRefNode(local_idx)) {
                            try self.declareHelperImportSpec(local_node.span, spec_node.span, @backingInt(local_idx));
                        } else if (!self.isInPredeclaredScope()) {
                            // user named import — predeclareImportDecl 미등록 시에만
                            // (nested import 등 비-top-level; ESM 상 드묾) 직접 declare.
                            try self.declareSymbolWithNode(local_node.span, .import_binding, spec_node.span, @backingInt(local_idx));
                        }
                    }
                },
                else => {},
            }
        }
    }

    /// Transform prepass sidecar marks references that must stay external.
    inline fn isExplicitGlobalRefNode(self: *const SemanticAnalyzer, node_idx: NodeIndex) bool {
        const sorted = self.explicit_global_ref_nodes;
        if (sorted.len == 0) return false;
        const key: u32 = @backingInt(node_idx);
        const Ctx = struct {
            fn order(ctx: u32, item: u32) std.math.Order {
                return std.math.order(ctx, item);
            }
        };
        return std.sort.binarySearch(u32, sorted, key, Ctx.order) != null;
    }

    /// #2869 sorted u32 slice (transformer pre-pass marker) 에 대해 binary search.
    /// 비어있으면 false (helper-aware path 비활성). hot path — 모든 식별자 resolve
    /// 가 통과하므로 빈 slice 의 fast-path 가 중요.
    inline fn isHelperRefNode(self: *const SemanticAnalyzer, node_idx: NodeIndex) bool {
        const sorted = self.helper_ref_nodes;
        if (sorted.len == 0) return false;
        const key: u32 = @backingInt(node_idx);
        const Ctx = struct {
            fn order(ctx: u32, item: u32) std.math.Order {
                return std.math.order(ctx, item);
            }
        };
        return std.sort.binarySearch(u32, sorted, key, Ctx.order) != null;
    }

    /// #2869 runtime helper import_specifier 의 local binding 을 user scope 와 격리한다.
    ///
    /// 의도적으로 `declareSymbolWithNode` 의 redeclaration / hoisting conflict 검증을
    /// 우회한다 — user 의 동일 이름 local 과 충돌하면 검증이 helper 의 등록을 막아
    /// `__extends call → user binding` shadow 회귀가 발생하기 때문. `facade` 우회
    /// (export default `_default`) 와 같은 코드베이스 관례.
    ///
    /// 등록되는 두 풀의 invariant: `helper_scope_map` 과 `scope_maps[var_scope]` 양쪽이
    /// 동일한 `sym_index` (즉 같은 `symbols.items[idx]`) 를 가리키므로 reference_count
    /// 등 카운터 갱신은 한 번만 하면 된다 (둘이 stale 될 일 없음).
    fn declareHelperImportSpec(
        self: *SemanticAnalyzer,
        name_span: Span,
        decl_span: Span,
        node_idx: u32,
    ) AllocError!void {
        // helper import 의 이름은 transformer 가 `addString` 으로 만든 string_table span
        // — owned 복사를 써야 symbol synthetic_name + helper_scope_map/scope_map 키가
        // dangling 되지 않는다 (#3100).
        const is_synthetic_name = name_span.start & ast_mod.Ast.STRING_TABLE_BIT != 0;
        const name_text = try self.ast.getTextStable(self.allocator, name_span);
        if (is_synthetic_name) try self.registerOwnedName(name_text);
        const target_scope = self.findVarScope();

        const sym_index = self.symbols.items.len;
        try self.symbols.append(self.allocator, .{
            .name = name_span,
            .scope_id = target_scope,
            .kind = .import_binding,
            .decl_flags = SymbolKind.import_binding.declFlags(),
            .declaration_span = decl_span,
            .origin_scope = self.current_scope,
            .synthetic_name = if (is_synthetic_name) name_text else "",
        });

        if (node_idx < self.symbol_ids.items.len) {
            self.symbol_ids.items[node_idx] = @intCast(sym_index);
        }

        try self.helper_scope_map.put(self.allocator, name_text, sym_index);

        // user 가 같은 이름을 점유하지 않은 경우에만 scope_maps 에도 등록. 점유 중이면
        // helper 는 helper_scope_map 에만 살아있고, linker 가 import_binding cross-module
        // resolve + collision rename 을 처리한다 (#2866 helper canonical_name 보존 경로).
        if (!target_scope.isNone() and target_scope.toIndex() < self.scope_maps.items.len) {
            const map = &self.scope_maps.items[target_scope.toIndex()];
            if (map.get(name_text) == null) {
                self.scopes.items[target_scope.toIndex()].symbol_count += 1;
                try map.put(self.allocator, name_text, sym_index);
            }
        }

        // facade 우회 경로 (export default _default) 와 동일하게 stmt_info 분배에 declare
        // ref 를 기록 — 누락 시 mangler liveness 가 어긋날 수 있다.
        self.recordDeclareRef(@intCast(sym_index), target_scope, node_idx);
    }

    /// strict mode에서 eval/arguments를 바인딩 이름으로 사용할 수 없다.
    /// module code는 항상 strict mode.
    fn checkStrictBindingName(self: *SemanticAnalyzer, span: Span) AllocError!void {
        if (!self.isCurrentStrict()) return;
        const name = self.ast.getText(span);
        if (std.mem.eql(u8, name, "eval") or std.mem.eql(u8, name, "arguments")) {
            try self.addErrorMsgCode(span, try std.fmt.allocPrint(
                self.allocator,
                "'{s}' cannot be used as a binding identifier in strict mode",
                .{name},
            ), .binding_strict_mode);
        }
    }

    fn visitExportNamedDeclaration(self: *SemanticAnalyzer, node: Node) AllocError!void {
        // extra: [declaration, specifiers_start, specifiers_len, source]
        const extra_start = node.data.extra;
        const extras = self.ast.extra_data.items;
        if (extra_start + 3 >= extras.len) return;
        const decl_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));
        const specs_start = extras[extra_start + 1];
        const specs_len = extras[extra_start + 2];
        const source_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start + 3]));

        if (self.namespace_depth > 0) {
            // Namespace export is a property of its IIFE parameter. Keep the
            // local declaration/ref IDs, but never publish a module export.
            // The property is observable even when no source identifier reads
            // it. Mark its binding live so the bundle dead-store pass cannot
            // erase the initializer before codegen writes namespace.property.
            try self.visitNode(decl_idx);
            if (!decl_idx.isNone() and @backingInt(decl_idx) < self.ast.nodes.items.len) {
                self.markExportedDeclSymbols(self.ast.getNode(decl_idx));
            }
            // `export { local as name }` is emitted as `namespace.name = local`.
            if (source_idx.isNone() and specs_start + specs_len <= extras.len) {
                for (specs_start..specs_start + specs_len) |slot| {
                    const spec_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[slot]));
                    if (spec_idx.isNone() or @backingInt(spec_idx) >= self.ast.nodes.items.len) continue;
                    const spec = self.ast.getNode(spec_idx);
                    if (spec.tag != .export_specifier or (spec.data.binary.flags & module_parser.SPEC_FLAG_TYPE_ONLY) != 0) continue;
                    const local_idx = spec.data.binary.left;
                    if (local_idx.isNone() or @backingInt(local_idx) >= self.ast.nodes.items.len) continue;
                    const local = self.ast.getNode(local_idx);
                    if (local.tag != .string_literal) self.resolveIdentifier(self.ast.getText(local.span), local_idx, .{ .read = true });
                }
            }
            return;
        }

        // export { a, b as c } — specifier로 내보낸 이름 추적
        if (specs_len > 0 and specs_start + specs_len <= extras.len) {
            const spec_indices = extras[specs_start .. specs_start + specs_len];
            for (spec_indices) |raw_idx| {
                const spec_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
                if (spec_idx.isNone() or @backingInt(spec_idx) >= self.ast.nodes.items.len) continue;
                const spec_node = self.ast.getNode(spec_idx);
                if (spec_node.tag == .export_specifier) {
                    // markAutoTypeOnlyExportSpecifiers (transpile.zig) 가 이미 type-only 로
                    // 마킹한 specifier 는 transformer 가 자동 drop 한다. 시맨틱 검증 (binding
                    // 존재 / value 사용) 전부 skip — 출력에서 사라질 노드라 검증 무의미.
                    if ((spec_node.data.binary.flags & module_parser.SPEC_FLAG_TYPE_ONLY) != 0) continue;

                    // exported name = right (the "as" name, or same as local if no "as")
                    const exported_idx = spec_node.data.binary.right;
                    if (!exported_idx.isNone() and @backingInt(exported_idx) < self.ast.nodes.items.len) {
                        const exported_node = self.ast.getNode(exported_idx);
                        const name = self.ast.getText(exported_node.span);
                        // string literal은 따옴표 제거
                        const effective_name = if (name.len >= 2 and (name[0] == '\'' or name[0] == '"'))
                            name[1 .. name.len - 1]
                        else
                            name;
                        try self.registerExportedName(effective_name, exported_node.span);
                    }

                    // source 없는 export { x } — local 바인딩이 존재하는지 검증 필요
                    if (source_idx.isNone() and self.is_module) {
                        const local_idx = spec_node.data.binary.left;
                        if (!local_idx.isNone() and @backingInt(local_idx) < self.ast.nodes.items.len) {
                            const local_node = self.ast.getNode(local_idx);
                            if (local_node.tag != .string_literal) {
                                const local_name = self.ast.getText(local_node.span);
                                try self.checkExportBinding(local_name, local_node.span);
                                // local 심볼에 is_exported 세팅 — mangler.shouldSkip 이 단일 파일
                                // transpile 에서 이름을 보존하고, specifier 출력이 원본 이름을
                                // 그대로 쓰더라도 참조 정합성이 유지된다.
                                self.markSymbolExported(local_name, false);
                                // #1791: export specifier 의 local 은 value 참조.
                                // 기존 analyzer 는 존재 검증만 하고 Reference 를 만들지
                                // 않았는데, 이 경우 Phase D 가 `export { X }` 의 X 를
                                // 미사용으로 오판 → import drop → ReferenceError.
                                self.resolveIdentifier(local_name, local_idx, .{ .read = true });
                            }
                        }
                    }
                }
            }
        }

        // export declaration (export var/let/const/function/class)
        if (!decl_idx.isNone() and @backingInt(decl_idx) < self.ast.nodes.items.len) {
            const decl_node = self.ast.getNode(decl_idx);
            // 선언에서 내보내는 이름 추적
            try self.collectExportedDeclNames(decl_node);
        }

        try self.visitNode(decl_idx);

        // visitNode 가 심볼을 생성한 뒤에야 플래그 세팅이 가능. 그 이전에는 심볼이 존재하지 않는다.
        if (!decl_idx.isNone() and @backingInt(decl_idx) < self.ast.nodes.items.len) {
            const decl_node = self.ast.getNode(decl_idx);
            self.markExportedDeclSymbols(decl_node);
        }
    }

    /// export default 시 "default" 이름을 등록한다.
    /// inner가 named function/class 선언이 아니면 `_default` facade 심볼을 생성하여
    /// scope_maps[0]에 등록 — identifier expression도 값 snapshot용 별도 SID를 가진다.
    fn visitExportDefaultDeclaration(self: *SemanticAnalyzer, node: Node, node_idx: NodeIndex) AllocError!void {
        try self.registerExportedName("default", node.span);

        const inner_idx = node.data.unary.operand;
        const unresolved_default_identifier = self.isUnresolvedDefaultIdentifier(inner_idx);
        const needs_facade = module_parser.defaultExportNeedsFacade(self.ast, inner_idx, node.data.unary.flags);

        if (needs_facade) {
            // _default facade 심볼 생성 — declareSymbolWithNode 우회 (재선언 검증 불필요)
            const module_scope = self.findVarScope();
            if (!module_scope.isNone()) {
                const sym_index = self.symbols.items.len;
                const facade_name = try self.ast.addString("_default");
                try self.symbols.append(self.allocator, .{
                    .name = facade_name,
                    .scope_id = module_scope,
                    .kind = .variable_const,
                    .decl_flags = .{ .block_scoped = true, .is_const = true, .is_exported = true, .is_default_export = true },
                    .declaration_span = node.span,
                    .origin_scope = module_scope,
                    .synthetic_name = "_default",
                });
                // symbol_ids에 export_default_declaration 노드 자체를 기록
                const ni = @backingInt(node_idx);
                if (ni < self.symbol_ids.items.len) {
                    self.symbol_ids.items[ni] = @intCast(sym_index);
                }
                // scope_maps[0]에 "_default" 등록 — emitter/StmtInfo가 찾을 수 있도록
                // The facade is only a reachability token. Preserve a user's
                // real `_default` binding in lexical lookup when one exists.
                const facade_would_capture_source_reference = blk: {
                    if (!unresolved_default_identifier or inner_idx.isNone()) break :blk false;
                    const source_reference_name = self.ast.getText(self.ast.getNode(inner_idx).span);
                    if (std.mem.eql(u8, source_reference_name, "_default")) break :blk true;
                    var decoded_name_buffer: [64]u8 = undefined;
                    const decoded_name = Scanner.decodeIdentifierEscapesInto(
                        source_reference_name,
                        &decoded_name_buffer,
                    ) orelse break :blk false;
                    break :blk std.mem.eql(u8, decoded_name, "_default");
                };
                if (!facade_would_capture_source_reference and
                    !self.scope_maps.items[module_scope.toIndex()].contains("_default"))
                    try self.scope_maps.items[module_scope.toIndex()].put(self.allocator, "_default", sym_index);
                // StmtInfo 사전 수집: facade 심볼을 declared 로 기록 (#1669: scope 무관).
                self.recordDeclareRef(@intCast(sym_index), module_scope, null);
                // export default <literal> → facade 심볼에 const_kind + 사이드테이블 텍스트 설정
                if (!inner_idx.isNone() and @backingInt(inner_idx) < self.ast.nodes.items.len) {
                    const cv = self.extractConstValue(self.ast.getNode(inner_idx));
                    if (cv.kind != .none) {
                        self.symbols.items[sym_index].const_kind = cv.kind;
                        if (cv.kind == .number and cv.number_text.len > 0) {
                            self.numeric_const_texts.put(self.allocator, @intCast(sym_index), cv.number_text) catch {
                                self.alloc_failed = true;
                            };
                        }
                    }
                }
            }
        }

        // 내부 선언 순회
        try self.visitNode(inner_idx);

        // needs_facade=false 경로는 named function/class declaration뿐이다.
        // Identifier expressions keep their own source identity but export a snapshot facade.
        if (!needs_facade and !inner_idx.isNone() and @backingInt(inner_idx) < self.ast.nodes.items.len) {
            const inner = self.ast.getNode(inner_idx);
            switch (inner.tag) {
                .function_declaration, .class_declaration => {
                    const e = inner.data.extra;
                    if (e < self.ast.extra_data.items.len) {
                        const name_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
                        if (!name_idx.isNone() and @backingInt(name_idx) < self.ast.nodes.items.len) {
                            const name_node = self.ast.getNode(name_idx);
                            self.markSymbolExported(self.ast.getText(name_node.span), true);
                        }
                    }
                },
                .identifier_reference => {
                    self.markSymbolExported(self.ast.getText(inner.span), true);
                },
                else => {},
            }
        }
    }

    /// A bare identifier can be a valid module-level value without naming a
    /// lexical binding (for example a global installed on `globalThis`). Such
    /// an `export default` still captures its value at module evaluation time,
    /// so give it the same exact facade identity as an anonymous expression.
    fn isUnresolvedDefaultIdentifier(self: *SemanticAnalyzer, inner_idx: NodeIndex) bool {
        if (inner_idx.isNone() or @backingInt(inner_idx) >= self.ast.nodes.items.len) return false;
        const inner = self.ast.getNode(inner_idx);
        if (inner.tag != .identifier_reference) return false;
        if (self.isExplicitGlobalRefNode(inner_idx)) return true;

        const name = self.ast.getText(inner.span);
        if (self.isHelperRefNode(inner_idx)) return self.helper_scope_map.get(name) == null;

        var scope_id = self.current_scope;
        while (!scope_id.isNone()) {
            if (self.findSymbolIndexInScope(scope_id, name) != null) return false;
            const raw = scope_id.toIndex();
            if (raw >= self.scopes.items.len) break;
            scope_id = self.scopes.items[raw].parent;
        }
        return true;
    }

    /// `export = expr;` (TS CJS interop) — transformer 가 `module.exports = expr;` 로 lower.
    /// inner identifier reference 의 symbol 에 `is_exported` 플래그를 set 해서 mangler 가
    /// rename 하지 않도록 보호한다 (`export default someVar` 와 동일 패턴).
    fn visitTsExportAssignment(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const inner_idx = node.data.unary.operand;
        try self.visitNode(inner_idx);

        if (inner_idx.isNone() or @backingInt(inner_idx) >= self.ast.nodes.items.len) return;
        const inner = self.ast.getNode(inner_idx);
        if (inner.tag == .identifier_reference) {
            self.markSymbolExported(self.ast.getText(inner.span), false);
        }
    }

    /// export * as name — name을 등록한다.
    fn visitExportAllDeclaration(self: *SemanticAnalyzer, node: Node) AllocError!void {
        const x = module_parser.readExportAllExtras(self.ast, node.data.extra);
        const name_idx = x.exported_name;
        if (!name_idx.isNone() and @backingInt(name_idx) < self.ast.nodes.items.len) {
            const name_node = self.ast.getNode(name_idx);
            const name = self.ast.getText(name_node.span);
            const effective_name = if (name.len >= 2 and (name[0] == '\'' or name[0] == '"'))
                name[1 .. name.len - 1]
            else
                name;
            try self.registerExportedName(effective_name, name_node.span);
        }
    }

    /// 선언에서 내보내는 이름을 추적한다 (export var x, export function f, etc.)
    fn collectExportedDeclNames(self: *SemanticAnalyzer, node: Node) AllocError!void {
        switch (node.tag) {
            .variable_declaration => {
                // variable_declaration → declarator → binding name
                const extra_start = node.data.extra;
                const extras = self.ast.extra_data.items;
                if (extra_start + 2 >= extras.len) return;
                const decl_start = extras[extra_start + 1];
                const decl_len = extras[extra_start + 2];
                if (decl_start + decl_len > extras.len) return;
                for (extras[decl_start .. decl_start + decl_len]) |raw_idx| {
                    const decl_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
                    if (decl_idx.isNone() or @backingInt(decl_idx) >= self.ast.nodes.items.len) continue;
                    const decl_node = self.ast.getNode(decl_idx);
                    if (decl_node.tag == .variable_declarator) {
                        const binding_idx: NodeIndex = @fromBackingInt(@intCast(extras[decl_node.data.extra]));
                        try self.collectBindingExportNames(binding_idx);
                    }
                }
            },
            .function_declaration, .class_declaration, .ts_enum_declaration, .flow_enum_declaration => {
                const extras = self.ast.extra_data.items;
                if (node.data.extra >= extras.len) return;
                const name_idx: NodeIndex = @fromBackingInt(@intCast(extras[node.data.extra]));
                if (!name_idx.isNone() and @backingInt(name_idx) < self.ast.nodes.items.len) {
                    const name_node = self.ast.getNode(name_idx);
                    const name = self.ast.getText(name_node.span);
                    try self.registerExportedName(name, name_node.span);
                }
            },
            .ts_module_declaration => {
                const name_idx = node.data.binary.left;
                if (!name_idx.isNone() and @backingInt(name_idx) < self.ast.nodes.items.len) {
                    const name_node = self.ast.getNode(name_idx);
                    if (name_node.tag == .binding_identifier)
                        try self.registerExportedName(self.ast.getText(name_node.span), name_node.span);
                }
            },
            .flow_component_wrapper => {
                if (self.flowComponentConstDeclaration(node)) |decl| try self.collectExportedDeclNames(decl);
            },
            else => {},
        }
    }

    /// 바인딩 패턴에서 내보내는 이름을 수집한다.
    fn collectBindingExportNames(self: *SemanticAnalyzer, idx: NodeIndex) AllocError!void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        if (node.tag == .binding_identifier) {
            const name = self.ast.getText(node.span);
            try self.registerExportedName(name, node.span);
        }
    }

    /// `export` 선언이 만든 심볼들에 `is_exported` 플래그를 세팅한다.
    /// visitNode 로 심볼 생성이 완료된 후 호출되어야 한다.
    ///
    /// Note: `collectExportedDeclNames` 와 동일한 AST 구조 (variable_declaration /
    /// function_declaration / class_declaration / ts_enum_declaration) 를 순회한다. 지원 대상이 바뀌면
    /// 두 함수를 함께 갱신할 것 — 한쪽만 놓치면 이름은 exported 로 기록되는데
    /// 심볼 플래그가 안 세팅되거나 반대의 불일치가 발생한다.
    fn markExportedDeclSymbols(self: *SemanticAnalyzer, node: Node) void {
        switch (node.tag) {
            .variable_declaration => {
                const extra_start = node.data.extra;
                const extras = self.ast.extra_data.items;
                if (extra_start + 2 >= extras.len) return;
                const decl_start = extras[extra_start + 1];
                const decl_len = extras[extra_start + 2];
                if (decl_start + decl_len > extras.len) return;
                for (extras[decl_start .. decl_start + decl_len]) |raw_idx| {
                    const decl_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
                    if (decl_idx.isNone() or @backingInt(decl_idx) >= self.ast.nodes.items.len) continue;
                    const decl_node = self.ast.getNode(decl_idx);
                    if (decl_node.tag == .variable_declarator) {
                        const binding_idx: NodeIndex = @fromBackingInt(@intCast(extras[decl_node.data.extra]));
                        self.markExportedBinding(binding_idx);
                    }
                }
            },
            .function_declaration, .class_declaration, .ts_enum_declaration, .flow_enum_declaration => {
                const extras = self.ast.extra_data.items;
                if (node.data.extra >= extras.len) return;
                const name_idx: NodeIndex = @fromBackingInt(@intCast(extras[node.data.extra]));
                if (!name_idx.isNone() and @backingInt(name_idx) < self.ast.nodes.items.len) {
                    const name_node = self.ast.getNode(name_idx);
                    const name = self.ast.getText(name_node.span);
                    self.markSymbolExported(name, false);
                }
            },
            .ts_module_declaration => {
                const name_idx = node.data.binary.left;
                if (!name_idx.isNone() and @backingInt(name_idx) < self.ast.nodes.items.len) {
                    const name_node = self.ast.getNode(name_idx);
                    if (name_node.tag == .binding_identifier)
                        self.markSymbolExported(self.ast.getText(name_node.span), false);
                }
            },
            .flow_component_wrapper => {
                if (self.flowComponentConstDeclaration(node)) |decl| self.markExportedDeclSymbols(decl);
            },
            else => {},
        }
    }

    /// 바인딩 패턴을 재귀 순회하며 식별자 심볼에 `is_exported` 세팅.
    /// destructuring export 지원 (`export const { a, b } = obj`). 지원 태그는
    /// `registerBinding` 의 부분집합 — assignment_target_* 은 export 가 아니므로 제외.
    fn markExportedBinding(self: *SemanticAnalyzer, idx: NodeIndex) void {
        if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .binding_identifier => {
                const name = self.ast.getText(node.span);
                self.markSymbolExported(name, false);
            },
            .array_pattern, .object_pattern => {
                const split = self.ast.nodeListSplitRest(node.data.list);
                for (split.elements) |raw_idx| {
                    self.markExportedBinding(@fromBackingInt(@intCast(raw_idx)));
                }
                if (split.rest_operand) |op| self.markExportedBinding(op);
            },
            .binding_property => {
                // binary: { left = key, right = value (binding) }
                self.markExportedBinding(node.data.binary.right);
            },
            .assignment_pattern => {
                // binary: { left = binding, right = default_value }
                self.markExportedBinding(node.data.binary.left);
            },
            else => {},
        }
    }

    /// module scope 에서 `name` 심볼을 찾아 export 플래그를 세팅한다.
    /// `is_default` true 이면 `is_default_export` 도 함께 세팅.
    /// 찾지 못하면 no-op — `export { x } from 'mod'` 처럼 local binding 이 없는 재export,
    /// 또는 import binding 만 있는 이름이 대상일 수 있다.
    fn markSymbolExported(self: *SemanticAnalyzer, name: []const u8, is_default: bool) void {
        const module_scope = self.findVarScope();
        if (module_scope.isNone()) return;
        const scope_idx = module_scope.toIndex();
        if (scope_idx >= self.scope_maps.items.len) return;
        const sym_idx = self.scope_maps.items[scope_idx].get(name) orelse return;
        if (sym_idx >= self.symbols.items.len) return;
        self.symbols.items[sym_idx].decl_flags.is_exported = true;
        if (is_default) self.symbols.items[sym_idx].decl_flags.is_default_export = true;
    }

    /// 내보낸 이름을 등록한다. JS에서 중복이면 에러, TS에서는 허용 (oxc 동일).
    /// TS에서는 function overload, namespace merge 등으로 같은 이름의 export가 합법.
    fn registerExportedName(self: *SemanticAnalyzer, name: []const u8, span: Span) AllocError!void {
        if (!self.is_module) return;
        if (self.exported_names.get(name)) |previous_span| {
            // TS 모드: duplicate export 체크 스킵 (oxc: !is_typescript() 조건)
            // JS 모드에서만 에러
            if (!self.is_ts) {
                const msg = try std.fmt.allocPrint(self.allocator, "Duplicate export name '{s}'", .{name});
                try self.addErrorMsgCodeWithPrevious(span, msg, .duplicate_export, previous_span);
            }
        } else {
            try self.exported_names.put(self.allocator, name, span);
        }
    }

    /// export { x } (without from) — x가 선언된 바인딩인지 검증한다.
    /// module scope에서 VarDeclaredNames + LexicallyDeclaredNames에 없으면 에러.
    fn checkExportBinding(self: *SemanticAnalyzer, name: []const u8, span: Span) AllocError!void {
        // module scope 에서만 조회한다 (markSymbolExported 와 동일 기준). 함수 파라미터나
        // 중첩 스코프 로컬은 module export 를 만족하지 못하므로, 전체 symbol 을 이름으로
        // 스캔하던 과거 방식은 그런 이름을 hit 해 false-negative(에러 누락) 였다.
        // RFC #3310 (D20): import 는 module top hoist 라 forward `export { X }; import X`
        // 도 valid — predeclareImportDecl 가 1st-pass 에서 user import 를 .import_binding
        // symbol 로 module scope 에 등록하므로 이 module-scope 조회가 forward import 도 hit.
        const module_scope = self.findVarScope();
        if (!module_scope.isNone()) {
            const scope_idx = module_scope.toIndex();
            if (scope_idx < self.scope_maps.items.len and
                self.scope_maps.items[scope_idx].get(name) != null) return; // 존재
        }
        // 찾지 못함 → 에러
        try self.addErrorMsgCode(span, try std.fmt.allocPrint(
            self.allocator,
            "Export '{s}' is not defined",
            .{name},
        ), .export_not_defined);
    }

    // ================================================================
    // 헬퍼
    // ================================================================

    /// 바인딩 패턴에서 이름을 추출하여 심볼로 등록한다.
    /// 단순 식별자, 배열 패턴, 객체 패턴을 재귀적으로 처리.
    fn registerBinding(self: *SemanticAnalyzer, idx: NodeIndex, kind: SymbolKind) AllocError!void {
        if (idx.isNone()) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .formal_parameter => {
                const e = node.data.extra;
                if (!self.ast.hasExtra(e, 2)) return;
                const pattern: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
                const default_value: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 2]));
                try self.registerBinding(pattern, kind);
                if (!default_value.isNone()) {
                    try self.visitNode(default_value);
                }
            },
            .binding_identifier, .assignment_target_identifier => {
                try self.declareSymbolWithNode(node.span, kind, node.span, @backingInt(idx));
            },
            .array_pattern, .array_assignment_target, .object_pattern, .object_assignment_target => {
                const split = self.ast.nodeListSplitRest(node.data.list);
                for (split.elements) |raw_idx| {
                    try self.registerBinding(@fromBackingInt(@intCast(raw_idx)), kind);
                }
                if (split.rest_operand) |op| {
                    try self.registerBinding(op, kind);
                }
            },
            .binding_property,
            .assignment_target_property_property,
            => {
                // binary: { left = key, right = value }
                // computed key(`let {[k]: t} = o`)의 `[k]` 는 값으로 평가되는 표현식 —
                // 바인딩은 아니지만 읽기 참조로 방문해야 `k` 선언이 살아남는다 (#4515).
                try self.visitComputedPatternKey(node.data.binary.left);
                try self.registerBinding(node.data.binary.right, kind);
            },
            .assignment_target_property_identifier => {
                // `{ x }` / `{ x = imported.value }`: left가 바인딩, right는 default 표현식.
                try self.registerBinding(node.data.binary.left, kind);
                if (!node.data.binary.right.isNone()) {
                    try self.visitNode(node.data.binary.right);
                }
            },
            .assignment_pattern, .assignment_expression, .assignment_target_with_default => {
                // binary: { left = binding, right = default_value }
                try self.registerBinding(node.data.binary.left, kind);
                // 기본값 순회 — 식별자 참조를 포함할 수 있음 (e.g. function f(a = imported))
                try self.visitNode(node.data.binary.right);
            },
            else => {},
        }
    }

    /// Visit parameter decorator expressions before entering the function scope.
    /// They run during class evaluation, so a same-named method parameter must not shadow them.
    fn visitParameterDecorators(self: *SemanticAnalyzer, params: ast_mod.NodeList) AllocError!void {
        const split = self.ast.nodeListSplitRest(params);
        for (split.elements) |raw_idx| {
            const param_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (param_idx.isNone()) continue;
            const param = self.ast.getNode(param_idx);
            if (param.tag != .formal_parameter) continue;
            const extra = param.data.extra;
            if (extra + 5 >= self.ast.extra_data.items.len) continue;
            try self.visitNodeList(.{
                .start = self.ast.extra_data.items[extra + 4],
                .len = self.ast.extra_data.items[extra + 5],
            });
        }
    }

    /// 함수 파라미터를 현재 스코프에 등록한다.
    /// FunctionDeclarationInstantiation creates this binding in an ordinary
    /// function's parameter environment. Arrows inherit that exact identity.
    /// Simple lists wait for body declaration instantiation so lexical/function
    /// declarations called arguments can suppress the implicit object.
    fn declareImplicitArguments(self: *SemanticAnalyzer, owner_scope: ScopeId, owner: NodeIndex) AllocError!void {
        const map = &self.scope_maps.items[owner_scope.toIndex()];
        if (map.get("arguments")) |id| {
            // A source var redeclares the same native arguments binding.
            // Parameters and lexical/function declarations supply their own.
            if (self.symbols.items[id].kind == .variable_var and
                !self.namespace_member_owners.contains(@intCast(id)))
                self.symbols.items[id].synthetic_kind = .implicit_arguments;
            return;
        }
        const name = try self.ast.addString("arguments");
        const id = self.symbols.items.len;
        // This engine-supplied name has static storage. Unlike source string
        // table bindings it needs no separately owned name allocation.
        // The parameter kind models an unknown value initialized at native
        // function entry; implicit_arguments distinguishes it from a literal
        // formal. Do not fabricate an AST parameter or count it in formal names.
        try self.symbols.append(self.allocator, .{
            .name = name,
            .scope_id = owner_scope,
            .origin_scope = owner_scope,
            .kind = .parameter,
            .decl_flags = SymbolKind.parameter.declFlags(),
            .declaration_span = self.ast.getNode(owner).span,
            .synthetic_kind = .implicit_arguments,
            .synthetic_name = "arguments",
        });
        self.scopes.items[owner_scope.toIndex()].symbol_count += 1;
        try self.scope_maps.items[owner_scope.toIndex()].put(self.allocator, "arguments", id);
        self.recordDeclareRef(@intCast(id), owner_scope, null);
    }

    fn registerParams(self: *SemanticAnalyzer, params: ast_mod.NodeList, implicit_arguments: bool) AllocError!void {
        const split = self.ast.nodeListSplitRest(params);
        // Parameter initializers can refer to later parameters (and must hit
        // their TDZ binding), so install every parameter identity before
        // resolving any initializer expression.
        for (split.elements) |raw_idx| {
            try self.predeclareBindingNames(@fromBackingInt(@intCast(raw_idx)), .parameter);
        }
        if (split.rest_operand) |op| {
            try self.predeclareBindingNames(op, .parameter);
        }
        if (implicit_arguments) try self.declareImplicitArguments(self.current_scope, self.current_visit_node);
        for (split.elements) |raw_idx| {
            try self.visitBindingPatternExpressions(@fromBackingInt(@intCast(raw_idx)));
        }
        if (split.rest_operand) |op| {
            try self.visitBindingPatternExpressions(op);
        }
    }

    const FunctionScopeState = struct {
        body_scope_saved: ScopeId,
        parameter_scope_saved: ?ScopeId = null,
    };

    /// Function strictness belongs to its own Directive Prologue. It must be
    /// known before parameter/body scopes and their bindings are created;
    /// changing an enclosing sloppy declaration environment would alter Annex B.
    fn functionBodyHasUseStrict(self: *const SemanticAnalyzer, body_idx: NodeIndex) bool {
        if (body_idx.isNone() or @backingInt(body_idx) >= self.ast.nodes.items.len) return false;
        const body = self.ast.getNode(body_idx);
        if (body.tag != .block_statement) return false;
        const list = body.data.list;
        if (list.start > self.ast.extra_data.items.len or list.len > self.ast.extra_data.items.len - list.start) return false;
        for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw| {
            const index: NodeIndex = @fromBackingInt(raw);
            if (index.isNone() or raw >= self.ast.nodes.items.len) return false;
            const node = self.ast.getNode(index);
            if (node.tag != .directive) return false;
            const text = self.ast.getText(node.span);
            if (std.mem.eql(u8, text, "\"use strict\"") or std.mem.eql(u8, text, "'use strict'")) return true;
        }
        return false;
    }

    fn enterParameterScope(
        self: *SemanticAnalyzer,
        params_root: NodeIndex,
        has_parameter_expressions: bool,
        function_strict: bool,
    ) AllocError!?ScopeId {
        if (!has_parameter_expressions) return null;
        if (params_root.isNone() or @backingInt(params_root) >= self.ast.nodes.items.len)
            std.debug.panic("parameter expressions require a parameter AST owner", .{});
        const saved_visit_node = self.current_visit_node;
        self.current_visit_node = params_root;
        const saved = try self.enterScope(.function, function_strict);
        self.current_visit_node = saved_visit_node;
        return saved;
    }

    fn captureFunctionParameterNames(self: *SemanticAnalyzer, body_scope: ScopeId, parameter_scope: ScopeId) AllocError!void {
        var names: std.StringHashMapUnmanaged(SymbolId) = .empty;
        errdefer names.deinit(self.allocator);
        var parameters = self.scope_maps.items[parameter_scope.toIndex()].iterator();
        while (parameters.next()) |entry| {
            if (self.symbols.items[entry.value_ptr.*].kind == .parameter and
                self.symbols.items[entry.value_ptr.*].synthetic_kind != .implicit_arguments)
                try names.put(self.allocator, entry.key_ptr.*, @fromBackingInt(@as(u32, @intCast(entry.value_ptr.*))));
        }
        try self.function_parameter_names.put(self.allocator, body_scope, names);
    }

    fn enterFunctionScopesWithParams(
        self: *SemanticAnalyzer,
        params_root: NodeIndex,
        params: ast_mod.NodeList,
        has_parameter_expressions: bool,
        body_idx: NodeIndex,
    ) AllocError!FunctionScopeState {
        const function_strict = self.is_strict_mode or self.functionBodyHasUseStrict(body_idx);
        const parameter_scope_saved = try self.enterParameterScope(params_root, has_parameter_expressions, function_strict);
        if (parameter_scope_saved == null) {
            const body_scope_saved = try self.enterScope(.function, function_strict);
            try self.implicit_arguments_owners.put(self.allocator, self.current_scope, self.current_visit_node);
            try self.registerParams(params, false);
            try self.captureFunctionParameterNames(self.current_scope, self.current_scope);
            return .{ .body_scope_saved = body_scope_saved };
        }
        try self.registerParams(params, true);
        const parameter_scope = self.current_scope;
        const body_scope_saved = try self.enterScope(.function, function_strict);
        try self.parameter_environments.put(self.allocator, self.current_scope, parameter_scope);
        try self.captureFunctionParameterNames(self.current_scope, parameter_scope);
        return .{ .body_scope_saved = body_scope_saved, .parameter_scope_saved = parameter_scope_saved };
    }

    fn enterArrowFunctionScopes(
        self: *SemanticAnalyzer,
        params_root: NodeIndex,
        has_parameter_expressions: bool,
        body_idx: NodeIndex,
    ) AllocError!FunctionScopeState {
        const function_strict = self.is_strict_mode or self.functionBodyHasUseStrict(body_idx);
        const parameter_scope_saved = try self.enterParameterScope(params_root, has_parameter_expressions, function_strict);
        if (parameter_scope_saved == null) {
            const body_scope_saved = try self.enterScope(.function, function_strict);
            try self.declareArrowParams(params_root);
            try self.checkArrowParameterDuplicates(params_root);
            try self.visitArrowParameterExpressions(params_root);
            try self.captureFunctionParameterNames(self.current_scope, self.current_scope);
            return .{ .body_scope_saved = body_scope_saved };
        }
        try self.declareArrowParams(params_root);
        try self.checkArrowParameterDuplicates(params_root);
        try self.visitArrowParameterExpressions(params_root);
        const parameter_scope = self.current_scope;
        const body_scope_saved = try self.enterScope(.function, function_strict);
        try self.parameter_environments.put(self.allocator, self.current_scope, parameter_scope);
        try self.captureFunctionParameterNames(self.current_scope, parameter_scope);
        return .{ .body_scope_saved = body_scope_saved, .parameter_scope_saved = parameter_scope_saved };
    }

    fn checkArrowParameterDuplicates(self: *SemanticAnalyzer, params_root: NodeIndex) AllocError!void {
        if (!params_root.isNone())
            try checker.checkDuplicateArrowParams(self.ast, params_root, &self.errors, self.allocator);
    }

    fn exitFunctionScopes(self: *SemanticAnalyzer, scopes: FunctionScopeState) void {
        self.exitScope(scopes.body_scope_saved);
        if (scopes.parameter_scope_saved) |saved| self.exitScope(saved);
    }

    fn paramsHaveExpressions(self: *SemanticAnalyzer, params: ast_mod.NodeList) AllocError!bool {
        return ast_walk.parameterListHasExpressions(self.allocator, self.ast, params);
    }

    fn functionParamsNode(self: *const SemanticAnalyzer, function: Node) NodeIndex {
        const slot: u32 = switch (function.tag) {
            .arrow_function_expression => 0,
            .function_declaration, .function_expression, .function, .method_definition => 1,
            else => return .none,
        };
        if (!self.ast.hasExtra(function.data.extra, slot)) return .none;
        return self.ast.readExtraNode(function.data.extra, slot);
    }

    fn parameterHasExpressions(self: *SemanticAnalyzer, root: NodeIndex) AllocError!bool {
        return ast_walk.parameterHasExpressions(self.allocator, self.ast, root);
    }

    /// 함수 본문 내부를 순회한다 (block_statement의 스코프 중복 생성 방지).
    fn visitFunctionBodyInner(self: *SemanticAnalyzer, body_idx: NodeIndex) AllocError!void {
        if (body_idx.isNone()) return;
        const body_node = self.ast.getNode(body_idx);
        if (body_node.tag == .block_statement) {
            // lexical 을 var pre-pass 보다 먼저 등록 — `predeclareVarDeclsRecursive` 의
            // function_declaration 분기가 outer lexical 충돌을 감지해 Annex B B.3.3.1
            // 의 hoist-skip 을 수행하기 위해 필요.
            try self.predeclareLexicalDecls(body_node.data.list);
            try self.predeclareVarDecls(body_node.data.list);
            try self.visitStmtList(body_node.data.list);
        } else {
            try self.visitNode(body_idx);
        }
    }

    /// 함수 body의 var 선언을 현재 함수 스코프에 재귀적으로 미리 등록한다.
    /// var는 함수 스코프까지 hoisting되므로, 코드에서 사용 위치가 선언보다 앞이어도 resolve 가능해야 한다.
    /// if/for/while/block 안의 var도 포함하기 위해 재귀 탐색.
    fn predeclareVarDecls(self: *SemanticAnalyzer, list: NodeList) AllocError!void {
        if (list.len == 0) return;
        if (list.start + list.len > self.ast.extra_data.items.len) return;
        const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
        const saved = self.current_stmt_idx;
        defer self.current_stmt_idx = saved;
        // FunctionDeclarationInstantiation initializes body functions before
        // ordinary vars. A var initialized by such a function does not inherit
        // the same-named parameter's value.
        for ([_]bool{ true, false }) |function_pass| {
            for (indices, 0..) |raw_idx, i| {
                const index: NodeIndex = @fromBackingInt(raw_idx);
                if ((self.labelledFunctionDeclaration(index) != null) != function_pass) continue;
                if (self.enable_stmt_info) self.current_stmt_idx = @intCast(i);
                try self.predeclareVarDeclsRecursive(index, true);
            }
        }
    }

    fn predeclareVarDeclsPreservingStmtIdx(self: *SemanticAnalyzer, list: NodeList) AllocError!void {
        if (list.len == 0) return;
        if (list.start + list.len > self.ast.extra_data.items.len) return;
        const indices = self.ast.extra_data.items[list.start .. list.start + list.len];
        for (indices) |raw_idx| {
            try self.predeclareVarDeclsRecursive(@fromBackingInt(@intCast(raw_idx)), false);
        }
    }

    fn addAnnexBBarrier(self: *SemanticAnalyzer, binding: NodeIndex, added: *std.ArrayList([]const u8)) AllocError!void {
        var identifiers = try ast_walk.bindingIdentifiers(self.allocator, self.ast, binding, .{});
        defer identifiers.deinit();
        while (try identifiers.next()) |identifier| {
            const raw = self.ast.getText(self.ast.getNode(identifier).span);
            const name = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, raw);
            const owned = name.ptr != raw.ptr;
            var retained = false;
            defer if (owned and !retained) self.allocator.free(name);
            const entry = try self.annex_b_barriers.getOrPut(self.allocator, name);
            if (!entry.found_existing) entry.value_ptr.* = .{ .count = 0, .owned = owned };
            added.append(self.allocator, entry.key_ptr.*) catch |err| {
                if (!entry.found_existing) _ = self.annex_b_barriers.remove(name);
                return err;
            };
            if (!entry.found_existing) retained = owned;
            entry.value_ptr.count += 1;
        }
    }

    fn removeAnnexBBarriers(self: *SemanticAnalyzer, added: []const []const u8) void {
        for (added) |name| {
            const entry = self.annex_b_barriers.getEntry(name).?;
            entry.value_ptr.count -= 1;
            if (entry.value_ptr.count == 0) {
                const key = entry.key_ptr.*;
                const owned = entry.value_ptr.owned;
                _ = self.annex_b_barriers.remove(name);
                if (owned) self.allocator.free(key);
            }
        }
    }

    fn addAnnexBLexicalBarriers(self: *SemanticAnalyzer, statement: Node, added: *std.ArrayList([]const u8)) AllocError!void {
        switch (statement.tag) {
            .variable_declaration => {
                if (!self.ast.variableDeclarationKind(statement).isLexical()) return;
                const start = self.ast.extra_data.items[statement.data.extra + 1];
                const len = self.ast.extra_data.items[statement.data.extra + 2];
                for (self.ast.extra_data.items[start .. start + len]) |raw| {
                    const declaration = self.ast.getNode(@fromBackingInt(raw));
                    if (declaration.tag == .variable_declarator)
                        try self.addAnnexBBarrier(self.ast.readExtraNode(declaration.data.extra, 0), added);
                }
            },
            .function_declaration => {
                if (self.ast.isTypeOnlySignature(statement)) return;
                // Sloppy ordinary block functions permit the nested Annex B
                // var binding of the same name. Other lexical functions and
                // erased/strict declarations retain their existing barrier.
                const flags = self.ast.extra_data.items[statement.data.extra + ast_mod.FunctionExtra.flags];
                const body = self.ast.readExtraNode(statement.data.extra, ast_mod.FunctionExtra.body);
                if (self.isCurrentStrict() or functionSymbolKind(flags) != .function_decl or body.isNone())
                    try self.addAnnexBBarrier(self.ast.readExtraNode(statement.data.extra, 0), added);
            },
            .class_declaration => try self.addAnnexBBarrier(self.ast.readExtraNode(statement.data.extra, 0), added),
            .labeled_statement => try self.addAnnexBLexicalBarriers(self.ast.getNode(statement.data.binary.right), added),
            else => {},
        }
    }

    fn predeclareVarDeclsInLexicalRegion(self: *SemanticAnalyzer, lists: []const NodeList) AllocError!void {
        // A direct block function is checked against the enclosing lexical
        // region; its own lexical binding does not suppress its Annex B alias.
        for (lists) |list| {
            for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw| {
                const index: NodeIndex = @fromBackingInt(raw);
                if (self.labelledFunctionDeclaration(index) != null)
                    try self.predeclareVarDeclsRecursive(index, false);
            }
        }
        var added: std.ArrayList([]const u8) = .empty;
        defer added.deinit(self.allocator);
        defer self.removeAnnexBBarriers(added.items);
        for (lists) |list| {
            for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw|
                try self.addAnnexBLexicalBarriers(self.ast.getNode(@fromBackingInt(raw)), &added);
        }
        for (lists) |list| {
            for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw| {
                const index: NodeIndex = @fromBackingInt(raw);
                if (self.labelledFunctionDeclaration(index) == null)
                    try self.predeclareVarDeclsRecursive(index, false);
            }
        }
    }

    fn predeclareVarDeclsRecursive(
        self: *SemanticAnalyzer,
        idx: NodeIndex,
        is_direct_function_body_statement: bool,
    ) AllocError!void {
        if (idx.isNone()) return;
        if (@backingInt(idx) >= self.ast.nodes.items.len) return;
        const node = self.ast.getNode(idx);
        switch (node.tag) {
            .variable_declaration => {
                // 바운드 체크는 predeclareVarDecl 내부에서 수행.
                if (self.ast.variableDeclarationKind(node).isLexical()) return; // let/const/using/await_using는 block scoped
                try self.predeclareVarDecl(node);
            },
            // 함수 선언도 hoisting 대상 (var scope에 등록).
            // Annex B B.3.3.1: outer var scope 에 같은 이름의 lexical 이 있으면
            // hoist skip (var binding 이 early error 를 만들 상황엔 extension 미적용).
            .function_declaration => {
                if (self.ast.isTypeOnlySignature(node)) return;
                // Strict code gives nested block functions only their lexical block binding.
                // Only declarations directly in a function body's statement list are
                // predeclared in its var scope; recursive Annex B hoisting is sloppy-only.
                if (!is_direct_function_body_statement and self.isCurrentStrict()) return;
                if (!is_direct_function_body_statement) {
                    const flags = self.ast.extra_data.items[node.data.extra + ast_mod.FunctionExtra.flags];
                    if (functionSymbolKind(flags) != .function_decl) return;
                    const name_idx = self.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name);
                    if (name_idx.isNone()) return;
                    const name_node = self.ast.getNode(name_idx);
                    const raw_name = try self.ast.getTextStable(self.allocator, name_node.span);
                    defer if ((name_node.span.start & ast_mod.Ast.STRING_TABLE_BIT) != 0) self.allocator.free(raw_name);
                    const name_text = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, raw_name);
                    defer if (name_text.ptr != raw_name.ptr) self.allocator.free(name_text);
                    const var_scope = self.findVarScope();
                    if (self.annex_b_barriers.contains(name_text)) return;
                    if (self.findSymbolInScope(var_scope, name_text)) |existing| if (existing.kind.isBlockScoped()) return;
                    if (self.function_parameter_names.get(var_scope)) |parameters| {
                        if (parameters.contains(name_text)) return;
                    }
                    try self.declareSymbolWithNode(name_node.span, .variable_var, node.span, null);
                    if (self.findSymbolIndexInScope(var_scope, name_text)) |variable| {
                        try self.annex_b_variable_targets.put(self.allocator, idx, .{
                            .variable = @fromBackingInt(@as(u32, @intCast(variable))),
                        });
                    }
                    return;
                }
                const extra_start = node.data.extra;
                const extras = self.ast.extra_data.items;
                if (extra_start + ast_mod.FunctionExtra.flags >= extras.len) return;
                const name_idx: NodeIndex = @fromBackingInt(@intCast(extras[extra_start]));
                if (!name_idx.isNone() and @backingInt(name_idx) < self.ast.nodes.items.len) {
                    const name_node = self.ast.getNode(name_idx);
                    const var_scope = self.findVarScope();
                    const name_text = self.ast.getText(name_node.span);
                    if (self.findSymbolInScope(var_scope, name_text)) |existing| {
                        if (existing.kind.isBlockScoped()) return;
                        // 같은 var 스코프의 같은 이름 함수 선언(중복 선언, Annex B 블록 함수)은 런타임
                        // 바인딩 하나다. 새 심볼을 만들면 앞 심볼이 스코프 맵에서 밀려나 선언도 참조도 없는
                        // 고아가 된다. 재선언이 허용되는 경우만 기존 심볼을 그대로 쓴다 — 허용되지 않으면
                        // 아래 선언이 early error 를 낸다.
                        if (existing.kind.isFunctionLike() and
                            self.canRedeclare(existing.kind, functionSymbolKind(extras[extra_start + ast_mod.FunctionExtra.flags]), var_scope))
                            return;
                    }
                    // generator / async / async-generator 는 block-scoped function-like 이므로
                    // 1st pass 부터 정확한 SymbolKind 로 등록해야 후속 같은-이름 function-like
                    // declaration 의 redecl early error (Block LexicallyDeclaredNames duplicate)
                    // 가 detect 된다.
                    try self.declareSymbolWithNode(name_node.span, functionSymbolKind(extras[extra_start + ast_mod.FunctionExtra.flags]), name_node.span, null);
                }
            },
            // 재귀 대상: block/if/for/while/switch/try/labeled 등
            .block_statement => {
                try self.predeclareVarDeclsInLexicalRegion(&.{node.data.list});
            },
            // Class static initialization owns a separate var environment.
            .static_block => {},
            .if_statement => {
                try self.predeclareVarDeclsRecursive(node.data.ternary.a, false);
                try self.predeclareVarDeclsRecursive(node.data.ternary.b, false);
                try self.predeclareVarDeclsRecursive(node.data.ternary.c, false);
            },
            .for_statement => {
                const extras = self.ast.extra_data.items;
                if (node.data.extra + 3 < extras.len) {
                    try self.predeclareVarDeclsRecursive(@fromBackingInt(@intCast(extras[node.data.extra])), false); // init
                    var added: std.ArrayList([]const u8) = .empty;
                    defer added.deinit(self.allocator);
                    defer self.removeAnnexBBarriers(added.items);
                    const initializer: NodeIndex = @fromBackingInt(extras[node.data.extra]);
                    if (!initializer.isNone()) try self.addAnnexBLexicalBarriers(self.ast.getNode(initializer), &added);
                    try self.predeclareVarDeclsRecursive(@fromBackingInt(@intCast(extras[node.data.extra + 3])), false); // body
                }
            },
            .for_in_statement, .for_of_statement, .for_await_of_statement => {
                try self.predeclareVarDeclsRecursive(node.data.ternary.a, false);
                var added: std.ArrayList([]const u8) = .empty;
                defer added.deinit(self.allocator);
                defer self.removeAnnexBBarriers(added.items);
                if (!node.data.ternary.a.isNone()) try self.addAnnexBLexicalBarriers(self.ast.getNode(node.data.ternary.a), &added);
                try self.predeclareVarDeclsRecursive(node.data.ternary.c, false);
            },
            .while_statement, .do_while_statement => {
                try self.predeclareVarDeclsRecursive(node.data.binary.right, false);
            },
            .labeled_statement => {
                try self.predeclareVarDeclsRecursive(node.data.binary.right, is_direct_function_body_statement);
            },
            .with_statement => {
                try self.predeclareVarDeclsRecursive(node.data.binary.right, false);
            },
            .try_statement => {
                try self.predeclareVarDeclsRecursive(node.data.ternary.a, false);
                try self.predeclareVarDeclsRecursive(node.data.ternary.b, false);
                try self.predeclareVarDeclsRecursive(node.data.ternary.c, false);
            },
            .catch_clause => {
                var added: std.ArrayList([]const u8) = .empty;
                defer added.deinit(self.allocator);
                defer self.removeAnnexBBarriers(added.items);
                const parameter = node.data.binary.left;
                if (!parameter.isNone() and self.ast.getNode(parameter).tag != .binding_identifier)
                    try self.addAnnexBBarrier(parameter, &added);
                try self.predeclareVarDeclsRecursive(node.data.binary.right, false);
            },
            // switch: extra = [discriminant, cases.start, cases.len], case: extra = [test, body.start, body.len].
            // case 안의 var·블록 함수도 함수 스코프로 호이스팅된다 (Annex B.3.3 은 case 절도 포함).
            .switch_statement => {
                const extras = self.ast.extra_data.items;
                const extra = node.data.extra;
                if (extra > extras.len or extras.len - extra < 3) return;
                const cases_start = extras[extra + 1];
                const cases_len = extras[extra + 2];
                if (cases_start > extras.len or cases_len > extras.len - cases_start) return;
                var lists: std.ArrayList(NodeList) = .empty;
                defer lists.deinit(self.allocator);
                for (extras[cases_start .. cases_start + cases_len]) |raw_case| {
                    const clause = self.ast.getNode(@fromBackingInt(raw_case));
                    const case_extra = clause.data.extra;
                    if (clause.tag != .switch_case or case_extra > extras.len or extras.len - case_extra < 3) continue;
                    try lists.append(self.allocator, .{ .start = extras[case_extra + 1], .len = extras[case_extra + 2] });
                }
                try self.predeclareVarDeclsInLexicalRegion(lists.items);
            },
            .switch_case => {
                const extras = self.ast.extra_data.items;
                const extra = node.data.extra;
                if (extra > extras.len or extras.len - extra < 3) return;
                try self.predeclareVarDeclsPreservingStmtIdx(.{ .start = extras[extra + 1], .len = extras[extra + 2] });
            },
            .expression_statement => {
                // expression_statement 안에 var는 없으므로 스킵
            },
            else => {},
        }
    }
};

test "initial import expression provenance distinguishes parameter and body use scopes" {
    const Parser = @import("../parser/parser.zig").Parser;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "function run(value=import('./parameter.cjs')) { const body=1; return import('./body.cjs'); } run();");
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".mjs");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(u32, 2), analyzer.node_scope_provenance.count());
    var parameter_scope: ScopeId = .none;
    var body_scope: ScopeId = .none;
    for (analyzer.symbols.items) |row| {
        if (std.mem.eql(u8, row.nameText(parser.ast.source), "value")) parameter_scope = row.scope_id;
        if (std.mem.eql(u8, row.nameText(parser.ast.source), "body")) body_scope = row.scope_id;
    }
    try std.testing.expect(!parameter_scope.isNone() and !body_scope.isNone() and parameter_scope != body_scope);
    var entries = analyzer.node_scope_provenance.iterator();
    while (entries.next()) |entry| {
        const raw = @backingInt(entry.key_ptr.*);
        try std.testing.expect(!analyzer.scope_owner_map.contains(raw));
        const node = parser.ast.getNode(entry.key_ptr.*);
        const argument = parser.ast.getNode(node.data.binary.left);
        const text = parser.ast.getText(argument.span);
        if (std.mem.indexOf(u8, text, "parameter") != null) try std.testing.expectEqual(parameter_scope, entry.value_ptr.scope) else try std.testing.expectEqual(body_scope, entry.value_ptr.scope);
    }
}

test "Annex B scoped lexical barrier keys own escaped allocations without retaining duplicate copies" {
    const allocator = std.testing.allocator;
    var scanner = try Scanner.init(allocator, "let r\\u0065ad;");
    defer scanner.deinit();
    var parser = @import("../parser/parser.zig").Parser.init(allocator, &scanner);
    defer parser.deinit();
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    var binding: NodeIndex = .none;
    for (parser.ast.nodes.items, 0..) |node, raw| if (node.tag == .binding_identifier) {
        binding = @fromBackingInt(@as(u32, @intCast(raw)));
    };
    try std.testing.expect(!binding.isNone());
    var added: std.ArrayList([]const u8) = .empty;
    defer added.deinit(allocator);
    defer analyzer.removeAnnexBBarriers(added.items);
    try analyzer.addAnnexBBarrier(binding, &added);
    try analyzer.addAnnexBBarrier(binding, &added);
    try std.testing.expectEqual(@as(usize, 1), analyzer.annex_b_barriers.count());
    try std.testing.expectEqual(@as(u32, 2), analyzer.annex_b_barriers.get("read").?.count);
    analyzer.removeAnnexBBarriers(added.items);
    added.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), analyzer.annex_b_barriers.count());
}

test "namespace parameter selector owns decoded source and rejected candidates on allocation failure" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const source = "const _N=10;const _N1=11;namespace \\u004e{export const value=_N}";
            const ScannerType = @import("../lexer/scanner.zig").Scanner;
            const ParserType = @import("../parser/parser.zig").Parser;
            var scanner = try ScannerType.init(std.testing.allocator, source);
            defer scanner.deinit();
            var parser = ParserType.init(std.testing.allocator, &scanner);
            defer parser.deinit();
            parser.configureFromExtension(".ts");
            _ = try parser.parse();
            var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
            defer analyzer.deinit();
            var name: ?NodeIndex = null;
            for (parser.ast.nodes.items) |node| {
                if (node.tag == .ts_module_declaration) name = node.data.binary.left;
            }
            const candidate = try analyzer.chooseNamespaceIifeParamName(name orelse return error.MissingActualNamespace);
            defer allocator.free(candidate);
            try std.testing.expectEqualStrings("_N2", candidate);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "suspension binding preparation records initial catch key and default references" {
    const Parser = @import("../parser/parser.zig").Parser;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "function mark(){return 42}function key(){return 'value'}try{throw {}}catch({[key()]:first=mark(),nested:[last=mark()]=[]}){first;last;}";
    var scanner = try Scanner.init(a, source);
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".mjs");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.enable_source_external_origins = true;
    try analyzer.analyze();
    var catch_scope: ScopeId = .none;
    var mark_id: ?u32 = null;
    var key_id: ?u32 = null;
    for (analyzer.symbols.items, 0..) |symbol, index| {
        const name = symbol.nameText(parser.ast.source);
        if (symbol.kind == .catch_binding) {
            if (catch_scope.isNone()) catch_scope = symbol.scope_id;
            try std.testing.expectEqual(catch_scope, symbol.scope_id);
        }
        if (symbol.kind.isFunctionLike() and std.mem.eql(u8, name, "mark")) mark_id = @intCast(index);
        if (symbol.kind.isFunctionLike() and std.mem.eql(u8, name, "key")) key_id = @intCast(index);
    }
    try std.testing.expect(!catch_scope.isNone() and mark_id != null and key_id != null);
    var key_reads: usize = 0;
    var default_reads: usize = 0;
    var body_reads: usize = 0;
    for (analyzer.references.items) |reference| {
        if (!reference.flags.read or reference.node_index.isNone()) continue;
        const raw_id = @backingInt(reference.symbol_id);
        const raw_node = @backingInt(reference.node_index);
        if (raw_id == mark_id.? or raw_id == key_id.?) {
            try std.testing.expectEqual(catch_scope, reference.scope_id);
            try std.testing.expectEqual(@as(?u32, raw_id), analyzer.symbol_ids.items[raw_node]);
            if (raw_id == mark_id.?) default_reads += 1 else key_reads += 1;
        } else if (analyzer.symbols.items[raw_id].kind == .catch_binding) {
            try std.testing.expect(reference.scope_id != catch_scope);
            try std.testing.expectEqual(catch_scope, analyzer.scopes.items[reference.scope_id.toIndex()].parent);
            body_reads += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), key_reads);
    try std.testing.expectEqual(@as(usize, 2), default_reads);
    try std.testing.expectEqual(@as(usize, 2), body_reads);
}
