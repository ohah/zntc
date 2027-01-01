//! ZNTC AST Node Definitions
//!
//! ECMAScript / TypeScript / JSX AST 노드를 정의한다.
//! oxc/SWC를 참고하여 ~200개 세분화 노드 (D037).
//!
//! 설계 원칙:
//! - 고정 24바이트 노드 (Bun 참고, D037)
//! - 인덱스 기반 참조 (포인터 대신, D004)
//! - 카테고리별 파일 분리 (js, ts, jsx, literal)
//!
//! 참고:
//! - references/oxc/crates/oxc_ast/src/ast/
//! - references/swc/crates/swc_ecma_ast/src/

const std = @import("std");
const Span = @import("../lexer/token.zig").Span;
const string_escape = @import("../string_escape.zig");

// ============================================================
// 인덱스 타입 — 포인터 대신 u32 인덱스로 노드를 참조 (D004)
// ============================================================

/// AST 노드 인덱스. 노드 배열의 위치를 가리킨다.
pub const NodeIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn isNone(self: NodeIndex) bool {
        return self == .none;
    }
};

/// 노드 인덱스 리스트 (가변 길이 자식을 표현).
/// extra_data 배열에서 시작 위치와 길이로 참조.
/// extern struct: Data extern union의 필드로 사용하기 위해 C ABI 호환.
pub const NodeList = extern struct {
    start: u32,
    len: u32,
};

/// 문자열 참조. 소스 코드의 byte offset 범위를 가리킨다.
/// 별도 문자열 테이블 없이 소스를 직접 참조 (zero-copy).
pub const StringRef = Span;

// ============================================================
// 최상위 노드 — 24바이트 고정 크기 (D037)
// ============================================================

