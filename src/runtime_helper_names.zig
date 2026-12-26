//! Runtime Helper 이름 테이블 — transformer/bundler 공용 abstraction.
//!
//! minify 모드에서 `__xxx` → `$xx` 축약 이름 매핑을 단일 소스로 관리한다.
//! transformer (AST identifier emit) 와 bundler (preamble + mangler reserved)
//! 양쪽이 **이 모듈에만 의존** — 서로에게 의존하지 않아 레이어 역전 없음.
//!
//! - `NAMES`: 각 helper 의 축약 이름 상수 (base_name 참조용).
//! - `PAIRS`: `(base_name, short)` 매핑 테이블. 단일 소스.
//! - `helperName(base, minify)`: transformer 가 AST identifier 이름 결정 시 호출.
//! - `ALL_SHORT_NAMES`: mangler 예약 / 테스트 iterate 용.
//!
//! 실제 preamble 문자열 템플릿 (`CJS_RUNTIME_MIN` 등) 은 `bundler/domain/emission/runtime/runtime_helpers.zig`
//! 에 유지된다 — bundler-only concern. 이 모듈은 **이름만** 담당.

const std = @import("std");

pub const NAMES = struct {
    // bundler interop
    pub const CJS_FACTORY_MIN = "$c"; // __commonJS — 호출 빈도 가장 높음 (모듈 wrapper 마다)
    // CJS 래퍼의 선호 파라미터 이름 (`$c(($e, $m) => {...})`). 모듈 안 이름과 충돌하면
    // emitter 가 suffix 를 붙인다. helper 가 아니라 파라미터라 PAIRS 에는 없지만
    // linker mangler 의 예약 대상이다 — [[CJS_WRAPPER_PARAM_NAMES]] (#4491, #4819).
    pub const CJS_WRAPPER_EXPORTS_MIN = "$e"; // exports (ESM_FACTORY_MIN 과 철자가 같다)
    pub const CJS_WRAPPER_MODULE_MIN = "$m"; // module
    pub const REQUIRE_MIN = "$r"; // __commonJS body 내부 function __require
    pub const ESM_FACTORY_MIN = "$e"; // __esm
    pub const EXPORT_MIN = "$x"; // __export
    pub const TOESM_MIN = "$tE"; // __toESM
    pub const TOCOMMONJS_MIN = "$tC"; // __toCommonJS
    // Object.* alias — __toESM/__export body 에서 참조.
    pub const CREATE_MIN = "$cr"; // __create
    pub const GET_PROTO_OF_MIN = "$gP"; // __getProtoOf
    pub const DEF_PROP_MIN = "$dp"; // __defProp
    pub const GET_OWN_PROP_NAMES_MIN = "$gN"; // __getOwnPropNames
    pub const GET_OWN_PROP_DESC_MIN = "$gD"; // __getOwnPropDesc
    pub const HAS_OWN_MIN = "$hO"; // __hasOwn
    pub const COPY_PROPS_MIN = "$cp"; // __copyProps
    // transformer-emitted downlevel (RN/ES5 타겟에서 다수 emit)
    pub const EXTENDS_MIN = "$eX"; // __extends (ES2015 class)
    pub const CLASS_CALL_CHECK_MIN = "$cC"; // __classCallCheck
    pub const CLASS_DEFINE_PROPERTY_MIN = "$cDp"; // __classDefineProperty
    pub const CLASS_METHODS_MIN = "$cM"; // __classMethods
    pub const SPREAD_PROPS_MIN = "$sPr"; // __spreadProps
    pub const SPREAD_VALUES_MIN = "$sVa"; // __spreadValues
    pub const CALL_SUPER_MIN = "$cS"; // __callSuper
    pub const SUPER_GET_MIN = "$sPg"; // __superGet
    pub const SUPER_SET_MIN = "$sPs"; // __superSet
    pub const ASSERT_THIS_INITIALIZED_MIN = "$aT"; // __assertThisInitialized
    pub const ASSERT_THIS_UNINITIALIZED_MIN = "$aU"; // __assertThisUninitialized
    pub const POSSIBLE_CONSTRUCTOR_RETURN_MIN = "$pR"; // __possibleConstructorReturn
    pub const NATIVE_CTOR_THIS_MIN = "$nC"; // __nativeCtorThis
    pub const TDZ_MIN = "$td"; // __tdz
    pub const READ_MIN = "$rd"; // __read
    pub const SUSPENSION_INVOKE_MIN = "$sI";
    pub const READINESS_ALL_MIN = "$tRa"; // __tlaReadyAll
    pub const ASYNC_MIN = "$aS"; // __async (async/await → generator)
    pub const ASYNC_VALUES_MIN = "$aV"; // __asyncValues (for-await-of)
    pub const YIELD_STAR_MIN = "$yS"; // __yieldStar (async generator 안 yield* 위임)
    /// __publicField — class field 하나마다 한 번씩 호출되므로 출현 빈도가 매우 높다.
    /// 축약이 빠져 있어 minify 산출물에서 13자 × 필드 수만큼 더 나갔다 (#4629 후속).
    pub const PUBLIC_FIELD_MIN = "$pb";
    pub const TO_PROPERTY_KEY_MIN = "$pk"; // __toPropertyKey (computed class key, #5553)
    pub const POW_MIN = "$pw"; // __pow (`a ** b` that may use BigInts)
    pub const RUNTIME_REQUIRE_MIN = "$rq"; // __runtimeRequire
    pub const GENERATOR_MIN = "$gn"; // __generator
    pub const REST_MIN = "$rs"; // __rest (object rest destructure)
    pub const TAGGED_TEMPLATE_MIN = "$tt"; // __taggedTemplateLiteral
    pub const ARRAY_LIKE_TO_ARRAY_MIN = "$aL"; // __arrayLikeToArray
    pub const TO_CONSUMABLE_ARRAY_MIN = "$tA"; // __toConsumableArray (array spread)
    pub const NAME_MIN = "$nm"; // __name (--keep-names)
    pub const NATIVE_SETTER_MIN = "$ns"; // __nativeSetter
    pub const NAMED_PROPERTY_MIN = "$np"; // __namedProperty (computed property function names)
    pub const TO_BINARY_MIN = "$tb"; // __toBinary (binary loader asset)
    // ES2022 private field downlevel
    pub const PRIVATE_METHOD_INIT_MIN = "$pI"; // __classPrivateMethodInit
    pub const PRIVATE_METHOD_GET_MIN = "$pG"; // __classPrivateMethodGet
    pub const PRIVATE_FIELD_SET_MIN = "$pF"; // __classPrivateFieldSet
    pub const PRIVATE_FIELD_SET_LOCAL = "__zntcClassPrivateFieldSet";
    pub const STATIC_PRIVATE_ACCESS_MIN = "$sA"; // __classCheckPrivateStaticAccess
    pub const STATIC_PRIVATE_DESC_MIN = "$sD"; // __classCheckPrivateStaticFieldDescriptor
    pub const STATIC_PRIVATE_GET_MIN = "$sG"; // __classStaticPrivateFieldSpecGet
    pub const STATIC_PRIVATE_SET_MIN = "$sS"; // __classStaticPrivateFieldSpecSet
    // decorator
    pub const DECORATE_CLASS_MIN = "$dC"; // __decorateClass
    pub const DECORATE_PARAM_MIN = "$dK"; // __decorateParam
    pub const DEF_PROP_2_MIN = "$dp2"; // __defProp2 (DECORATOR body, $dp 와 분리)
    pub const METADATA_MIN = "$mD"; // __metadata
    pub const ES_DECORATE_MIN = "$eD"; // __esDecorate
    pub const RUN_INITIALIZERS_MIN = "$rI"; // __runInitializers
    pub const SET_FUNCTION_NAME_MIN = "$sF"; // __setFunctionName
    pub const PROP_KEY_MIN = "$pK"; // __propKey
    // ES2025 explicit resource management
    pub const USING_MIN = "$us"; // __using
    pub const CALL_DISPOSE_MIN = "$cD"; // __callDispose
    // RegExp downlevel
    pub const WRAP_REGEXP_MIN = "$wR"; // __wrapRegExp (named capture downlevel)
};

