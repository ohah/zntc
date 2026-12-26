//! ZNTC 에러 코드 레지스트리
//!
//! 모든 진단 메시지에 고유 코드를 부여한다.
//! 코드 형식: "ZNTC" + 4자리 숫자 (예: ZNTC0001)
//!
//! 번호 체계:
//!   0001-0099  타겟/호환성
//!   0100-0199  번들러: import/export/resolve
//!   0200-0299  번들러: 파일/로더
//!   0300-0399  파서: import/export
//!   0400-0499  파서: 선언/클래스
//!   0500-0599  파서: 바인딩/식별자/파라미터
//!   0600-0699  파서: 식/연산자
//!   0700-0799  파서: 문/제어 흐름
//!   0800-0899  파서: strict mode
//!   0900-0999  파서: 템플릿/JSX/TS/Flow
//!   1000-1099  시맨틱: 재선언/스코프
//!   1100-1199  시맨틱: private member
//!   1200-1299  시맨틱: export/label
//!   1300-1399  시맨틱: class/getter/setter/object
//!   1400-1499  codegen: RN view config 빌드
//!   1500-1599  트랜스포머: 기능 경고/다운레벨

/// 문서 사이트 에러 레퍼런스 base URL. Code.docsUrl이 여기에 코드를 붙여 전체 URL 생성.
const docs_url_base = "https://ohah.github.io/zntc/reference/errors/";