/// AST 노드. 모든 노드가 이 구조체로 표현된다.
/// 24바이트 고정 크기 — 캐시 라인(64B)에 2.6개 들어감.
///
/// 작은 데이터는 `data` union에 인라인,
/// 큰 데이터는 extra_data 배열의 인덱스로 참조.
pub const Node = struct {
    /// 노드 종류 (2바이트)
    tag: Tag,

    /// 소스 위치 (8바이트)
    span: Span,

    /// 노드별 데이터 (union, Tag에 의해 어떤 variant인지 결정)
    /// 작은 데이터는 인라인, 큰 데이터는 extra_data 인덱스
    data: Data,

    comptime {
        // 24바이트 고정 크기 검증
        std.debug.assert(@sizeOf(Node) == 24);
    }

    /// 노드 종류. ~200개. u16으로 표현 (256 초과 가능).
    pub const Tag = enum(u16) {
        // ==============================================================
        // Special
        // ==============================================================
        invalid = 0,
        /// 배열 패턴/리터럴의 빈 슬롯 ([, , x] 의 빈 부분)
        elision,

        // ==============================================================
        // Program
        // ==============================================================
        program,

        // ==============================================================
        // Literals (7개)
        // ==============================================================
        boolean_literal,
        null_literal,
        numeric_literal,
        string_literal,
        bigint_literal,
        regexp_literal,
        template_literal,

        // ==============================================================
        // Expressions
        // ==============================================================
        this_expression,
        identifier_reference,
        private_identifier,
        array_expression,
        object_expression,
        function_expression,
        arrow_function_expression,
        class_expression,
        // 단항
        unary_expression,
        update_expression,
        await_expression,
        yield_expression,
        // 이항
        binary_expression,
        logical_expression,
        // 멤버 접근
        computed_member_expression,
        static_member_expression,
        private_field_expression,
        // 호출
        call_expression,
        new_expression,
        import_expression,
        // 기타 표현식
        conditional_expression,
        assignment_expression,
        sequence_expression,
        spread_element,
        parenthesized_expression,
        chain_expression,
        tagged_template_expression,
        meta_property,
        super_expression,
        template_element,

        // ==============================================================
        // Statements
        // ==============================================================
        block_statement,
        empty_statement,
        expression_statement,
        if_statement,
        switch_statement,
        switch_case,
        while_statement,
        do_while_statement,
        for_statement,
        for_in_statement,
        for_of_statement,
        /// for await (x of iter) {} — for_of_statement와 동일한 데이터 레이아웃
        for_await_of_statement,
        break_statement,
        continue_statement,
        return_statement,
        throw_statement,
        try_statement,
        catch_clause,
        with_statement,
        labeled_statement,
        debugger_statement,
        directive,
        hashbang,

        // ==============================================================
        // Declarations
        // ==============================================================
        variable_declaration,
        variable_declarator,
        function_declaration,
        class_declaration,
        import_declaration,
        import_specifier,
        import_default_specifier,
        import_namespace_specifier,
        import_attribute,
        export_named_declaration,
        export_default_declaration,
        export_all_declaration,
        export_specifier,

        // ==============================================================
        // Functions / Classes
        // ==============================================================
        function,
        formal_parameters,
        formal_parameter,
        rest_element,
        function_body,
        class_body,
        method_definition,
        property_definition,
        static_block,
        accessor_property,
        decorator,

        // ==============================================================
        // Patterns
        // ==============================================================
        binding_identifier,
        array_pattern,
        object_pattern,
        assignment_pattern,
        binding_property,
        binding_rest_element,
        array_assignment_target,
        object_assignment_target,
        assignment_target_with_default,
        /// destructuring LHS에서 identifier_reference를 대체.
        /// 예: `[x] = arr` → x가 assignment_target_identifier로 변환.
        /// data: string_ref (identifier의 소스 위치)
        assignment_target_identifier,
        /// destructuring LHS에서 shorthand property를 대체.
        /// 예: `{x} = obj` → x가 assignment_target_property_identifier로 변환.
        /// data: binary (left=key, right=value, shorthand)
        assignment_target_property_identifier,
        /// destructuring LHS에서 long-form property를 대체.
        /// 예: `{x: y} = obj` → assignment_target_property_property로 변환.
        /// data: binary (left=key, right=value)
        assignment_target_property_property,
        /// destructuring LHS에서 spread_element을 대체.
        /// 예: `[...x] = arr` → ...x가 assignment_target_rest로 변환.
        /// data: unary (operand = target)
        assignment_target_rest,

        // ==============================================================
        // Object Properties
        // ==============================================================
        object_property,
        computed_property_key,

        // ==============================================================
        // JSX
        // ==============================================================
        jsx_element,
        jsx_opening_element,
        jsx_closing_element,
        jsx_fragment,
        jsx_opening_fragment,
        jsx_closing_fragment,
        jsx_attribute,
        jsx_spread_attribute,
        jsx_expression_container,
        jsx_empty_expression,
        jsx_text,
        jsx_namespaced_name,
        jsx_member_expression,
        jsx_identifier,
        jsx_spread_child,

        // ==============================================================
        // TypeScript Types
        // ==============================================================
        ts_any_keyword,
        ts_string_keyword,
        ts_boolean_keyword,
        ts_number_keyword,
        ts_never_keyword,
        ts_unknown_keyword,
        ts_null_keyword,
        ts_undefined_keyword,
        ts_void_keyword,
        ts_symbol_keyword,
        ts_object_keyword,
        ts_bigint_keyword,
        ts_this_type,
        ts_intrinsic_keyword,
        ts_type_reference,
        ts_qualified_name,
        ts_array_type,
        ts_tuple_type,
        ts_named_tuple_member,
        ts_union_type,
        ts_intersection_type,
        ts_conditional_type,
        ts_type_operator,
        ts_optional_type,
        ts_rest_type,
        ts_indexed_access_type,
        ts_type_literal,
        ts_function_type,
        ts_constructor_type,
        ts_mapped_type,
        ts_template_literal_type,
        ts_infer_type,
        ts_parenthesized_type,
        ts_import_type,
        ts_type_query,
        ts_literal_type,
        ts_type_predicate,

        // ==============================================================
        // TypeScript Declarations
        // ==============================================================
        ts_type_alias_declaration,
        ts_interface_declaration,
        ts_interface_body,
        ts_property_signature,
        ts_method_signature,
        ts_call_signature,
        ts_construct_signature,
        ts_index_signature,
        ts_getter_signature,
        ts_setter_signature,
        ts_enum_declaration,
        ts_enum_body,
        ts_enum_member,
        ts_module_declaration,
        // 미emit. parseNamespaceBlock 이 .block_statement 로 emit — 일반 block visitor /
        // dead-code 분석을 special case 없이 재사용. tsc/swc/oxc 는 별도 노드, esbuild/Bun 도
        // 분리 안 하고 stmt list 직접 보유. 영구 dead 후보지만 enum parity 위해 유지.
        ts_module_block,
        ts_import_equals_declaration,
        // 미emit. import-equals 의 require("x") 는 일반 .call_expression 으로 파싱되고
        // expression.zig:888 inline scan 이 CJS import record 등록. tsc/swc/oxc 는 별도
        // wrapper 노드, esbuild/Bun 은 SLocal flag 패턴. 영구 dead 후보지만 enum parity 위해 유지.
        ts_external_module_reference,
        // emit 됨 (module.zig). transformer 가 `module.exports = expr;` 로 lowering
        // (rolldown/oxc/esbuild/swc 동일 패턴). data.unary.operand = rhs expression.
        ts_export_assignment,
        // 미emit. module.zig:860 가 NodeIndex.none 으로 strip 중. `export as namespace X;`
        // 는 UMD global 선언 — 순수 declarative, runtime emission 없음. 모든 번들러가 strip
        // (esbuild 는 STypeScriptShared no-op 노드로 보존). 영구 dead 후보지만 유지.
        ts_namespace_export_declaration,
        ts_type_parameter,
        ts_type_parameter_declaration,
        ts_type_parameter_instantiation,
        ts_this_parameter,
        ts_class_implements,

        // ==============================================================
        // Flow Types
        // ==============================================================
        flow_any_keyword,
        flow_string_keyword,
        flow_boolean_keyword,
        flow_number_keyword,
        flow_never_keyword,
        flow_null_keyword,
        flow_void_keyword,
        flow_symbol_keyword,
        flow_bigint_keyword,
        flow_this_type,
        /// mixed — Flow의 unknown에 해당하는 top type
        flow_mixed_keyword,
        /// empty — Flow의 never에 해당하는 bottom type
        flow_empty_keyword,
        flow_type_reference,
        flow_qualified_name,
        flow_array_type,
        flow_tuple_type,
        flow_union_type,
        flow_intersection_type,
        flow_function_type,
        flow_parenthesized_type,
        flow_literal_type,
        flow_type_query,
        /// ?Type — Flow nullable type (TS에 없는 전용 구문)
        flow_nullable_type,
        flow_type_parameter,
        flow_type_parameter_declaration,
        flow_type_parameter_instantiation,
        flow_this_parameter,
        /// type Foo = Type — Flow type alias
        flow_type_alias_declaration,
        /// opaque type Foo = Type — Flow opaque type (supertype constraint 포함 가능)
        flow_opaque_type,
        /// interface Foo extends Bar { ... } — Flow interface declaration
        flow_interface_declaration,
        /// enum Status { ... } / enum Status of string { ... } — Flow enum declaration.
        /// extra = [name, members_start, members_len, base_type] — base_type 는 FlowEnumBaseType.
        flow_enum_declaration,
        /// enum 의 단일 member — `Name = init` 또는 `Name`. data.binary = { left=key, right=init }.
        flow_enum_member,
        /// expr as Type — Flow type cast expression
        flow_as_expression,
        /// (expr: Type) — Flow TypeCast expression
        flow_type_cast_expression,
        /// `{ key: Type }` — Flow inexact object type. data = .list (members).
        /// 각 멤버는 `flow_property_signature` (지원되지 않는 멤버는 skip).
        /// `parseObjectType` 가 생성. PR #2348 § 4 (codegen) 가 멤버를 읽어 schema 빌드.
        flow_object_type,
        /// {| key: Type |} — Flow exact object type. data = .list (members).
        flow_exact_object_type,
        /// Flow object type 의 단일 property — `[+|-]?key[?]: Type`.
        /// extra = [key, type_ann, flags] (TS 의 `ts_property_signature` 와 동일 layout).
        /// flags 는 `parser/ts.zig` 의 `PropertySignatureFlags` 사용 — Flow 의 `+key`
        /// (covariant) 는 `flags.readonly = true` 로 매핑. `-key` (contravariant) 는
        /// 현재 별도 비트 없음 (codegen 미사용, drop).
        flow_property_signature,
        /// Flow object type 의 spread element — `...Type`. data = .binary (left=type ref).
        /// `Type.Object.SpreadProperty` (Flow 공식 parser, `reference/flow/src/parser/type_parser.ml:1724`)
        /// 동등. codegen schema_builder 가 base type ref 를 type_index 로 lookup 후
        /// 멤버 머지 (#2348 후속, #2416). flow_object_type / flow_exact_object_type 의
        /// members list 에 flow_property_signature 와 혼합 출현.
        flow_object_spread_property,
        /// Flow component with ref → React.forwardRef wrapper
        /// extra = [func_decl, const_decl]
        /// func_decl: function Name_withRef({...props}, ref) { body }
        /// const_decl: const Name = React.forwardRef(Name_withRef)
        flow_component_wrapper,

        // ==============================================================
        // TypeScript Expressions
        // ==============================================================
        ts_as_expression,
        ts_satisfies_expression,
        ts_non_null_expression,
        ts_type_assertion,
        ts_instantiation_expression,

        // ==============================================================
        // 합계: 개수는 컴파일 타임에 Tag 필드 수로 자동 검증
        // ==============================================================

        /// 위 Literals 블록의 7개 태그를 한 군데서 판정 — 새 literal 추가시
        /// silent bypass 차단. generic-args speculation 등 "literal LHS 면
        /// callable 불가" 분기에서 쓰인다.
        pub fn isLiteralTag(tag: Tag) bool {
            return switch (tag) {
                .boolean_literal,
                .null_literal,
                .numeric_literal,
                .string_literal,
                .bigint_literal,
                .regexp_literal,
                .template_literal,
                => true,
                else => false,
            };
        }

        /// type-only 선언 태그 판별.
        /// export 문에서 이 태그의 decl은 런타임 코드를 생성하지 않으므로
        /// export_named_declaration으로 래핑하지 않아야 함.
        pub fn isTypeOnlyDeclaration(tag: Tag) bool {
            return switch (tag) {
                .ts_type_alias_declaration,
                .ts_interface_declaration,
                .flow_type_alias_declaration,
                .flow_opaque_type,
                .flow_interface_declaration,
                => true,
                else => false,
            };
        }

        /// TS/Flow runtime-transparent type wrapper 태그 (괄호 제외).
        /// 모두 `data.unary.operand` 로 안쪽 값 노드에 접근 가능하며 런타임상
        /// noop — 타입 스트립 후 operand 만 남는다. 새 wrapper 태그 추가 시
        /// 이 함수만 갱신하면 코드베이스 전 분기가 따라온다 (#3129).
        pub fn isTransparentTypeWrapper(tag: Tag) bool {
            return isParenFreeTypeWrapper(tag) or tag == .flow_type_cast_expression;
        }

        /// transparent type wrapper 중 **소스에 괄호가 없는** 것만 (`x as T`/`x satisfies T`/
        /// `x!`/`<T>x`/`x<T>`/Flow `x as T`). Flow 의 `flow_type_cast_expression`(`(x: T)`)은
        /// **괄호 자체**라 제외된다 — 괄호는 문법상 경계를 만들기 때문에(OptionalChain 의 base 를
        /// PrimaryExpression 으로 만들어 체인을 끊는다: `(new a: any)?.b` 는 유효) 괄호를
        /// 투명하게 통과하면 안 되는 **구문 검사**에서 이 술어를 써야 한다 (#4500).
        pub fn isParenFreeTypeWrapper(tag: Tag) bool {
            return switch (tag) {
                .ts_as_expression,
                .ts_satisfies_expression,
                .ts_non_null_expression,
                .ts_type_assertion,
                .ts_instantiation_expression,
                .flow_as_expression,
                => true,
                else => false,
            };
        }

        /// `isTransparentTypeWrapper` + `parenthesized_expression`.
        /// `unwrapTransparentWrappers` 처럼 괄호까지 통과해야 하는 곳에서 사용.
        pub fn isTransparentWrapper(tag: Tag) bool {
            return tag == .parenthesized_expression or isTransparentTypeWrapper(tag);
        }

        /// 노드 데이터의 종류. AST 워커가 자식 노드를 일관되게 탐색하기 위해 사용.
        pub const DataKind = enum {
            /// 리프 노드: 자식 없음 (none, string_ref, number_bytes)
            leaf,
            /// unary: operand 1개 (data.unary.operand)
            unary,
            /// binary: left + right (data.binary.left, data.binary.right)
            binary,
            /// ternary: a + b + c (data.ternary.a, data.ternary.b, data.ternary.c)
            ternary,
            /// list: 가변 자식 목록 (data.list.start, data.list.len)
            list,
            /// extra: extra_data 기반 가변 레이아웃 (태그별 구조 다름)
            extra,
        };

        /// 노드 레이아웃 정의 (Single Source of Truth).
        /// 모든 Tag는 반드시 여기에 등록되어야 한다.
        /// extra 노드의 child_offsets는 NodeIndex인 필드의 오프셋만 포함.
        const Layout = struct {
            kind: DataKind,
            /// extra 노드의 NodeIndex 필드 오프셋. leaf/unary/binary/ternary/list는 비어 있음.
            child_offsets: []const u8 = &.{},
            /// extra 노드의 간접 NodeIndex 리스트 필드. {start_offset, len_offset} 쌍.
            /// extra_data[e + start_offset .. + start_offset + extra_data[e + len_offset]]가 NodeIndex 리스트.
            list_offsets: []const [2]u8 = &.{},
            /// Fixed runtime payload width in u32 words. Zero denotes a
            /// type-only layout not traversed by runtime subtree cloning.
            extra_words: u8 = 0,
            /// `kind == .leaf` 전용: 이 태그가 실제로 쓰는 `Data` sub-variant 의 의미 바이트 폭.
            /// leaf 은 `none`(u32=4) / `string_ref`(Span=8) / `number_bytes`([8]u8=8) 셋을 conflate 하므로
            /// 직렬화 폭이 태그마다 다르다. `.none` 만 쓰는 태그는 4(꼬리 4B 는 미초기화 poison →
            /// 직렬화 제외해야 결정적), `string_ref`/`number_bytes` 를 쓸 수 있는 태그는 8(좁히면 데이터 손실).
            /// leaf 가 아닌 kind 는 무시(`dataWidth` 가 kind 로 분기).
            leaf_width: u8 = 8,
        };

        // ────────────────────────────────────────────────────
        // 노드 레이아웃 테이블 — 태그 추가 시 반드시 여기에 등록.
        // comptime 검증으로 누락 시 컴파일 에러.
        // ────────────────────────────────────────────────────
        fn getLayout(tag: Tag) Layout {
            return switch (tag) {
                // === leaf (wide: `string_ref`(Span=8) 또는 `number_bytes`([8]u8=8) 을 쓸 수 있어 8B) ===
                // ⚠️ 폭 분류 기준 = **파서가 만드는 노드**(디스크 캐시 ast_codec 은 transformer pre-pass
                // **전** parse 산출물만 직렬화한다 — graph/parse_module.zig:267 참조). transformer/
                // plugin 이 다른 variant 로 만드는 노드(예: number_bytes numeric_literal)는 캐시되지 않으므로
                // 폭 분류에 포함하지 않는다. 폭을 8 미만으로 좁히면 string_ref 의 상위 4B 가 손실되므로 8.
                .string_literal, // 파서: 대부분 string_ref, ambient module 이름(ts) 만 .none
                .regexp_literal,
                .identifier_reference,
                .private_identifier,
                .binding_identifier,
                .import_default_specifier,
                .import_namespace_specifier,
                .jsx_text,
                .jsx_identifier,
                // assignment_target_identifier: 파서 cover.zig 가 `identifier_reference`(string_ref)
                // 를 setTag 로 retag 한 노드 — string_ref 데이터를 그대로 보유하고 codegen
                // (debug_metadata.zig)이 `data.string_ref` 를 읽으므로 wide(8B). 별도 addNode 생성
                // site 가 없어(setTag 경로) data-variant 스캔으로는 안 잡힘 — retag 경로 주의.
                .assignment_target_identifier,
                // literal type: 파서가 키워드 리터럴(true/false/template)일 때 `.none`,
                // 값 리터럴(string/number/bigint)일 때 `.string_ref`. schema_builder 가
                // 값 리터럴의 `data.string_ref` 를 읽으므로 8B 보존 필수(좁히면 silent miscompile).
                .ts_literal_type,
                .flow_literal_type,
                => .{ .kind = .leaf, .leaf_width = 8 },

                // === leaf (none-only: 파서가 항상 `Data.none`(u32=4B) → 4B) ===
                // active variant 가 `none` 뿐이라 의미 폭이 4B 다. 직렬화를 4B 로 좁혀 union 꼬리
                // [4..8] 의 미초기화 poison 을 stream 에서 제외 → 결정적(#4438 none-leaf 누출 차단).
                // (boolean_literal/numeric_literal 은 파서에서 .none 뿐 — transformer 가 만드는
                //  number_bytes/string_ref 변형은 pre-pass 후라 캐시 대상 아님.)
                .invalid,
                .elision,
                .boolean_literal,
                .numeric_literal,
                .null_literal,
                .bigint_literal,
                .this_expression,
                .empty_statement,
                .debugger_statement,
                .directive,
                .hashbang,
                .super_expression,
                .meta_property,
                .template_element,
                .jsx_empty_expression,
                .jsx_closing_element,
                .jsx_opening_fragment,
                .jsx_closing_fragment,
                .ts_any_keyword,
                .ts_string_keyword,
                .ts_boolean_keyword,
                .ts_number_keyword,
                .ts_never_keyword,
                .ts_unknown_keyword,
                .ts_null_keyword,
                .ts_undefined_keyword,
                .ts_void_keyword,
                .ts_symbol_keyword,
                .ts_object_keyword,
                .ts_bigint_keyword,
                .ts_this_type,
                .ts_intrinsic_keyword,
                .flow_any_keyword,
                .flow_string_keyword,
                .flow_boolean_keyword,
                .flow_number_keyword,
                .flow_never_keyword,
                .flow_null_keyword,
                .flow_void_keyword,
                .flow_symbol_keyword,
                .flow_bigint_keyword,
                .flow_this_type,
                .flow_mixed_keyword,
                .flow_empty_keyword,
                => .{ .kind = .leaf, .leaf_width = 4 },

                // === unary ===
                .expression_statement,
                .return_statement,
                .throw_statement,
                .spread_element,
                .parenthesized_expression,
                .await_expression,
                .yield_expression,
                .rest_element,
                .decorator,
                .chain_expression,
                .computed_property_key,
                .break_statement,
                .continue_statement,
                .static_block,
                // unary_expression, update_expression → extra 섹션에서 처리
                .assignment_target_rest,
                .binding_rest_element,
                .jsx_spread_attribute,
                .jsx_expression_container,
                .jsx_spread_child,
                .ts_optional_type,
                .ts_rest_type,
                .ts_type_operator,
                .ts_non_null_expression,
                .ts_export_assignment,
                .flow_nullable_type,
                // TS/Flow type-cast / assertion expressions — codegen emitter 가
                // data.unary.operand 만 출력 (type 부분 스트리핑).
                // codegen.zig::emitExpression 의 .ts_as_expression 등 arm 참고.
                .ts_as_expression,
                .ts_satisfies_expression,
                .ts_type_assertion,
                .ts_instantiation_expression,
                .flow_as_expression,
                .flow_type_cast_expression,
                => .{ .kind = .unary },

                // === binary ===
                .binary_expression,
                .logical_expression,
                .assignment_expression,
                // switch_case → extra (아래에서 처리)
                .catch_clause,
                .labeled_statement,
                .while_statement,
                .do_while_statement,
                .with_statement,
                // static_member_expression, private_field_expression → extra (아래에서 처리)
                .assignment_target_property_identifier,
                .assignment_target_property_property,
                .binding_property,
                .assignment_pattern,
                .assignment_target_with_default,
                .import_specifier,
                .export_specifier,
                .jsx_attribute,
                .jsx_namespaced_name,
                .jsx_member_expression,
                .ts_qualified_name,
                .ts_type_predicate,
                .ts_enum_member,
                .flow_enum_member,
                .flow_qualified_name,
                // ts_module_declaration: binary = { left=name, right=body_or_inner, flags }
                // codegen::emitNamespaceIIFEInner 가 data.binary.left/right 를 읽는다.
                .ts_module_declaration,
                // ts_import_equals_declaration: binary = { left=name, right=value, flags }
                // transformer::visitImportEqualsDeclaration 가 data.binary.left/right
                // 를 읽어 `const X = require(...)` 런타임 코드로 변환한다.
                .ts_import_equals_declaration,
                // import_attribute: binary = { left=key, right=value, flags }
                // ESM `import ... with { type: "json" }` 의 각 attr. key/value 가
                // 실존하므로 leaf 가 아닌 binary layout.
                .import_attribute,
                // import_expression: binary = { left=arg, right=options, flags }
                // `import(x)` 는 right=none. `import(x, { with: {...} })` 는 options 를
                // 일반 ObjectExpression 으로 보존. codegen 이 right 유무로 ", opts" 출력 결정.
                .import_expression,
                => .{ .kind = .binary },

                // === ternary ===
                .conditional_expression,
                .for_in_statement,
                .for_of_statement,
                .for_await_of_statement,
                .if_statement,
                .try_statement,
                => .{ .kind = .ternary },

                // === list ===
                .program,
                .block_statement,
                .sequence_expression,
                .class_body,
                .formal_parameters,
                .function_body,
                .template_literal,
                .array_expression,
                .object_expression,
                .array_pattern,
                .object_pattern,
                .array_assignment_target,
                .object_assignment_target,
                .ts_union_type,
                .ts_intersection_type,
                .ts_tuple_type,
                .ts_type_literal,
                .ts_interface_body,
                .ts_enum_body,
                .ts_module_block,
                .ts_type_parameter_declaration,
                .ts_type_parameter_instantiation,
                .flow_union_type,
                .flow_intersection_type,
                .flow_tuple_type,
                .flow_object_type,
                .flow_exact_object_type,
                .flow_type_parameter_declaration,
                .flow_type_parameter_instantiation,
                => .{ .kind = .list },

                // === extra: 태그별 NodeIndex 오프셋 명시 ===
                // 호출: extra = [callee(0), args_start(1), args_len(2), flags]
                .call_expression, .new_expression => .{ .kind = .extra, .extra_words = 4, .child_offsets = &.{0}, .list_offsets = &.{.{ 1, 2 }} },
                // tagged template: extra = [tag(0), template(1), flags]
                .tagged_template_expression => .{ .kind = .extra, .extra_words = 3, .child_offsets = &.{ 0, 1 } },
                // member: extra = [object(0), property(1), flags]
                .static_member_expression,
                .private_field_expression,
                .computed_member_expression,
                => .{ .kind = .extra, .extra_words = 3, .child_offsets = &.{ 0, 1 } },
                // function: extra = [name(0), params(1), body(2), flags(3), ret_type(4)]
                .function_expression, .function_declaration, .function => .{ .kind = .extra, .extra_words = 5, .child_offsets = &.{ 0, 1, 2 } },
                // arrow: extra = [params(0), body(1), flags]
                .arrow_function_expression => .{ .kind = .extra, .extra_words = 3, .child_offsets = &.{ 0, 1 } },
                // class: extra = [name(0), super(1), body(2), type_params(3), impl_start, impl_len, deco_start, deco_len]
                .class_expression, .class_declaration => .{ .kind = .extra, .extra_words = 8, .child_offsets = &.{ 0, 1, 2 } },
                // method: extra = [key(0), params(1), body(2), flags(3), deco_start(4), deco_len(5)]
                .method_definition => .{ .kind = .extra, .extra_words = 6, .child_offsets = &.{ 0, 1, 2 } },
                // property_definition: extra = [key(0), init(1), flags, deco_start, deco_len]
                .property_definition, .accessor_property => .{ .kind = .extra, .extra_words = 5, .child_offsets = &.{ 0, 1 } },
                // for_statement: extra = [init(0), test(1), update(2), body(3)]
                .for_statement => .{ .kind = .extra, .extra_words = 4, .child_offsets = &.{ 0, 1, 2, 3 } },
                // switch_statement: extra = [discriminant(0), cases_start(1), cases_len(2)]
                .switch_statement => .{ .kind = .extra, .extra_words = 3, .child_offsets = &.{0}, .list_offsets = &.{.{ 1, 2 }} },
                // switch_case: extra = [test(0), stmts_start(1), stmts_len(2)]
                .switch_case => .{ .kind = .extra, .extra_words = 3, .child_offsets = &.{0}, .list_offsets = &.{.{ 1, 2 }} },
                // variable_declaration: extra = [kind_flags, list_start(1), list_len(2)]
                .variable_declaration => .{ .kind = .extra, .extra_words = 3, .child_offsets = &.{}, .list_offsets = &.{.{ 1, 2 }} },
                // variable_declarator: extra = [name(0), type_ann(1), init(2)]
                .variable_declarator => .{ .kind = .extra, .extra_words = 3, .child_offsets = &.{ 0, 2 } },
                // formal_parameter: extra = [pattern(0), type_ann(1), default(2), flags, deco_start, deco_len]
                .formal_parameter => .{ .kind = .extra, .extra_words = 6, .child_offsets = &.{ 0, 2 } },
                // TS enum: [name, members_start, members_len, flags, runtime_prelude].
                // Prelude is .none in parsed source and a real IIFE-body block
                // after lowering. Flow keeps its independent four-slot layout.
                .ts_enum_declaration => .{ .kind = .extra, .extra_words = 5, .child_offsets = &.{ 0, 4 }, .list_offsets = &.{.{ 1, 2 }} },
                .flow_enum_declaration => .{ .kind = .extra, .extra_words = 4, .child_offsets = &.{0}, .list_offsets = &.{.{ 1, 2 }} },
                // unary/update_expression: 파서에서 data.extra로 생성 — extra = [operand(0), flags]
                .unary_expression, .update_expression => .{ .kind = .extra, .extra_words = 2, .child_offsets = &.{0} },
                // object_property: binary = { left: key, right: value, flags: prop_flags }
                .object_property => .{ .kind = .binary },
                // import_declaration: extra = [specs_start(0), specs_len(1), source(2), phase_flags, attrs_start, attrs_len]
                // phase_flags: u32. low 4 bits = ImportPhase (0=none, 1=defer, 2=source)
                .import_declaration => .{ .kind = .extra, .extra_words = 6, .child_offsets = &.{2}, .list_offsets = &.{.{ 0, 1 }} },
                // export_named: extra = [decl(0), specs_start, specs_len, source(3), attrs_start(4), attrs_len(5)]
                .export_named_declaration => .{ .kind = .extra, .extra_words = 6, .child_offsets = &.{ 0, 3 }, .list_offsets = &.{.{ 1, 2 }} },
                // export_all: extra = [exported_name(0), source(1), attrs_start(2), attrs_len(3)]
                // `export *` 은 exported_name = .none, `export * as ns` 는 namespace identifier.
                .export_all_declaration => .{ .kind = .extra, .extra_words = 4, .child_offsets = &.{ 0, 1 } },
                // export_default: unary = { operand: decl, flags: module.EXPORT_DEFAULT_NAMED_DECLARATION }
                .export_default_declaration => .{ .kind = .unary },
                // jsx_element: extra = [tag(0), attrs_start, attrs_len, children_start, children_len]
                .jsx_element => .{ .kind = .extra, .extra_words = 5, .child_offsets = &.{0}, .list_offsets = &.{ .{ 1, 2 }, .{ 3, 4 } } },
                // jsx_opening_element: extra = [tag(0), attrs_start, attrs_len]
                .jsx_opening_element => .{ .kind = .extra, .extra_words = 3, .child_offsets = &.{0}, .list_offsets = &.{.{ 1, 2 }} },
                // jsx_fragment: list = children (파서에서 .list로 저장)
                .jsx_fragment => .{ .kind = .list },
                // flow_component_wrapper: extra = [func_decl(0), const_decl(1)]
                .flow_component_wrapper => .{ .kind = .extra, .extra_words = 2, .child_offsets = &.{ 0, 1 } },
                // flow_object_spread_property: unary = { operand: argument_type, flags: 0 }
                // Flow `Type.Object.SpreadProperty` 동등 — argument 가 type ref (보통 단순)
                // 또는 임의 type expression. codegen schema_builder 가 type ref 만 추적.
                .flow_object_spread_property => .{ .kind = .unary },
                // TS declarations — 대부분 타입 전용이므로 런타임 워커에서 무시 가능
                .ts_type_reference,
                .ts_array_type,
                .ts_named_tuple_member,
                .ts_conditional_type,
                .ts_indexed_access_type,
                .ts_function_type,
                .ts_constructor_type,
                .ts_mapped_type,
                .ts_template_literal_type,
                .ts_infer_type,
                .ts_parenthesized_type,
                .ts_import_type,
                .ts_type_query,
                .ts_type_alias_declaration,
                .ts_interface_declaration,
                .ts_property_signature,
                .ts_method_signature,
                .ts_call_signature,
                .ts_construct_signature,
                .ts_index_signature,
                .ts_getter_signature,
                .ts_setter_signature,
                .ts_external_module_reference,
                .ts_namespace_export_declaration,
                .ts_type_parameter,
                .ts_this_parameter,
                .ts_class_implements,
                => .{ .kind = .extra, .child_offsets = &.{} },
                // Flow declarations — 타입 전용
                .flow_type_reference,
                .flow_array_type,
                .flow_function_type,
                .flow_parenthesized_type,
                .flow_type_query,
                .flow_type_parameter,
                .flow_this_parameter,
                .flow_type_alias_declaration,
                .flow_opaque_type,
                .flow_interface_declaration,
                .flow_property_signature,
                => .{ .kind = .extra, .child_offsets = &.{} },
            };
        }

        /// `getLayout` of every tag. Each step of a walk over the tree looks here, up to three
        /// times per child, so it has to be a load and not a switch over all tags.
        const layouts = blk: {
            @setEvalBranchQuota(10_000);
            const tags = std.enums.values(Tag);
            var table: [tags.len]Layout = undefined;
            for (tags) |t| table[@backingInt(t)] = getLayout(t);
            break :blk table;
        };

        /// leaf 태그 중 **파서가** active variant 를 `string_ref`/`number_bytes`(8B)로 만들 수 있는
        /// 집합(직렬화 폭 8). 나머지 leaf 는 파서에서 `none`(4B)뿐이라 폭 4. (디스크 캐시는 transformer
        /// pre-pass 전 parse 산출물만 직렬화하므로 transformer/plugin 의 wide 변형은 분류 대상 아님 —
        /// graph/parse_module.zig:267.) 이 분류가 틀리면(wide 를 4 로 좁히면) string_ref 의 상위 4B 가
        /// 손실돼 silent miscompile, none-only 를 8 로 넓히면 꼬리 poison 누출(#4438). codec(ast_codec)
        /// 이 `dataWidth(=leaf_width)` 로 직렬화/역직렬화하므로 진실 소스를 한 곳에 둔다.
        pub const WIDE_LEAF_TAGS = [_]Tag{
            .string_literal,           .regexp_literal,             .identifier_reference,
            .private_identifier,       .binding_identifier,         .assignment_target_identifier,
            .import_default_specifier, .import_namespace_specifier, .jsx_text,
            .jsx_identifier,           .ts_literal_type,            .flow_literal_type,
        };

        // leaf_width 무결성 comptime 검증:
        //  (1) 모든 leaf 의 leaf_width 는 4 또는 8.
        //  (2) WIDE_LEAF_TAGS ⊆ {leaf_width==8}, 그 외 모든 leaf 는 leaf_width==4.
        // getLayout 의 leaf 분류와 위 목록이 어긋나면(태그 이동/오타) 컴파일 에러로 막는다 —
        // 직렬화 폭 drift = round-trip 손실(좁힘) 또는 비결정성(넓힘)이라 silent 하면 위험.
        comptime {
            @setEvalBranchQuota(10_000);
            for (std.enums.values(Tag)) |t| {
                const L = getLayout(t);
                if (L.kind != .leaf) continue;
                if (L.leaf_width != 4 and L.leaf_width != 8)
                    @compileError("leaf_width 는 4(none) 또는 8(string_ref/number_bytes) 이어야 함: " ++ @tagName(t));
                var is_wide = false;
                for (WIDE_LEAF_TAGS) |w| {
                    if (w == t) is_wide = true;
                }
                if (is_wide and L.leaf_width != 8)
                    @compileError("WIDE_LEAF_TAGS 에 있으나 leaf_width != 8: " ++ @tagName(t));
                if (!is_wide and L.leaf_width != 4)
                    @compileError("none-only leaf 인데 leaf_width != 4 (또는 WIDE_LEAF_TAGS 누락): " ++ @tagName(t));
            }
        }

        /// 태그의 데이터 레이아웃 종류를 반환한다.
        pub fn dataKind(tag: Tag) DataKind {
            return layouts[@backingInt(tag)].kind;
        }

        /// 이 태그의 active `Data` variant 가 실제로 의미를 갖는 바이트 폭.
        /// `Data` extern union 은 12바이트지만 작은 variant 가 active 일 때 나머지 꼬리
        /// 바이트는 미초기화(union 특성)다. 직렬화(ast_codec #4438)가 이 폭만큼만 쓰고
        /// 역직렬화가 나머지를 0 으로 채워 결정성을 보장한다 — 폭 밖 바이트는 어떤 reader
        /// 도 읽지 않으므로(active variant 가 아님) round-trip 동치.
        ///
        ///   leaf   : 태그별 sub-variant 폭 — none(4) / string_ref·number_bytes(8). `leaf_width`
        ///            테이블이 진실 소스(none-only=4, wide=8). 8 로 일괄 처리하면 none-only leaf 의
        ///            꼬리 [4..8] poison 이 stream 에 누출돼 같은 입력도 byte 비결정(#4438).
        ///   unary  : operand(4)+flags(2)+_pad(2) = 8
        ///   binary : left(4)+right(4)+flags(2)+_pad(2) = 12
        ///   ternary: a(4)+b(4)+c(4) = 12
        ///   list   : start(4)+len(4) = 8
        ///   extra  : u32 인덱스 = 4
        pub fn dataWidth(tag: Tag) usize {
            const layout = &layouts[@backingInt(tag)];
            return switch (layout.kind) {
                .leaf => layout.leaf_width,
                .unary, .list => 8,
                .binary, .ternary => 12,
                .extra => 4,
            };
        }

        /// Exact runtime extra payload width, independent of allocation order.
        /// TS enums use five words (including runtime_prelude); Flow enums use four.
        pub fn runtimeExtraWords(tag: Tag) ?u8 {
            const words = layouts[@backingInt(tag)].extra_words;
            return if (words == 0) null else words;
        }

        /// extra 노드의 NodeIndex 자식 필드 오프셋을 반환한다.
        /// extra가 아닌 노드는 빈 배열 반환.
        pub fn extraChildOffsets(tag: Tag) []const u8 {
            return layouts[@backingInt(tag)].child_offsets;
        }

        /// extra 노드의 간접 NodeIndex 리스트 필드 오프셋을 반환한다.
        /// 각 항목은 {start_offset, len_offset} 쌍.
        /// extra_data[e + start]부터 len개의 NodeIndex가 자식 리스트.
        pub fn extraListOffsets(tag: Tag) []const [2]u8 {
            return layouts[@backingInt(tag)].list_offsets;
        }
    };

    /// 노드별 인라인 데이터 (12바이트).
    /// 작은 데이터는 여기에 직접 저장, 큰 데이터는 extra 인덱스로 참조.
    ///
    /// f64를 [8]u8로 저장하는 이유:
    ///   f64의 정렬이 8바이트 → union 전체 정렬이 8 → 패딩으로 16바이트가 됨.
    ///   [8]u8은 정렬 1이므로 union 크기가 12바이트(ternary)로 유지된다.
    ///   Node = tag(2) + pad(2) + span(8) + data(12) = 24바이트.
    ///   읽기/쓰기는 @bitCast로 변환 (컴파일타임, 런타임 비용 0).
    /// extern union으로 safety 태그 없이 정확한 크기 보장.
    ///
    /// 왜 extern인가?
    ///   Zig bare union은 Debug 빌드에서 active 필드 추적 태그(4바이트)를
    ///   추가하여 Node가 24바이트를 초과한다.
    ///   extern union은 C ABI 레이아웃을 따르므로 태그 없이 가장 큰 필드의
    ///   크기(12바이트, ternary)가 곧 union 크기가 된다.
    ///
    /// f64를 [8]u8로 저장하는 이유:
    ///   f64의 정렬이 8바이트 → union 정렬이 8 → 패딩으로 16바이트가 됨.
    ///   [8]u8은 정렬 1이므로 union 크기가 12바이트로 유지된다.
    ///   읽기/쓰기는 @bitCast로 변환 (컴파일타임, 런타임 비용 0).
    pub const Data = extern union {
        /// 단순 노드 (자식 없음)
        none: u32,

        /// 단항 (자식 1개)
        unary: extern struct {
            operand: NodeIndex,
            flags: u16,
            _pad: u16 = 0,
        },

        /// 이항 (자식 2개)
        binary: extern struct {
            left: NodeIndex,
            right: NodeIndex,
            flags: u16,
            _pad: u16 = 0,
        },

        /// 삼항 (자식 3개)
        ternary: extern struct {
            a: NodeIndex,
            b: NodeIndex,
            c: NodeIndex,
        },

        /// 리스트 참조 (가변 길이 자식)
        list: NodeList,

        /// 문자열 참조 (식별자, 리터럴 값 등)
        string_ref: StringRef,

        /// 숫자 리터럴 값 (f64를 [8]u8로 저장, 정렬 패딩 방지)
        /// 쓰기: .{ .number_bytes = @bitCast(my_f64) }
        /// 읽기: const val: f64 = @bitCast(node.data.number_bytes);
        number_bytes: [8]u8,

        /// extra_data 배열 인덱스 (큰 데이터용)
        extra: u32,

        /// `Data{ .none = v }` 와 동일하되 **union 꼬리([4..12])를 0 으로 채운** 결정적 생성자.
        /// extern union 의 aggregate literal `.{ .none = v }` 은 active variant 밖 꼬리를 미초기화로
        /// 남긴다(주변 메모리 = poison). wide-leaf 태그(WIDE_LEAF_TAGS, 직렬화 폭 8)를 `.none` 으로
        /// 만들면 그 poison 이 [4..8] 에 들어가 codec(폭 8) 직렬화 stream 을 비결정화한다(#4438).
        /// 그런 태그의 `.none` 생성은 이 헬퍼를 써서 꼬리를 0 으로 박는다 — round-trip 동일 + 결정적.
        /// (none-only leaf 는 폭이 4 라 [4..8] 을 직렬화하지 않으므로 헬퍼 불필요.)
        pub fn noneLeaf(v: u32) Data {
            var d: Data = undefined;
            @memset(std.mem.asBytes(&d), 0);
            d.none = v;
            return d;
        }
    };
};