/// Bindings emitted together by the raw ESM interop preamble. Each helper is
/// selected as one graph-wide output identity so direct eval and source-level
/// bindings cannot collide with the injected declarations.
pub const EsmInteropRuntimeHelper = enum(u4) {
    create,
    get_proto_of,
    def_prop,
    get_own_prop_names,
    get_own_prop_desc,
    has_own,
    copy_props,
    to_esm,
    export_helper,
    to_common_js,
};

pub const ESM_INTEROP_RUNTIME_HELPERS = [_]EsmInteropRuntimeHelper{
    .create,
    .get_proto_of,
    .def_prop,
    .get_own_prop_names,
    .get_own_prop_desc,
    .has_own,
    .copy_props,
    .to_esm,
    .export_helper,
    .to_common_js,
};

pub fn esmInteropRuntimeHelperBaseName(helper: EsmInteropRuntimeHelper) []const u8 {
    return switch (helper) {
        .create => "__create",
        .get_proto_of => "__getProtoOf",
        .def_prop => "__defProp",
        .get_own_prop_names => "__getOwnPropNames",
        .get_own_prop_desc => "__getOwnPropDesc",
        .has_own => "__hasOwn",
        .copy_props => "__copyProps",
        .to_esm => "__toESM",
        .export_helper => "__export",
        .to_common_js => "__toCommonJS",
    };
}