/// 에러 코드. 각 항목은 고유한 번호를 가진다.
pub const Code = enum(u16) {
    // ═══════════════════════════════════════════════════════
    // 0001-0099: 타겟/호환성
    // ═══════════════════════════════════════════════════════
    top_level_await_target = 1,
    /// Top-level await는 ESM 포맷 전용 — CJS/IIFE/UMD/AMD 에서는 런타임 동작 불가.
    /// bundler emitter 에서 non-ESM 포맷 + TLA 조합 감지 시 경고로 emit.
    tla_requires_esm_format = 2,
    /// Code splitting 은 dynamic import 활용한 multi-chunk 시나리오 — ESM 만 지원
    /// (cjs/iife/umd/amd 의 require/wrapper 시스템과 호환 X). esbuild/rollup 동일.
    splitting_requires_esm_format = 3,
    /// build / build_chunks 의 entry path 가 비어있거나 VFS 에 미등록.
    invalid_entry_path = 4,
    /// preserveModules 는 모듈별 individual ESM 파일 출력 — cjs/iife/umd/amd 의
    /// runtime require/wrapper 모델로는 직접 표현 불가. esbuild/rollup 동일.
    preserve_modules_requires_esm_format = 5,

    // ═══════════════════════════════════════════════════════
    // 0100-0199: 번들러 — import/export/resolve
    // ═══════════════════════════════════════════════════════
    unresolved_import = 100,
    missing_export = 101,
    circular_dependency = 102,
    resolve_error = 103,
    circular_reexport = 104,
    ambiguous_export = 105,
    output_exports_conflict = 106,
    require_async_module = 107,
    /// 직접 eval 이 원래 이름으로 읽을 수 있는 변수를 이름 충돌 때문에 바꿈 (warning).
    eval_reads_renamed_binding = 108,

    // ═══════════════════════════════════════════════════════
    // 0200-0299: 번들러 — 파일/로더
    // ═══════════════════════════════════════════════════════
    read_error = 200,
    json_parse_error = 201,
    no_loader = 202,
    require_context_invalid = 203,
    require_context_no_handler = 204,
    plugin_error = 205,
    import_meta_glob_invalid = 206,
    output_path_collision = 207,

    // ═══════════════════════════════════════════════════════
    // 0300-0399: 파서 — import/export
    // ═══════════════════════════════════════════════════════
    import_in_script = 300,
    import_not_top_level = 301,
    import_defer_requires_binding = 302,
    import_string_requires_as = 303,
    duplicate_import_attribute = 304,
    export_in_script = 305,
    export_not_top_level = 306,
    export_string_local_binding = 307,
    module_source_expected = 308,
    export_in_statement = 309,
    import_in_statement = 310,
    import_cannot_new = 311,
    import_meta_in_script = 312,
    import_meta_expected = 313,
    import_source_requires_args = 314,

    // ═══════════════════════════════════════════════════════
    // 0400-0499: 파서 — 선언/클래스
    // ═══════════════════════════════════════════════════════
    function_in_statement = 401,
    function_in_statement_strict = 402,
    generator_in_statement = 403,
    async_function_in_statement = 404,
    class_in_statement = 405,
    class_constructor_invalid = 406,
    class_member_hash_constructor = 407,
    class_field_constructor = 408,
    static_field_prototype = 409,
    static_method_prototype = 410,
    class_after_decorator = 411,
    class_or_export_after_decorator = 412,
    decorator_invalid_target = 415,
    labelled_function_in_loop = 413,
    lexical_in_statement = 414,

    // ═══════════════════════════════════════════════════════
    // 0500-0599: 파서 — 바인딩/식별자/파라미터
    // ═══════════════════════════════════════════════════════
    identifier_expected = 500,
    binding_pattern_expected = 501,
    escaped_reserved_word = 502,
    escaped_reserved_word_strict = 503,
    reserved_word_identifier = 504,
    reserved_word_identifier_strict = 505,
    keywords_escape = 506,
    let_in_lexical = 507,
    const_not_initialized = 508,
    async_identifier_for_of = 509,
    let_identifier_for_of = 510,
    single_var_for_in_of = 511,
    for_in_of_initializer = 512,
    rest_must_be_last = 513,
    rest_trailing_comma = 514,
    duplicate_parameter = 515,
    private_in_destructuring = 516,
    invalid_assignment_target = 517,
    assignment_eval_arguments_strict = 518,

    // ═══════════════════════════════════════════════════════
    // 0600-0699: 파서 — 식/연산자
    // ═══════════════════════════════════════════════════════
    expression_expected = 600,
    unary_exponentiation = 601,
    nullish_mix_logical = 602,
    private_outside_in = 603,
    private_rhs_in = 604,
    private_delete = 605,
    private_super_access = 606,
    super_outside_method = 620,
    super_call_outside_constructor = 621,
    super_in_optional_chain = 622,
    optional_chain_new = 623,
    tagged_template_optional = 607,
    property_key_expected = 608,
    property_colon_expected = 609,
    shorthand_initializer = 610,
    reserved_shorthand = 611,
    reserved_shorthand_strict = 612,
    yield_shorthand_generator = 613,
    await_shorthand_async = 614,
    private_object_key = 615,
    arguments_class_field = 616,
    arguments_class_static = 617,
    string_lone_surrogate = 618,
    new_target_outside_function = 619,

    // ═══════════════════════════════════════════════════════
    // 0700-0799: 파서 — 문/제어 흐름
    // ═══════════════════════════════════════════════════════
    return_outside_function = 700,
    break_outside = 701,
    continue_outside = 702,
    switch_duplicate_default = 703,
    case_default_expected = 704,
    catch_finally_expected = 705,
    throw_newline = 706,
    escaped_reserved_label = 707,
    escaped_reserved_label_strict = 708,
    reserved_label_strict = 709,

    // ═══════════════════════════════════════════════════════
    // 0800-0899: 파서 — strict mode
    // ═══════════════════════════════════════════════════════
    with_strict = 800,
    octal_literal_strict = 801,
    octal_escape_strict = 802,
    delete_identifier_strict = 803,
    use_strict_non_simple = 804,
    /// import 바인딩/namespace 멤버 변형(`marker = v`/`ns.x = v`/`delete ns.x`/`ns.x++`).
    /// ESM: import 바인딩은 read-only, namespace 객체는 sealed. 번들 단계 검출(esbuild/
    /// rolldown parity — 둘 다 bundle 시 에러, transform/transpile 은 통과).
    assign_to_import = 805,

    // ═══════════════════════════════════════════════════════
    // 0900-0999: 파서 — await/yield/템플릿/JSX/TS/Flow
    // ═══════════════════════════════════════════════════════
    await_identifier = 900,
    await_in_parameters = 901,
    await_in_static_initializer = 902,
    await_in_non_async_module = 903,
    await_in_arrow_params = 904,
    await_in_async_arrow_params = 905,
    yield_in_parameters = 906,
    yield_in_arrow_params = 907,
    template_invalid_escape = 908,
    template_continuation_expected = 909,
    jsx_tag_expected = 910,
    jsx_spread_expected = 911,
    ts_type_expected = 912,
    ts_mapped_type_in = 913,
    flow_opaque_type = 914,
    ts_index_sig_modifier = 915,
    ts_index_sig_optional = 916,
    yield_outside_generator = 917,
    ts_syntax_in_js = 918,
    ts_type_too_deeply_nested = 919,
    expr_too_deeply_nested = 920,

    // ═══════════════════════════════════════════════════════
    // 1000-1099: 시맨틱 — 재선언/스코프
    // ═══════════════════════════════════════════════════════
    identifier_redeclared = 1000,
    binding_strict_mode = 1001,

    // ═══════════════════════════════════════════════════════
    // 1100-1199: 시맨틱 — private member
    // ═══════════════════════════════════════════════════════
    private_redeclared = 1100,
    private_undeclared = 1101,

    // ═══════════════════════════════════════════════════════
    // 1200-1299: 시맨틱 — export/label
    // ═══════════════════════════════════════════════════════
    duplicate_export = 1200,
    export_not_defined = 1201,
    label_redeclared = 1202,
    continue_non_loop_label = 1203,
    undefined_label = 1204,

    // ═══════════════════════════════════════════════════════
    // 1300-1399: 시맨틱 — class/getter/setter/object
    // ═══════════════════════════════════════════════════════
    duplicate_constructor = 1300,
    proto_duplicate = 1301,
    getter_no_params = 1302,
    setter_one_param = 1303,

    // ═══════════════════════════════════════════════════════
    // 1400-1499: codegen — RN view config 빌드 (#2348)
    // ═══════════════════════════════════════════════════════
    /// type reference 가 같은 파일에 정의 안 됨 — 보통 cross-file import 상황.
    /// codegen plugin 이 fail-fast 후 JS fallback (`@react-native/codegen`) 으로 위임.
    codegen_unresolved_type_reference = 1400,
    /// codegen 이 인식 못 하는 prop type 형태 (array of object, complex generic 등).
    /// 향후 PR #3b-2 에서 확장.
    codegen_unsupported_prop_type = 1401,
    /// NativeProps declaration 이 object literal 도 wrapper 도 아님.
    codegen_invalid_native_props_body = 1402,
    /// 같은 schema 안에 같은 이름 component 가 2 개 이상 — `SchemaValidator.js` 동등.
    codegen_duplicate_component = 1403,
    /// 인헤리턴스 / intersection chain 깊이 한계 초과 (cycle 또는 이상 구조).
    codegen_inheritance_too_deep = 1404,

    // ═══════════════════════════════════════════════════════
    // 1500-1599: 트랜스포머 — 기능 경고/다운레벨
    // ═══════════════════════════════════════════════════════
    /// @jsx/@jsxFrag pragma 가 automatic JSX runtime 아래에서 무시됨 (warning).
    jsx_pragma_ignored = 1500,
    /// RegExp inline modifier group ((?i:...)) 가 타겟 미지원이라 그대로 emit (warning).
    regex_modifier_unsupported = 1501,
    /// dynamic scope 에서는 안전하게 낮출 수 없어 exponentiation 을 그대로 emit (warning).
    exponentiation_dynamic_scope = 1502,
    /// `with` 안의 lexical-capturing arrow 를 안전하게 낮출 수 없어 그대로 emit (warning).
    arrow_dynamic_scope = 1503,
    /// 동적 direct eval 인자가 lexical capture 별칭을 볼 수 있어 arrow 를 그대로 emit (warning).
    arrow_dynamic_eval = 1504,
    /// Class initializer lexical environment cannot be safely downleveled (error).
    static_initializer_dynamic_scope = 1505,
    /// A dynamic capture retains private syntax that the target requires to lower (error).
    arrow_private_dynamic_scope = 1506,
    /// An actual with environment intercepts generated accessor builtin bindings.
    object_accessor_with_scope = 1507,
    object_accessor_eval_scope = 1508,
    /// Direct eval observes a loop lexical environment requiring lowering.
    loop_dynamic_scope = 1509,
    generator_native_lexical_resume = 1510,
    generator_native_lexical_nesting = 1511,
    class_heritage_eval = 1512,
    /// strict 코드의 직접 eval 이 낮춘 화살표·async·generator 바깥의 `arguments` 를 읽을 수 없음 (warning).
    lowered_eval_arguments = 1513,

    /// 에러 코드를 "ZNTC0001" 형식의 문자열로 반환한다.
    pub fn format(self: Code) []const u8 {
        @setEvalBranchQuota(100_000);
        return switch (self) {
            inline else => |v| comptime std.fmt.comptimePrint("ZNTC{d:0>4}", .{@backingInt(v)}),
        };
    }

    /// The code of an error that ended a build or a transform before it had diagnostics.
    pub fn ofFailure(err: anyerror) ?Code {
        return switch (err) {
            error.StaticInitializerDynamicScope => .static_initializer_dynamic_scope,
            error.ArrowPrivateDynamicScope => .arrow_private_dynamic_scope,
            error.LoopDynamicScope => .loop_dynamic_scope,
            error.GeneratorNativeLexicalResume => .generator_native_lexical_resume,
            error.GeneratorNativeLexicalNesting => .generator_native_lexical_nesting,
            error.ClassHeritageEval => .class_heritage_eval,
            error.OutputExportsConflict => .output_exports_conflict,
            error.CodeSplittingRequiresESM => .splitting_requires_esm_format,
            error.PreserveModulesRequiresESM => .preserve_modules_requires_esm_format,
            error.InvalidEntryModule, error.InvalidPath => .invalid_entry_path,
            error.ModuleNotFound => .unresolved_import,
            error.JsonParseError => .json_parse_error,
            else => null,
        };
    }

    /// 이 코드에 해당하는 문서 URL. comptime const 반환, 할당 없음.
    /// 문서 사이트 라우트는 소문자 `zntc` 폴더를 사용 (사이트 빌더가 소문자 slug).
    pub fn docsUrl(self: Code) []const u8 {
        @setEvalBranchQuota(100_000);
        return switch (self) {
            inline else => |v| comptime std.fmt.comptimePrint(docs_url_base ++ "zntc{d:0>4}/", .{@backingInt(v)}),
        };
    }

    /// 에러 수정 힌트. 없으면 null.
    /// comptime const 문자열만 반환 — 할당 없음. 렌더러가 "help: ..." 로 출력.
    pub fn help(self: Code) ?[]const u8 {
        return switch (self) {
            // 시맨틱 재선언/참조 (PR 2/2.5/3에서 커버한 에러들)
            .identifier_redeclared => "Use a different identifier, or change 'let'/'const' to 'var' if redeclaration is intended.",
            .private_redeclared => "Private field names must be unique within a class. Rename one of the declarations.",
            .private_undeclared => "Private fields must be declared in an enclosing class body before being referenced.",
            .duplicate_export => "Rename one of the exports, or use a single 'export { x as a, y as b }' form.",
            .export_not_defined => "Ensure the exported name is declared in module scope before the export statement.",
            .label_redeclared => "Label names must be unique within the enclosing function. Rename the inner label.",
            .undefined_label => "The 'break'/'continue' label must match a label declared in an enclosing statement.",
            .continue_non_loop_label => "'continue' requires the target label to be attached to a loop (for/while/do).",
            .duplicate_constructor => "Merge the constructor bodies into a single 'constructor()' method.",
            .duplicate_parameter => "Parameter names must be unique in strict mode and within destructuring patterns.",
            .switch_duplicate_default => "A 'switch' can have at most one 'default' case — remove the duplicate.",
            // 타겟
            .top_level_await_target => "Set --target=es2022 or later, or wrap the code in an 'async' function.",
            .tla_requires_esm_format => "Use --format=esm, or wrap the top-level await in an async IIFE.",
            .splitting_requires_esm_format => "Use --format=esm, or disable codeSplitting.",
            .preserve_modules_requires_esm_format => "Use --format=esm, or disable preserveModules.",
            .invalid_entry_path => "Provide a non-empty entry path that exists in the VFS / file system.",
            // 번들러
            .unresolved_import => "Check the import path spelling and confirm the file exists.",
            .missing_export => "Verify the exported name. Use 'export * from' or named re-exports if needed.",
            // codegen (#2348)
            .codegen_unresolved_type_reference => "Define the referenced type in the same file, or codegen will fall back to @react-native/codegen.",
            .codegen_unsupported_prop_type => "Use a primitive (boolean/string/number), reserved type (ColorValue/PointValue/...), or function type for events. Complex shapes (nested objects, generic arrays) are not yet supported.",
            .codegen_invalid_native_props_body => "NativeProps must be a `type X = { ... }` or `type X = $ReadOnly<{ ... }>` declaration referencing an object literal.",
            .codegen_duplicate_component => "Each component name in a NativeComponent spec must be unique within the schema.",
            .codegen_inheritance_too_deep => "Inheritance / intersection chain exceeds depth limit. Check for cycles (interface A extends B; interface B extends A) or flatten the hierarchy.",
            else => null,
        };
    }

    /// Recoverable validation 에러인지 판정.
    /// true면 AST 구조는 정상이고 런타임(V8/Hermes 등)도 실행하므로, 번들러는
    /// 모듈을 스킵하지 말고 계속 진행해야 한다 (esbuild/rollup 동일 정책).
    ///
    /// 예: `"use strict"` + non-simple params는 ECMAScript 14.1.2상 SyntaxError
    /// 이지만 모든 실제 엔진에서 실행됨 — webpack UMD 번들에 흔히 존재 (#1291).
    pub fn isRecoverable(self: Code) bool {
        return switch (self) {
            .use_strict_non_simple => true,
            else => false,
        };
    }

    /// 이 에러 코드의 기본 메시지를 반환한다.
    pub fn message(self: Code) []const u8 {
        return switch (self) {
            // 타겟
            .top_level_await_target => "Top-level await is not available in the configured target environment",
            .tla_requires_esm_format => "Top-level await requires ESM output format",
            .splitting_requires_esm_format => "Code splitting requires ESM output format",
            .preserve_modules_requires_esm_format => "preserveModules requires ESM output format",
            .invalid_entry_path => "Entry path is empty or not found",
            // 번들러
            .unresolved_import => "Could not resolve import",
            .missing_export => "Export not found in module",
            .circular_dependency => "Circular dependency detected",
            .resolve_error => "Module resolution failed",
            .circular_reexport => "Re-export references the module itself (self-cycle)",
            .ambiguous_export => "Ambiguous import: a name is exported by multiple modules via 'export *'",
            .output_exports_conflict => "Output exports conflict with the selected module format",
            .require_async_module => "require() cannot be used on a module graph with top-level await",
            .eval_reads_renamed_binding => "Direct eval may not find a top-level name or an import that the bundle renames or drops",
            .read_error => "Failed to read file",
            .json_parse_error => "Failed to parse JSON",
            .no_loader => "No loader is configured for this file type",
            .require_context_invalid => "Invalid require.context() call",
            .require_context_no_handler => "require.context() requires a configured handler",
            .plugin_error => "Bundler plugin error",
            .import_meta_glob_invalid => "Invalid import.meta.glob() call",
            .output_path_collision => "More than one output file has the same name",
            // 파서: import/export
            .import_in_script => "'import' declaration is only allowed in module code",
            .import_not_top_level => "'import' declaration must be at the top level",
            .import_defer_requires_binding => "'import defer/source' requires a binding",
            .import_string_requires_as => "String literal in import specifier requires 'as' binding",
            .duplicate_import_attribute => "Duplicate import attribute key",
            .export_in_script => "'export' declaration is only allowed in module code",
            .export_not_top_level => "'export' declaration must be at the top level",
            .export_string_local_binding => "String literal cannot be used as local binding in export",
            .module_source_expected => "Module source string expected",
            .export_in_statement => "'export' is not allowed in statement position",
            .import_in_statement => "'import' is not allowed in statement position",
            .import_cannot_new => "'import' cannot be used with 'new'",
            .import_meta_in_script => "'import.meta' is only allowed in module code",
            .import_meta_expected => "Expected 'import.meta', 'import.source', or 'import.defer'",
            .import_source_requires_args => "'import.source'/'import.defer' requires arguments",
            // 파서: 선언/클래스
            .function_in_statement => "Function declaration is not allowed in statement position",
            .function_in_statement_strict => "Function declaration is not allowed in statement position in strict mode",
            .generator_in_statement => "Generator declaration is not allowed in statement position",
            .async_function_in_statement => "Async function declaration is not allowed in statement position",
            .class_in_statement => "Class declaration is not allowed in statement position",
            .class_constructor_invalid => "Class constructor cannot be a getter, setter, generator, or async",
            .class_member_hash_constructor => "Class member cannot be named '#constructor'",
            .class_field_constructor => "Class field cannot be named 'constructor'",
            .static_field_prototype => "Static class field cannot be named 'prototype'",
            .static_method_prototype => "Static class method cannot be named 'prototype'",
            .class_after_decorator => "Class expected after decorator",
            .class_or_export_after_decorator => "Class or export expected after decorator",
            .decorator_invalid_target => "Decorators are not valid on class static blocks",
            .labelled_function_in_loop => "Labelled function declaration is not allowed in loop body",
            .lexical_in_statement => "Lexical declaration is not allowed in statement position",
            // 파서: 바인딩/식별자/파라미터
            .identifier_expected => "Identifier expected",
            .binding_pattern_expected => "Binding pattern expected",
            .escaped_reserved_word => "Escaped reserved word cannot be used as identifier",
            .escaped_reserved_word_strict => "Escaped reserved word cannot be used as identifier in strict mode",
            .reserved_word_identifier => "Reserved word cannot be used as identifier",
            .reserved_word_identifier_strict => "Reserved word in strict mode cannot be used as identifier",
            .keywords_escape => "Keywords cannot contain escape characters",
            .let_in_lexical => "'let' is not allowed as variable name in lexical declaration",
            .const_not_initialized => "Const declarations must be initialized",
            .async_identifier_for_of => "'async' is not allowed as identifier in for-of left-hand side",
            .let_identifier_for_of => "'let' is not allowed as identifier in for-of left-hand side",
            .single_var_for_in_of => "Only a single variable declaration is allowed in a for-in/for-of statement",
            .for_in_of_initializer => "For-in/for-of loop variable declaration may not have an initializer",
            .rest_must_be_last => "Rest element must be last element",
            .rest_trailing_comma => "Rest element may not have a trailing comma",
            .duplicate_parameter => "Duplicate parameter name",
            .private_in_destructuring => "Private name is not allowed in destructuring pattern",
            .invalid_assignment_target => "Invalid assignment target",
            .assignment_eval_arguments_strict => "Assignment to 'eval' or 'arguments' is not allowed in strict mode",
            // 파서: 식/연산자
            .expression_expected => "Expression expected",
            .unary_exponentiation => "Unary expression cannot be the left operand of '**'",
            .nullish_mix_logical => "Cannot mix '??' with '&&' or '||' without parentheses",
            .private_outside_in => "Private name is not valid outside of 'in' expression",
            .private_rhs_in => "Private name is not valid as right-hand side of 'in' expression",
            .private_delete => "Private fields cannot be deleted",
            .private_super_access => "Private field access on super is not allowed",
            .super_outside_method => "'super' is not allowed outside of a method",
            .super_call_outside_constructor => "'super()' is only allowed in a class constructor",
            .super_in_optional_chain => "'super' cannot be used as the base of an optional chain",
            .optional_chain_new => "Invalid optional chain in 'new' expression",
            .tagged_template_optional => "Tagged template cannot be used in optional chain",
            .property_key_expected => "Property key expected",
            .property_colon_expected => "Expected ':' after property key",
            .shorthand_initializer => "Invalid shorthand property initializer",
            .reserved_shorthand => "Reserved word cannot be used as shorthand property",
            .reserved_shorthand_strict => "Reserved word in strict mode cannot be used as shorthand property",
            .yield_shorthand_generator => "'yield' cannot be used as shorthand property in generator",
            .await_shorthand_async => "'await' cannot be used as shorthand property in async/module",
            .private_object_key => "Private identifier is not allowed as object property key",
            .arguments_class_field => "'arguments' is not allowed in class field initializer",
            .arguments_class_static => "'arguments' is not allowed in class static initializer",
            .string_lone_surrogate => "String literal contains lone surrogate",
            .new_target_outside_function => "'new.target' is not allowed outside of functions",
            // 파서: 문/제어 흐름
            .return_outside_function => "'return' outside of function",
            .break_outside => "'break' outside of loop or switch",
            .continue_outside => "'continue' outside of loop",
            .switch_duplicate_default => "Only one default clause is allowed in a switch statement",
            .case_default_expected => "Case or default expected",
            .catch_finally_expected => "Catch or finally expected",
            .throw_newline => "No line break is allowed after 'throw'",
            .escaped_reserved_label => "Escaped reserved word cannot be used as label",
            .escaped_reserved_label_strict => "Escaped reserved word cannot be used as label in strict mode",
            .reserved_label_strict => "Reserved word in strict mode cannot be used as label",
            // 파서: strict mode
            .with_strict => "'with' is not allowed in strict mode",
            .octal_literal_strict => "Octal literals are not allowed in strict mode",
            .octal_escape_strict => "Octal escape sequences are not allowed in strict mode",
            .delete_identifier_strict => "Deleting an identifier is not allowed in strict mode",
            .assign_to_import => "Cannot assign to or delete an imported binding",
            .use_strict_non_simple => "\"use strict\" not allowed in function with non-simple parameters",
            // 파서: await/yield/템플릿/JSX/TS/Flow
            .await_identifier => "'await' cannot be used as identifier in this context",
            .await_in_parameters => "'await' expression is not allowed in formal parameters",
            .await_in_static_initializer => "'await' is not allowed in class static initializer",
            .await_in_non_async_module => "'await' is not allowed in non-async function in module code",
            .await_in_arrow_params => "'await' is not allowed in arrow function parameters",
            .await_in_async_arrow_params => "'await' is not allowed in async arrow function parameters",
            .yield_in_parameters => "'yield' expression is not allowed in formal parameters",
            .yield_in_arrow_params => "'yield' is not allowed in arrow function parameters",
            .yield_outside_generator => "'yield' is not allowed outside generator function",
            .template_invalid_escape => "Invalid escape sequence in template literal",
            .template_continuation_expected => "Expected template continuation",
            .jsx_tag_expected => "JSX tag name expected",
            .jsx_spread_expected => "Spread expected",
            .ts_type_expected => "Type expected",
            .ts_mapped_type_in => "Expected 'in' in mapped type",
            .flow_opaque_type => "Expected 'type' after 'opaque'",
            .ts_index_sig_modifier => "Modifiers cannot appear on index signature parameters",
            .ts_index_sig_optional => "An index signature parameter cannot have a question mark",
            .ts_syntax_in_js => "TypeScript syntax is not allowed in JavaScript source",
            .ts_type_too_deeply_nested => "Type is nested too deeply",
            .expr_too_deeply_nested => "Expression is nested too deeply",
            // 시맨틱: 재선언
            .identifier_redeclared => "Identifier has already been declared",
            .binding_strict_mode => "Cannot be used as a binding identifier in strict mode",
            // 시맨틱: private member
            .private_redeclared => "Private field has already been declared",
            .private_undeclared => "Private field must be declared in an enclosing class",
            // 시맨틱: export/label
            .duplicate_export => "Duplicate export name",
            .export_not_defined => "Export is not defined",
            .label_redeclared => "Label has already been declared",
            .continue_non_loop_label => "Cannot continue to non-loop label",
            .undefined_label => "Undefined label",
            // 시맨틱: class/getter/setter/object
            .duplicate_constructor => "A class may only have one constructor",
            .proto_duplicate => "Property name __proto__ appears more than once in object literal",
            .getter_no_params => "Getter must not have any formal parameters",
            .setter_one_param => "Setter must have exactly one formal parameter",
            // codegen (#2348)
            .codegen_unresolved_type_reference => "Type reference is not defined in the same file",
            .codegen_unsupported_prop_type => "Prop type is not supported by codegen",
            .codegen_invalid_native_props_body => "NativeProps body is not an object literal or known wrapper",
            .codegen_duplicate_component => "Duplicate component name in schema",
            .codegen_inheritance_too_deep => "Inheritance / intersection chain exceeds depth limit",
            // 트랜스포머
            .generator_native_lexical_resume => "State-machine lowering cannot preserve this retained class lexical environment in its generated callback",
            .generator_native_lexical_nesting => "State-machine lowering cannot merge distinct source lexical cells into generated callback storage",
            .jsx_pragma_ignored => "@jsx / @jsxFrag pragma ignored under the automatic JSX runtime",
            .regex_modifier_unsupported => "Regular expression inline modifier group is an ES2025 feature not supported by the target",
            .exponentiation_dynamic_scope => "Exponentiation is preserved because a dynamic scope makes Math downleveling unsafe",
            .object_accessor_eval_scope => "Computed accessor object is retained because opaque eval can intercept generated bindings; the configured target may not support retained syntax",
            .object_accessor_with_scope => "Computed accessor object is retained in its with environment; the configured target may not support retained syntax",
            .arrow_dynamic_scope => "Arrow or containing class/object literal is preserved because a dynamic scope makes lexical capture downleveling unsafe; the target may not support syntax retained inside it",
            .static_initializer_dynamic_scope => "Class initializer or extracted private method cannot preserve its dynamic class lexical environment",
            .loop_dynamic_scope => "Direct eval observes a loop lexical environment that cannot be lowered safely",
            .class_heritage_eval => "Class heritage direct eval cannot preserve strictness in a sloppy lowered evaluation context",
            .lowered_eval_arguments => "Direct eval in strict code cannot read the arguments of the function around a lowered arrow, async function or generator",
            .arrow_private_dynamic_scope => "Retained dynamic capture contains private class syntax that requires lowering for the configured target",
            .arrow_dynamic_eval => "Arrow is preserved because a dynamic direct eval can observe generated lexical capture bindings; the target may not support retained arrow syntax",
        };
    }
};

const std = @import("std");

// ─── 테스트 ───

test "Code.format: ZNTC0001" {
    try std.testing.expectEqualStrings("ZNTC0001", Code.top_level_await_target.format());
}

test "Code.format: ZNTC0100" {
    try std.testing.expectEqualStrings("ZNTC0100", Code.unresolved_import.format());
}

test "Code.format: ZNTC0300" {
    try std.testing.expectEqualStrings("ZNTC0300", Code.import_in_script.format());
}

test "Code.format: ZNTC1000" {
    try std.testing.expectEqualStrings("ZNTC1000", Code.identifier_redeclared.format());
}

test "Code.message: returns non-empty for all codes" {
    const fields = @typeInfo(Code).@"enum".field_values;
    inline for (fields) |value| {
        const code: Code = @fromBackingInt(@intCast(value));
        try std.testing.expect(code.message().len > 0);
    }
}