// ============================================================
// AST 저장소
// ============================================================

/// AST 전체를 저장하는 구조체.
/// 모든 노드는 nodes 배열에, 가변 길이 데이터는 extra_data에 저장.
pub const Ast = struct {
    /// Only temporary parser/transformer instances may borrow a build sink.
    /// Clones and cached ASTs always start detached.
    trace: ?*const @import("../bundler/ports/runtime.zig").Trace = null,

    /// 노드 배열 (24바이트 × N)
    nodes: std.ArrayList(Node),

    /// Generated lexical declarations whose binding lifetime or immutability
    /// must survive syntax minification and cycle storage demotion. Their
    /// original let/const kind travels with the AST into the emitter.
    preserve_lexical_declaration_indices: std.ArrayListUnmanaged(u32) = .empty,

    /// 추가 데이터 (NodeIndex 배열, 가변 길이 리스트 등)
    extra_data: std.ArrayList(u32),

    /// 소스 코드 참조 (zero-copy)
    source: []const u8,

    /// 합성 문자열 저장소.
    /// 트랜스포머가 소스에 없는 텍스트를 생성할 때 사용 (예: enum IIFE의 숫자 리터럴).
    /// Span의 bit 31이 1이면 source 대신 string_table에서 읽는다.
    /// getText(span)으로 투명하게 접근.
    string_table: std.ArrayList(u8),

    /// addString 전용 intern map. K=Span (8B), V=void.
    /// stored Span 의 byte 본문은 string_table 안에 있으므로 별도 owned key 불필요.
    /// hash/eql 은 매 호출 시 caller 가 `SpanCtx` 를 즉석 생성해 전달 (HashMap 자체는
    /// ctx 를 저장하지 않음 — Ast 가 옮겨져도 stale 문제 없음).
    string_interns: StringInternMap,

    /// addString intern map 의 hit/miss 통계. `ZNTC_DEBUG=string_intern` 시 dump.
    /// transpile 경로에서 Ast 가 arena 안에 살아 `Ast.deinit` 이 호출되지 않으므로
    /// `transpile.zig` 가 arena 해제 직전 `dumpStringInternStatsIfEnabled` 를 직접 호출.
    /// 4 × u32 = 16B 추가, hot path 비용은 increment 4 회뿐.
    string_intern_hits: u32 = 0,
    string_intern_misses: u32 = 0,
    string_intern_bytes_saved: u32 = 0,
    string_intern_bytes_overhead: u32 = 0,

    /// 파싱 중 JSX element/fragment가 발견되었는지 (automatic JSX import 주입용)
    has_jsx: bool = false,

    /// `<Tag {...props} key={k} />` 가 있는가. jsx_lowering 이 이 패턴에 대해
    /// `_createElement` fallback 을 emit 하므로 bundler 가 `react` synthetic import
    /// 주입 여부를 이 플래그로 결정.
    has_jsx_key_after_spread: bool = false,

    /// `@decorator` 가 있는가. graph pre-pass 게이트가 O(1) 체크로 사용 — 레거시
    /// decorator 변환은 graph 단계에서 transformer 결과를 link 단계 helper import
    /// 등록에 반영해야 한다.
    has_decorator: bool = false,

    /// TS `enum` 또는 `namespace`/`module` 선언이 있는가. graph pre-pass 게이트용.
    /// 두 구문 모두 IIFE 로 lowering 되어 graph-visible 변환을 유발한다.
    has_ts_namespace_or_enum: bool = false,

    /// `import X = require(...)` (또는 `import X = ns.Y`) 가 있는가. graph pre-pass
    /// 게이트용 — value-bearing import-equals 는 strip 대상이 아니라 lowering 대상.
    has_ts_import_equals: bool = false,

    /// `export = expr;` (TS CJS interop) 가 있는가. graph pre-pass 게이트용 —
    /// transformer 가 `module.exports = expr;` 로 lowering 한다 (rolldown/oxc 패턴).
    has_ts_export_equals: bool = false,

    /// Flow `enum X { ... }` 이 있는가. graph 단계에서 `flow-enums-runtime` synthetic
    /// require 주입 여부를 O(1) 로 결정 (linear AST walk 회피).
    has_flow_enum_declaration: bool = false,
    /// Flow enum/match/ref-component 중 graph-visible 런타임 lowering 대상이 있는가.
    /// 일반 JS 모듈의 AST 전체 스캔을 피하면서 graph pre-pass를 O(1)로 gate한다.
    has_flow_runtime_transform: bool = false,
    /// An object literal declares a getter (`{ get p() {} }`). Reading a property
    /// of such an object can run code, so tree shaking keeps those reads (#5665).
    has_object_getter: bool = false,
    /// TypeScript 소스(`.ts`/`.tsx`/`.mts`/`.cts` 또는 loader=ts/tsx). transformer 의 import
    /// elision 이 타입으로만 쓴 default/namespace import 를 지우는 범위(#5595) — JS 는 import
    /// 가 모듈을 평가하므로 그대로 둔다.
    is_typescript: bool = false,
    /// The file has the syntax of an ES module. Only the parser can tell: `import type` is no reason
    /// for one and `import.meta` is, and imports that are added to a file later change nothing.
    is_es_module: bool = false,

    /// per-file JSX pragma 주석 (D026). lexer 가 주석에서 감지해 채운다. transform
    /// 단계에서 `TransformOptions.withModuleJsxPragmas` 가 module 단위로
    /// jsx_runtime/factory/fragment/import_source 를 override (file pragma > tsconfig/CLI,
    /// esbuild/TS 동일). 모두 source 슬라이스 — Ast.source 가 backing.
    jsx_pragma_factory: ?[]const u8 = null, // `@jsx h`
    jsx_pragma_fragment: ?[]const u8 = null, // `@jsxFrag Fragment`
    jsx_pragma_runtime: ?[]const u8 = null, // `@jsxRuntime automatic`
    jsx_pragma_import_source: ?[]const u8 = null, // `@jsxImportSource preact`

    /// D1 (RFC #1672) 디버그 인프라. Transformer.init 시점의 `nodes.items.len` snapshot.
    /// null = 미변환. boundary 이상의 노드는 transformer 가 append 한 것.
    /// D1a 부터 clone 경로 (Transformer.init → cloneForTransformer) 에서 활성.
    /// D1b 이후 in-place mutation 경로에서도 동일 의미 유지. debug_log 의
    /// `ast_mutation` 카테고리 + `assertInvariants` 에서 활용.
    transform_boundary: ?u32 = null,

    /// D1 디버그 인프라. transform() 완료 시 root NodeIndex snapshot.
    /// D1a 부터 clone AST 에 기록 — 같은 Transformer 인스턴스의 이중 transform 을
    /// `assertInvariants` 가 탐지. D1b (in-place) 전환 시 shared module 재진입
    /// 탐지/차단 용도로 확장 예정.
    transformed_root: ?NodeIndex = null,
    /// #4598: `es2022_tla.lowerProgram` 이 이 program 을 async IIFE 로 이미 감쌌는지.
    ///
    /// ⚠️ Transformer **인스턴스** 필드로는 안 된다. graph prepass 와 emit 이 각각 새
    /// Transformer 를 만들고, `transform_cache` 가 없는 모듈은 emit 에서 transform 이
    /// 다시 돌아 **이미 감싼 body 를 또 감싼다** → async IIFE 가 두 개 방출돼 side-effect
    /// 가 2회 실행된다(유닛 테스트가 잡음). AST 는 두 인스턴스가 공유하므로 여기 둔다.
    tla_lowered: bool = false,

    /// Parser가 런타임 AST에서 제거한 top-level type-only binding 이름. `declare` 선언과
    /// `export default interface`처럼 노드 자체가 사라지는 선언의 이름을 보존해
    /// `export { X as Y }` 자동 elision이 런타임 binding으로 오인하지 않게 한다.
    /// 키는 source/string_table slice이며 Ast 수명 동안 유효하다.
    type_only_binding_names: std.StringHashMapUnmanaged(void) = .empty,

    /// 메모리 할당자 (Zig 0.15: ArrayList가 더 이상 allocator를 저장하지 않음)
    allocator: std.mem.Allocator,

    /// string_table 마커. Span.start의 bit 31이 1이면 string_table 참조.
    pub const STRING_TABLE_BIT: u32 = 0x80000000;

    /// stored Span 의 byte 본문을 string_table 에서 디코드해 hash/eql 수행.
    /// intern 의 동치 invariant: addString 이 유일 진입점이므로 같은 byte 는 항상
    /// 같은 offset 으로 등록 → start+end 쌍이 곧 identity. 디코드 비교 불필요.
    const SpanCtx = struct {
        table: *const std.ArrayList(u8),
        pub fn hash(self: @This(), span: Span) u64 {
            std.debug.assert(span.start & STRING_TABLE_BIT != 0);
            const start = span.start & ~STRING_TABLE_BIT;
            const end = span.end & ~STRING_TABLE_BIT;
            return std.hash_map.hashString(self.table.items[start..end]);
        }
        pub fn eql(self: @This(), a: Span, b: Span) bool {
            _ = self;
            return a.start == b.start and a.end == b.end;
        }
    };

    /// raw `[]const u8` query 로 stored Span 을 lookup. eql 시 stored Span 디코드 후 비교.
    const SpanLookupAdapter = struct {
        table: *const std.ArrayList(u8),
        pub fn hash(self: @This(), key: []const u8) u64 {
            _ = self;
            return std.hash_map.hashString(key);
        }
        pub fn eql(self: @This(), key: []const u8, stored: Span) bool {
            const start = stored.start & ~STRING_TABLE_BIT;
            const end = stored.end & ~STRING_TABLE_BIT;
            return std.mem.eql(u8, key, self.table.items[start..end]);
        }
    };

    const StringInternMap = std.HashMapUnmanaged(Span, void, SpanCtx, std.hash_map.default_max_load_percentage);

    pub fn init(allocator: std.mem.Allocator, source: []const u8) Ast {
        var nodes: std.ArrayList(Node) = .empty;
        var extra_data: std.ArrayList(u32) = .empty;
        // 핫 ArrayList 두 곳을 source 길이 기반 평균 밀도로 한 번에 capacity 를 잡아
        // lazy realloc 의 2x peak (이전 buffer + 새 buffer 공존) 를 회피한다. 87MB
        // synthetic 입력 실측: nodes 만 적용 시 RSS 2.99 GB → 2.32 GB (-22%, PR
        // #3926), extra_data 까지 적용 시 RSS 2.32 → 2.23 GB (-98 MB / -4.2% 추가).
        // 측정 fixture = typescript.js / _tsc.js / mobx / date-fns/cdn / vue / svelte.
        //   nodes:      source.len / 8  (range 3.60–9.76 byte/node, mean 7.44)
        //   extra_data: source.len / 6  (range 3.19–8.07 byte/entry, mean 6.43)
        // svelte 처럼 밀도 높은 corpus 는 평균 ratio 로 ~50% cover 돼 1 라운드 lazy
        // grow 가 남지만, 평균 corpus 의 RSS 절감을 우선 (cap 가설은 87MB 측정으로
        // 반증 — pre-warm 이 lazy 보다 항상 RSS 작거나 같음). 시그니처가 error union
        // 이 아니므로 OOM 은 `catch {}` 후 기존 lazy grow 경로로 fallback.
        nodes.ensureTotalCapacity(allocator, source.len / 8) catch {};
        extra_data.ensureTotalCapacity(allocator, source.len / 6) catch {};
        return .{
            .nodes = nodes,
            .extra_data = extra_data,
            .string_table = .empty,
            .string_interns = .empty,
            .allocator = allocator,
            .source = source,
        };
    }

    pub fn deinit(self: *Ast) void {
        self.dumpStringInternStatsIfEnabled();
        self.nodes.deinit(self.allocator);
        self.extra_data.deinit(self.allocator);
        self.preserve_lexical_declaration_indices.deinit(self.allocator);
        self.string_table.deinit(self.allocator);
        self.type_only_binding_names.deinit(self.allocator);
        self.deinitStringInterns();
    }

    pub fn emitDiagnostic(self: *const Ast, level: @import("../bundler/ports/runtime.zig").Level, comptime fmt: []const u8, args: anytype) void {
        const trace = self.trace orelse return;
        trace.diagnostics.emit(level, fmt, args);
    }

    pub fn dumpStringInternStatsIfEnabled(self: *const Ast) void {
        const trace = self.trace orelse return;
        if (!trace.enabled(.string_intern)) return;
        const total = self.string_intern_hits + self.string_intern_misses;
        if (total == 0) return;
        const hit_pct: f32 = @as(f32, @floatFromInt(self.string_intern_hits)) * 100.0 /
            @as(f32, @floatFromInt(total));
        trace.print(
            .string_intern,
            "hits={d} misses={d} hit%={d:.1} saved={d}B overhead={d}B entries={d}\n",
            .{
                self.string_intern_hits,
                self.string_intern_misses,
                hit_pct,
                self.string_intern_bytes_saved,
                self.string_intern_bytes_overhead,
                self.string_interns.count(),
            },
        );
    }

    fn deinitStringInterns(self: *Ast) void {
        // K=Span 8B, V=void. owned heap 없음 — 단순 deinit.
        self.string_interns.deinit(self.allocator);
    }

    /// 트랜스포머용 AST 복제본을 생성한다.
    /// 파서의 nodes/extra_data/string_table을 새 allocator로 복사한다.
    /// 이후 addNode/addString 등은 새 allocator로 append된다.
    ///
    /// 원본 AST는 변경되지 않으므로 HMR 재처리 등에 안전하다.
    pub fn cloneForTransformer(source_ast: *const Ast, allocator: std.mem.Allocator) !Ast {
        var cloned: Ast = .{
            .nodes = .empty,
            .extra_data = .empty,
            .string_table = .empty,
            .string_interns = .empty,
            .source = source_ast.source,
            .has_jsx = source_ast.has_jsx,
            .has_jsx_key_after_spread = source_ast.has_jsx_key_after_spread,
            .has_decorator = source_ast.has_decorator,
            .has_ts_namespace_or_enum = source_ast.has_ts_namespace_or_enum,
            .has_ts_import_equals = source_ast.has_ts_import_equals,
            .has_ts_export_equals = source_ast.has_ts_export_equals,
            .has_flow_enum_declaration = source_ast.has_flow_enum_declaration,
            .has_flow_runtime_transform = source_ast.has_flow_runtime_transform,
            .has_object_getter = source_ast.has_object_getter,
            // #5608: transformer import elision 범위(TS 만). 빠뜨리면 번들 경로의
            // transformer 가 TS 모듈을 JS 로 보고 타입 전용 named import 를 남긴다.
            .is_typescript = source_ast.is_typescript,
            .is_es_module = source_ast.is_es_module,
            .jsx_pragma_factory = source_ast.jsx_pragma_factory,
            .jsx_pragma_fragment = source_ast.jsx_pragma_fragment,
            .jsx_pragma_runtime = source_ast.jsx_pragma_runtime,
            .jsx_pragma_import_source = source_ast.jsx_pragma_import_source,
            .allocator = allocator,
            // #1961: source_ast 가 이미 transform 된 상태면 transformed_root + boundary 도
            // 복사. 그렇지 않으면 emit 단계 transformer 가 graph pre-pass 결과를 무시하고
            // 두 번째 transform 을 시작 → ast.transformed_root 의 cache hit 분기를 놓침.
            .transformed_root = source_ast.transformed_root,
            .transform_boundary = source_ast.transform_boundary,
            // counter 도 carry — clone 후 측정에서 `count() == misses` invariant 유지.
            .string_intern_hits = source_ast.string_intern_hits,
            .string_intern_misses = source_ast.string_intern_misses,
            .string_intern_bytes_saved = source_ast.string_intern_bytes_saved,
            .string_intern_bytes_overhead = source_ast.string_intern_bytes_overhead,
        };
        // A failed clone must release every buffer already allocated.
        errdefer cloned.deinit();
        // transformer 가 추가하는 노드 / extra_data 의 양을 8 corpus 직접 계측
        // (typescript.js / _tsc.js / svelte / mobx / vue / date-fns / pako /
        // 87MB synthetic): nodes 는 max 1.495x, extra_data 는 max 1.956x. 그래서
        //   nodes:      2x   (1.495 + 33% headroom)
        //   extra_data: 2.1x (1.956 + 5% noise 마진)
        // 8 corpus 모두에서 cloned.{nodes,extra_data} 의 prewarm 직후 capacity 와
        // transform 끝의 capacity 가 동일 — 한 round 도 lazy grow 발생 안 함을
        // instrumented 측정으로 확인.
        try cloned.nodes.ensureTotalCapacityPrecise(allocator, source_ast.nodes.items.len * 2);
        cloned.nodes.appendSliceAssumeCapacity(source_ast.nodes.items);
        try cloned.extra_data.ensureTotalCapacityPrecise(allocator, source_ast.extra_data.items.len * 21 / 10);
        cloned.extra_data.appendSliceAssumeCapacity(source_ast.extra_data.items);
        try cloned.string_table.appendSlice(allocator, source_ast.string_table.items);
        // A transformed AST may be cloned for later emission. Generated
        // immutable bindings must retain their declaration identity through
        // that copy, including later syntax/cycle demotion passes.
        try cloned.preserve_lexical_declaration_indices.appendSlice(allocator, source_ast.preserve_lexical_declaration_indices.items);
        // intern map 은 stored Span 만 복사 (owned key dupe 불필요). 새 ctx 는 cloned 의
        // string_table 을 가리키므로, 같은 offset 에서 같은 byte content 디코드 → hash 동일.
        cloned.string_interns = try source_ast.string_interns.cloneContext(
            allocator,
            SpanCtx{ .table = &cloned.string_table },
        );
        return cloned;
    }

    /// A copy for the passes that change a transformed tree right before it is printed. The tree
    /// itself belongs to the module: other modules read it at the same time, and a later build
    /// starts from it. `allocator` is an arena, which also frees what a failure leaves behind.
    pub fn cloneForOutput(source_ast: *const Ast, allocator: std.mem.Allocator) !Ast {
        var copy = source_ast.*;
        copy.allocator = allocator;
        copy.nodes = try copyWithRoom(Node, allocator, source_ast.nodes.items);
        copy.extra_data = try copyWithRoom(u32, allocator, source_ast.extra_data.items);
        copy.string_table = try copyWithRoom(u8, allocator, source_ast.string_table.items);
        copy.preserve_lexical_declaration_indices = try source_ast.preserve_lexical_declaration_indices.clone(allocator);
        copy.string_interns = try source_ast.string_interns.cloneContext(allocator, SpanCtx{ .table = &copy.string_table });
        return copy;
    }

    /// For `Relocation`. Names point into the source and into the table of strings, and the index
    /// of that table asks the table itself.
    pub fn relocate(self: *Ast, relocation: anytype) std.mem.Allocator.Error!void {
        @setEvalBranchQuota(100_000);
        const interns = self.string_interns;
        self.string_interns = .empty;
        errdefer self.string_interns = interns;
        try relocation.text(&self.source);
        {
            const table = self.string_table.items.ptr;
            // Recording the new text range may fail after the copy.
            defer if (self.string_table.items.ptr != table) {
                self.string_table.capacity = self.string_table.items.len;
            };
            try relocation.text(&self.string_table.items);
        }
        inline for (@typeInfo(Ast).@"struct".field_names) |name|
            if (comptime !std.mem.eql(u8, name, "string_interns")) try relocation.value(&@field(self, name));
        self.string_interns = if (interns.metadata != null and relocation.holds(@intFromPtr(interns.metadata.?)))
            try interns.cloneContext(relocation.to, SpanCtx{ .table = &self.string_table })
        else
            interns;
    }

    /// Takes back every change since `copy` was made with `cloneForOutput`. The lists of a tree
    /// only grow, so there is room for what they held.
    pub fn restore(self: *Ast, copy: *const Ast) void {
        var restored = copy.*;
        restored.allocator = self.allocator;
        restored.type_only_binding_names = self.type_only_binding_names;
        inline for (.{ "nodes", "extra_data", "string_table", "preserve_lexical_declaration_indices" }) |name| {
            @field(restored, name) = @field(self, name);
            @field(restored, name).clearRetainingCapacity();
            @field(restored, name).appendSliceAssumeCapacity(@field(copy, name).items);
        }
        restored.string_interns = self.string_interns;
        restored.string_interns.clearRetainingCapacity();
        self.* = restored;
        var spans = copy.string_interns.keyIterator();
        while (spans.next()) |span| self.string_interns.putAssumeCapacityContext(span.*, {}, .{ .table = &self.string_table });
    }

    /// Those passes add little, so a small reserve keeps the lists from being copied again.
    fn copyWithRoom(comptime T: type, allocator: std.mem.Allocator, items: []const T) !std.ArrayList(T) {
        var list: std.ArrayList(T) = try .initCapacity(allocator, items.len + items.len / 8 + 16);
        list.appendSliceAssumeCapacity(items);
        return list;
    }

    /// 노드를 추가하고 인덱스를 반환한다.
    ///
    /// 가능하면 `addBinaryNode` / `addUnaryNode` / `addTernaryNode` / `addExtraNode` /
    /// `addListNode` / `addLeafNode` 같은 variant-typed helper 를 사용할 것. Debug
    /// 빌드에서 tag 의 `dataKind()` 와 전달한 variant 의 매칭을 assertion 으로 검증해
    /// `object_property` 에 `.extra` 를, `unary_expression` 에 `.unary` 를 쓰는 식의
    /// silent failure (#1797) 를 조기 포착. release 에선 zero-cost.
    pub fn addNode(self: *Ast, node: Node) !NodeIndex {
        const index: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, node);
        if (self.trace) |trace| {
            trace.print(
                .ast_mutation,
                "addNode idx={d} tag={s} (total={d}, boundary={?})\n",
                .{ index, @tagName(node.tag), self.nodes.items.len, self.transform_boundary },
            );
        }
        return @fromBackingInt(@intCast(index));
    }

    /// `binary` variant 를 쓰는 노드 (object_property, assignment_expression 등) 를
    /// 안전하게 추가. Debug 빌드에서 tag↔variant 매칭 assertion.
    pub fn addBinaryNode(self: *Ast, tag: Node.Tag, span: Span, left: NodeIndex, right: NodeIndex, flags: u16) !NodeIndex {
        assertDataKind(tag, .binary);
        return self.addNode(.{
            .tag = tag,
            .span = span,
            .data = .{ .binary = .{ .left = left, .right = right, .flags = flags } },
        });
    }

    /// `unary` variant 를 쓰는 노드 (return_statement, expression_statement 등).
    pub fn addUnaryNode(self: *Ast, tag: Node.Tag, span: Span, operand: NodeIndex, flags: u16) !NodeIndex {
        assertDataKind(tag, .unary);
        return self.addNode(.{
            .tag = tag,
            .span = span,
            .data = .{ .unary = .{ .operand = operand, .flags = flags } },
        });
    }

    /// `ternary` variant 를 쓰는 노드 (if_statement, conditional_expression 등).
    pub fn addTernaryNode(self: *Ast, tag: Node.Tag, span: Span, a: NodeIndex, b: NodeIndex, c: NodeIndex) !NodeIndex {
        assertDataKind(tag, .ternary);
        return self.addNode(.{
            .tag = tag,
            .span = span,
            .data = .{ .ternary = .{ .a = a, .b = b, .c = c } },
        });
    }

    /// `extra` variant 를 쓰는 노드 (function_declaration, call_expression 등).
    /// `extra_idx` 는 사전에 `addExtras` 로 얻은 인덱스.
    pub fn addExtraNode(self: *Ast, tag: Node.Tag, span: Span, extra_idx: u32) !NodeIndex {
        assertDataKind(tag, .extra);
        return self.addNode(.{
            .tag = tag,
            .span = span,
            .data = .{ .extra = extra_idx },
        });
    }

    /// 자식 없는 `extra` 노드 — TS/Flow strip-target 타입 표기 전용 (#1802 B2).
    /// getLayout 이 `.extra, child_offsets = &.{}` 로 선언되어 있고 codegen/
    /// transformer/semantic 어디도 data 를 읽지 않는 tag 에 사용. parse 부수효과
    /// (advance, parseX) 만 필요한 경우 이 helper 로 node 만 등록.
    /// empty `addExtras` 호출은 zero-alloc (ensureUnusedCapacity(0) no-op).
    pub fn addEmptyExtraNode(self: *Ast, tag: Node.Tag, span: Span) !NodeIndex {
        assertDataKind(tag, .extra);
        const extra_idx = try self.addExtras(&.{});
        return self.addNode(.{
            .tag = tag,
            .span = span,
            .data = .{ .extra = extra_idx },
        });
    }

    /// `list` variant 를 쓰는 노드 (block_statement, array_expression 등).
    pub fn addListNode(self: *Ast, tag: Node.Tag, span: Span, list: NodeList) !NodeIndex {
        assertDataKind(tag, .list);
        return self.addNode(.{
            .tag = tag,
            .span = span,
            .data = .{ .list = list },
        });
    }

    /// `leaf` variant (자식 없음) — `none` / `string_ref` / `number_bytes` 서브 variant
    /// 중 하나. 호출자가 이미 Data union 을 구성해 전달.
    pub fn addLeafNode(self: *Ast, tag: Node.Tag, span: Span, data: Node.Data) !NodeIndex {
        assertDataKind(tag, .leaf);
        return self.addNode(.{ .tag = tag, .span = span, .data = data });
    }

    inline fn assertDataKind(tag: Node.Tag, expected: Node.Tag.DataKind) void {
        if (@import("builtin").mode != .debug) return;
        const actual = tag.dataKind();
        if (actual != expected) {
            std.debug.panic(
                "addNode: tag '{s}' expects dataKind .{s} but .{s} was passed",
                .{ @tagName(tag), @tagName(actual), @tagName(expected) },
            );
        }
    }

    /// Debug-only invariant 검증 (D1 디버깅 인프라).
    /// `transform_boundary` 가 설정됐다면 boundary 이하의 노드는 parser 가 채운 것,
    /// 이상의 노드는 transformer 가 append 한 것. 이 영역이 명확한지 확인한다.
    /// 프로덕션에서는 no-op — Debug 빌드에서만 실행.
    pub fn assertInvariants(self: *const Ast) void {
        if (@import("builtin").mode != .debug) return;
        if (self.transform_boundary) |boundary| {
            // boundary 는 nodes.items.len 을 넘지 않아야 — transformer 가 노드를
            // 제거하지 않고 append 만 한다는 설계 규약.
            std.debug.assert(boundary <= self.nodes.items.len);
        }
        // transformed_root 가 있다면 valid index 여야.
        if (self.transformed_root) |root| {
            const idx = @backingInt(root);
            if (!root.isNone()) {
                std.debug.assert(idx < self.nodes.items.len);
            }
        }
    }

    /// The node with the statements of the file. It is the last node only until a pass adds others,
    /// as folding a condition does.
    pub fn programIndex(self: *const Ast) ?NodeIndex {
        if (self.nodes.items.len == 0) return null;
        const root = self.transformed_root orelse @as(NodeIndex, @fromBackingInt(@as(u32, @intCast(self.nodes.items.len - 1))));
        return if (self.getNode(root).tag == .program) root else null;
    }

    pub fn program(self: *const Ast) ?Node {
        return self.getNode(self.programIndex() orelse return null);
    }

    /// 인덱스로 노드를 가져온다.
    pub fn getNode(self: *const Ast, index: NodeIndex) Node {
        return self.nodes.items[@backingInt(index)];
    }

    /// 노드의 태그를 변경한다 (cover grammar 변환용).
    /// 24바이트 고정 크기이므로 태그만 바꾸면 새 노드 할당 없이 변환 가능.
    pub fn setTag(self: *Ast, index: NodeIndex, new_tag: Node.Tag) void {
        self.nodes.items[@backingInt(index)].tag = new_tag;
    }

    /// `name` 만 남긴 타입 별칭. 지워진 타입 선언의 자리에 놓으며 출력에는 나오지 않는다.
    pub fn erasedTypeAlias(self: *Ast, name: NodeIndex, span: Span) !Node {
        self.setTag(name, .binding_identifier);
        const none = @backingInt(NodeIndex.none);
        const extra = try self.addExtras(&.{ @backingInt(name), none, none });
        return .{ .tag = .ts_type_alias_declaration, .span = span, .data = .{ .extra = extra } };
    }

    /// `binary` shape 노드 (예: `import_specifier` / `export_specifier`) 의 flags
    /// bitfield 만 갱신. semantic 단계에서 type-only 같은 후속 정보를 marker 로
    /// 박을 때 사용 (전체 node 교체 회피).
    pub fn setBinaryFlags(self: *Ast, index: NodeIndex, new_flags: u16) void {
        self.nodes.items[@backingInt(index)].data.binary.flags = new_flags;
    }

    /// 노드 in-place 교체. 주로 transformer 의 cover-grammar / await→yield rewrite 같이
    /// 하위 트리는 보존하면서 같은 인덱스의 tag/data 만 새 형태로 바꿀 때. span 은 caller 가
    /// 보존하든 변경하든 자유 — 일반적으로는 source 위치 유지를 위해 기존 span 유지.
    pub fn replaceNode(self: *Ast, index: NodeIndex, new_node: Node) void {
        self.nodes.items[@backingInt(index)] = new_node;
    }

    /// variable_declaration 노드의 kind를 typed enum으로 반환.
    /// node.tag == .variable_declaration 가정. extra[0]에 저장된 u32를 디코드.
    pub inline fn variableDeclarationKind(self: *const Ast, node: Node) VariableDeclarationKind {
        return VariableDeclarationKind.fromU32(self.extra_data.items[node.data.extra]);
    }

    pub inline fn setVariableDeclarationKind(self: *Ast, node: Node, kind: VariableDeclarationKind) void {
        self.extra_data.items[node.data.extra] = @backingInt(kind);
    }

    /// `formal_parameters` 노드를 생성한다. transformer가 function/method를 새로 만들 때
    /// slot 1(arrow는 slot 0)에 넣을 NodeIndex를 반환 — caller는 `@intFromEnum(...)` 으로 extras에 기록.
    pub fn addFormalParameters(self: *Ast, list: NodeList, span: Span) !NodeIndex {
        return self.addNode(.{
            .tag = .formal_parameters,
            .span = span,
            .data = .{ .list = list },
        });
    }

    /// 함수형 노드의 formal_parameters NodeList를 반환한다 (extra_data 인덱스 + len).
    /// 지원 태그: function_declaration / function_expression / function /
    /// arrow_function_expression / method_definition.
    /// formal_parameters 노드가 없거나 잘못된 경우 빈 NodeList 반환.
    /// consumer에서 registerParams/checkDuplicateParams 등 (start, len) 시그니처 호출에 사용.
    pub fn functionParamsList(self: *const Ast, node: Node) NodeList {
        const params_slot: u32 = switch (node.tag) {
            .arrow_function_expression => 0,
            .function_declaration, .function_expression, .function, .method_definition => 1,
            else => return .{ .start = 0, .len = 0 },
        };
        if (node.data.extra + params_slot >= self.extra_data.items.len) return .{ .start = 0, .len = 0 };
        const params_idx: NodeIndex = @fromBackingInt(@intCast(self.extra_data.items[node.data.extra + params_slot]));
        if (params_idx.isNone() or @backingInt(params_idx) >= self.nodes.items.len) return .{ .start = 0, .len = 0 };
        const params_node = self.getNode(params_idx);
        if (params_node.tag != .formal_parameters) return .{ .start = 0, .len = 0 };
        return params_node.data.list;
    }

    /// 함수형 노드의 body NodeIndex 를 반환한다.
    /// 지원 태그: function_declaration / function_expression / function /
    /// arrow_function_expression / method_definition. arrow 는 extra[1], 나머지는 extra[2].
    /// (params 슬롯 다음 칸 — `functionParamsList` 와 같은 슬롯 규칙.)
    /// body 가 없거나 잘못된 경우 null.
    /// ECMA-262 IsAnonymousFunctionDefinition: the binding it initializes
    /// becomes the function's or class's `.name`.
    pub fn isAnonymousFunctionDefinition(self: *const Ast, idx: NodeIndex) bool {
        var current = idx;
        while (!current.isNone() and @backingInt(current) < self.nodes.items.len) {
            const node = self.getNode(current);
            switch (node.tag) {
                .parenthesized_expression => current = node.data.unary.operand,
                .arrow_function_expression => return true,
                // Declarations are anonymous only as `export default`.
                .function_expression, .function_declaration => return self.readExtraNode(node.data.extra, FunctionExtra.name).isNone(),
                .class_expression, .class_declaration => return self.readExtraNode(node.data.extra, ClassExtra.name).isNone(),
                else => return false,
            }
        }
        return false;
    }

    pub fn functionBodyBlock(self: *const Ast, node: Node) ?NodeIndex {
        const body_slot: u32 = switch (node.tag) {
            .arrow_function_expression => 1,
            .function_declaration, .function_expression, .function, .method_definition => 2,
            else => return null,
        };
        if (!self.hasExtra(node.data.extra, body_slot)) return null;
        const body_idx = self.readExtraNode(node.data.extra, body_slot);
        if (body_idx.isNone()) return null;
        return body_idx;
    }

    /// A non-ambient TypeScript signature stays in the source AST for type
    /// consumers, but owns no runtime export, declaration or parameter scope.
    pub fn isTypeOnlySignature(self: *const Ast, node: Node) bool {
        if (!self.is_typescript) return false;
        const ambient_mask: u32 = switch (node.tag) {
            .function_declaration => FunctionFlags.is_ambient,
            .method_definition => MethodFlags.is_ambient,
            else => return false,
        };
        return self.hasExtra(node.data.extra, FunctionExtra.flags) and
            self.functionBodyBlock(node) == null and
            self.readExtra(node.data.extra, FunctionExtra.flags) & ambient_mask == 0;
    }

    /// A statement that exists only for the type checker.
    pub fn isTypeOnlyStatement(self: *const Ast, node: Node) bool {
        return node.tag.isTypeOnlyDeclaration() or self.isTypeOnlySignature(node);
    }

    /// A class member that exists only for the type checker: a signature, an
    /// `abstract`/`declare` field or an uninitialized Flow variance field.
    pub fn isTypeOnlyMember(self: *const Ast, node: Node) bool {
        return switch (node.tag) {
            .property_definition, .accessor_property => self.readExtra(node.data.extra, PropertyExtra.flags) & PropertyFlags.type_only != 0,
            else => self.isTypeOnlySignature(node),
        };
    }

    /// 함수형 노드의 파라미터 슬라이스를 반환한다 (각 element는 NodeIndex의 raw u32).
    /// 지원 태그: function_declaration / function_expression / function /
    /// arrow_function_expression / method_definition.
    /// 모두 `formal_parameters` 노드를 unwrap (arrow는 extra[0], 나머지는 extra[1]).
    /// formal_parameters 노드가 비어 있거나 params가 없으면 빈 슬라이스 반환.
    pub fn functionParams(self: *const Ast, node: Node) []const u32 {
        const params_slot: u32 = switch (node.tag) {
            .arrow_function_expression => 0,
            .function_declaration, .function_expression, .function, .method_definition => 1,
            else => return &[_]u32{},
        };
        const params_idx: NodeIndex = @fromBackingInt(@intCast(self.extra_data.items[node.data.extra + params_slot]));
        if (params_idx.isNone()) return &[_]u32{};
        const params_node = self.getNode(params_idx);
        if (params_node.tag != .formal_parameters) return &[_]u32{};
        const list = params_node.data.list;
        if (list.len == 0) return &[_]u32{};
        return self.extra_data.items[list.start .. list.start + list.len];
    }

    /// binding-pattern 컨테이너의 elements와 rest를 분리해 반환한다.
    /// 모든 walker가 이 helper 한 곳을 거치면 rest 태그 case set이 캡슐화되어
    /// 새 walker 추가 시 누락 위험이 사라진다.
    pub const ContainerRestSplit = struct {
        /// rest의 inner binding. rest가 없거나 컨테이너 노드가 아니면 null.
        rest_operand: ?NodeIndex,
        /// rest를 제외한 일반 element들의 raw 인덱스 슬라이스.
        elements: []const u32,
    };

    /// binding-pattern 컨테이너(array_pattern / object_pattern / formal_parameters /
    /// array_assignment_target / object_assignment_target)의 NodeList에서
    /// 마지막 element가 rest 노드(rest_element / binding_rest_element /
    /// assignment_target_rest)인지 검사하고 분리해 반환한다.
    /// 호출자는 보통 switch arm 안에서 컨테이너 태그를 이미 확인했으므로 NodeList만 넘긴다.
    pub inline fn nodeListSplitRest(self: *const Ast, list: NodeList) ContainerRestSplit {
        const empty: ContainerRestSplit = .{ .rest_operand = null, .elements = &[_]u32{} };
        if (list.len == 0) return empty;
        if (list.start + list.len > self.extra_data.items.len) return empty;
        const all = self.extra_data.items[list.start .. list.start + list.len];
        const last_idx: NodeIndex = @fromBackingInt(@intCast(all[all.len - 1]));
        if (last_idx.isNone() or @backingInt(last_idx) >= self.nodes.items.len) {
            return .{ .rest_operand = null, .elements = all };
        }
        const last_node = self.getNode(last_idx);
        return switch (last_node.tag) {
            .rest_element, .binding_rest_element, .assignment_target_rest => .{
                .rest_operand = last_node.data.unary.operand,
                .elements = all[0 .. all.len - 1],
            },
            else => .{ .rest_operand = null, .elements = all },
        };
    }

    /// extra_data에 값을 추가하고 시작 인덱스를 반환한다.
    pub fn addExtra(self: *Ast, value: u32) !u32 {
        const index: u32 = @intCast(self.extra_data.items.len);
        try self.extra_data.append(self.allocator, value);
        return index;
    }

    /// extra_data에 NodeIndex 리스트를 추가한다.
    /// 한 번의 capacity check로 전체 리스트를 추가 (O(1) alloc check).
    pub fn addNodeList(self: *Ast, indices: []const NodeIndex) !NodeList {
        const start: u32 = @intCast(self.extra_data.items.len);
        const len: u32 = @intCast(indices.len);
        try self.extra_data.ensureUnusedCapacity(self.allocator, len);
        for (indices) |idx| {
            self.extra_data.appendAssumeCapacity(@backingInt(idx));
        }
        return .{ .start = start, .len = len };
    }

    /// extra_data에 여러 u32 값을 한 번에 추가하고 시작 인덱스를 반환한다.
    /// 한 번의 capacity check로 전체를 추가 (개별 addExtra N번보다 효율적).
    pub fn addExtras(self: *Ast, values: []const u32) !u32 {
        const start: u32 = @intCast(self.extra_data.items.len);
        try self.extra_data.ensureUnusedCapacity(self.allocator, values.len);
        for (values) |v| {
            self.extra_data.appendAssumeCapacity(v);
        }
        return start;
    }

    /// extra_data에서 u32 값을 읽는다. 범위 밖이면 0 반환.
    pub fn readExtra(self: *const Ast, base: u32, offset: u32) u32 {
        const idx = base + offset;
        if (idx >= self.extra_data.items.len) return 0;
        return self.extra_data.items[idx];
    }

    /// extra_data에서 NodeIndex를 읽는다. 범위 밖이면 NodeIndex.none.
    pub fn readExtraNode(self: *const Ast, base: u32, offset: u32) NodeIndex {
        return @fromBackingInt(@intCast(self.readExtra(base, offset)));
    }

    /// `readExtraNode` 의 bounds-check 생략 버전. caller 가 `base + offset` 이 valid 함을
    /// 외부 invariant 로 보장할 때 사용 (예: list iteration 에서 \[start, start+len) 가
    /// 이미 검증된 경우). hot loop 에서 매 iteration 의 추가 branch 회피.
    pub fn readExtraNodeUnchecked(self: *const Ast, base: u32, offset: u32) NodeIndex {
        return @fromBackingInt(@intCast(self.extra_data.items[base + offset]));
    }

    /// `void 0`: always undefined, and nothing is lost without it.
    pub fn isVoidLiteral(self: *const Ast, node: Node) bool {
        if (node.tag != .unary_expression or !self.hasExtra(node.data.extra, 1)) return false;
        const operator: @import("../lexer/token.zig").Kind = @fromBackingInt(@intCast(@as(u8, @truncate(self.readExtra(node.data.extra, 1)))));
        const operand = self.readExtraNode(node.data.extra, 0);
        return operator == .kw_void and !operand.isNone() and self.getNode(operand).tag == .numeric_literal;
    }

    /// extra_data가 base+max_offset까지 유효한지 확인.
    pub fn hasExtra(self: *const Ast, base: u32, max_offset: u32) bool {
        return base + max_offset < self.extra_data.items.len;
    }

    /// extra_data 의 \[start, start+len) 구간을 NodeIndex 로 순회. realloc-safe —
    /// 매 `next()` 호출이 `extra_data.items` 를 다시 읽어 `start + i` 위치의 현재 값을 반환.
    /// caller 가 iteration 중 `addNode` / `addExtras` 등으로 extra_data 를 grow 시켜도
    /// 안전 (#2422 의 slice-capture-then-recurse 버그 회피 표준 패턴).
    /// `start + len` 은 caller 가 list 생성 시점에 검증된 값이므로 unchecked 접근.
    pub fn iterateExtraList(self: *const Ast, list: NodeList) ExtraListIter {
        return .{ .ast = self, .start = list.start, .len = list.len };
    }

    pub const ExtraListIter = struct {
        ast: *const Ast,
        start: u32,
        len: u32,
        i: u32 = 0,

        pub fn next(self: *ExtraListIter) ?NodeIndex {
            if (self.i >= self.len) return null;
            const node = self.ast.readExtraNodeUnchecked(self.start, self.i);
            self.i += 1;
            return node;
        }
    };

    /// span이 가리키는 소스 텍스트를 반환한다.
    /// source와 string_table 모두 지원 (getText에 위임).
    pub fn getSourceText(self: *const Ast, span: Span) []const u8 {
        return self.getText(span);
    }

    /// identifier 류 노드의 "이름" 텍스트 (#4218).
    ///
    /// transformer 가 합성한 식별자(es_helpers.makeTempVarRef 등)는 sourcemap
    /// 용으로 node.span 을 원본 소스 위치로 유지하고 실제 이름은
    /// data.string_ref(string_table) 에만 둘 수 있다. codegen 은 string_ref 를
    /// 정본으로 출력하므로 이름 해석(semantic)도 string_ref 가 string_table
    /// 참조면 그쪽을 읽어야 한다 — span 으로 읽으면 원본 텍스트(`o.a?.b` 등)가
    /// 이름이 되어 미해결 참조가 되고, bundle 의 post-transform 재분석에서
    /// temp 선언만 심볼을 얻어 tree-shake 오삭제/반쪽 rename 이 발생했다.
    /// 파서 생성 노드는 string_ref == span 이라 동작 불변.
    pub fn identifierNameText(self: *const Ast, node: Node) []const u8 {
        return self.getText(self.identifierNameSpan(node));
    }

    /// The semantic name and its bounds share this selection with codegen.
    /// A generated identifier's diagnostic source span may name another token.
    pub fn identifierNameSpan(self: *const Ast, node: Node) Span {
        _ = self;
        const ref = node.data.string_ref;
        return if (ref.start & STRING_TABLE_BIT != 0) ref else node.span;
    }

    /// 합성 문자열을 string_table에 추가하고, 이를 가리키는 Span을 반환한다.
    /// 반환된 Span의 start에는 bit 31이 설정되어 getText()가 string_table에서 읽도록 한다.
    ///
    /// 사용 예:
    ///   const span = try ast.addString("React");
    ///   // 나중에 ast.getText(span)으로 "React" 반환
    pub fn addString(self: *Ast, text: []const u8) !Span {
        const adapter = SpanLookupAdapter{ .table = &self.string_table };
        const ctx = SpanCtx{ .table = &self.string_table };

        // hit path: string_table / map 둘 다 read-only.
        if (self.string_interns.getKeyAdapted(text, adapter)) |span| {
            self.string_intern_hits +|= 1;
            self.string_intern_bytes_saved +|= @intCast(text.len);
            return span;
        }

        // miss path 의 fail-atomicity:
        //   1. intern map 의 capacity 부터 reserve (실패 → string_table 무상태)
        //   2. string_table append (실패 → reserved capacity 만 남음, 무해)
        //   3. assumeCapacity 로 intern put (alloc 없음 → 실패 불가)
        // 어느 단계가 OOM 으로 실패해도 두 자료구조는 일관 상태 유지.
        try self.string_interns.ensureUnusedCapacityContext(self.allocator, 1, ctx);

        std.debug.assert(self.string_table.items.len + text.len < STRING_TABLE_BIT);
        const start: u32 = @intCast(self.string_table.items.len);

        // text 가 string_table 자기 자신의 슬라이스일 수 있다. appendSlice 가 realloc 을
        // 일으키면 text.ptr 이 dangling 이 되고, 같은 allocation 내 memcpy 는 debug 모드에서
        // alias panic. offset 을 먼저 저장한 뒤 realloc 후 같은 offset 에서 byte 단위 복사.
        const table_base = self.string_table.items.ptr;
        const base_addr = @intFromPtr(table_base);
        const items_end = base_addr + self.string_table.items.len;
        const tp = @intFromPtr(text.ptr);
        const text_in_table = tp >= base_addr and tp + text.len <= items_end;

        if (text_in_table) {
            const offset: usize = tp - base_addr;
            try self.string_table.ensureUnusedCapacity(self.allocator, text.len);
            const dest_start = self.string_table.items.len;
            self.string_table.items.len = dest_start + text.len;
            var i: usize = 0;
            while (i < text.len) : (i += 1) {
                self.string_table.items[dest_start + i] = self.string_table.items[offset + i];
            }
        } else {
            try self.string_table.appendSlice(self.allocator, text);
        }

        const end: u32 = @intCast(self.string_table.items.len);
        const span = Span{
            .start = start | STRING_TABLE_BIT,
            .end = end | STRING_TABLE_BIT,
        };

        // text.ptr 이 self-slice 였을 경우 위 ensureUnusedCapacity 가 realloc 을 일으켜
        // dangling 됐을 수 있다. 방금 append 한 영역의 stable slice 로 lookup 한다 — byte
        // 본문은 동일하므로 hash/eql 결과 같음.
        const lookup_text = self.string_table.items[start .. start + text.len];
        const gop = self.string_interns.getOrPutAssumeCapacityAdapted(lookup_text, adapter);
        std.debug.assert(!gop.found_existing);
        gop.key_ptr.* = span;

        self.string_intern_misses +|= 1;
        self.string_intern_bytes_overhead +|= @intCast(text.len);
        return span;
    }

    /// 같은 텍스트라도 매 호출마다 새 위치를 준다. 임시 변수의 이름이 함수마다
    /// 재사용되어도 생성된 변수의 정체성을 Span으로 구별할 때 사용한다.
    /// 일반 문자열 interning 표에는 넣지 않는다.
    pub fn addUniqueString(self: *Ast, text: []const u8) !Span {
        std.debug.assert(self.string_table.items.len + text.len < STRING_TABLE_BIT);
        const start: u32 = @intCast(self.string_table.items.len);
        // 호출자가 string_table의 조각을 넘겨도 append 중 realloc으로 원본이
        // 무효화되지 않도록 원래 offset을 기억한다.
        const table_base = self.string_table.items.ptr;
        const base_addr = @intFromPtr(table_base);
        const items_end = base_addr + self.string_table.items.len;
        const tp = @intFromPtr(text.ptr);
        const text_in_table = tp >= base_addr and tp + text.len <= items_end;
        if (text_in_table) {
            const offset: usize = tp - base_addr;
            try self.string_table.ensureUnusedCapacity(self.allocator, text.len);
            self.string_table.items.len += text.len;
            for (0..text.len) |i| self.string_table.items[start + i] = self.string_table.items[offset + i];
        } else {
            try self.string_table.appendSlice(self.allocator, text);
        }
        return .{ .start = start | STRING_TABLE_BIT, .end = @as(u32, @intCast(self.string_table.items.len)) | STRING_TABLE_BIT };
    }

    /// Span이 가리키는 텍스트를 반환한다.
    /// bit 31이 설정되어 있으면 string_table에서, 아니면 source에서 읽는다.
    /// 기존 getSourceText와 달리, 합성 문자열도 투명하게 처리한다.
    /// string_literal의 raw 텍스트에서 따옴표를 제거한 specifier 반환.
    /// "path" → path, 'path' → path. 따옴표가 없으면 그대로 반환.
    pub fn stripStringQuotes(raw: []const u8) []const u8 {
        if (raw.len >= 2 and (raw[0] == '"' or raw[0] == '\''))
            return raw[1 .. raw.len - 1];
        return raw;
    }

    pub fn getText(self: *const Ast, span: Span) []const u8 {
        if (span.start & STRING_TABLE_BIT != 0) {
            // string_table 참조
            const start = span.start & ~STRING_TABLE_BIT;
            const end = span.end & ~STRING_TABLE_BIT;
            return self.string_table.items[start..end];
        }
        return self.source[span.start..span.end];
    }

    /// `getText` 와 같지만, span 이 `string_table` 을 가리키면 (transformer 가 `addString`
    /// 으로 만든 synthetic 이름 — runtime helper / JSX runtime import 등) `allocator` 로
    /// owned 복사를 반환한다. `string_table` 은 후속 transform/link 단계에서 reallocate/free
    /// 될 수 있어, raw 슬라이스를 parse 이후까지 들고 가면 dangling → 출력에 `0xaa` 등
    /// garbage 가 섞인다 (#3100). source span 은 `source` 가 안 움직이므로 그대로 반환.
    pub fn getTextStable(self: *const Ast, allocator: std.mem.Allocator, span: Span) ![]const u8 {
        const text = self.getText(span);
        if (span.start & STRING_TABLE_BIT != 0) return allocator.dupe(u8, text);
        return text;
    }

    /// object_property 노드에서 value 위치 노드를 반환한다.
    /// shorthand `{ x }` 는 right 가 none → key (left) 가 곧 value.
    /// 그 외 explicit `{ k: v }` 는 right 가 value.
    pub fn objectPropertyValue(prop: Node) NodeIndex {
        return if (prop.data.binary.right.isNone()) prop.data.binary.left else prop.data.binary.right;
    }

    /// object/method/class key 노드에서 정적 이름을 디코드된 owned UTF-8 로 추출한다.
    /// identifier 계열, string_literal (escape 디코드), numeric_literal,
    /// computed_property_key (literal inner) 까지 처리. 그 외 (computed expr)
    /// 는 null. caller 가 반환된 slice 를 free 한다. invalid string literal
    /// (불완전 escape 등) 도 null.
    pub fn staticKeyName(
        self: *const Ast,
        alloc: std.mem.Allocator,
        key_idx: NodeIndex,
    ) std.mem.Allocator.Error!?[]u8 {
        if (key_idx.isNone() or @backingInt(key_idx) >= self.nodes.items.len) return null;
        const n = self.getNode(key_idx);
        return switch (n.tag) {
            .identifier_reference, .binding_identifier, .private_identifier => try alloc.dupe(u8, self.getText(n.data.string_ref)),
            .numeric_literal => try alloc.dupe(u8, self.getText(n.span)),
            .string_literal => try decodeStringLiteralKey(self, alloc, key_idx),
            .computed_property_key => blk: {
                const inner = n.data.unary.operand;
                if (inner.isNone()) break :blk null;
                const inner_n = self.getNode(inner);
                break :blk switch (inner_n.tag) {
                    .string_literal => try decodeStringLiteralKey(self, alloc, inner),
                    .numeric_literal => try alloc.dupe(u8, self.getText(inner_n.span)),
                    else => null,
                };
            },
            else => null,
        };
    }

    /// object/method/class key 노드에서 non-computed 정적 이름만 추출한다.
    /// `staticKeyName` 은 codegen/contextual-name 용도로 computed literal 도 해석하지만,
    /// class constructor / object `__proto__` early error 의 PropName 규칙에서는
    /// ComputedPropertyName 이 empty 로 취급되어야 한다.
    pub fn directStaticKeyName(
        self: *const Ast,
        alloc: std.mem.Allocator,
        key_idx: NodeIndex,
    ) std.mem.Allocator.Error!?[]u8 {
        if (key_idx.isNone() or @backingInt(key_idx) >= self.nodes.items.len) return null;
        const key = self.getNode(key_idx);
        if (key.tag == .computed_property_key) return null;
        if (key.tag == .identifier_reference or key.tag == .binding_identifier) {
            const raw = self.identifierNameText(key);
            if (std.mem.indexOfScalar(u8, raw, '\\') == null) return try alloc.dupe(u8, raw);
            const scratch = try alloc.alloc(u8, raw.len);
            defer alloc.free(scratch);
            const decoded = @import("../lexer/scanner.zig").Scanner.decodeIdentifierEscapesInto(raw, scratch) orelse raw;
            return try alloc.dupe(u8, decoded);
        }
        return self.staticKeyName(alloc, key_idx);
    }
};