pub const EsmInteropRuntimeNames = struct {
    names: [@typeInfo(EsmInteropRuntimeHelper).@"enum".field_names.len][]const u8 = undefined,

    pub fn get(self: EsmInteropRuntimeNames, helper: EsmInteropRuntimeHelper) []const u8 {
        return self.names[@backingInt(helper)];
    }

    pub fn set(self: *EsmInteropRuntimeNames, helper: EsmInteropRuntimeHelper, name: []const u8) void {
        self.names[@backingInt(helper)] = name;
    }
};

pub fn defaultEsmInteropRuntimeNames(minify: bool) EsmInteropRuntimeNames {
    var result: EsmInteropRuntimeNames = .{};
    inline for (ESM_INTEROP_RUNTIME_HELPERS) |helper| {
        result.set(helper, helperName(esmInteropRuntimeHelperBaseName(helper), minify));
    }
    return result;
}

/// Identifier spellings used only inside the raw CJS runtime factory template.
/// Their bindings are represented by graph-level synthetic SymbolIDs; output
/// code receives these names from the linker's final rename table.
pub const CjsRuntimeInternalNames = struct {
    callback_parameter: []const u8 = "cb",
    module_parameter: []const u8 = "mod",
    catch_parameter: []const u8 = "e",
    require_function: []const u8 = "__require",
};

/// Identifier spellings used only inside the raw ESM runtime factory template.
/// Their bindings are represented by graph-level synthetic SymbolIDs; output
/// code receives these names from the linker's final rename table.
pub const EsmRuntimeInternalNames = struct {
    factory_parameter: []const u8 = "fn",
    result_parameter: []const u8 = "res",
    catch_parameter: []const u8 = "e",
    init_function: []const u8 = "__init",
    factory_local: []const u8 = "f",
};

/// Identifier spellings for lexical bindings in the raw ESM interop helper
/// templates (`__copyProps`, `__toESM`, `__export`, and `__toCommonJS`).
pub const EsmInteropRuntimeInternalNames = struct {
    copy_props_to: []const u8 = "to",
    copy_props_from: []const u8 = "from",
    copy_props_desc: []const u8 = "desc",
    copy_props_keys: []const u8 = "keys",
    copy_props_index: []const u8 = "i",
    copy_props_key: []const u8 = "key",
    copy_props_closure_key: []const u8 = "k",
    to_esm_module: []const u8 = "mod",
    to_esm_node_mode: []const u8 = "isNodeMode",
    to_esm_target: []const u8 = "target",
    export_target: []const u8 = "target",
    export_all: []const u8 = "all",
    export_name: []const u8 = "name",
    to_common_js_module: []const u8 = "mod",
};

