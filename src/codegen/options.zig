//! Public codegen option types.

const std = @import("std");
const types = @import("../bundler/domain/types.zig");

/// 모듈 출력 형식
pub const ModuleFormat = enum {
    esm, // ESM (import/export 그대로)
    cjs, // CommonJS (require/exports 변환)
};

/// 타겟 플랫폼 (import.meta polyfill 등에 사용)
pub const Platform = enum {
    browser,
    node,
    neutral,
    react_native,

    /// browser와 동일한 동작을 하는 플랫폼인지 (Node 빌트인 대체, browser 필드 등).
    pub fn isBrowserLike(self: Platform) bool {
        return self == .browser or self == .react_native;
    }
};

/// 들여쓰기 문자 (D044)
pub const IndentChar = enum {
    tab,
    space,
};

/// 번들러 linker가 생성하는 per-module 메타데이터.
/// codegen이 import 스킵 + 식별자 리네임에 사용.
pub const LinkingMetadata = @import("../bundler/domain/linking/linker.zig").LinkingMetadata;

pub const QuoteStyle = enum {
    double, // " (기본, esbuild/oxc/SWC 호환)
    single, // '
    preserve, // 원본 유지
};

/// JSX 런타임 모드. tsconfig "jsx" 필드 또는 CLI --jsx 옵션으로 결정.
pub const JsxRuntime = enum {
    /// React.createElement (또는 커스텀 factory). import 자동 주입 없음.
    classic,
    /// jsx/jsxs from "<importSource>/jsx-runtime". import 자동 주입.
    automatic,
    /// jsxDEV from "<importSource>/jsx-dev-runtime". source info 포함.
    automatic_dev,
    /// JSX 를 변환 없이 그대로 출력 (tsc `"jsx": "preserve"` 동등). TypeScript
    /// 어노테이션만 strip. downstream tool (`@vitejs/plugin-react` /
    /// `@preact/preset-vite` / `vite-plugin-solid` 등) 이 JSX 처리 담당하도록
    /// 위임할 때 사용 — vite/rollup plugin chain 안에서 ZNTC 가 먼저 처리해도
    /// JSX 가 raw 로 남아 후속 plugin 이 정상 변환 가능.
    preserve,

    /// CLI / NAPI string 입력을 enum 으로 변환. invalid 면 null — caller 가
    /// strict throw (NAPI) 또는 default fallback (CLI) 정책을 결정.
    /// tsconfig vocab (`react` / `react-jsx` / `react-jsxdev` / `react-native`)
    /// 은 받지 않음 — `tsconfig_merge.mapTsConfigJsxToRuntime` 가 처리.
    pub fn fromString(s: []const u8) ?JsxRuntime {
        if (std.mem.eql(u8, s, "classic")) return .classic;
        if (std.mem.eql(u8, s, "automatic")) return .automatic;
        if (std.mem.eql(u8, s, "automatic-dev")) return .automatic_dev;
        if (std.mem.eql(u8, s, "preserve")) return .preserve;
        return null;
    }
};

/// CJS wrapper `exports`/`module` 식별자 기본 이름. 옵션 default 와 PR-2
/// free-ref 가드의 "기본값이면 no-op(회귀 0)" 판정이 이 단일 소스를 공유 —
/// 리터럴 중복 시 default 변경이 회귀 0 불변식을 silent 로 깨므로 const 화.
pub const default_cjs_exports_name = "exports";
pub const default_cjs_module_name = "module";

/// `newline` 값: 래퍼 안에 놓일 코드의 줄바꿈.
pub const indented_newline = "\n\t";