fn decodeStringLiteralKey(
    ast: *const Ast,
    alloc: std.mem.Allocator,
    idx: NodeIndex,
) std.mem.Allocator.Error!?[]u8 {
    const n = ast.getNode(idx);
    return string_escape.decodeJsStringLiteral(alloc, ast.getText(n.span)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidStringLiteral, error.InvalidEscape => null,
    };
}

// ============================================================
// Function Declaration Flags (extra_data에 저장되는 비트 플래그)
// parser와 semantic analyzer가 공유.
// ============================================================

/// function declaration/expression의 flags 비트.
/// 실제 extra 레이아웃은 `FunctionExtra` 참고 (params 는 wrapper 노드 1슬롯).
/// yield_expression 의 `data.unary.flags`. 파서·codegen·transformer 세 곳이 같은
/// 비트를 읽으므로 매직 숫자(`flags & 1`) 대신 여기를 쓴다.
pub const YieldFlags = struct {
    /// `yield* x` (delegate). 없으면 평범한 `yield x`.
    pub const is_delegate: u16 = 0x01;
};

pub const FunctionFlags = struct {
    pub const is_async: u32 = 0x01;
    pub const is_generator: u32 = 0x02;
    pub const no_side_effects: u32 = 0x04; // @__NO_SIDE_EFFECTS__
    /// A transform emitted a scoped NamedEvaluation helper for this declaration.
    /// Codegen must not append another helper using the later emitted alias.
    pub const name_preserved: u32 = 0x08;
    pub const is_ambient: u32 = 0x10;
};