/// Output spellings for top-level bindings declared by the raw HMR preamble.
/// Public global-object keys stay canonical; these are only lexical locals
/// used inside the generated bundle and by generated callsites.
pub const HmrRuntimeInternalNames = struct {
    global: []const u8 = "__zntc_g",
    modules: []const u8 = "__zntc_modules",
    hot_callbacks: []const u8 = "__zntc_hot_cbs",
    hot_data: []const u8 = "__zntc_hot_data",
    schedule: []const u8 = "__zntc_schedule",
    reload: []const u8 = "__zntc_reload",
    resolve_refresh: []const u8 = "__zntc_resolveRefresh",
    refresh_boundary: []const u8 = "__zntc_isReactRefreshBoundary",
    refresh_timer: []const u8 = "__zntc_refreshTimer",
    enqueue_update: []const u8 = "__zntc_enqueueUpdate",
    make_hot: []const u8 = "__zntc_make_hot",
    original_commonjs: []const u8 = "__zntc_orig_commonJS",
    original_esm: []const u8 = "__zntc_orig_esm",
    apply_update: []const u8 = "__zntc_apply_update",
    /// The function that starts the module with a number, and a call of it under the guard.
    module_function: []const u8 = "__zntc_fn",
    run_module: []const u8 = "__zntc_run",
};