pub const CodegenOptions = struct {
    compiler_statement_insertions: ?*const @import("compiler_statement_insertions.zig").Set = null,
    compiler_literal_overrides: ?*const std.AutoHashMapUnmanaged(u32, []const u8) = null,
    module_format: ModuleFormat = .esm,
    /// Emit source-module execution awaits inside the native generator shell.
    /// Source function execution boundaries suspend this projection locally.
    module_await_as_yield: bool = false,
    /// Set only after the native module root instantiation prologue was emitted.
    native_module_instantiation_prologue_emitted: bool = false,
    native_module_using: ?*const @import("native_module_using.zig").Context = null,
    native_module_import_projection: ?*const @import("native_module_import_projection.zig").Context = null,
    native_module_storage_projection: ?*const @import("native_module_storage_projection.zig").Context = null,
    /// Standalone runtime helpers, emitted after the program's hashbang and
    /// directive prologue. Writing them through codegen also advances mappings.
    program_preamble: []const u8 = "",
    /// 문자열 따옴표 스타일 (기본: 쌍따옴표, esbuild/oxc 호환)
    quote_style: QuoteStyle = .double,
    /// 들여쓰기 문자 (D044: Tab 기본)
    indent_char: IndentChar = .tab,
    /// Space일 때 들여쓰기 너비 (기본 2)
    indent_width: u8 = 2,
    /// 줄바꿈 문자 (D045: \n 기본, Windows는 \r\n). 래퍼 안에 놓일 코드는 `indented_newline` 을 쓴다:
    /// 만들어진 코드를 나중에 들여쓰면 템플릿 리터럴 안의 줄까지 밀려 값이 바뀐다.
    newline: []const u8 = "\n",
    /// 공백/줄바꿈/들여쓰기 최소화
    minify_whitespace: bool = false,
    /// Peephole 출력 최적화 - boolean literal을 `!0`/`!1`로 축약(#1552).
    /// `minify_whitespace`와 독립적으로 켤 수 있음(transformer의 AST fold와 별개).
    minify_syntax: bool = false,
    /// 소스맵 생성 활성화
    sourcemap: bool = false,
    /// #4243: identifier 위치의 `\u{...}` brace escape(ES2015)를 es5 호환 `\uXXXX`
    /// 로 다운레벨. unicode_brace_escape 미지원 타겟(es5)일 때 transform 이 set.
    /// codegen 이 모든 identifier/property/key emit funnel 에서 일괄 적용(소스/
    /// 합성/디스트럭처링/클래스필드 구분 없이 한 지점).
    lower_unicode_brace: bool = false,
    /// The target lacks arrow functions: a namespace/enum IIFE the codegen
    /// writes itself is a `function` expression (#4797).
    lower_arrow: bool = false,
    /// 소스맵 sourceRoot 필드
    source_root: []const u8 = "",
    /// 소스맵에 sourcesContent 포함 여부 (기본: true)
    sources_content: bool = true,
    /// 번들러 linker 메타데이터. 설정 시 import 스킵 + 식별자 리네임 적용.
    linking_metadata: ?*const LinkingMetadata = null,
    /// Transformed AST node -> source semantic symbol for standalone output.
    /// LinkingMetadata supplies this map in bundle/mangle paths.
    semantic_symbol_ids: []const ?u32 = &.{},
    /// Semantic rows and generated IIFE owner scopes used to resolve virtual
    /// TypeScript namespace/enum parameters by SymbolId.
    semantic_symbols: []const @import("../semantic/symbol.zig").Symbol = &.{},
    /// Transformer-selected output spellings keyed by the same SymbolId as
    /// `semantic_symbol_ids`. LinkingMetadata renames take precedence when
    /// present; this carries non-minified transforms such as ES5 block names
    /// through codegen without relying on each copied AST node's text.
    semantic_symbol_name_overrides: ?*const std.AutoHashMapUnmanaged(u32, []const u8) = null,
    /// Exact compiler-selected source binding aliases, independent of mangling.
    source_binding_aliases: ?*const std.AutoHashMapUnmanaged(u32, []const u8) = null,
    semantic_scope_maps: []const std.StringHashMapUnmanaged(usize) = &.{},
    generated_iife_scope_owner_map: ?*const std.AutoHashMapUnmanaged(u32, u32) = null,
    /// Fail closed when runtime TypeScript IIFEs are emitted without their
    /// generated parameter identities. Low-level codegen callers may retain
    /// the legacy text fallback by leaving this false.
    require_generated_iife_symbols: bool = false,
    /// Source nested namespace binding SID -> canonical shared member SID.
    namespace_declaration_owners: ?*const std.AutoHashMapUnmanaged(u32, u32) = null,
    /// Exact generated destructuring temp bindings that remain IIFE locals.
    destructuring_temp_bindings: ?*const std.AutoHashMapUnmanaged(u32, void) = null,
    /// __esm 래핑 모듈: CJS import 변환 시 const 대신 var 사용.
    /// ESM의 import는 hoisted이지만 CJS 변환 시 선언 위치에 출력되어 TDZ 발생.
    use_var_for_imports: bool = false,
    /// __esm 래핑 모듈: CJS export 출력 억제 (exports.x, module.exports).
    /// __esm 모듈의 export는 emitter의 __export()가 처리하므로 codegen에서 생성하면 안 됨.
    skip_cjs_exports: bool = false,
    /// JSON을 CJS require()로 소비할 때 synthetic named export declarations를 생략.
    /// default object는 `module.exports = {...}`로 유지한다.
    skip_cjs_named_export_decls: bool = false,
    /// CJS wrapper 본문의 `exports`/`module` 식별자 이름. `exports`/`module`
    /// 은 `__commonJS` wrapper 의 arrow 파라미터(`(exports,module)=>{...}`)라
    /// 순수 함수 지역 바인딩 — 호출자(`cb((mod={exports:{}}).exports,mod)`)
    /// 와 무관해 이름만 바꿔도 의미 불변. 기본값은 원본 그대로라 옵션 미주입
    /// 시 바이트 동일(회귀 0). emitter 가 wrapper 파라미터와 같은 값을 주입해
    /// codegen 합성 구문(`exports.x=`, `module.exports=`)과 본문 free 참조를
    /// 단일 소스로 동기화한다.
    cjs_exports_name: []const u8 = default_cjs_exports_name,
    cjs_module_name: []const u8 = default_cjs_module_name,
    /// 번들 모드에서 ESM이 아닐 때 import.meta -> {} 치환 (esbuild 호환)
    replace_import_meta: bool = false,
    /// Wrapped module bodies use CJS declaration stripping inside an ESM output.
    /// Keep metadata lexical to that output Module Record, including source functions.
    native_module_import_meta: bool = false,
    /// 타겟 플랫폼. import.meta polyfill 방식을 결정한다.
    /// - node: import.meta.url -> require("url").pathToFileURL(__filename).href,
    ///         import.meta.dirname -> __dirname, import.meta.filename -> __filename
    /// - browser/neutral: import.meta.url -> browser_worker_base, import.meta.dirname -> "", import.meta.filename -> ""
    platform: Platform = .browser,
    /// --keep-names: restore `.name` of renamed functions/classes (keep_names.zig).
    keep_names: bool = false,
    /// Producer-resolved spelling of the already selected standalone helper.
    /// Bundle/semantic-less callers retain their existing shared runtime ABI.
    keep_names_helper_name: ?[]const u8 = null,
    /// The target supports class static blocks (`static { __name(this, ..) }`).
    keep_names_static_block: bool = false,
    // JSX 옵션 제거: Transformer의 jsx_lowering이 JSX -> call_expression 변환을 담당.
    // JsxRuntime enum은 graph.zig/emitter.zig/transpile.zig에서 여전히 사용.
    /// __esm 호이스팅 모드: variable_declaration을 할당문으로 변환 (키워드 제거).
    /// emitter가 var 선언을 래퍼 밖에 별도 배치.
    esm_var_assign_only: bool = false,
    /// `var` declarations nested in the `__esm` factory's top-level blocks: the
    /// wrapper hoists them too, so they are written as assignments (#4749).
    esm_nested_var_decls: ?*const std.AutoHashMapUnmanaged(u32, void) = null,
    /// 번들러가 strict 모듈 코드를 `"use strict"` 없는 함수 안에 내보낼 때(iife/umd/amd
    /// scope hoisting, `__esm` 래퍼, dev HMR eval) 켠다. sloppy 실행에서는 Annex B 가 블록
    /// 함수 선언을 바깥 함수의 `var` 로 끌어올려 다른 모듈 바인딩을 덮는다. 블록 함수 선언을
    /// 블록 맨 위의 `let f = function(){}` 로 낮춰 소스(strict)의 블록 스코프 의미를 지킨다
    /// (esbuild 와 동일, #5454).
    lower_strict_block_functions: bool = false,
    /// The output says "use strict" for all of its code already, so the directives of helpers go.
    omit_strict_directives: bool = false,
    /// (#4587 target a) preserve-modules + CJS unwrapped 모듈: 재할당되는 export 바인딩이
    /// `exports.<name>` 로 rename 됐을 때(linking_metadata.renames 가 `"exports."` prefix),
    /// 그 선언(`let A = init`)을 `exports.A = init;` 할당으로 낮춘다(`let exports.A` = SyntaxError
    /// 회피). 이 flag 는 top-level 선언 emit 의 renames 조회를 흔한 ESM 경로에서 건너뛰게 하는
    /// cheap 게이트 — pm-cjs 아닌 경로엔 오버헤드 0.
    pm_cjs_storage: bool = false,
    /// Native PM CJS default-expression carrier keeps its lexical TDZ.
    pm_cjs_native_default: bool = false,
    pm_cjs_early_default_name: bool = false,
    /// circular 모듈 (cycle_group > 0) 의 top-level `const`/`let` 을 `var` 로 강등 (#2198).
    /// 같은 IIFE/scope 안에 hoisted IL 이 그대로 emit 되면 cycle 모듈끼리 정의 전 참조가
    /// 발생해 TDZ ReferenceError 가 throw됨 (esbuild 와 동일 패턴 - var 호이스팅으로
    /// `undefined` fallback). `var` 강등 후엔 ESM live binding 의미를 *대부분* 보존:
    /// cycle init 중 read 는 `undefined`, init 후 read 는 정상 값.
    force_var_for_cycle: bool = false,
    /// dev mode 에서 ESM 래퍼 없이 출력하는 모듈의 ID.
    dev_module_id: ?[]const u8 = null,
    /// What `import.meta.url` becomes in a dev bundle for the browser. Null otherwise.
    dev_url: ?[]const u8 = null,
    /// What `import.meta.hot` becomes, such as `__zntc_make_hot("main.js")`. Null outside dev mode.
    import_meta_hot: ?[]const u8 = null,
    /// Graph-selected lexical name for the HMR module registry.
    dev_hmr_modules_name: []const u8 = "__zntc_modules",
    /// require.context match 의 abs path -> module ID 변환 base.
    /// `__zntc_modules[<id>]` lookup 이 모듈 등록 ID 와 일치해야 하므로 emitter 가 동일
    /// `root_dir` 을 전달. null 이면 변환 없음 (legacy 절대 경로).
    require_context_module_id_root: ?[]const u8 = null,
    /// require.context match 의 init-call 참조 문자열 — import_records 와 같은 인덱스로
    /// [record_index][match_index]. emitter 가 linker 로 미리 계산해 전달
    /// (`(init_X(),__toCommonJS(exports_X))`). code_splitting / production 단일번들에서
    /// `__zntc_modules[id]`(dev HMR 전용) 대신 사용(issue #4039 + production require.context).
    /// 비어있으면(dev 단일번들) codegen 이 `__zntc_modules` fallback. element null = resolve 실패.
    require_context_init_refs: []const []const ?[]const u8 = &.{},
    /// 모듈의 import 레코드. codegen 이 require.context 호출을 여기서 찾아 직접 출력.
    import_records: []const types.ImportRecord = &.{},
    /// Metro x_facebook_sources function map emit 활성화.
    /// --platform=react-native 시 자동 활성화 (PR#3).
    sourcemap_function_map: bool = false,
    /// The variable with the address of an output that is not an ES module. Selected before module
    /// printers run, and null when no module needs it.
    browser_worker_base: ?[]const u8 = null,
    /// `new Worker(new URL("./worker.ts", import.meta.url))` 의 specifier->worker chunk filename
    /// 매핑 (per-module). emitNew 가 이 맵을 보고 매칭되면 filename + import.meta.url polyfill
    /// 로 직접 emit. bundler 가 모듈별로 sub-map 을 추출해 주입한다 (graph.worker_entries 에서
    /// 도출). null/empty 면 fast-exit - worker 가 없는 모듈에서 추가 비용 0.
    worker_map: ?*const std.StringHashMapUnmanaged([]const u8) = null,
    /// Debug 빌드 전용 내부 invariant. private syntax downlevel 대상인데 transformer 후
    /// raw private AST가 codegen까지 도달하면 사용자 입력 에러가 아니라 transformer 버그다.
    assert_no_raw_private_syntax: bool = false,
};

test {
    _ = @import("module_await_projection_test.zig");
}

test {
    _ = @import("native_module_using_test.zig");
}

test {
    _ = @import("native_module_import_meta_test.zig");
}

test {
    _ = @import("native_module_import_projection_test.zig");
}

test {
    _ = @import("native_module_default_test.zig");
}