/// function_declaration / function_expression extras 레이아웃: [name, params, body, flags, return_type].
/// 매직 offset 숫자 (`readU32(e, 3)`) 대신 `FunctionExtra.flags` 사용.
pub const FunctionExtra = struct {
    pub const name: u32 = 0;
    pub const params: u32 = 1;
    pub const body: u32 = 2;
    pub const flags: u32 = 3;
    pub const return_type: u32 = 4;
};

/// The optional runtime prelude is part of the canonical AST graph. It shares
/// the enum IIFE's existing function scope and is emitted before member actions.
pub const EnumExtra = struct {
    pub const name: u32 = 0;
    pub const members_start: u32 = 1;
    pub const members_len: u32 = 2;
    pub const flags: u32 = 3;
    pub const runtime_prelude: u32 = 4;
};

/// method_definition의 flags 비트 (extra[3] u16).
/// parser/object.zig + parser/class.zig에서 동일하게 기록하고 semantic/transformer가 읽음.
pub const MethodFlags = struct {
    pub const is_static: u32 = 0x01;
    pub const is_getter: u32 = 0x02;
    pub const is_setter: u32 = 0x04;
    pub const is_async: u32 = 0x08;
    pub const is_generator: u32 = 0x10;
    pub const is_abstract: u32 = 0x20;
    pub const is_declare: u32 = 0x40;
    pub const is_ambient: u32 = 0x80;
};