/// 모든 runtime helper 의 `(base_name, short_name)` 단일 소스 테이블.
/// 새 helper 추가는 여기에 entry 만 추가 — `helperName` 조회, mangler 예약, 테스트
/// iteration 이 전부 이 테이블을 consume 하므로 세 곳의 drift 를 구조적으로 방지한다.
pub const PAIRS = [_]struct { base: []const u8, short: []const u8 }{
    // bundler interop (#1618 + #1621)
    .{ .base = "__commonJS", .short = NAMES.CJS_FACTORY_MIN },
    .{ .base = "__require", .short = NAMES.REQUIRE_MIN },
    .{ .base = "__esm", .short = NAMES.ESM_FACTORY_MIN },
    .{ .base = "__export", .short = NAMES.EXPORT_MIN },
    .{ .base = "__toESM", .short = NAMES.TOESM_MIN },
    .{ .base = "__toCommonJS", .short = NAMES.TOCOMMONJS_MIN },
    .{ .base = "__create", .short = NAMES.CREATE_MIN },
    .{ .base = "__getProtoOf", .short = NAMES.GET_PROTO_OF_MIN },
    .{ .base = "__defProp", .short = NAMES.DEF_PROP_MIN },
    .{ .base = "__getOwnPropNames", .short = NAMES.GET_OWN_PROP_NAMES_MIN },
    .{ .base = "__getOwnPropDesc", .short = NAMES.GET_OWN_PROP_DESC_MIN },
    .{ .base = "__hasOwn", .short = NAMES.HAS_OWN_MIN },
    .{ .base = "__copyProps", .short = NAMES.COPY_PROPS_MIN },
    // transformer-emitted downlevel (#1621)
    .{ .base = "__extends", .short = NAMES.EXTENDS_MIN },
    .{ .base = "__classCallCheck", .short = NAMES.CLASS_CALL_CHECK_MIN },
    .{ .base = "__classDefineProperty", .short = NAMES.CLASS_DEFINE_PROPERTY_MIN },
    .{ .base = "__classMethods", .short = NAMES.CLASS_METHODS_MIN },
    .{ .base = "__spreadProps", .short = NAMES.SPREAD_PROPS_MIN },
    .{ .base = "__spreadValues", .short = NAMES.SPREAD_VALUES_MIN },
    .{ .base = "__callSuper", .short = NAMES.CALL_SUPER_MIN },
    .{ .base = "__superGet", .short = NAMES.SUPER_GET_MIN },
    .{ .base = "__superSet", .short = NAMES.SUPER_SET_MIN },
    .{ .base = "__assertThisInitialized", .short = NAMES.ASSERT_THIS_INITIALIZED_MIN },
    .{ .base = "__assertThisUninitialized", .short = NAMES.ASSERT_THIS_UNINITIALIZED_MIN },
    .{ .base = "__possibleConstructorReturn", .short = NAMES.POSSIBLE_CONSTRUCTOR_RETURN_MIN },
    .{ .base = "__nativeCtorThis", .short = NAMES.NATIVE_CTOR_THIS_MIN },
    .{ .base = "__tdz", .short = NAMES.TDZ_MIN },
    .{ .base = "__read", .short = NAMES.READ_MIN },
    .{ .base = "__suspensionInvoke", .short = NAMES.SUSPENSION_INVOKE_MIN },
    .{ .base = "__tlaReadyAll", .short = NAMES.READINESS_ALL_MIN },
    .{ .base = "__async", .short = NAMES.ASYNC_MIN },
    .{ .base = "__asyncValues", .short = NAMES.ASYNC_VALUES_MIN },
    .{ .base = "__yieldStar", .short = NAMES.YIELD_STAR_MIN },
    .{ .base = "__publicField", .short = NAMES.PUBLIC_FIELD_MIN },
    .{ .base = "__toPropertyKey", .short = NAMES.TO_PROPERTY_KEY_MIN },
    .{ .base = "__pow", .short = NAMES.POW_MIN },
    .{ .base = "__runtimeRequire", .short = NAMES.RUNTIME_REQUIRE_MIN },
    .{ .base = "__generator", .short = NAMES.GENERATOR_MIN },
    .{ .base = "__rest", .short = NAMES.REST_MIN },
    .{ .base = "__taggedTemplateLiteral", .short = NAMES.TAGGED_TEMPLATE_MIN },
    .{ .base = "__arrayLikeToArray", .short = NAMES.ARRAY_LIKE_TO_ARRAY_MIN },
    .{ .base = "__toConsumableArray", .short = NAMES.TO_CONSUMABLE_ARRAY_MIN },
    .{ .base = "__name", .short = NAMES.NAME_MIN },
    .{ .base = "__nativeSetter", .short = NAMES.NATIVE_SETTER_MIN },
    .{ .base = "__namedProperty", .short = NAMES.NAMED_PROPERTY_MIN },
    .{ .base = "__toBinary", .short = NAMES.TO_BINARY_MIN },
    .{ .base = "__classPrivateMethodInit", .short = NAMES.PRIVATE_METHOD_INIT_MIN },
    .{ .base = "__classPrivateMethodGet", .short = NAMES.PRIVATE_METHOD_GET_MIN },
    .{ .base = "__classPrivateFieldSet", .short = NAMES.PRIVATE_FIELD_SET_MIN },
    .{ .base = "__classCheckPrivateStaticAccess", .short = NAMES.STATIC_PRIVATE_ACCESS_MIN },
    .{ .base = "__classCheckPrivateStaticFieldDescriptor", .short = NAMES.STATIC_PRIVATE_DESC_MIN },
    .{ .base = "__classStaticPrivateFieldSpecGet", .short = NAMES.STATIC_PRIVATE_GET_MIN },
    .{ .base = "__classStaticPrivateFieldSpecSet", .short = NAMES.STATIC_PRIVATE_SET_MIN },
    .{ .base = "__decorateClass", .short = NAMES.DECORATE_CLASS_MIN },
    .{ .base = "__decorateParam", .short = NAMES.DECORATE_PARAM_MIN },
    .{ .base = "__defProp2", .short = NAMES.DEF_PROP_2_MIN },
    .{ .base = "__metadata", .short = NAMES.METADATA_MIN },
    .{ .base = "__esDecorate", .short = NAMES.ES_DECORATE_MIN },
    .{ .base = "__runInitializers", .short = NAMES.RUN_INITIALIZERS_MIN },
    .{ .base = "__setFunctionName", .short = NAMES.SET_FUNCTION_NAME_MIN },
    .{ .base = "__propKey", .short = NAMES.PROP_KEY_MIN },
    .{ .base = "__using", .short = NAMES.USING_MIN },
    .{ .base = "__callDispose", .short = NAMES.CALL_DISPOSE_MIN },
    .{ .base = "__wrapRegExp", .short = NAMES.WRAP_REGEXP_MIN },
};

/// PAIRS 로부터 base_name → short_name comptime 해시맵.
const helper_map: std.StaticStringMap([]const u8) = blk: {
    var entries: [PAIRS.len]struct { []const u8, []const u8 } = undefined;
    for (PAIRS, 0..) |p, i| entries[i] = .{ p.base, p.short };
    break :blk std.StaticStringMap([]const u8).initComptime(entries);
};

