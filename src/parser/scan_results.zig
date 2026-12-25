//! Parser-local import/export scan types.
//!
//! 파서가 AST를 구축하면서 동시에 import/export 정보를 수집할 때 사용하는 타입.
//! bundler의 types.zig, binding_scanner.zig 타입과 유사하지만
//! bundler 의존성 없이 파서 단독으로 사용 가능하다.
//!
//! enable_scan=true일 때만 파서가 이 타입들을 사용하여 레코드/바인딩을 수집하고,
//! graph.zig에서 bundler 타입으로 변환한다.

const Span = @import("../lexer/token.zig").Span;

/// import 종류 — bundler types.ImportKind와 동일한 레이아웃.
pub const ImportKind = enum {
    static_import,
    dynamic_import,
    re_export,
    side_effect,
    require,
    worker,
    glob,
    require_context,
    css_url,
    css_import,
    asset_url,
};

/// require.context mode — bundler types.RequireContextMode와 1:1.
pub const RequireContextMode = enum {
    sync,
    eager,
    lazy,
    lazy_once,
};

/// Define entry — bundler/transformer 의 DefineEntry 와 동일 layout.
/// parser 가 bundler dep 없이 정적 평가에 사용. (#1579 Phase 2.6)
pub const DefineEntry = struct {
    /// 키: `process.env.NODE_ENV` 같은 식별자/멤버 체인 텍스트.
    key: []const u8,
    /// 치환 값: JS 표현식 문자열. 예: `"\"production\""` (JSON 인용 string),
    /// `"true"` (bool), `"42"` (number) 등. evaluator 가 형식별로 해석.
    value: []const u8,
};

/// 파서가 수집하는 import 레코드. bundler ImportRecord의 경량 버전.
/// 비-literal dynamic import() specifier 경고 메시지 (parser/scanner 공용).
pub const dynamic_import_non_literal_reason =
    "dynamic import() requires a string literal specifier; non-literal (variable/template/concatenated) specifiers are left as native runtime import() and not code-split";

/// The values of `with { type: "…" }` that decide how a file is read.
pub const ImportAttributeType = enum { text, bytes, json, css };

pub const ScanImportRecord = struct {
    /// Exact static module-source literal, captured when the record is created.
    source_node: @import("ast.zig").NodeIndex = .none,
    call_node: @import("ast.zig").NodeIndex = .none,
    /// 원본 import 경로 (따옴표 제거됨, 소스 코드 참조)
    specifier: []const u8,
    /// import 종류
    kind: ImportKind,
    /// 소스 문자열의 span (따옴표 포함)
    span: Span,
    /// worker: new URL(...) 전체 범위
    url_span: ?Span = null,
    /// worker: `new Worker(url, { type: 'module' })` — ESM 으로 방출한다 (#4603).
    worker_module: bool = false,
    /// import.meta.glob: eager 모드
    glob_eager: bool = false,
    /// import.meta.glob: named export 추출 (e.g., "setup")
    glob_import_name: ?[]const u8 = null,
    /// require.context: recursive 인자 (default true). #1579
    context_recursive: bool = true,
    /// require.context: filter regex 패턴 본문 (slashes 제외)
    context_filter: ?[]const u8 = null,
    /// require.context: filter regex flags
    context_filter_flags: ?[]const u8 = null,
    /// require.context: 매칭 mode (default sync)
    context_mode: RequireContextMode = .sync,
    /// require.context: invalid 인자 reason (graph 가 BundlerDiagnostic 으로 변환)
    context_invalid_reason: ?[]const u8 = null,
    /// dynamic import(): 비-literal specifier reason. graph resolve 가 warning
    /// 으로 변환, record 는 resolved=.none 유지 → native import() passthrough.
    dynamic_invalid_reason: ?[]const u8 = null,
    /// asset_url: `?query` / `#fragment` behind the file.
    url_suffix: []const u8 = "",
    /// `import()`: the second argument says nothing but attributes.
    has_attributes: bool = false,
    attribute_type: ?ImportAttributeType = null,
    /// `import defer` or `import.defer()`.
    is_deferred: bool = false,
};

/// import 바인딩 종류.
pub const ImportBindingKind = enum {
    default,
    named,
    namespace,
};

/// 파서가 수집하는 import 바인딩. bundler ImportBinding의 경량 버전.
pub const ScanImportBinding = struct {
    kind: ImportBindingKind,
    /// 이 모듈에서 사용하는 로컬 이름 (e.g. "bar" in `import { foo as bar }`)
    local_name: []const u8,
    /// 상대 모듈에서 export된 이름 (e.g. "foo", "default", "*")
    imported_name: []const u8,
    /// 로컬 바인딩의 소스 위치
    local_span: Span,
    /// Exact AST node that carries the analyzer SymbolId for this import binding.
    local_symbol_node_index: ?u32 = null,
    local_declaration_node_index: ?u32 = null,
    /// 어떤 import 문에서 왔는지 (scan_import_records 인덱스)
    import_record_index: u32,
};

/// export 바인딩 종류. bundler ExportBinding.Kind와 1:1 (intCast 대응 유지).
pub const ExportBindingKind = enum {
    local,
    re_export,
    re_export_star,
    re_export_namespace,
};

/// 파서가 수집하는 export 바인딩. bundler ExportBinding의 경량 버전.
pub const ScanExportBinding = struct {
    /// 외부에 노출되는 이름 (e.g. "x", "default", "b" in `export { a as b }`)
    exported_name: []const u8,
    /// 모듈 내부 이름 (e.g. "x", "a")
    local_name: []const u8,
    /// 소스 위치
    local_span: Span,
    /// Local exports carry the exact AST node whose analyzer SymbolId owns the
    /// exported value. Null for re-exports and synthetic default facades.
    local_symbol_node_index: ?u32 = null,
    /// Exact declaration/specifier which produced this public export carrier.
    source_export_node_index: ?u32 = null,
    source_declaration_node_index: ?u32 = null,
    source_specifier_node_index: ?u32 = null,
    /// Actual producer edge, not a public-name lookup. Rebuilt from restored ASTs.
    has_public_key_literal: bool = false,
    public_key_specifier_node_index: ?u32 = null,
    public_key_literal_node_index: ?u32 = null,
    /// export 종류
    kind: ExportBindingKind,
    /// re-export 시 소스 모듈의 scan_import_records 인덱스
    import_record_index: ?u32 = null,
    /// (#4587) 선언이 destructuring pattern 안인지 (bundler ExportBinding 로 전파).
    declared_via_pattern: bool = false,
    /// (#4587) declarator 초기값이 함수/화살표/클래스 표현식인지 (bundler ExportBinding 로 전파).
    init_is_fn_or_class: bool = false,
    /// `export default` AST node used to carry its analyzer facade SymbolId.
    default_export_node_index: ?u32 = null,
    /// Anonymous defaults need a generated `_default` facade binding.
    has_default_export_facade: bool = false,
};

/// CJS/ESM 감지 결과.
pub const ScanResult = struct {
    has_esm_syntax: bool = false,
    has_cjs_require: bool = false,
    has_module_exports: bool = false,
    has_exports_dot: bool = false,
    has_esmodule_marker: bool = false,
};