/// JS numeric literal 텍스트 → f64. `0x` / `0o` / `0b` prefix 와 십진/지수 모두 처리.
/// minify (binary fold) 와 codegen (truthy 판정) 모두에서 사용 — 한 곳에서 정의해
/// prefix 처리 drift 를 막는다.
pub fn parseNumericText(text: []const u8) ?f64 {
    if (text.len == 0) return null;
    if (text.len >= 2 and text[0] == '0') {
        const digits = text[2..];
        const v: u64 = switch (text[1]) {
            'x', 'X' => std.fmt.parseInt(u64, digits, 16) catch return null,
            'o', 'O' => std.fmt.parseInt(u64, digits, 8) catch return null,
            'b', 'B' => std.fmt.parseInt(u64, digits, 2) catch return null,
            else => return std.fmt.parseFloat(f64, text) catch null,
        };
        return @floatFromInt(v);
    }
    return std.fmt.parseFloat(f64, text) catch null;
}

/// `get x() {}` plain accessor 판별 — async/generator/setter 비트 모두 0.
/// CJS lazy-getter 패턴 (RN core `module.exports = { get X() {} }`) 인식 + 같은
/// 모양 검사가 추가될 때 단일 술어로 공유. (#2683)
pub inline fn isPlainGetterFlags(flags: u32) bool {
    const others = MethodFlags.is_setter | MethodFlags.is_async | MethodFlags.is_generator;
    return (flags & MethodFlags.is_getter) != 0 and (flags & others) == 0;
}