/// PAIRS 의 short name 만 뽑은 comptime 배열. mangler 예약/테스트 iterate 용.
pub const ALL_SHORT_NAMES: [PAIRS.len][]const u8 = blk: {
    var names: [PAIRS.len][]const u8 = undefined;
    for (PAIRS, 0..) |p, i| names[i] = p.short;
    break :blk names;
};

/// minify 시 CJS 래퍼가 우선 시도하는 파라미터 이름 (`$c(($e, $m) => { ... })`).
/// 모듈의 binding/reference 와 충돌하면 emitter 가 사용 가능한 suffix 를 고른다 (#4819).
/// helper 이름이 아니라 *래퍼 파라미터*라 `PAIRS` 에 없지만, linker 가 다른 모듈의
/// 래퍼 안에서 참조되는 이름을 배정하지 않도록 기본 이름은 여전히 예약한다 (#4491).
///
/// 예약하지 않으면 모듈이 많아질 때 mangler 가 모듈 게터에 `$m` 을 배정하고, 다른 CJS
/// 래퍼 안에서 그 게터를 참조하면 래퍼의 `$m` 파라미터(= module 객체)가 게터를 **섀도잉**
/// 한다 → `TypeError: $m is not a function`. 빌드도 파싱도 통과하고 **런타임에만** 터진다
/// (highlight.js: 언어 모듈 190개+ → 자연히 걸림).
///
/// `$e` 는 우연히 `ESM_FACTORY_MIN` 과 같은 이름이라 지금까지 예약됐고 `$m` 만 노출됐다 —
/// 우연에 기대지 않도록 둘 다 여기에 명시한다.
pub const CJS_WRAPPER_PARAM_NAMES = [_][]const u8{
    NAMES.CJS_WRAPPER_EXPORTS_MIN,
    NAMES.CJS_WRAPPER_MODULE_MIN,
};

/// minify 된 런타임 텍스트가 쓰는 짧은 이름 전부. mangler 는 이 이름을 다른 것에 주지 않는다.
/// 빠진 이름은 `runtime_helpers.zig` 의 "every short name in a runtime text is reserved" 가 찾는다.
/// 나머지 고정 이름(`__zntc_modules`, `__zntc_require`, …)은 길어서 mangler 가 만들지 않는다.
pub const RESERVED_SHORT_NAMES = ALL_SHORT_NAMES ++ CJS_WRAPPER_PARAM_NAMES ++ [_][]const u8{
    // `GUARDED_RUNTIME_MIN`: the calls that report errors to React Native.
    "$zg", "$zgG", "$zi",
};

/// tslib UMD 가 global 에 노출하는 private class helper 이름.
/// 출처: `node_modules/tslib/tslib.js` 의 `exporter("__classPrivate*", ...)`.
/// 시그니처가 ZNTC inline 과 다를 수 있으므로, `PAIRS` 에 같은 base 가 있으면
/// (즉 ZNTC 가 그 이름으로 inline emit 한다면) `LOCAL_OVERRIDES` 에 `__zntc`
/// prefix local 을 등록해 격리해야 한다. 새 helper 추가 / tslib 업데이트로
/// PAIRS 가 늘면 아래 `comptime` drift check 가 빌드 타임에 잡는다.
pub const TSLIB_UMD_EXPORTS = [_][]const u8{
    "__classPrivateFieldGet",
    "__classPrivateFieldSet",
    "__classPrivateFieldIn",
};

/// 비minify 모드에서 helper 의 local 이름을 ZNTC 전용 prefix 로 격리하는 매핑.
/// tslib UMD 가 같은 이름을 global 에 노출해도 emit 된 호출이 사용자 코드의
/// helper 로 잘못 resolve 되지 않도록 보장 (#3141 `ea519cbb`).
pub const LOCAL_OVERRIDES = [_]struct { base: []const u8, local: []const u8 }{
    .{ .base = "__classPrivateFieldSet", .local = NAMES.PRIVATE_FIELD_SET_LOCAL },
};

// 빌드 타임 drift 가드 — `TSLIB_UMD_EXPORTS` 와 `PAIRS` 가 겹치는 base 는
// 반드시 `LOCAL_OVERRIDES` 에 등록되어야 한다. ZNTC 가 새 inline helper 를
// 추가하다가 tslib 와 충돌하는 이름을 우연히 사용하는 경우, 또는 tslib
// 신규 helper export 가 PAIRS 에 추가될 경우, 컴파일 단계에서 즉시 실패.
comptime {
    @setEvalBranchQuota(10_000);
    for (TSLIB_UMD_EXPORTS) |tslib_name| {
        var in_pairs = false;
        for (PAIRS) |p| {
            if (std.mem.eql(u8, p.base, tslib_name)) {
                in_pairs = true;
                break;
            }
        }
        if (in_pairs) {
            var has_override = false;
            for (LOCAL_OVERRIDES) |o| {
                if (std.mem.eql(u8, o.base, tslib_name)) {
                    has_override = true;
                    break;
                }
            }
            if (!has_override) {
                @compileError("tslib UMD export collides with ZNTC inline helper, add LOCAL_OVERRIDES entry: " ++ tslib_name);
            }
        }
    }
}

/// transformer 가 AST identifier 로 emit 하는 runtime helper local 이름을 minify 플래그에
/// 따라 축약/원본으로 선택한다. non-helper identifier (Math, writable 등) 에는
/// 호출하지 않는다 — `PAIRS` 에 등록된 이름만 처리. 매핑에 없으면 원본 반환
/// (mangler_test 가 drift 를 빌드 타임에 잡음).
pub fn helperName(base_name: []const u8, minify: bool) []const u8 {
    if (!minify) {
        // tslib UMD 와 시그니처가 다른 ZNTC inline helper 는 `__zntc` prefix
        // 로 local 격리. drift 는 위 comptime check 로 빌드 타임에 검출.
        inline for (LOCAL_OVERRIDES) |o| {
            if (std.mem.eql(u8, base_name, o.base)) return o.local;
        }
        return base_name;
    }
    return helper_map.get(base_name) orelse base_name;
}

/// Standalone helper preambles also declare these two identity-named helpers;
/// unlike the others they are deliberately absent from PAIRS because they do
/// not have a minified spelling.
const identity_runtime_names = [_][]const u8{ "__values", "__await" };

/// Whether `name` can occur as a top-level helper local in an emitted runtime
/// preamble for this formatting mode. Used by the standalone collision rewriter.
pub fn isRuntimeHelperLocalName(name: []const u8, minify: bool) bool {
    inline for (PAIRS) |pair| {
        if (std.mem.eql(u8, name, helperName(pair.base, minify))) return true;
    }
    for (identity_runtime_names) |identity| {
        if (std.mem.eql(u8, name, identity)) return true;
    }
    return false;
}

test "helperName: tslib UMD 와 충돌하는 PAIRS entry 는 LOCAL_OVERRIDES 로 격리" {
    // TSLIB_UMD_EXPORTS 에 등록된 이름이 PAIRS 에도 있다면 (즉 ZNTC inline
    // 이 그 이름을 emit 한다면) helperName(.., false) 결과는 반드시 base 와
    // 달라야 한다. comptime drift check 가 빌드 타임에 잡지만, runtime
    // invariant 도 명시적으로 잠가 invariant 위반 시 즉시 실패.
    for (TSLIB_UMD_EXPORTS) |tslib_name| {
        var in_pairs = false;
        for (PAIRS) |p| {
            if (std.mem.eql(u8, p.base, tslib_name)) {
                in_pairs = true;
                break;
            }
        }
        if (!in_pairs) continue;

        const local = helperName(tslib_name, false);
        try std.testing.expect(!std.mem.eql(u8, local, tslib_name));
    }
}

test "helperName: 일반 helper 는 비minify 에서 base 그대로 반환" {
    // PRIVATE_FIELD_SET 외 다른 helper 는 override 없으니 base 그대로.
    try std.testing.expectEqualStrings("__extends", helperName("__extends", false));
    try std.testing.expectEqualStrings("__generator", helperName("__generator", false));
    try std.testing.expectEqualStrings("__classCallCheck", helperName("__classCallCheck", false));
}

test "helperName: minify 모드는 short 매핑 반환" {
    try std.testing.expectEqualStrings(NAMES.EXTENDS_MIN, helperName("__extends", true));
    try std.testing.expectEqualStrings(NAMES.PRIVATE_FIELD_SET_MIN, helperName("__classPrivateFieldSet", true));
}