/// method_definition → function_declaration/expression으로 추출할 때
/// async/generator 비트를 FunctionFlags 위치로 옮긴다.
/// 두 공간의 비트 위치가 달라 복사할 때마다 같은 매핑이 반복되던 것을 한 곳에 모았다.
/// (method의 static/getter/setter 비트는 function에 해당 개념 없음 — 폐기)
pub fn methodFlagsToFunctionFlags(method_flags: u32) u32 {
    var fn_flags: u32 = 0;
    if ((method_flags & MethodFlags.is_async) != 0) fn_flags |= FunctionFlags.is_async;
    if ((method_flags & MethodFlags.is_generator) != 0) fn_flags |= FunctionFlags.is_generator;
    return fn_flags;
}

/// method_definition extras 레이아웃: [key, params, body, flags, deco_start, deco_len] (#1513).
/// 매직 offset 숫자 (`readU32(e, 3)`) 대신 `MethodExtra.flags` 사용.
pub const MethodExtra = struct {
    pub const key: u32 = 0;
    pub const params: u32 = 1;
    pub const body: u32 = 2;
    pub const flags: u32 = 3;
    pub const deco_start: u32 = 4;
    pub const deco_len: u32 = 5;
};

/// property_definition / accessor_property extras 레이아웃: [key, init, flags, deco_start, deco_len] (#1513).
pub const PropertyExtra = struct {
    pub const key: u32 = 0;
    pub const init: u32 = 1;
    pub const flags: u32 = 2;
    pub const deco_start: u32 = 3;
    pub const deco_len: u32 = 4;
};

/// property_definition / accessor_property의 flags 비트 (PropertyExtra.flags).
/// class member parser가 method/property를 같은 함수에서 파싱하므로
/// `MethodFlags`와 비트 위치를 공유한다. property에서 의미있는 비트만 expose.
/// (getter/setter/async/generator는 method 전용 — property에선 parser가 기록하지 않음)
pub const PropertyFlags = struct {
    pub const is_static: u32 = 0x01;
    pub const is_abstract: u32 = 0x20;
    pub const is_declare: u32 = 0x40;
    /// Flow covariant(+)/contravariant(-) field without an initializer.
    pub const flow_variance: u32 = 0x80;
    pub const type_only: u32 = is_abstract | is_declare | flow_variance;
};

/// class_declaration / class_expression extras 레이아웃:
/// [name, super, body, type_params, impl_start, impl_len, deco_start, deco_len] (#1513).
pub const ClassExtra = struct {
    pub const name: u32 = 0;
    pub const super: u32 = 1;
    pub const body: u32 = 2;
    pub const type_params: u32 = 3;
    pub const impl_start: u32 = 4;
    pub const impl_len: u32 = 5;
    pub const deco_start: u32 = 6;
    pub const deco_len: u32 = 7;
};

/// formal_parameter extras 레이아웃: [pattern, type_ann, default, flags, deco_start, deco_len] (#1513).
pub const FormalParameterExtra = struct {
    pub const pattern: u32 = 0;
    pub const type_ann: u32 = 1;
    pub const default: u32 = 2;
    pub const flags: u32 = 3;
    pub const deco_start: u32 = 4;
    pub const deco_len: u32 = 5;
};

/// call_expression / new_expression의 flags 비트 (D082).
/// extra: [callee, args_start, args_len, flags]
pub const CallFlags = struct {
    pub const is_pure: u32 = 0x01; // @__PURE__ / #__PURE__
    pub const optional_chain: u32 = 0x02; // a?.()
    /// new_expression 전용: 인자 절(괄호)이 있었는가. `new a()` (= `new MemberExpression
    /// Arguments`, MemberExpression) 면 set, `new a`/`new new a()` 의 바깥 new (= NewExpression)
    /// 면 unset. trailing optional chain(`new ...?.x`)의 base 체인 head 가 인자 없는 new 면
    /// SyntaxError — ECMAScript 상 OptionalChain base 는 MemberExpression/CallExpression 만 가능.
    /// parse-time 전용(finishNewExpressionWithArgs set, optionalChainArglessNewHead read);
    /// codegen/transformer 는 미사용.
    pub const had_arguments: u32 = 0x04;
    /// new_expression 전용: callee 에 optional chain(`?.`)이 있었는가 (`new a?.b`). 이건
    /// SyntaxError 라서 parseNewCallee 가 그 자리에서 ZNTC0623 을 보고하고, 복구를 위해 `?.` 를
    /// **비-optional 멤버로 소비**한다 — 그래서 callee 서브트리에는 optional 흔적이 남지 않는다.
    /// 이 비트가 그 잃어버린 구조 정보를 new 노드에 보존한다. trailing `?.`(`new a?.b\`x\`?.c`)를
    /// 검사하는 postfix 루프가 같은 new 에 대해 623 을 또 보고하지 않도록 하는 데 쓴다 (#4048).
    /// parse-time 전용; codegen/transformer 는 미사용.
    pub const callee_optional_chain: u32 = 0x08;
    /// transformer 전용: 바로 앞에서 만든 객체에 자기 속성 하나를 정의하는 호출
    /// (`(_a = {}, __publicField(_a, key, value), _a)`). 그 객체를 아무도 읽지 않으면 필요 없다.
    /// `is_pure` 와 달리 이 호출만 따로 지울 수는 없다.
    pub const defines_own: u32 = 0x10;
    /// transformer 전용: 그 속성의 computed key 를 이름으로 바꾸는 호출. `{ [key]: value }` 가 그렇듯
    /// key 가 순수하면 순수하다.
    pub const converts_key: u32 = 0x20;
};

/// static_member_expression / computed_member_expression / private_field_expression의 flags (D082).
/// extra: [object, property, flags]
pub const MemberFlags = struct {
    pub const optional_chain: u32 = 0x01; // a?.b, a?.[b]
};

/// member/call spine 이 (TS/Flow type wrapper + chain_expression 을 통과하되 paren 은 경계로
/// 두고) optional `?.` 로 시작/연속되는지. paren 은 optional chain 을 끊으므로(`(a?.b).c` 의
/// `.c` 는 None) 통과하지 않는다. type wrapper(`as T`/`<T>x`/`!`)·chain_expression 은 체인을
/// 안 끊어 통과한다. codegen(괄호 재유도: `objectContinuesOptionalChain`)과 transformer(타입
/// 래퍼 통과 optional 검출: `spineHasOptionalChainThroughTypeWrappers`)의 공용 단일 구현.
pub fn spineHasOptionalChain(ast: *const Ast, idx: NodeIndex) bool {
    const extras = ast.extra_data.items;
    var cur = idx;
    var guard: u32 = 0;
    while (guard < 100_000) : (guard += 1) {
        if (cur.isNone() or @backingInt(cur) >= ast.nodes.items.len) return false;
        const n = ast.getNode(cur);
        if (n.tag == .chain_expression or Node.Tag.isTransparentTypeWrapper(n.tag)) {
            cur = n.data.unary.operand;
            continue;
        }
        switch (n.tag) {
            .static_member_expression, .computed_member_expression, .private_field_expression => {
                const e = n.data.extra;
                if (e + 2 >= extras.len) return false; // 불완전 노드 — 체인 끊김(extras[e] 미보장 oob 방지)
                if ((extras[e + 2] & MemberFlags.optional_chain) != 0) return true;
                cur = @fromBackingInt(@intCast(extras[e])); // object
            },
            .call_expression => {
                const e = n.data.extra;
                if (e + 3 >= extras.len) return false;
                if ((extras[e + 3] & CallFlags.optional_chain) != 0) return true;
                cur = @fromBackingInt(@intCast(extras[e])); // callee
            },
            else => return false, // identifier / paren(체인 끊김) / 기타 head
        }
    }
    return false;
}

/// with_statement 의 `binary.flags`.
pub const WithFlags = struct {
    /// 파서가 원본에서 읽은 `with`. 노드를 복사해도 함께 따라가므로, 변환이 끝난 뒤에도
    /// AST 플러그인이 새로 만든 `with`(이 비트가 없다)와 구별할 수 있다.
    pub const source: u16 = 0x01;
};

/// unary_expression의 flags (D082).
/// extra: [operand, operator_and_flags]
/// operator_and_flags: bits [0-7] = operator Kind, bit 8 = postfix, bits [16-31] = 확장 플래그
pub const UnaryFlags = struct {
    pub const postfix: u32 = 0x100; // x++ / x--

    pub fn isPostfix(flags: u32) bool {
        return (flags & postfix) != 0;
    }
};

/// jsx_attribute 의 binary.flags.
pub const JsxAttributeFlags = struct {
    /// `name="value"`. JS 문자열이 아니다: `\` 는 글자이고 HTML entity 를 쓴다.
    /// `name={"value"}` 도 string_literal 노드라 이 표시로만 구분된다.
    pub const quoted: u16 = 0x01;
};

/// arrow_function_expression의 flags (D082).
/// 실제 extra 레이아웃은 `ArrowExtra` 참고.
pub const ArrowFlags = struct {
    pub const is_async: u32 = 0x01;
    pub const no_side_effects: u32 = 0x02; // @__NO_SIDE_EFFECTS__
};

/// arrow_function_expression extras 레이아웃: [params, body, flags].
/// 매직 offset 숫자 (`readU32(e, 2)`) 대신 `ArrowExtra.flags` 사용.
pub const ArrowExtra = struct {
    pub const params: u32 = 0;
    pub const body: u32 = 1;
    pub const flags: u32 = 2;
};

/// tagged_template_expression의 flags (D082).
/// extra: [tag, template, flags]
pub const TaggedTemplateFlags = struct {
    pub const is_pure: u32 = 0x01; // @__PURE__
};

/// variable_declaration의 kind. extra[0]에 u32로 저장.
/// 매직넘버(0~4) 대신 typed enum 사용. 값은 wire-compat 유지를 위해 고정.
pub const VariableDeclarationKind = enum(u32) {
    @"var" = 0,
    let = 1,
    @"const" = 2,
    using = 3,
    await_using = 4,

    pub inline fn fromU32(v: u32) VariableDeclarationKind {
        return switch (v) {
            0 => .@"var",
            1 => .let,
            2 => .@"const",
            3 => .using,
            4 => .await_using,
            else => .@"var", // 미지값은 var로 fallback (parser fallback과 일치)
        };
    }

    pub inline fn isLexical(self: VariableDeclarationKind) bool {
        return self != .@"var";
    }

    pub inline fn isUsing(self: VariableDeclarationKind) bool {
        return self == .using or self == .await_using;
    }
};

test "restore takes back every change since the copy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ast = Ast.init(a, "");
    const name = try ast.addString("before");
    const leaf = try ast.addNode(.{ .tag = .identifier_reference, .span = name, .data = .{ .string_ref = name } });
    const list = try ast.addNodeList(&.{leaf});
    const root = try ast.addNode(.{ .tag = .program, .span = name, .data = .{ .list = list } });
    ast.transformed_root = root;

    var other = std.heap.ArenaAllocator.init(std.testing.allocator);
    const copy = try ast.cloneForOutput(other.allocator());
    ast.nodes.items[@backingInt(leaf)].tag = .null_literal;
    ast.extra_data.items[list.start] = @backingInt(root);
    for (0..200) |i| {
        const added = try ast.addString(try std.fmt.allocPrint(a, "added{d}", .{i}));
        _ = try ast.addNodeList(&.{try ast.addNode(.{ .tag = .identifier_reference, .span = added, .data = .{ .string_ref = added } })});
    }
    ast.transformed_root = leaf;
    ast.restore(&copy);
    other.deinit();

    try std.testing.expectEqual(@as(usize, 2), ast.nodes.items.len);
    try std.testing.expectEqual(Node.Tag.identifier_reference, ast.getNode(leaf).tag);
    try std.testing.expectEqualSlices(u32, &.{@backingInt(leaf)}, ast.extra_data.items[list.start..][0..list.len]);
    try std.testing.expectEqualStrings("before", ast.string_table.items);
    try std.testing.expectEqual(@as(?NodeIndex, root), ast.transformed_root);
    // The names that are left are still shared, and a name that is gone is not.
    try std.testing.expectEqual(name, try ast.addString("before"));
    try std.testing.expectEqualStrings("added7", ast.getText(try ast.addString("added7")));
}
