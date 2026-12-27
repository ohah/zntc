//! ZNTC Bundler — Runtime Helpers
//!
//! 번들 출력에 주입되는 런타임 헬퍼 상수 모음.
//! emitter.zig, emitChunks, main.zig 등에서 공용으로 사용한다.
//!
//! 각 헬퍼는 normal(포맷팅) + minified 두 벌로 제공.

const std = @import("std");
const RuntimeHelpers = @import("../../../../transformer/runtime_helper_bits.zig").RuntimeHelpers;

/// Fixed global reads made by the raw TDZ preamble's constructor expressions.
/// These are output protocol roles, not source-binding identity lookups.
pub const LexicalTdzConstructor = enum {
    reference_error,
    type_error,

    pub fn globalName(self: LexicalTdzConstructor) []const u8 {
        return switch (self) {
            .reference_error => "ReferenceError",
            .type_error => "TypeError",
        };
    }
};
pub const lexical_tdz_constructors = [_]LexicalTdzConstructor{ .reference_error, .type_error };

/// Final semantic local spellings for standalone inline helpers emitted from
/// declaration templates. Null leaves the template's canonical local intact.
pub const StandaloneRuntimeHelperLocalNames = struct {
    strict_output: bool = false,
    extends: ?[]const u8 = null,
    generator: ?[]const u8 = null,
    rest: ?[]const u8 = null,
    array_like_to_array: ?[]const u8 = null,
    to_consumable_array: ?[]const u8 = null,
    assert_this_initialized: ?[]const u8 = null,
    assert_this_uninitialized: ?[]const u8 = null,
    possible_constructor_return: ?[]const u8 = null,
    native_ctor_this: ?[]const u8 = null,
    es_decorate: ?[]const u8 = null,
    run_initializers: ?[]const u8 = null,
    set_function_name: ?[]const u8 = null,
    prop_key: ?[]const u8 = null,
    get_own_prop_desc: ?[]const u8 = null,
    decorate_class: ?[]const u8 = null,
    decorate_param: ?[]const u8 = null,
    def_prop_2: ?[]const u8 = null,
    class_private_method_init: ?[]const u8 = null,
    class_private_method_get: ?[]const u8 = null,
    class_static_private_access: ?[]const u8 = null,
    class_static_private_descriptor: ?[]const u8 = null,
    class_static_private_get: ?[]const u8 = null,
    class_static_private_set: ?[]const u8 = null,
    class_private_field_set: ?[]const u8 = null,
    call_super: ?[]const u8 = null,
    super_get: ?[]const u8 = null,
    super_set: ?[]const u8 = null,
    class_call_check: ?[]const u8 = null,
    class_define_property: ?[]const u8 = null,
    class_methods: ?[]const u8 = null,
    spread_props: ?[]const u8 = null,
    spread_intrinsics_isolated: bool = false,
    spread_values: ?[]const u8 = null,
    suspension_invoke: ?[]const u8 = null,
    async_helper: ?[]const u8 = null,
    async_generator: ?[]const u8 = null,
    await_helper: ?[]const u8 = null,
    async_values: ?[]const u8 = null,
    using: ?[]const u8 = null,
    call_dispose: ?[]const u8 = null,
    tagged_template_literal: ?[]const u8 = null,
    values: ?[]const u8 = null,
    read: ?[]const u8 = null,
    public_field: ?[]const u8 = null,
    to_property_key: ?[]const u8 = null,
    pow: ?[]const u8 = null,
    native_parameter_named_property: ?[]const u8 = null,
    native_setter: ?[]const u8 = null,
    wrap_regex: ?[]const u8 = null,
    yield_star: ?[]const u8 = null,
    keep_names: ?[]const u8 = null,
    tdz: ?[]const u8 = null,
    metadata: ?[]const u8 = null,
};

// ============================================================
// External runtime package specifiers
// ============================================================

/// `babel-plugin-transform-flow-enums` 호환 runtime helper. Flow enum codegen 과
/// graph 의 synthetic require 주입이 같은 specifier 를 공유해야 require_rewrites
/// 매핑이 hit 한다 (#2401).
pub const FLOW_ENUMS_RUNTIME_SPECIFIER = "flow-enums-runtime";

// ============================================================
// CJS Interop
// ============================================================

/// Node ESM 환경에서 전역 `require` 부재 문제를 `createRequire(import.meta.url)`로 해결하는 shim.
/// 참고: esbuild `internal/linker/linker.go`의 `needsCreateRequireShim`.
pub const REQUIRE_SHIM = "import { createRequire } from \"node:module\";\nconst require = createRequire(import.meta.url);\n";
pub const REQUIRE_SHIM_MIN = "import{createRequire}from\"node:module\";const require=createRequire(import.meta.url);";

/// ESM 번들에 CJS wrapper가 섞일 때 preamble에 require shim을 주입.
/// 호출부에서 `platform=node + format=esm + CJS wrap 존재` 조건을 판정하고 호출한다.
pub fn appendRequireShim(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, minify: bool) !void {
    try appendRequireShimWithLocalName(buf, allocator, minify, "createRequire");
}

/// Emit the Node ESM require shim with a caller-selected import binding.
/// The binding shares the bundle's module scope and therefore must be chosen
/// against source symbols and linker-generated locals before being written.
pub fn appendRequireShimWithLocalName(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    minify: bool,
    create_require_local: []const u8,
) !void {
    if (std.mem.eql(u8, create_require_local, "createRequire")) {
        try buf.appendSlice(allocator, if (minify) REQUIRE_SHIM_MIN else REQUIRE_SHIM);
        return;
    }

    if (minify) {
        try buf.appendSlice(allocator, "import{createRequire as ");
        try buf.appendSlice(allocator, create_require_local);
        try buf.appendSlice(allocator, "}from\"node:module\";const require=");
        try buf.appendSlice(allocator, create_require_local);
        try buf.appendSlice(allocator, "(import.meta.url);");
    } else {
        try buf.appendSlice(allocator, "import { createRequire as ");
        try buf.appendSlice(allocator, create_require_local);
        try buf.appendSlice(allocator, " } from \"node:module\";\nconst require = ");
        try buf.appendSlice(allocator, create_require_local);
        try buf.appendSlice(allocator, "(import.meta.url);\n");
    }
}

// #1618 / #1621 / #1752: runtime helper 축약 이름 테이블은 `src/runtime_helper_names.zig`
// 공용 모듈로 이전. transformer (`es_helpers.makeRuntimeHelperRef`) 와 bundler (이 파일의
// preamble 템플릿 + `mangler.isReservedOrGlobal`) 가 해당 공용 모듈에만 의존하여 레이어
// 역전이 없다. 기존 `runtime_helpers.NAMES` / `PAIRS` / `helperName` 접근 경로는
// re-export 로 호환 유지.
const names_mod = @import("../../../../runtime_helper_names.zig");
pub const NAMES = names_mod.NAMES;
pub const PAIRS = names_mod.PAIRS;
pub const ALL_SHORT_NAMES = names_mod.ALL_SHORT_NAMES;
pub const helperName = names_mod.helperName;

// cb 는 모듈의 함수다. 개발 빌드만 모듈 id 를 이름으로 가진 객체(`{"path"(exports, module){...}}`)를
// 넘기고 `*_NAMED` 를 쓴다 — HMR 레지스트리가 그 이름을 읽는다. 여는 쪽은 `Wrapper`.
//
// Node 처럼 `exports` 를 `this` 로 넘긴다 (`this.x = 1`, UMD 의 `}(this, …)`).
//
// Node/Metro 처럼 factory 가 throw 하면 미완성 module 캐시를 버린다. RN dev 의
// ErrorUtils guard 가 첫 예외를 보고만 하고 계속 진행해도 빈 exports 객체가 이후
// require 결과로 고정되지 않아야 한다.
pub const CJS_RUNTIME = "var __commonJS = (cb, mod) => function __require() {\n\tif (mod) return mod.exports;\n\tmod = { exports: {} };\n\ttry { cb.call(mod.exports, mod.exports, mod); }\n\tcatch (e) { mod = void 0; throw e; }\n\treturn mod.exports;\n};\n";
pub const CJS_RUNTIME_MIN = "var " ++ NAMES.CJS_FACTORY_MIN ++ "=(cb,mod)=>()=>{if(mod)return mod.exports;mod={exports:{}};try{cb.call(mod.exports,mod.exports,mod)}catch(e){mod=void 0;throw e}return mod.exports};";

// __commonJS ES5 호환 (RN/Hermes — `configurable_exports=true`): arrow → function.
// ES5 는 arrow expression body 가 없어 function expression 그대로지만, 이름은 제거.
// #1751: trailing `;` — 뒤따르는 `var __xxx=...` 와 문법 구분 필수 (minify 연속 emit).
pub const CJS_RUNTIME_ES5 = "var __commonJS = function(cb, mod) { return function __require() {\n\tif (mod) return mod.exports;\n\tmod = { exports: {} };\n\ttry { cb.call(mod.exports, mod.exports, mod); }\n\tcatch (e) { mod = void 0; throw e; }\n\treturn mod.exports;\n}; };\n";
const CJS_RUNTIME_NAMED = "var __commonJS = function(cb, mod) { return function __require() {\n\tif (mod) return mod.exports;\n\tmod = { exports: {} };\n\ttry { cb[Object.keys(cb)[0]].call(mod.exports, mod.exports, mod); }\n\tcatch (e) { mod = void 0; throw e; }\n\treturn mod.exports;\n}; };\n";
pub const CJS_RUNTIME_ES5_MIN = "var " ++ NAMES.CJS_FACTORY_MIN ++ "=function(cb,mod){return function(){if(mod)return mod.exports;mod={exports:{}};try{cb.call(mod.exports,mod.exports,mod)}catch(e){mod=void 0;throw e}return mod.exports}};";

/// __toESM: CJS 모듈을 ESM namespace로 변환 (rolldown 호환).
/// isNodeMode=true(--platform=node)이면 항상 default: mod를 설정.
/// __esModule=true이면 원본 프로퍼티를 사용하되 default는 추가하지 않음.
///
/// __copyProps: getOwnPropertyNames로 non-enumerable 포함 전체 프로퍼티를 복사하고,
/// 원본 descriptor의 enumerable 플래그를 보존한다. key는 per-iteration으로 capture
/// (비-min: bind, min: IIFE) 하여 var 루프에서도 안전.
/// 호출자는 모두 2-arg (`__toESM`, `__toCommonJS`) 이므로 except 매개변수는 사용되지 않는다.
/// 참고: references/rolldown/crates/rolldown/src/runtime/index.js:86
pub const TOESM_RUNTIME =
    \\var __create = Object.create;
    \\var __getProtoOf = Object.getPrototypeOf;
    \\var __defProp = Object.defineProperty;
    \\var __getOwnPropNames = Object.getOwnPropertyNames;
    \\var __getOwnPropDesc = Object.getOwnPropertyDescriptor;
    \\var __hasOwn = Object.prototype.hasOwnProperty;
    \\var __copyProps = (to, from, desc) => {
    \\  if (from && typeof from === "object" || typeof from === "function") {
    \\    for (var keys = __getOwnPropNames(from), i = 0, key; i < keys.length; i++) {
    \\      key = keys[i];
    \\      if (!__hasOwn.call(to, key))
    \\        __defProp(to, key, { get: ((k) => from[k]).bind(null, key), enumerable: !(desc = __getOwnPropDesc(from, key)) || desc.enumerable });
    \\    }
    \\  }
    \\  return to;
    \\};
    \\var __toESM = (mod, isNodeMode, target) => (target = mod != null ? __create(__getProtoOf(mod)) : {}, __copyProps(isNodeMode || !mod || !mod.__esModule ? __defProp(target, "default", { value: mod, enumerable: true }) : target, mod));
    \\
;
pub const TOESM_RUNTIME_MIN =
    "var " ++ NAMES.CREATE_MIN ++ "=Object.create," ++
    NAMES.GET_PROTO_OF_MIN ++ "=Object.getPrototypeOf," ++
    NAMES.DEF_PROP_MIN ++ "=Object.defineProperty," ++
    NAMES.GET_OWN_PROP_NAMES_MIN ++ "=Object.getOwnPropertyNames," ++
    NAMES.GET_OWN_PROP_DESC_MIN ++ "=Object.getOwnPropertyDescriptor," ++
    NAMES.HAS_OWN_MIN ++ "=Object.prototype.hasOwnProperty," ++
    NAMES.COPY_PROPS_MIN ++ "=(to,from,desc)=>{" ++
    "if(from&&typeof from===\"object\"||typeof from===\"function\"){" ++
    "for(var keys=" ++ NAMES.GET_OWN_PROP_NAMES_MIN ++ "(from),i=0,key;i<keys.length;i++){" ++
    "key=keys[i];" ++
    "if(!" ++ NAMES.HAS_OWN_MIN ++ ".call(to,key))" ++
    NAMES.DEF_PROP_MIN ++ "(to,key,{get:(k=>()=>from[k])(key),enumerable:!(desc=" ++ NAMES.GET_OWN_PROP_DESC_MIN ++ "(from,key))||desc.enumerable})" ++
    "}}return to};" ++
    "var " ++ NAMES.TOESM_MIN ++ "=(mod,isNodeMode,target)=>(" ++
    "target=mod!=null?" ++ NAMES.CREATE_MIN ++ "(" ++ NAMES.GET_PROTO_OF_MIN ++ "(mod)):{}," ++
    NAMES.COPY_PROPS_MIN ++ "(isNodeMode||!mod||!mod.__esModule?" ++ NAMES.DEF_PROP_MIN ++ "(target,\"default\",{value:mod,enumerable:true}):target,mod));";

/// __toESM ES5 문법 변종 — **non-configurable**. `--target=es5` 처럼 arrow 를 못 쓰는
/// 타겟용이다. `*_CONFIGURABLE` 은 arrow→function 과 `configurable: true` 를 **함께**
/// 바꾸는데, 그 둘은 별개 축이다(문법 vs 속성 서술자 의미). configurable 은 RN 이
/// 요구하는 의미 변경이라 아무 때나 켤 수 없으므로 빠져 있던 조합을 채운다. (#4630)
pub const TOESM_RUNTIME_ES5 =
    \\var __create = Object.create;
    \\var __getProtoOf = Object.getPrototypeOf;
    \\var __defProp = Object.defineProperty;
    \\var __getOwnPropNames = Object.getOwnPropertyNames;
    \\var __getOwnPropDesc = Object.getOwnPropertyDescriptor;
    \\var __hasOwn = Object.prototype.hasOwnProperty;
    \\var __copyProps = function(to, from, desc) {
    \\  if (from && typeof from === "object" || typeof from === "function") {
    \\    for (var keys = __getOwnPropNames(from), i = 0, key; i < keys.length; i++) {
    \\      key = keys[i];
    \\      if (!__hasOwn.call(to, key))
    \\        __defProp(to, key, { get: (function(k) { return from[k]; }).bind(null, key), enumerable: !(desc = __getOwnPropDesc(from, key)) || desc.enumerable });
    \\    }
    \\  }
    \\  return to;
    \\};
    \\var __toESM = function(mod, isNodeMode, target) { return target = mod != null ? __create(__getProtoOf(mod)) : {}, __copyProps(isNodeMode || !mod || !mod.__esModule ? __defProp(target, "default", { value: mod, enumerable: true }) : target, mod); };
    \\
;
pub const TOESM_RUNTIME_ES5_MIN =
    "var " ++ NAMES.CREATE_MIN ++ "=Object.create," ++
    NAMES.GET_PROTO_OF_MIN ++ "=Object.getPrototypeOf," ++
    NAMES.DEF_PROP_MIN ++ "=Object.defineProperty," ++
    NAMES.GET_OWN_PROP_NAMES_MIN ++ "=Object.getOwnPropertyNames," ++
    NAMES.GET_OWN_PROP_DESC_MIN ++ "=Object.getOwnPropertyDescriptor," ++
    NAMES.HAS_OWN_MIN ++ "=Object.prototype.hasOwnProperty," ++
    NAMES.COPY_PROPS_MIN ++ "=function(to,from,desc){" ++
    "if(from&&typeof from===\"object\"||typeof from===\"function\"){" ++
    "for(var keys=" ++ NAMES.GET_OWN_PROP_NAMES_MIN ++ "(from),i=0,key;i<keys.length;i++){" ++
    "key=keys[i];" ++
    "if(!" ++ NAMES.HAS_OWN_MIN ++ ".call(to,key))" ++
    NAMES.DEF_PROP_MIN ++ "(to,key,{get:(function(k){return from[k]}).bind(null,key),enumerable:!(desc=" ++ NAMES.GET_OWN_PROP_DESC_MIN ++ "(from,key))||desc.enumerable})" ++
    "}}return to};" ++
    "var " ++ NAMES.TOESM_MIN ++ "=function(mod,isNodeMode,target){" ++
    "return target=mod!=null?" ++ NAMES.CREATE_MIN ++ "(" ++ NAMES.GET_PROTO_OF_MIN ++ "(mod)):{}," ++
    NAMES.COPY_PROPS_MIN ++ "(isNodeMode||!mod||!mod.__esModule?" ++ NAMES.DEF_PROP_MIN ++ "(target,\"default\",{value:mod,enumerable:true}):target,mod)};";

/// __toESM configurable + ES5 호환: RN/Hermes용.
/// arrow → function, configurable: true. --platform=react-native에서 자동 활성화.
/// 같은 모듈에는 같은 객체를 돌려준다. React 를 import 하는 모듈마다 프로퍼티 40여 개를 다시
/// 복사하면 앱 시작 시간의 몇 분의 일이 여기에 든다. 순환 import 중에 받은 객체에는 나중에
/// 생긴 이름이 없으므로, 다시 부를 때 빠진 이름만 채운다.
pub const TOESM_RUNTIME_CONFIGURABLE =
    \\var __create = Object.create;
    \\var __getProtoOf = Object.getPrototypeOf;
    \\var __defProp = Object.defineProperty;
    \\var __getOwnPropNames = Object.getOwnPropertyNames;
    \\var __getOwnPropDesc = Object.getOwnPropertyDescriptor;
    \\var __hasOwn = Object.prototype.hasOwnProperty;
    \\var __copyProps = function(to, from, desc) {
    \\  if (from && typeof from === "object" || typeof from === "function") {
    \\    for (var keys = __getOwnPropNames(from), i = 0, key; i < keys.length; i++) {
    \\      key = keys[i];
    \\      if (!__hasOwn.call(to, key))
    \\        __defProp(to, key, { get: (function(k) { return from[k]; }).bind(null, key), enumerable: !(desc = __getOwnPropDesc(from, key)) || desc.enumerable, configurable: true });
    \\    }
    \\  }
    \\  return to;
    \\};
    \\var __toESM = function(mod, isNodeMode, target) {
    \\  if (!mod || typeof mod !== "object" && typeof mod !== "function") return __copyProps(__defProp(mod != null ? __create(__getProtoOf(mod)) : {}, "default", { value: mod, enumerable: true, configurable: true }), mod);
    \\  isNodeMode = isNodeMode || !mod.__esModule ? "node" : "babel";
    \\  if (!__toESM[isNodeMode]) __toESM[isNodeMode] = new WeakMap();
    \\  target = __toESM[isNodeMode].get(mod);
    \\  if (!target) {
    \\    target = __create(__getProtoOf(mod));
    \\    if (isNodeMode === "node") __defProp(target, "default", { value: mod, enumerable: true, configurable: true });
    \\    __toESM[isNodeMode].set(mod, target);
    \\  }
    \\  return __copyProps(target, mod);
    \\};
    \\
;
pub const TOESM_RUNTIME_CONFIGURABLE_MIN =
    "var " ++ NAMES.CREATE_MIN ++ "=Object.create," ++
    NAMES.GET_PROTO_OF_MIN ++ "=Object.getPrototypeOf," ++
    NAMES.DEF_PROP_MIN ++ "=Object.defineProperty," ++
    NAMES.GET_OWN_PROP_NAMES_MIN ++ "=Object.getOwnPropertyNames," ++
    NAMES.GET_OWN_PROP_DESC_MIN ++ "=Object.getOwnPropertyDescriptor," ++
    NAMES.HAS_OWN_MIN ++ "=Object.prototype.hasOwnProperty," ++
    NAMES.COPY_PROPS_MIN ++ "=function(to,from,desc){" ++
    "if(from&&typeof from===\"object\"||typeof from===\"function\"){" ++
    "for(var keys=" ++ NAMES.GET_OWN_PROP_NAMES_MIN ++ "(from),i=0,key;i<keys.length;i++){" ++
    "key=keys[i];" ++
    "if(!" ++ NAMES.HAS_OWN_MIN ++ ".call(to,key))" ++
    NAMES.DEF_PROP_MIN ++ "(to,key,{get:(function(k){return from[k]}).bind(null,key),enumerable:!(desc=" ++ NAMES.GET_OWN_PROP_DESC_MIN ++ "(from,key))||desc.enumerable,configurable:true})" ++
    "}}return to};" ++
    "var " ++ NAMES.TOESM_MIN ++ "=function(mod,isNodeMode,target){" ++
    "if(!mod||typeof mod!==\"object\"&&typeof mod!==\"function\")return " ++ NAMES.COPY_PROPS_MIN ++ "(" ++ NAMES.DEF_PROP_MIN ++ "(mod!=null?" ++ NAMES.CREATE_MIN ++ "(" ++ NAMES.GET_PROTO_OF_MIN ++ "(mod)):{},\"default\",{value:mod,enumerable:true,configurable:true}),mod);" ++
    "isNodeMode=isNodeMode||!mod.__esModule?\"node\":\"babel\";" ++
    "if(!" ++ NAMES.TOESM_MIN ++ "[isNodeMode])" ++ NAMES.TOESM_MIN ++ "[isNodeMode]=new WeakMap;" ++
    "target=" ++ NAMES.TOESM_MIN ++ "[isNodeMode].get(mod);" ++
    "if(!target){target=" ++ NAMES.CREATE_MIN ++ "(" ++ NAMES.GET_PROTO_OF_MIN ++ "(mod));" ++
    "if(isNodeMode===\"node\")" ++ NAMES.DEF_PROP_MIN ++ "(target,\"default\",{value:mod,enumerable:true,configurable:true});" ++
    NAMES.TOESM_MIN ++ "[isNodeMode].set(mod,target)}" ++
    "return " ++ NAMES.COPY_PROPS_MIN ++ "(target,mod)};";

/// __esm: ESM 모듈의 지연 초기화 팩토리.
/// factory throw 시 fn을 복원하여 cascade 실패 방지.
/// circular dep 재진입 시 fn=0(진행 중)이므로 skip.
pub const ESM_RUNTIME = "var __esm = (fn, res) => function __init() {\n\tif (!fn) return res;\n\tvar f = fn; fn = 0;\n\ttry { res = f(); }\n\tcatch(e) { fn = f; throw e; }\n\treturn res;\n};\n";
pub const ESM_RUNTIME_MIN = "var " ++ NAMES.ESM_FACTORY_MIN ++ "=(fn,res)=>function __init(){if(!fn)return res;var f=fn;fn=0;try{res=f()}catch(e){fn=f;throw e}return res};";

/// __esm ES5 호환: arrow → function.
pub const ESM_RUNTIME_ES5 = "var __esm = function(fn, res) { return function __init() {\n\tif (!fn) return res;\n\tvar f = fn; fn = 0;\n\ttry { res = f(); }\n\tcatch(e) { fn = f; throw e; }\n\treturn res;\n}; };\n";
const ESM_RUNTIME_NAMED = "var __esm = function(fn, res) { return function __init() {\n\tif (!fn) return res;\n\tvar f = fn; fn = 0;\n\ttry { res = (0, f[Object.keys(f)[0]])(); }\n\tcatch(e) { fn = f; throw e; }\n\treturn res;\n}; };\n";
// #1751: trailing `;` — 뒤따르는 `var __xxx=...` 와 문법 구분 필수.
pub const ESM_RUNTIME_ES5_MIN = "var " ++ NAMES.ESM_FACTORY_MIN ++ "=function(fn,res){return function __init(){if(!fn)return res;var f=fn;fn=0;try{res=f()}catch(e){fn=f;throw e}return res}};";

// ============================================================
// 런타임 require 레지스트리 코어 (P3-B / P3-C 수렴점)
// ============================================================
//
// **단일 canonical 레지스트리 코어 = `ZNTC_IIFE_RESOLVE_BROWSER`(아래).**
// PR1 의 `ZNTC_REGISTRY_RUNTIME`(CJS-Node require 로더 변형)은 한 번도
// 활성화되지 않은 초기 초안이었고(PR2 는 Node native require, PR3/4 는
// self-installing register + env-detect 로더 = active 코어), 실호출 0 의
// dead code 라 P3-C 에서 제거했다 — `__zntc_require`/cache 코어 중복 spell
// 해소(중복 구현 금지, MF RFC §4.1/§6.1). MF P1 의 container/shared scope
// 는 아래 active 코어(`ZNTC_REGISTER_INSTALL`+`ZNTC_IIFE_RESOLVE_BROWSER`
// 의 `__zntc_require`/`__zntc_mods`/`__zntc_cache`) 위에 얹는다.

// ============================================================
// IIFE code splitting 런타임 (P3-B PR3)
// ============================================================
//
// IIFE/브라우저는 네이티브 require 가 없어 PR1 레지스트리를 *활성화*한다.
// 디리스크 스파이크(RFC §6 IIFE)가 잡은 제약: 정적 dep 청크가 entry(해석
// 계층)보다 먼저 평가되면 `__zntc_register` 미존재로 실패. → **등록/해석
// 분리**:
//  - 등록(`__zntc_register`)은 **자기설치형** — 모든 청크 wrapper 가 멱등
//    prelude 로 보유, `g.__zntc_mods` 맵만 건드림. 코어보다 먼저여도 안전.
//  - 해석(`__zntc_require` + 브라우저 `<script>` 로더)은 entry 전용·멱등.
// load-order 요구는 "entry 가 정적 dep 들 뒤에 평가" 하나로 축소(호스트
// 책임 — RFC §5/§7). 이름은 cross-file 계약이라 mangle 금지(리터럴 emit).

/// 모든 IIFE 청크 wrapper 가 보유하는 자기설치형 register 식.
/// 사용: `(function(g){` ++ THIS ++ `({"<id>":function(exports,module,require){`
///       ++ <hoisted body+exports> ++ `}});})(typeof globalThis...)`
pub const ZNTC_REGISTER_INSTALL =
    "(g.__zntc_register||(g.__zntc_register=function(map){var M=g.__zntc_mods||(g.__zntc_mods={});for(var k in map)M[k]=map[k];}))";

pub const ZNTC_IIFE_GLOBAL = "(typeof globalThis!==\"undefined\"?globalThis:this)";

/// entry 청크 전용 해석 계층 — `__zntc_require`(모듈ID→factory, 캐시) +
/// 환경 감지 동적 로더(`__zntc_load_chunk`, public_path 기반, Promise 캐시):
/// DOM → `<script>` 주입 / Web Worker(`importScripts`) → importScripts /
/// 그 외(Deno·Node-ESM·번들 eval) → 동적 `import(url)`. self-register
/// payload 라 평가만 되면 됨. `if(!g.__zntc_require)` 멱등 가드. (PR4 비-DOM
/// 폴백 — 기존 DOM 전용은 worker/Deno 에서 `document is not defined`.)
/// 베이스라인: 동적 `import()` 지원(code-splitting 가능한 모든 현대 엔진의
/// 공통 전제 — webpack/rollup/esbuild splitting 런타임과 동일하게 리터럴
/// emit; eval/Function 우회는 CSP 적대적이라 미채택). 비-DOM 분기는 url 이
/// 해석 가능해야 함 → public_path 를 절대/URL 로 설정(호스트 책임).
/// CSP: strict `script-src 'nonce-..'` 환경에선 호스트가
/// `globalThis.__zntc_nonce` 를 설정 → 주입 `<script>` 에 `nonce` 부여
/// (webpack `__webpack_nonce__` 대응; `__zntc_public_path` 와 동일하게
/// 호스트-set 런타임 변수, 빌드 옵션 불필요).
///
/// P3-C(해소): PR1 의 dormant `ZNTC_REGISTRY_RUNTIME`(중복 `__zntc_require`/
/// cache spell, 실호출 0)를 제거 — 본 상수가 **단일 canonical 레지스트리
/// 코어**다. MF P1 의 container/shared scope 는 여기 `__zntc_require`/
/// `__zntc_mods`/`__zntc_cache` + `ZNTC_REGISTER_INSTALL` 위에 얹는다
/// (중복 구현 금지, MF RFC §4.1/§6.1).
fn zntcIifeResolveBrowser(comptime native_import: bool) []const u8 {
    return
    \\(function (g) {
    \\  if (g.__zntc_require) return;
    \\  var __zntc_cache = {};
    \\  var __zntc_cs = {};
    \\  g.__zntc_require = function (id) {
    \\    var c = __zntc_cache[id];
    \\    if (c) return c.exports;
    \\    var m = { exports: {} };
    \\    __zntc_cache[id] = m;
    \\    (0, g.__zntc_mods[id])(m.exports, m, g.__zntc_require);
    \\    return m.exports;
    \\  };
    \\  g.__zntc_load_chunk = function (spec) {
    \\    if (__zntc_cs[spec]) return __zntc_cs[spec];
    \\    var url = (g.__zntc_public_path || "") + spec;
    \\    return (__zntc_cs[spec] = new Promise(function (res, rej) {
    \\      if (typeof document !== "undefined" && document.createElement) {
    \\        var s = document.createElement("script");
    \\        s.src = url;
    \\        if (g.__zntc_nonce) s.setAttribute("nonce", g.__zntc_nonce);
    \\        s.onload = function () { res(); };
    \\        s.onerror = function () { rej(new Error("chunk load failed: " + spec)); };
    \\        document.head.appendChild(s);
    \\      } else if (typeof importScripts === "function") {
    \\        try { importScripts(url); res(); } catch (e) { rej(e); }
    \\      } else {
    \\
    ++ (if (native_import)
        "        Promise.resolve().then(function () { return import(url); }).then(function () { res(); }, rej);\n"
    else
        "        rej(new Error(\"chunk loading requires document or importScripts\"));\n") ++
        \\      }
        \\    }));
        \\  };
        \\})(typeof globalThis !== "undefined" ? globalThis : this);
        \\
    ;
}
fn zntcIifeResolveBrowserMin(comptime native_import: bool) []const u8 {
    return "(function(g){if(g.__zntc_require)return;var __zntc_cache={},__zntc_cs={};" ++
        "g.__zntc_require=function(id){var c=__zntc_cache[id];if(c)return c.exports;" ++
        "var m={exports:{}};__zntc_cache[id]=m;(0,g.__zntc_mods[id])(m.exports,m,g.__zntc_require);return m.exports};" ++
        "g.__zntc_load_chunk=function(spec){if(__zntc_cs[spec])return __zntc_cs[spec];" ++
        "var url=(g.__zntc_public_path||\"\")+spec;" ++
        "return __zntc_cs[spec]=new Promise(function(res,rej){" ++
        "if(typeof document!==\"undefined\"&&document.createElement){var s=document.createElement(\"script\");" ++
        "s.src=url;if(g.__zntc_nonce)s.setAttribute(\"nonce\",g.__zntc_nonce);s.onload=function(){res()};" ++
        "s.onerror=function(){rej(new Error(\"chunk load failed: \"+spec))};document.head.appendChild(s)}" ++
        "else if(typeof importScripts===\"function\"){try{importScripts(url);res()}catch(e){rej(e)}}" ++
        (if (native_import)
            "else{Promise.resolve().then(function(){return import(url)}).then(function(){res()},rej)}})};"
        else
            "else{rej(new Error(\"chunk loading requires document or importScripts\"))}})};") ++
        "})(typeof globalThis!==\"undefined\"?globalThis:this);";
}
pub const ZNTC_IIFE_RESOLVE_BROWSER = zntcIifeResolveBrowser(true);
pub const ZNTC_IIFE_RESOLVE_BROWSER_MIN = zntcIifeResolveBrowserMin(true);
pub const ZNTC_IIFE_RESOLVE_BROWSER_CLASSIC = zntcIifeResolveBrowser(false);
pub const ZNTC_IIFE_RESOLVE_BROWSER_CLASSIC_MIN = zntcIifeResolveBrowserMin(false);

/// entry 청크에 해석 계층(브라우저)을 1회 주입.
pub fn appendZntcResolveBrowser(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, minify: bool, native_import: bool) !void {
    try buf.appendSlice(allocator, if (native_import)
        (if (minify) ZNTC_IIFE_RESOLVE_BROWSER_MIN else ZNTC_IIFE_RESOLVE_BROWSER)
    else
        (if (minify) ZNTC_IIFE_RESOLVE_BROWSER_CLASSIC_MIN else ZNTC_IIFE_RESOLVE_BROWSER_CLASSIC));
}

/// 스플릿 ESM 출력에서 시트를 불러온다: `__zntc_css([시트 주소…], 기준 주소)`. 주소는 실행 순서대로다.
///
/// - 문서에 이미 있는 시트는 다시 넣지 않는다. 없는 시트는 목록에서 그다음에 오는 시트 앞에 넣어, 페이지를
///   여는 순서가 달라도 규칙의 순서가 같다.
/// - 돌려주는 함수는 받은 값을 시트가 모두 온 뒤에 넘긴다. `import(…).then(__zntc_css(…))` 로 쓰면 인자가 먼저
///   계산되므로 스크립트와 시트를 함께 받는다.
/// - 실패한 시트는 치워서 다음 호출이 다시 받게 하고, 모듈은 그대로 넘긴다.
/// - 문서가 없으면(Node, 워커) 아무것도 하지 않는다. `globalThis.__zntc_nonce` 는 스크립트와 똑같이 붙인다.
///
/// 모든 타겟이 같은 글자를 쓰도록 ES5 문법으로만 적는다.
pub const CSS_LOADER_RUNTIME = "var __zntc_css=function(names,base){var waits=[];if(typeof document!==\"undefined\"){" ++
    "var links=document.querySelectorAll(\"link[rel=stylesheet]\"),next=null,i=names.length;" ++
    "while(i--)(function(href){var link=null,j=links.length;" ++
    "while(j--)if(links[j].href.split(\"?\")[0]===href)link=links[j];" ++
    "if(!link){link=document.createElement(\"link\");link.rel=\"stylesheet\";link.href=href;" ++
    "if(globalThis.__zntc_nonce)link.setAttribute(\"nonce\",globalThis.__zntc_nonce);" ++
    "link.__zntc_css=new Promise(function(done){link.onload=done;link.onerror=function(){link.remove();done()}});" ++
    "if(next)next.parentNode.insertBefore(link,next);else document.head.appendChild(link)}" ++
    "if(link.__zntc_css)waits.push(link.__zntc_css);next=link})(new URL(names[i],base).href)}" ++
    "return function(value){return Promise.all(waits).then(function(){return value})}};\n";

/// __export: ESM namespace 객체에 live getter 등록 (esbuild 호환).
/// var foo_exports = {}; __export(foo_exports, { greet: () => greet });
/// __defProp은 __toESM 런타임에 이미 정의됨.
/// 참고: references/esbuild/internal/runtime/runtime.go:187
pub const EXPORT_RUNTIME = "var __export = (target, all) => {\n\tfor (var name in all)\n\t\t__defProp(target, name, { get: all[name], enumerable: true });\n};\n";
pub const EXPORT_RUNTIME_MIN = "var " ++ NAMES.EXPORT_MIN ++ "=(target,all)=>{for(var name in all)" ++ NAMES.DEF_PROP_MIN ++ "(target,name,{get:all[name],enumerable:true})};";

/// __export ES5 문법 변종 — non-configurable (#4630).
pub const EXPORT_RUNTIME_ES5 = "var __export = function(target, all) {\n\tfor (var name in all)\n\t\t__defProp(target, name, { get: all[name], enumerable: true });\n};\n";
pub const EXPORT_RUNTIME_ES5_MIN = "var " ++ NAMES.EXPORT_MIN ++ "=function(target,all){for(var name in all)" ++ NAMES.DEF_PROP_MIN ++ "(target,name,{get:all[name],enumerable:true})};";

/// __export configurable 버전: RN/Hermes 호환.
pub const EXPORT_RUNTIME_CONFIGURABLE = "var __export = function(target, all) {\n\tfor (var name in all)\n\t\t__defProp(target, name, { get: all[name], enumerable: true, configurable: true });\n};\n";
pub const EXPORT_RUNTIME_CONFIGURABLE_MIN = "var " ++ NAMES.EXPORT_MIN ++ "=function(target,all){for(var name in all)" ++ NAMES.DEF_PROP_MIN ++ "(target,name,{get:all[name],enumerable:true,configurable:true})};";

/// __toCommonJS: ESM namespace → CJS 호환 객체 변환 (rolldown 호환).
/// __commonJS로 래핑된 모듈은 mod["module.exports"]에 원본 exports가 있으므로
/// 복사 없이 직접 반환하여 getter/non-enumerable 프로퍼티를 보존한다.
/// 그 외에는 { __esModule: true } + 원본 프로퍼티 복사.
/// 참고: references/rolldown/crates/rolldown/src/runtime/index.js:105
/// __copyProps, __defProp, __hasOwn은 __toESM 런타임에 이미 정의됨.
pub const TOCOMMONJS_RUNTIME = "var __toCommonJS = mod => __hasOwn.call(mod, 'module.exports') ? mod['module.exports'] : __copyProps(__defProp({}, '__esModule', { value: true }), mod);\n";
pub const TOCOMMONJS_RUNTIME_MIN = "var " ++ NAMES.TOCOMMONJS_MIN ++ "=mod=>" ++ NAMES.HAS_OWN_MIN ++ ".call(mod,\"module.exports\")?mod[\"module.exports\"]:" ++ NAMES.COPY_PROPS_MIN ++ "(" ++ NAMES.DEF_PROP_MIN ++ "({},\"__esModule\",{value:true}),mod);";

/// __toCommonJS ES5 문법 변종 — non-configurable (#4630).
pub const TOCOMMONJS_RUNTIME_ES5 = "var __toCommonJS = function(mod) { return __hasOwn.call(mod, 'module.exports') ? mod['module.exports'] : __copyProps(__defProp({}, '__esModule', { value: true }), mod); };\n";
pub const TOCOMMONJS_RUNTIME_ES5_MIN = "var " ++ NAMES.TOCOMMONJS_MIN ++ "=function(mod){return " ++ NAMES.HAS_OWN_MIN ++ ".call(mod,\"module.exports\")?mod[\"module.exports\"]:" ++ NAMES.COPY_PROPS_MIN ++ "(" ++ NAMES.DEF_PROP_MIN ++ "({},\"__esModule\",{value:true}),mod)};";

/// __toCommonJS configurable 버전: RN/Hermes 호환.
/// `require()` 는 부를 때마다 같은 객체를 돌려줘야 한다.
pub const TOCOMMONJS_RUNTIME_CONFIGURABLE = "var __toCommonJS = function(mod) {\n\tif (__hasOwn.call(mod, 'module.exports')) return mod['module.exports'];\n\tif (!__toCommonJS.known) __toCommonJS.known = new WeakMap();\n\tif (!__toCommonJS.known.has(mod)) __toCommonJS.known.set(mod, __defProp({}, '__esModule', { value: true, configurable: true }));\n\treturn __copyProps(__toCommonJS.known.get(mod), mod);\n};\n";
pub const TOCOMMONJS_RUNTIME_CONFIGURABLE_MIN = "var " ++ NAMES.TOCOMMONJS_MIN ++ "=function(mod){if(" ++ NAMES.HAS_OWN_MIN ++ ".call(mod,\"module.exports\"))return mod[\"module.exports\"];" ++
    "if(!" ++ NAMES.TOCOMMONJS_MIN ++ ".known)" ++ NAMES.TOCOMMONJS_MIN ++ ".known=new WeakMap;" ++
    "if(!" ++ NAMES.TOCOMMONJS_MIN ++ ".known.has(mod))" ++ NAMES.TOCOMMONJS_MIN ++ ".known.set(mod," ++ NAMES.DEF_PROP_MIN ++ "({},\"__esModule\",{value:true,configurable:true}));" ++
    "return " ++ NAMES.COPY_PROPS_MIN ++ "(" ++ NAMES.TOCOMMONJS_MIN ++ ".known.get(mod),mod)};";

// ============================================================
// Decorator
// ============================================================

/// __decorateClass: experimental decorators 변환 시 주입 (esbuild 호환).
/// __defProp은 __toESM 런타임에도 있지만, decorator 단독 사용 시를 위해 별도 선언.
pub const DECORATOR_RUNTIME =
    \\var __defProp2 = Object.defineProperty;
    \\var __getOwnPropDesc = Object.getOwnPropertyDescriptor;
    \\var __decorateClass = (decorators, target, key, kind) => {
    \\  var result = kind > 1 ? void 0 : kind ? __getOwnPropDesc(target, key) : target;
    \\  for (var i = decorators.length - 1, decorator; i >= 0; i--)
    \\    if (decorator = decorators[i])
    \\      result = (kind ? decorator(target, key, result) : decorator(result)) || result;
    \\  if (kind && result) __defProp2(target, key, result);
    \\  return result;
    \\};
    \\var __decorateParam = (index, decorator) => (target, key) => decorator(target, key, index);
    \\
;
pub const DECORATOR_RUNTIME_MIN =
    "var " ++ NAMES.DEF_PROP_2_MIN ++ "=Object.defineProperty," ++
    NAMES.GET_OWN_PROP_DESC_MIN ++ "=Object.getOwnPropertyDescriptor," ++
    NAMES.DECORATE_CLASS_MIN ++ "=(decorators,target,key,kind)=>{" ++
    "var result=kind>1?void 0:kind?" ++ NAMES.GET_OWN_PROP_DESC_MIN ++ "(target,key):target;" ++
    "for(var i=decorators.length-1,decorator;i>=0;i--)" ++
    "if(decorator=decorators[i])result=(kind?decorator(target,key,result):decorator(result))||result;" ++
    "if(kind&&result)" ++ NAMES.DEF_PROP_2_MIN ++ "(target,key,result);" ++
    "return result}," ++
    NAMES.DECORATE_PARAM_MIN ++ "=(index,decorator)=>(target,key)=>decorator(target,key,index);";

/// __metadata: emitDecoratorMetadata 시 Reflect.metadata 호출 (TypeScript 호환).
/// design:type, design:paramtypes, design:returntype 메타데이터를 클래스/멤버에 부착.
pub const METADATA_RUNTIME =
    \\var __metadata = (key, value) => {
    \\  if (typeof Reflect !== "undefined" && typeof Reflect.metadata === "function")
    \\    return Reflect.metadata(key, value);
    \\};
    \\
;
pub const METADATA_RUNTIME_MIN = "var " ++ NAMES.METADATA_MIN ++ "=(key,value)=>{if(typeof Reflect!==\"undefined\"&&typeof Reflect.metadata===\"function\")return Reflect.metadata(key,value)};";

// ============================================================
// TC39 Stage 3 Decorators (TypeScript 5.0+ / tslib 호환)
// ============================================================

/// __esDecorate: Stage 3 decorator를 class/member에 적용 (tslib 호환).
/// ctor=null이면 field/class, descriptorIn=null이면 prototype/constructor에서 descriptor 조회.
/// contextIn.kind에 따라 "class", "method", "getter", "setter", "field", "accessor" 분기.
pub const ES_DECORATOR_RUNTIME =
    \\var __esDecorate = function(ctor, descriptorIn, decorators, contextIn, initializers, extraInitializers) {
    \\  function accept(f) { if (f !== void 0 && typeof f !== "function") throw new TypeError("Function expected"); return f; }
    \\  var kind = contextIn.kind, key = kind === "getter" ? "get" : kind === "setter" ? "set" : "value";
    \\  var target = !descriptorIn && ctor ? contextIn["static"] ? ctor : ctor.prototype : null;
    \\  var descriptor = descriptorIn || (target ? Object.getOwnPropertyDescriptor(target, contextIn.name) : {});
    \\  var _, done = false;
    \\  for (var i = decorators.length - 1; i >= 0; i--) {
    \\    var context = {};
    \\    for (var p in contextIn) context[p] = p === "access" ? {} : contextIn[p];
    \\    for (var p in contextIn.access) context.access[p] = contextIn.access[p];
    \\    context.addInitializer = function(f) { if (done) throw new TypeError("Cannot add initializers after decoration has completed"); extraInitializers.push(accept(f || null)); };
    \\    var result = (0, decorators[i])(kind === "accessor" ? { get: descriptor.get, set: descriptor.set } : descriptor[key], context);
    \\    if (kind === "accessor") {
    \\      if (result === void 0) continue;
    \\      if (result === null || typeof result !== "object") throw new TypeError("Object expected");
    \\      if (_ = accept(result.get)) descriptor.get = _;
    \\      if (_ = accept(result.set)) descriptor.set = _;
    \\      if (_ = accept(result.init)) initializers.unshift(_);
    \\    } else if (_ = accept(result)) {
    \\      if (kind === "field") initializers.unshift(_);
    \\      else descriptor[key] = _;
    \\    }
    \\  }
    \\  if (target) Object.defineProperty(target, contextIn.name, descriptor);
    \\  done = true;
    \\};
    \\var __runInitializers = function(thisArg, initializers, value) {
    \\  var useValue = arguments.length > 2;
    \\  for (var i = 0; i < initializers.length; i++) {
    \\    value = useValue ? initializers[i].call(thisArg, value) : initializers[i].call(thisArg);
    \\  }
    \\  return useValue ? value : void 0;
    \\};
    \\var __setFunctionName = function(f, name, prefix) {
    \\  if (typeof name === "symbol") name = name.description ? "[".concat(name.description, "]") : "";
    \\  return Object.defineProperty(f, "name", { configurable: true, value: prefix ? "".concat(prefix, " ", name) : name });
    \\};
    \\var __propKey = function(x) {
    \\  return typeof x === "symbol" ? x : "".concat(x);
    \\};
    \\
;

pub const ES_DECORATOR_RUNTIME_MIN =
    "var " ++ NAMES.ES_DECORATE_MIN ++ "=function(ctor,descriptorIn,decorators,contextIn,initializers,extraInitializers){" ++
    "function accept(f){if(f!==void 0&&typeof f!==\"function\")throw new TypeError(\"Function expected\");return f}" ++
    "var kind=contextIn.kind,key=kind===\"getter\"?\"get\":kind===\"setter\"?\"set\":\"value\";" ++
    "var target=!descriptorIn&&ctor?contextIn[\"static\"]?ctor:ctor.prototype:null;" ++
    "var descriptor=descriptorIn||(target?Object.getOwnPropertyDescriptor(target,contextIn.name):{});" ++
    "var _,done=false;" ++
    "for(var i=decorators.length-1;i>=0;i--){" ++
    "var context={};for(var p in contextIn)context[p]=p===\"access\"?{}:contextIn[p];" ++
    "for(var p in contextIn.access)context.access[p]=contextIn.access[p];" ++
    "context.addInitializer=function(f){if(done)throw new TypeError(\"Cannot add initializers after decoration has completed\");extraInitializers.push(accept(f||null))};" ++
    "var result=(0,decorators[i])(kind===\"accessor\"?{get:descriptor.get,set:descriptor.set}:descriptor[key],context);" ++
    "if(kind===\"accessor\"){if(result===void 0)continue;if(result===null||typeof result!==\"object\")throw new TypeError(\"Object expected\");" ++
    "if(_=accept(result.get))descriptor.get=_;if(_=accept(result.set))descriptor.set=_;if(_=accept(result.init))initializers.unshift(_)}" ++
    "else if(_=accept(result)){if(kind===\"field\")initializers.unshift(_);else descriptor[key]=_}}" ++
    "if(target)Object.defineProperty(target,contextIn.name,descriptor);done=true};" ++
    "var " ++ NAMES.RUN_INITIALIZERS_MIN ++ "=function(thisArg,initializers,value){var useValue=arguments.length>2;for(var i=0;i<initializers.length;i++){value=useValue?initializers[i].call(thisArg,value):initializers[i].call(thisArg)}return useValue?value:void 0};" ++
    "var " ++ NAMES.SET_FUNCTION_NAME_MIN ++ "=function(f,name,prefix){if(typeof name===\"symbol\")name=name.description?\"[\".concat(name.description,\"]\"):\"\";return Object.defineProperty(f,\"name\",{configurable:true,value:prefix?\"\".concat(prefix,\" \",name):name})};" ++
    "var " ++ NAMES.PROP_KEY_MIN ++ "=function(x){return typeof x===\"symbol\"?x:\"\".concat(x)};";

// ============================================================
// ES2015+ Downlevel
// ============================================================

/// __classCallCheck: class를 new 없이 호출하면 TypeError (ES2015 스펙 준수).
pub const CLASS_CALL_CHECK_RUNTIME =
    \\var __classCallCheck = function(instance, Constructor) {
    \\  if (!(instance instanceof Constructor))
    \\    throw new TypeError("Cannot call a class as a function");
    \\};
    \\
;
pub const CLASS_CALL_CHECK_RUNTIME_MIN = "var " ++ NAMES.CLASS_CALL_CHECK_MIN ++ "=function(instance,Constructor){if(!(instance instanceof Constructor))throw new TypeError(\"Cannot call a class as a function\")};";

/// The provider is outside a pinned source parameter's lexical environment.
/// Keep this a pure declaration: unused class families must not read Object.
// Ordinary object groups define properties; unlike spread operands, their
// accessors must not be invoked while composing the final object.
pub const SPREAD_VALUES_RUNTIME =
    \\var __spreadValues = (function(O, R) {
    \\  var names = O.getOwnPropertyNames, symbols = O.getOwnPropertySymbols, descriptor = O.getOwnPropertyDescriptor, define = O.defineProperty, keys = R && R.ownKeys;
    \\  return function(target, source) {
    \\    if (source == null) return target;
    \\    source = O(source);
    \\    var all = (keys || names)(source), pass = 0, i, d;
    \\    do for (i = 0; i < all.length; i++) {
    \\      d = descriptor(source, all[i]);
    \\      if (d && d.enumerable) define(target, all[i], { __proto__: null, value: source[all[i]], enumerable: true, configurable: true, writable: true });
    \\    } while (!keys && symbols && !pass++ && (all = symbols(source)));
    \\    return target;
    \\  };
    \\})({}.constructor, typeof Reflect === "object" && Reflect);
    \\
;
pub const SPREAD_VALUES_RUNTIME_MIN = "var " ++ NAMES.SPREAD_VALUES_MIN ++ "=(function(t,a){var p=t.getOwnPropertyNames,i=t.getOwnPropertySymbols,u=t.getOwnPropertyDescriptor,y=t.defineProperty,f=a&&a.ownKeys;return function(l,e){if(e==null)return l;e=t(e);var n=(f||p)(e),s=0,r,o;do for(r=0;r<n.length;r++)o=u(e,n[r]),o&&o.enumerable&&y(l,n[r],{__proto__:null,value:e[n[r]],enumerable:!0,configurable:!0,writable:!0});while(!f&&i&&!s++&&(n=i(e)));return l}})({}.constructor,typeof Reflect==\"object\"&&Reflect);";

// One half of an accessor leaves the other half that is already there.
pub const SPREAD_PROPS_RUNTIME =
    \\var __spreadProps = (function(O) {
    \\  var names = O.getOwnPropertyNames, symbols = O.getOwnPropertySymbols, descriptor = O.getOwnPropertyDescriptor, define = O.defineProperty, proto = O.getPrototypeOf, setProto = O.setPrototypeOf;
    \\  function copy(target, source) {
    \\    var p = proto(source), pass = 0, all = names(source), i, d;
    \\    if (p !== O.prototype) setProto(target, p);
    \\    do for (i = 0; i < all.length; i++) {
    \\      d = descriptor(source, all[i]);
    \\      if (d.get === void 0) delete d.get;
    \\      if (d.set === void 0) delete d.set;
    \\      define(target, all[i], setProto ? setProto(d, null) : d);
    \\    } while (symbols && !pass++ && (all = symbols(source)));
    \\    return target;
    \\  }
    \\  return define(copy, "getPrototypeOf", { __proto__: null, value: proto });
    \\})({}.constructor);
    \\
;
pub const SPREAD_PROPS_RUNTIME_MIN = "var " ++ NAMES.SPREAD_PROPS_MIN ++ "=(function(e){var d=e.getOwnPropertyNames,l=e.getOwnPropertySymbols,P=e.getOwnPropertyDescriptor,s=e.defineProperty,f=e.getPrototypeOf,n=e.setPrototypeOf;function a(i,r){var y=f(r),g=0,p=d(r),o,t;y!==e.prototype&&n(i,y);do for(o=0;o<p.length;o++)t=P(r,p[o]),t.get===void 0&&delete t.get,t.set===void 0&&delete t.set,s(i,p[o],n?n(t,null):t);while(l&&!g++&&(p=l(r)));return i}return s(a,\"getPrototypeOf\",{__proto__:null,value:f})})({}.constructor);";

// Dynamic source names stay visible to eval. These providers capture their
// intrinsics before source execution and never read its Object/Reflect cells.
pub const SPREAD_VALUES_ISOLATED_RUNTIME =
    \\var __spreadValues = (function(O) {
    \\  var assign=O.assign, create=O.create, names=O.getOwnPropertyNames, symbols=O.getOwnPropertySymbols, define=O.defineProperty;
    \\  return function(target,source) {
    \\    if(source==null)return target;
    \\    var values=assign(create(null),source), keys=names(values), extra=symbols?symbols(values):[],d=create(null);
    \\    d.enumerable=true;d.configurable=true;d.writable=true;
    \\    for(var pass=0;pass<2;pass++) {
    \\      var list=pass?extra:keys;
    \\      for(var i=0;i<list.length;i++){var key=list[i];d.value=values[key];define(target,key,d);}
    \\    }
    \\    return target;
    \\  };
    \\})(({}).constructor);
;
pub const SPREAD_VALUES_ISOLATED_RUNTIME_MIN = "var " ++ NAMES.SPREAD_VALUES_MIN ++ "=(function(O){var u=O.assign,a=O.create,f=O.getOwnPropertyNames,o=O.getOwnPropertySymbols,p=O.defineProperty;return function(t,s){if(s==null)return t;var n=u(a(null),s),h=f(n),g=o?o(n):[],d=a(null);d.enumerable=!0;d.configurable=!0;d.writable=!0;for(var r=0;r<2;r++){var c=r?g:h;for(var i=0;i<c.length;i++){var l=c[i];d.value=n[l];p(t,l,d)}}return t}})({}.constructor);";

pub const SPREAD_PROPS_ISOLATED_RUNTIME =
    \\var __spreadProps = (function(O) {
    \\  var getProto=O.getPrototypeOf,setProto=O.setPrototypeOf,objectProto=O.prototype,names=O.getOwnPropertyNames,symbols=O.getOwnPropertySymbols,descriptor=O.getOwnPropertyDescriptor,define=O.defineProperty,create=O.create;
    \\  var copy=function(target,source) {
    \\    var proto=getProto(source);
    \\    if(proto!==objectProto)setProto(target,proto);
    \\    var keys=names(source),extra=symbols?symbols(source):[];
    \\    for(var pass=0;pass<2;pass++) {
    \\      var list=pass?extra:keys;
    \\      for(var i=0;i<list.length;i++) {
    \\        var key=list[i],original=descriptor(source,key),d=create(null);
    \\        d.enumerable=original.enumerable;d.configurable=original.configurable;
    \\        if(descriptor(original,"value")){d.value=original.value;d.writable=original.writable;}
    \\        else {if(original.get!==void 0)d.get=original.get;if(original.set!==void 0)d.set=original.set;}
    \\        define(target,key,d);
    \\      }
    \\    }
    \\    return target;
    \\  };
    \\  var property=create(null);property.value=getProto;define(copy,"getPrototypeOf",property);
    \\  return copy;
    \\})(({}).constructor);
;
pub const SPREAD_PROPS_ISOLATED_RUNTIME_MIN = "var " ++ NAMES.SPREAD_PROPS_MIN ++ "=(function(O){var o=O.getPrototypeOf,v=O.setPrototypeOf,y=O.prototype,b=O.getOwnPropertyNames,s=O.getOwnPropertySymbols,c=O.getOwnPropertyDescriptor,l=O.defineProperty,u=O.create,f=function(r,n){var h=o(n);h!==y&&v(r,h);var x=b(n),S=s?s(n):[];for(var a=0;a<2;a++){var g=a?S:x;for(var i=0;i<g.length;i++){var _=g[i],t=c(n,_),d=u(null);d.enumerable=t.enumerable;d.configurable=t.configurable;if(c(t,\"value\"))d.value=t.value,d.writable=t.writable;else{if(t.get!==void 0)d.get=t.get;if(t.set!==void 0)d.set=t.set}l(r,_,d)}}return r},p=u(null);p.value=o;l(f,\"getPrototypeOf\",p);return f})({}.constructor);";

pub const CLASS_DEFINE_PROPERTY_RUNTIME =
    \\var __classDefineProperty = function(target, key, descriptor) {
    \\  return Object.defineProperty(target, key, descriptor);
    \\};
    \\
;
pub const CLASS_DEFINE_PROPERTY_RUNTIME_MIN = "var " ++ NAMES.CLASS_DEFINE_PROPERTY_MIN ++ "=function(t,k,d){return Object.defineProperty(t,k,d)};";

/// Defines the methods and accessors of an object literal on a class or its prototype. In a class
/// they are not enumerable. The other half of an accessor may be there already.
pub const CLASS_METHODS_RUNTIME =
    \\var __classMethods = (function(O) {
    \\  var names = O.getOwnPropertyNames, descriptor = O.getOwnPropertyDescriptor, define = O.defineProperty;
    \\  return function(target, methods) {
    \\    for (var i = 0, all = names(methods), d; i < all.length; i++) {
    \\      d = descriptor(methods, all[i]);
    \\      d.enumerable = false;
    \\      if (!d.get) delete d.get;
    \\      if (!d.set) delete d.set;
    \\      define(target, all[i], d);
    \\    }
    \\  };
    \\})({}.constructor);
    \\
;
pub const CLASS_METHODS_RUNTIME_MIN = "var " ++ NAMES.CLASS_METHODS_MIN ++ "=(function(O){var n=O.getOwnPropertyNames,g=O.getOwnPropertyDescriptor,f=O.defineProperty;return function(t,m){for(var i=0,a=n(m),d;i<a.length;i++)d=g(m,a[i]),d.enumerable=!1,d.get||delete d.get,d.set||delete d.set,f(t,a[i],d)}})({}.constructor);";

/// __callSuper: super() 호출을 Reflect.construct로 래핑 (SWC _call_super 호환).
/// 네이티브 ES6 클래스(Error, Map 등)를 extends할 때 .call()이 불가하므로
/// Reflect.construct를 사용하여 올바른 내부 슬롯을 가진 인스턴스를 생성.
/// 트랜스파일된 클래스에는 fallback으로 .apply()를 사용.
pub const CALL_SUPER_RUNTIME =
    \\var __callSuper = function(Parent, args, NewTarget) {
    \\  if (typeof Reflect !== "undefined" && typeof Reflect.construct === "function") {
    \\    return Reflect.construct(Parent, args || [], NewTarget);
    \\  }
    \\  var _this = Object.create(NewTarget.prototype);
    \\  var result = Parent.apply(_this, args);
    \\  if (result && (typeof result === "object" || typeof result === "function")) return result;
    \\  return _this;
    \\};
    \\
;
pub const CALL_SUPER_RUNTIME_MIN = "var " ++ NAMES.CALL_SUPER_MIN ++ "=function(Parent,args,NewTarget){if(typeof Reflect!==\"undefined\"&&typeof Reflect.construct===\"function\")return Reflect.construct(Parent,args||[],NewTarget);var _this=Object.create(NewTarget.prototype);var result=Parent.apply(_this,args);if(result&&(typeof result===\"object\"||typeof result===\"function\"))return result;return _this};";

/// __superGet/__superSet: super property 접근 시 receiver(this)를 보존한다.
/// `Parent.prototype.x` 직접 접근은 getter/setter의 this를 Parent.prototype으로 바꾸므로
/// ES2015 [[Get]]/[[Set]]의 receiver 인자를 helper에서 명시적으로 전달한다.
pub const SUPER_GET_RUNTIME =
    \\var __superGet = (function(O){
    \\var getDesc=O.getOwnPropertyDescriptor,getProto=O.getPrototypeOf,invoke=(function(){}).call.bind((function(){}).apply);
    \\return function(parent,prop,receiver){
    \\while(parent){var desc=getDesc(parent,prop);if(desc){var getter=getDesc(desc,"get");if(getter)return getter.value?invoke(getter.value,receiver,[]):void 0;return desc.value;}parent=getProto(parent);}
    \\};})(({}).constructor);
;
pub const SUPER_GET_RUNTIME_MIN = "var " ++ NAMES.SUPER_GET_MIN ++ "=(function(O){var i=O.getOwnPropertyDescriptor,a=O.getPrototypeOf,o=(function(){}).call.bind((function(){}).apply);return function(t,s,c){while(t){var n=i(t,s);if(n){var r=i(n,\"get\");return r?r.value?o(r.value,c,[]):void 0:n.value}t=a(t)}}})({}.constructor);";

pub const SUPER_SET_RUNTIME =
    \\var __superSet = (function(O){
    \\var getDesc=O.getOwnPropertyDescriptor,getProto=O.getPrototypeOf,invoke=(function(){}).call.bind((function(){}).apply);
    \\return function(parent,prop,value,receiver){
    \\while(parent){var desc=getDesc(parent,prop);if(desc){var setter=getDesc(desc,"set");if(setter){if(setter.value){invoke(setter.value,receiver,[value]);return value;}throw new TypeError("Cannot set property");}if(desc.writable){receiver[prop]=value;return value;}throw new TypeError("Cannot set property");}parent=getProto(parent);}receiver[prop]=value;return value;
    \\};})(({}).constructor);
;
pub const SUPER_SET_RUNTIME_MIN = "var " ++ NAMES.SUPER_SET_MIN ++ "=(function(O){var s=O.getOwnPropertyDescriptor,c=O.getPrototypeOf,l=(function(){}).call.bind((function(){}).apply);return function(n,r,t,i){while(n){var a=s(n,r);if(a){var o=s(a,\"set\");if(o){if(o.value){l(o.value,i,[t]);return t}throw new TypeError(\"Cannot set property\")}if(a.writable){i[r]=t;return t}throw new TypeError(\"Cannot set property\")}n=c(n)}i[r]=t;return t}})({}.constructor);";

/// derived constructor의 `this` 초기화 상태를 ES5 출력에서 보존한다.
/// Babel/SWC helper와 같은 역할: super() 전 this 접근, super() 중복 호출,
/// primitive return을 런타임에서 spec에 맞게 throw한다.
pub const DERIVED_CONSTRUCTOR_RUNTIME =
    \\var __assertThisInitialized = function(self) {
    \\  if (self === void 0) throw new ReferenceError("this hasn't been initialised - super() hasn't been called");
    \\  return self;
    \\};
    \\var __assertThisUninitialized = function(self) {
    \\  if (self !== void 0) throw new ReferenceError("Super constructor may only be called once");
    \\};
    \\var __possibleConstructorReturn = function(call, self) {
    \\  if (call && (typeof call === "object" || typeof call === "function")) return call;
    \\  if (call !== void 0) throw new TypeError("Derived constructors may only return object or undefined");
    \\  return __assertThisInitialized(self);
    \\};
    \\
++ @import("native_constructor_frame_runtime.zig").source;
pub const DERIVED_CONSTRUCTOR_RUNTIME_MIN =
    "var " ++ NAMES.ASSERT_THIS_INITIALIZED_MIN ++ "=function(self){if(self===void 0)throw new ReferenceError(\"this hasn't been initialised - super() hasn't been called\");return self};" ++
    "var " ++ NAMES.ASSERT_THIS_UNINITIALIZED_MIN ++ "=function(self){if(self!==void 0)throw new ReferenceError(\"Super constructor may only be called once\")};" ++
    "var " ++ NAMES.POSSIBLE_CONSTRUCTOR_RETURN_MIN ++ "=function(call,self){if(call&&(typeof call===\"object\"||typeof call===\"function\"))return call;if(call!==void 0)throw new TypeError(\"Derived constructors may only return object or undefined\");return " ++ NAMES.ASSERT_THIS_INITIALIZED_MIN ++ "(self)};" ++ @import("native_constructor_frame_runtime.zig").minified(NAMES.NATIVE_CTOR_THIS_MIN);

/// One argument preserves the unconditional TDZ throw ABI used by parameter
/// defaults and class heritage. Lowered lexical cells may additionally use the
/// compiler-owned function itself as their uninitialized marker: unlike
/// `undefined`, that marker cannot be a normally initialized empty binding.
/// A write check is performed by the caller after evaluating the RHS; compound
/// operations must perform their read check before evaluating the RHS.
pub const TDZ_RUNTIME =
    \\var __tdz = function(name, value, readonlyWrite, state) {
    \\  if (arguments.length > 1 && (arguments.length > 3 ? state : value) !== __tdz) {
    \\    if (readonlyWrite) throw new TypeError("Assignment to constant variable.");
    \\    return value;
    \\  }
    \\  throw new ReferenceError(name + " is not defined - temporal dead zone");
    \\};
    \\
;
pub const TDZ_RUNTIME_MIN = "var $td=function(name,value,readonlyWrite,state){if(arguments.length>1&&(arguments.length>3?state:value)!==$td){if(readonlyWrite)throw new TypeError(\"Assignment to constant variable.\");return value}throw new ReferenceError(name+\" is not defined - temporal dead zone\")};";

/// The same for an output of several files. They have no variable in common, so five arguments
/// read or write whether an export of another file is initialized.
pub const TDZ_REGISTRY_RUNTIME =
    \\var __tdz = (function() {
    \\  var ObjectConstructor = ({}).constructor, create = ObjectConstructor.create, cells = create(null), domains = create(null), factoryDomains = create(null), URLConstructor = typeof URL === "function" && URL;
    \\  var descriptor = URLConstructor && ObjectConstructor.getOwnPropertyDescriptor(URLConstructor.prototype, "href"), getHref = descriptor && descriptor.get;
    \\  var call = (function() {}).call, invoke = call.bind(call);
    \\  var slice = "".slice, split = "".split, join = [].join, encode = encodeURIComponent;
    \\  function relativeFile(relative, base) {
    \\    var slash = base.length - 1;
    \\    while (slash >= 0 && base[slash] !== "/" && base[slash] !== "\\") slash--;
    \\    if (!relative) return base;
    \\    var parts = invoke(split, invoke(slice, base, 0, slash + 1) + relative, "/"), count = 0;
    \\    for (var i = 0; i < parts.length; i++) {
    \\      var part = parts[i];
    \\      if (part === "..") { if (count > 1) count--; }
    \\      else if (part !== ".") parts[count++] = part;
    \\    }
    \\    parts.length = count;
    \\    return invoke(join, parts, "/");
    \\  }
    \\  function relativeURL(relative, base) {
    \\    if (!relative) return base;
    \\    var end = base.length;
    \\    for (var j = 0; j < base.length; j++) if (base[j] === "?" || base[j] === "#") { end = j; break; }
    \\    var slash = end - 1;
    \\    while (slash >= 0 && base[slash] !== "/") slash--;
    \\    var segments = invoke(split, relative, "/");
    \\    for (var i = 0; i < segments.length; i++) if (segments[i] !== "." && segments[i] !== "..") segments[i] = encode(segments[i]);
    \\    return relativeFile(invoke(join, segments, "/"), invoke(slice, base, 0, end));
    \\  }
    \\  return function(name, value, readonlyWrite, state, operation) {
    \\    if (arguments.length === 5) {
    \\      var base = name[2], relative = name[1], logical = name[0], file = name[3] === "cjs", factory = name[3] === "factory";
    \\      if (factory ? typeof base !== "function" : typeof base !== "string" || !base) throw new TypeError("Missing lexical module identity");
    \\      var cell;
    \\      if (factory) {
    \\        var head = factoryDomains[logical], entry = head;
    \\        while (entry && entry.identity !== base) entry = entry.next;
    \\        if (!entry) { entry = { identity: base, next: head, cell: { initialized: false } }; factoryDomains[logical] = entry; }
    \\        cell = entry.cell;
    \\      } else {
    \\      var paths = domains[base] || (domains[base] = create(null));
    \\      var keys = paths[relative] || (paths[relative] = create(null));
    \\      cell = keys[logical];
    \\      if (!cell) {
    \\        var identity = file ? relativeFile(relative, base) : relative ? URLConstructor ? invoke(getHref, new URLConstructor(relative, base)) : relativeURL(relative, base) : base;
    \\        var key = (file ? "cjs:" : "esm:") + identity.length + ":" + identity + ":" + logical;
    \\        cell = cells[key] || (cells[key] = { initialized: false });
    \\        keys[logical] = cell;
    \\      }
    \\      }
    \\      if (operation === 0) return cell.initialized === true;
    \\      if (operation === 1) { cell.initialized = value === true; return value; }
    \\      throw new TypeError("Invalid lexical initialization operation");
    \\    }
    \\    if (arguments.length > 1 && (arguments.length > 3 ? state : value) !== __tdz) {
    \\      if (readonlyWrite) throw new TypeError("Assignment to constant variable.");
    \\      return value;
    \\    }
    \\    throw new ReferenceError(name + " is not defined - temporal dead zone");
    \\  };
    \\})();
    \\
;
pub const TDZ_REGISTRY_RUNTIME_MIN = "var $td = (function() {var ObjectConstructor = ({}).constructor, create = ObjectConstructor.create, cells = create(null), domains = create(null), factoryDomains = create(null), URLConstructor = typeof URL === \"function\" && URL;var descriptor = URLConstructor && ObjectConstructor.getOwnPropertyDescriptor(URLConstructor.prototype, \"href\"), getHref = descriptor && descriptor.get;var call = (function() {}).call, invoke = call.bind(call);var slice = \"\".slice, split = \"\".split, join = [].join, encode = encodeURIComponent;function relativeFile(relative, base) {var slash = base.length - 1;while (slash >= 0 && base[slash] !== \"/\" && base[slash] !== \"\\\\\") slash--;if (!relative) return base;var parts = invoke(split, invoke(slice, base, 0, slash + 1) + relative, \"/\"), count = 0;for (var i = 0; i < parts.length; i++) {var part = parts[i];if (part === \"..\") { if (count > 1) count--; }else if (part !== \".\") parts[count++] = part;}parts.length = count;return invoke(join, parts, \"/\");}function relativeURL(relative, base) {if (!relative) return base;var end = base.length;for (var j = 0; j < base.length; j++) if (base[j] === \"?\" || base[j] === \"#\") { end = j; break; }var slash = end - 1;while (slash >= 0 && base[slash] !== \"/\") slash--;var segments = invoke(split, relative, \"/\");for (var i = 0; i < segments.length; i++) if (segments[i] !== \".\" && segments[i] !== \"..\") segments[i] = encode(segments[i]);return relativeFile(invoke(join, segments, \"/\"), invoke(slice, base, 0, end));}return function(name, value, readonlyWrite, state, operation) {if (arguments.length === 5) {var base = name[2], relative = name[1], logical = name[0], file = name[3] === \"cjs\", factory = name[3] === \"factory\";if (factory ? typeof base !== \"function\" : typeof base !== \"string\" || !base) throw new TypeError(\"Missing lexical module identity\");var cell;if (factory) {var head = factoryDomains[logical], entry = head;while (entry && entry.identity !== base) entry = entry.next;if (!entry) { entry = { identity: base, next: head, cell: { initialized: false } }; factoryDomains[logical] = entry; }cell = entry.cell;} else {var paths = domains[base] || (domains[base] = create(null));var keys = paths[relative] || (paths[relative] = create(null));cell = keys[logical];if (!cell) {var identity = file ? relativeFile(relative, base) : relative ? URLConstructor ? invoke(getHref, new URLConstructor(relative, base)) : relativeURL(relative, base) : base;var key = (file ? \"cjs:\" : \"esm:\") + identity.length + \":\" + identity + \":\" + logical;cell = cells[key] || (cells[key] = { initialized: false });keys[logical] = cell;}}if (operation === 0) return cell.initialized === true;if (operation === 1) { cell.initialized = value === true; return value; }throw new TypeError(\"Invalid lexical initialization operation\");}if (arguments.length > 1 && (arguments.length > 3 ? state : value) !== $td) {if (readonlyWrite) throw new TypeError(\"Assignment to constant variable.\");return value;}throw new ReferenceError(name + \" is not defined - temporal dead zone\");};})();";

/// array destructuring의 iterable protocol read helper. TypeScript __read와 같은
/// 구조로 limit 개수만 읽고 iterator.return()으로 close한다.
// The optional third argument is one step of a pattern whose parts run code:
// 0 open, 1 step/value, 2 elision, 3 rest, 4 close (n = pending throw), 5 not null.
// Without it the first n values, or all, are read at once. The intrinsics are taken before the
// program can replace them, and nothing here reads a name that a file may declare itself.
pub const READ_RUNTIME =
    \\var __read = (function(O, key) {
    \\  var call = O.call, invoke = call.bind(call), define = O.defineProperty, list = [].constructor.prototype;
    \\  if (!key && O.getOwnPropertySymbols) O.getOwnPropertySymbols(list).forEach(function(k) { if (list.values && list[k] === list.values) key = k; });
    \\  function check(v) {
    \\    if (v === null || typeof v !== "object" && typeof v !== "function") invoke();
    \\    return v;
    \\  }
    \\  function step(it, wanted) {
    \\    if (!it.done) try {
    \\      var r = check(invoke(it.next, it.iterator));
    \\      if (r.done) it.done = true;
    \\      else if (wanted) return r.value;
    \\    } catch (e) { it.done = true; throw e; }
    \\  }
    \\  return function read(o, n, op) {
    \\    var i = 0, v, f = [];
    \\    if (op === 0) {
    \\      v = key ? check(invoke(o[key], o)) : { next: function() { return { done: i >= o.length, value: o[i++] }; } };
    \\      return { iterator: v, next: v.next, done: false };
    \\    }
    \\    if (op === 1) return step(o, true);
    \\    if (op === 2) return step(o);
    \\    if (op === 4) {
    \\      if (o && !o.done) try {
    \\        o.done = true;
    \\        v = o.iterator.return;
    \\        if (v != null) check(invoke(v, o.iterator));
    \\      } catch (e) { if (!n) throw e; }
    \\      return;
    \\    }
    \\    if (op === 5) {
    \\      if (o == null) invoke();
    \\      return o;
    \\    }
    \\    if (op !== 3) o = read(o, 0, 0);
    \\    while ((op === 3 || n === void 0 || i < n) && (v = step(o, true), !o.done)) define(f, i++, { __proto__: null, value: v, enumerable: true, configurable: true, writable: true });
    \\    if (op !== 3) read(o, 0, 4);
    \\    return f;
    \\  };
    \\})({}.constructor, typeof Symbol === "function" ? Symbol.iterator : void 0);
    \\
;
pub const READ_RUNTIME_MIN = "var " ++ NAMES.READ_MIN ++ "=(function(f,l){var s=f.call,i=s.bind(s),y=f.defineProperty,a=[].constructor.prototype;!l&&f.getOwnPropertySymbols&&f.getOwnPropertySymbols(a).forEach(function(r){a.values&&a[r]===a.values&&(l=r)});function c(r){return(r===null||typeof r!=\"object\"&&typeof r!=\"function\")&&i(),r}function d(r,e){if(!r.done)try{var u=c(i(r.next,r.iterator));if(u.done)r.done=!0;else if(e)return u.value}catch(t){throw r.done=!0,t}}return function r(e,u,t){var o=0,n,v=[];if(t===0)return n=l?c(i(e[l],e)):{next:function(){return{done:o>=e.length,value:e[o++]}}},{iterator:n,next:n.next,done:!1};if(t===1)return d(e,!0);if(t===2)return d(e);if(t===4){if(e&&!e.done)try{e.done=!0,n=e.iterator.return,n!=null&&c(i(n,e.iterator))}catch(b){if(!u)throw b}return}if(t===5)return e==null&&i(),e;for(t!==3&&(e=r(e,0,0));(t===3||u===void 0||o<u)&&(n=d(e,!0),!e.done);)y(v,o++,{__proto__:null,value:n,enumerable:!0,configurable:!0,writable:!0});return t!==3&&r(e,0,4),v}})({}.constructor,typeof Symbol==\"function\"?Symbol.iterator:void 0);";

/// __async: async/await → generator 변환 시 주입 (esbuild 호환).
/// generator-to-Promise wrapper. this/arguments를 fn.apply로 보존.
///
/// 스펙 참고: esbuild internal/runtime/runtime.go __async
/// One analyzed virtual module owns both aggregation and private PM protocol.
/// WeakMap membership, never a public property or a thenable guess, grants
/// access to an instantiated namespace and its initialization promise.
fn readinessAllRuntime(comptime name: []const u8) []const u8 {
    return "var __tlaReadinessStates;\n" ++
        "function " ++ name ++ "(values) { return Promise.all(values); }\n" ++
        name ++ ".register = function(hostExports, namespace) {\n" ++
        "  if (!__tlaReadinessStates) __tlaReadinessStates = new WeakMap();\n" ++
        "  var known = __tlaReadinessStates.get(hostExports);\n" ++
        "  if (known) { if (known.namespace !== namespace) throw new TypeError('Invalid TLA namespace owner'); return known; }\n" ++
        "  var state = {namespace: namespace, internals: hostExports, initializing: true, ready: null};\n" ++
        "  __tlaReadinessStates.set(hostExports, state);\n" ++
        "  return state;\n" ++
        "};\n" ++
        name ++ ".state = function(value) {\n" ++
        "  return __tlaReadinessStates && value !== null && (typeof value === 'object' || typeof value === 'function') ? __tlaReadinessStates.get(value) : void 0;\n" ++
        "};\n" ++
        name ++ ".importNamespace = function(path, initKey, namespaceKey, asynchronous) {\n" ++
        "  return Promise.all([]).then(function() {\n" ++
        "    var implementation = require(path);\n" ++
        "    if (asynchronous) {\n" ++
        "      var state = " ++ name ++ ".state(implementation);\n" ++
        "      if (!state || !state.ready) throw new TypeError('Missing TLA namespace readiness');\n" ++
        "      return state.ready.then(function() { return state.namespace; });\n" ++
        "    }\n" ++
        "    (0, implementation[initKey])();\n" ++
        "    return implementation[namespaceKey];\n" ++
        "  });\n" ++
        "};\n" ++
        name ++ ".publish = function(hostExports, hostModule, initialize, dependencies, readValue, assignHost) {\n" ++
        "  var state = __tlaReadinessStates && __tlaReadinessStates.get(hostExports);\n" ++
        "  if (!state || state.internals !== hostExports || !state.initializing || state.ready !== null) throw new TypeError('Invalid TLA publication owner');\n" ++
        "  var waits = [];\n" ++
        "  for (var i = 0; i < dependencies.length; i++) {\n" ++
        "    var dependency = dependencies[i];\n" ++
        "    if (!dependency || __tlaReadinessStates.get(dependency.internals) !== dependency) throw new TypeError('Invalid TLA dependency owner');\n" ++
        "    if (!dependency.initializing) { if (dependency.ready === null) throw new TypeError('Missing TLA dependency readiness'); waits.push(dependency.ready); }\n" ++
        "  }\n" ++
        "  var ready = Promise.all(waits).then(initialize).then(readValue);\n" ++
        "  state.ready = ready; state.initializing = false;\n" ++
        "  __tlaReadinessStates.set(ready, state);\n" ++
        "  if (assignHost) hostModule.exports = ready;\n" ++
        "  return ready;\n" ++
        "};\n";
}
/// Capture the actual invocation intrinsic before user evaluation. Invocation
/// never reads a user function's own call/apply properties. ES5 bind is native.
pub const SUSPENSION_INVOKE_RUNTIME = "var __suspensionInvoke = (function(){}).call.bind((function(){}).apply);";
pub const SUSPENSION_INVOKE_RUNTIME_MIN = "var " ++ NAMES.SUSPENSION_INVOKE_MIN ++ "=(function(){}).call.bind((function(){}).apply);";

pub const READINESS_ALL_RUNTIME = readinessAllRuntime("__tlaReadyAll");
pub const READINESS_ALL_RUNTIME_MIN = readinessAllRuntime(NAMES.READINESS_ALL_MIN);

/// The function that `__async` returns gets `this` from its caller. Code that is not strict would
/// make the global object of `undefined`, so the helper is strict where the output is not.
pub const ASYNC_RUNTIME =
    \\var __async = (fn) => function(...args) {
    \\  return new Promise((resolve, reject) => {
    \\    var gen = fn.apply(this, args);
    \\    function step(key, arg) {
    \\      try { var info = gen[key](arg); var value = info.value; }
    \\      catch (error) { reject(error); return; }
    \\      if (info.done) resolve(value);
    \\      else Promise.resolve(value).then(val => step("next", val), err => step("throw", err));
    \\    }
    \\    step("next");
    \\  });
    \\};
    \\
;
pub const ASYNC_RUNTIME_MIN = "var " ++ NAMES.ASYNC_MIN ++ "=(fn)=>function(...args){return new Promise((resolve,reject)=>{var gen=fn.apply(this,args);function step(key,arg){try{var info=gen[key](arg);var value=info.value}catch(error){reject(error);return}if(info.done)resolve(value);else Promise.resolve(value).then(val=>step(\"next\",val),err=>step(\"throw\",err))}step(\"next\")})};";

/// __async ES5 호환: arrow function, rest params 없이 동일 동작.
pub const ASYNC_RUNTIME_ES5 =
    \\var __async = function(fn) {
    \\  "use strict";
    \\  return function() {
    \\    var args = Array.prototype.slice.call(arguments);
    \\    var self = this;
    \\    return new Promise(function(resolve, reject) {
    \\      var gen = fn.apply(self, args);
    \\      function step(key, arg) {
    \\        try { var info = gen[key](arg); var value = info.value; }
    \\        catch (error) { reject(error); return; }
    \\        if (info.done) resolve(value);
    \\        else Promise.resolve(value).then(function(val) { step("next", val); }, function(err) { step("throw", err); });
    \\      }
    \\      step("next");
    \\    });
    \\  };
    \\};
    \\
;
pub const ASYNC_RUNTIME_ES5_MIN = "var " ++ NAMES.ASYNC_MIN ++ "=function(fn){\"use strict\";return function(){var args=Array.prototype.slice.call(arguments);var self=this;return new Promise(function(resolve,reject){var gen=fn.apply(self,args);function step(key,arg){try{var info=gen[key](arg);var value=info.value}catch(error){reject(error);return}if(info.done)resolve(value);else Promise.resolve(value).then(function(val){step(\"next\",val)},function(err){step(\"throw\",err)})}step(\"next\")})}};";

/// The texts of `__async` for a file of its own, by `strict_output`, `es5` and `minify`.
const async_runtimes: [2][2][2][]const u8 = blk: {
    @setEvalBranchQuota(20_000);
    break :blk .{
        .{
            .{
                strictBody(ASYNC_RUNTIME, "(fn) => ", "\n};\n", "{ \"use strict\"; return ", "\n}; };\n"),
                strictBody(ASYNC_RUNTIME_MIN, "(fn)=>", "};", "{\"use strict\";return ", "}};"),
            },
            .{ ASYNC_RUNTIME_ES5, ASYNC_RUNTIME_ES5_MIN },
        },
        .{
            .{ ASYNC_RUNTIME, ASYNC_RUNTIME_MIN },
            .{ without(ASYNC_RUNTIME_ES5, "  \"use strict\";\n"), without(ASYNC_RUNTIME_ES5_MIN, "\"use strict\";") },
        },
    };
};

fn without(comptime text: []const u8, comptime part: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, text, part).?;
    return text[0..at] ++ text[at + part.len ..];
}

/// Puts the function behind `arrow` into a body with a directive.
fn strictBody(comptime text: []const u8, comptime arrow: []const u8, comptime end: []const u8, comptime open: []const u8, comptime close: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, text, arrow).? + arrow.len;
    return text[0..at] ++ open ++ text[at .. text.len - end.len] ++ close;
}

/// __asyncValues: for-await-of 다운레벨 시 주입 (tslib 호환).
/// Async iterator (Symbol.asyncIterator) 가 있으면 그대로 사용, 아니면 sync iterator 를
/// async wrapper 로 래핑. (ES2018 for-await-of 스펙의 GetIterator 와 동일 동작.)
///
/// ES2015 preset (Promise / Symbol 필수) — 순수 ES5 환경에서는 Promise 폴리필 필요.
/// Hermes 는 Promise/Symbol.iterator 지원하므로 문제 없음.
pub const ASYNC_VALUES_RUNTIME =
    \\var __asyncValues = function(o) {
    \\  if (!Symbol.asyncIterator) throw new TypeError("Symbol.asyncIterator is not defined.");
    \\  var m = o[Symbol.asyncIterator], i;
    \\  return m ? m.call(o) : (o = typeof __values === "function" ? __values(o) : o[Symbol.iterator](),
    \\    i = {},
    \\    verb("next"),
    \\    verb("throw"),
    \\    verb("return"),
    \\    i[Symbol.asyncIterator] = function() { return this; },
    \\    i);
    \\  function verb(n) {
    \\    i[n] = o[n] && function(v) {
    \\      return new Promise(function(resolve, reject) {
    \\        v = o[n](v);
    \\        settle(resolve, reject, v.done, v.value);
    \\      });
    \\    };
    \\  }
    \\  function settle(resolve, reject, d, v) {
    \\    Promise.resolve(v).then(function(v) { resolve({ value: v, done: d }); }, reject);
    \\  }
    \\};
    \\
;
pub const ASYNC_VALUES_RUNTIME_MIN = "var " ++ NAMES.ASYNC_VALUES_MIN ++ "=function(o){if(!Symbol.asyncIterator)throw new TypeError(\"Symbol.asyncIterator is not defined.\");var m=o[Symbol.asyncIterator],i;return m?m.call(o):(o=typeof __values===\"function\"?__values(o):o[Symbol.iterator](),i={},verb(\"next\"),verb(\"throw\"),verb(\"return\"),i[Symbol.asyncIterator]=function(){return this},i);function verb(n){i[n]=o[n]&&function(v){return new Promise(function(resolve,reject){v=o[n](v);settle(resolve,reject,v.done,v.value)})}}function settle(resolve,reject,d,v){Promise.resolve(v).then(function(v){resolve({value:v,done:d})},reject)}};";

/// __extends: class 상속 prototype chain + static (ES2015). TypeScript __extends 호환.
///
/// `Object.setPrototypeOf(d, b)` 가 enumerable 무관 모든 static 을 prototype chain 으로
/// 잇는다. 이전엔 `for...in` 만 써서 `Object.defineProperty(C, ..., { configurable, writable, value })`
/// (enumerable 기본값 false) 로 정의된 static 이 누락 — Reanimated 의
/// `LinearTransition.springify` 같은 케이스. Hermes/V8 모두 setPrototypeOf 지원.
/// 네이티브 클래스처럼 `constructor` 는 열거되지 않는다: `for (const key in instance)`.
pub const EXTENDS_RUNTIME = "var __extends = function(d, b) {\n  if (b !== null) Object.setPrototypeOf(d, b);\n  d.prototype = Object.create(b && b.prototype, { constructor: { value: d, writable: true, configurable: true } });\n};\n";
pub const EXTENDS_RUNTIME_MIN = "var " ++ NAMES.EXTENDS_MIN ++ "=function(d,b){b!==null&&Object.setPrototypeOf(d,b);d.prototype=Object.create(b&&b.prototype,{constructor:{value:d,writable:true,configurable:true}})};";

/// __generator: generator 상태 머신 (ES2015). TypeScript __generator 호환.
/// signature: `__generator(thisArg, body, genFn)` — body 안 `this` 가 enclosing function 의
/// this 가 되도록 thisArg 첫 인자로 받음 (#1909). `body.call(thisArg, _)`.
/// genFn 은 프로토타입 체인 설정용 (compat-table generator prototype 호환):
///   g -> genFn.prototype -> __GeneratorPrototype -> IteratorPrototype (Symbol.iterator)
pub const GENERATOR_RUNTIME =
    \\var __generator = function() {
    \\  var __iterProto = {};
    \\  __iterProto[Symbol.iterator] = function() { return this; };
    \\  var __genProto = Object.create(__iterProto);
    \\  var __protoSet = typeof Symbol !== "undefined" ? Symbol("__protoSet") : "__gen_proto_set__";
    \\  return function(thisArg, body, genFn) {
    \\    var _ = { label: 0, sent: function() { if (t[0] & 1) throw t[1]; return t[1]; }, trys: [], ops: [] }, f, y, t, g;
    \\    if (genFn) {
    \\      if (!genFn[__protoSet]) {
    \\        Object.setPrototypeOf(genFn.prototype, __genProto);
    \\        genFn[__protoSet] = true;
    \\      }
    \\      g = Object.create(genFn.prototype);
    \\    } else {
    \\      g = {};
    \\      g[Symbol.iterator] = function() { return this; };
    \\    }
    \\    g.next = verb(0); g["throw"] = verb(1); g["return"] = verb(2);
    \\    return g;
    \\    function verb(n) { return function(v) { return step([n, v]); }; }
    \\    function step(op) {
    \\      if (f) throw new TypeError("Generator is already executing.");
    \\      while (g && (g = 0, op[0] && (_ = 0)), _) try {
    \\        if (f = 1, y && (t = op[0] & 2 ? y["return"] : op[0] ? y["throw"] || ((t = y["return"]) && t.call(y), 0) : y.next) && !(t = t.call(y, op[1])).done) return t;
    \\        if (y = 0, t) op = [op[0] & 2, t.value];
    \\        switch (op[0]) {
    \\          case 0: case 1: t = op; break;
    \\          case 4: _.label++; return { value: op[1], done: false };
    \\          case 5: _.label++; y = op[1]; op = [0]; continue;
    \\          case 7: op = _.ops.pop(); _.trys.pop(); continue;
    \\          default:
    \\            if (!(t = _.trys, t = t.length > 0 && t[t.length - 1]) && (op[0] === 6 || op[0] === 2)) { _ = 0; continue; }
    \\            if (op[0] === 3 && (!t || (op[1] > t[0] && op[1] < t[3]))) { _.label = op[1]; break; }
    \\            if (op[0] === 6 && _.label < t[1]) { _.label = t[1]; t = op; break; }
    \\            if (t && _.label < t[2]) { _.label = t[2]; _.ops.push(op); break; }
    \\            if (t[2]) _.ops.pop();
    \\            _.trys.pop(); continue;
    \\        }
    \\        op = body.call(thisArg, _);
    \\      } catch (e) { op = [6, e]; y = 0; } finally { f = t = 0; }
    \\      if (op[0] & 5) throw op[1]; return { value: op[0] ? op[1] : void 0, done: true };
    \\    }
    \\  };
    \\}();
    \\
;
pub const GENERATOR_RUNTIME_MIN = "var " ++ NAMES.GENERATOR_MIN ++ "=function(){var __iterProto={};__iterProto[Symbol.iterator]=function(){return this};var __genProto=Object.create(__iterProto);return function(thisArg,body,genFn){var _={label:0,sent:function(){if(t[0]&1)throw t[1];return t[1]},trys:[],ops:[]},f,y,t,g;if(genFn){if(!genFn.__proto_set){Object.setPrototypeOf(genFn.prototype,__genProto);genFn.__proto_set=true}g=Object.create(genFn.prototype)}else{g={};g[Symbol.iterator]=function(){return this}}g.next=verb(0);g[\"throw\"]=verb(1);g[\"return\"]=verb(2);return g;function verb(n){return function(v){return step([n,v])}}function step(op){if(f)throw new TypeError(\"Generator is already executing.\");while(g&&(g=0,op[0]&&(_=0)),_)try{if(f=1,y&&(t=op[0]&2?y[\"return\"]:op[0]?y[\"throw\"]||((t=y[\"return\"])&&t.call(y),0):y.next)&&!(t=t.call(y,op[1])).done)return t;if(y=0,t)op=[op[0]&2,t.value];switch(op[0]){case 0:case 1:t=op;break;case 4:_.label++;return{value:op[1],done:false};case 5:_.label++;y=op[1];op=[0];continue;case 7:op=_.ops.pop();_.trys.pop();continue;default:if(!(t=_.trys,t=t.length>0&&t[t.length-1])&&(op[0]===6||op[0]===2)){_=0;continue}if(op[0]===3&&(!t||(op[1]>t[0]&&op[1]<t[3]))){_.label=op[1];break}if(op[0]===6&&_.label<t[1]){_.label=t[1];t=op;break}if(t&&_.label<t[2]){_.label=t[2];_.ops.push(op);break}if(t[2])_.ops.pop();_.trys.pop();continue}op=body.call(thisArg,_)}catch(e){op=[6,e];y=0}finally{f=t=0}if(op[0]&5)throw op[1];return{value:op[0]?op[1]:void 0,done:true}}}}();";

/// __wrapRegExp: named capture group 다운레벨 (#1063). Hermes/ES5 등 named capture 미지원
/// 환경에서 strip 후에도 `re.exec(s).groups.NAME` / `s.replace(re, "$<NAME>")` 가 동작하도록
/// RegExp 를 wrap 한다. Babel `_wrapRegExp` 와 동일 패턴 (RegExp 상속 + exec/Symbol.replace
/// override + WeakMap 으로 groups map 보유).
///
/// constructor-side `setPrototypeOf(BabelRegExp, RegExp)` 는 `Symbol.species` 상속용 (#4200):
/// 없으면 `matchAll`/`split` 의 SpeciesConstructor 가 %RegExp% 로 폴백해 strip 된 패턴의
/// plain RegExp 를 새로 만들어 exec override 를 우회 → `.groups` 전부 유실. species 가
/// BabelRegExp 를 반환해야 `new BabelRegExp(re, flags)` 가 `_groups.get(re)` 폴백으로
/// 원본의 groups map 을 물려받는다 (babel `_inherits` 동형).
///
/// groups map 부재 가드 (#4207): `new re.constructor(re.source, re.flags)` (lodash
/// cloneRegExp 패턴) 처럼 source 문자열로 재구성하면 WeakMap 폴백이 miss → map 이
/// undefined. babel 은 여기서 throw 하지만 native 정합이 우선 (의도적 divergence):
/// buildGroups 는 map 부재 시 `result.groups` 패스스루 — strip 된 source clone 은
/// native 와 같이 undefined 가 되고, 모던 엔진에서 named-group 패턴을 직접 넣어
/// 재구성한 경우엔 native exec 가 만든 groups 를 클로버하지 않는다. `$<n>` 문자열
/// 치환은 super 위임(super 가 match 의 groups 를 그대로 사용), 콜백 groups 인자는
/// native 가 안 줄 때 생략. ES5 `__proto__` capture 는 pair array 로 받아 여기서
/// null-prototype map 으로 정규화해 호출자 스코프의 `JSON` 이름에 의존하지 않는다.
pub const WRAP_REGEXP_RUNTIME =
    \\var __wrapRegExp = function() {
    \\  __wrapRegExp = function(re, groups) { return new BabelRegExp(re, undefined, normalizeGroups(groups)); };
    \\  var _super = RegExp.prototype;
    \\  var _groups = new WeakMap();
    \\  function BabelRegExp(re, flags, groups) {
    \\    var _this = new RegExp(re, flags);
    \\    _groups.set(_this, groups || _groups.get(re));
    \\    return Object.setPrototypeOf(_this, BabelRegExp.prototype);
    \\  }
    \\  function normalizeGroups(groups) {
    \\    if (!Array.isArray(groups)) return groups;
    \\    return groups.reduce(function(map, entry) { map[entry[0]] = entry[1]; return map; }, Object.create(null));
    \\  }
    \\  Object.setPrototypeOf(BabelRegExp.prototype, RegExp.prototype);
    \\  Object.setPrototypeOf(BabelRegExp, RegExp);
    \\  BabelRegExp.prototype.exec = function(str) {
    \\    var result = _super.exec.call(this, str);
    \\    if (result) {
    \\      result.groups = buildGroups(result, this);
    \\      var indices = result.indices;
    \\      if (indices) indices.groups = buildGroups(indices, this);
    \\    }
    \\    return result;
    \\  };
    \\  BabelRegExp.prototype[Symbol.replace] = function(str, substitution) {
    \\    if (typeof substitution === "string") {
    \\      var groups = _groups.get(this);
    \\      if (!groups) return _super[Symbol.replace].call(this, str, substitution);
    \\      return _super[Symbol.replace].call(this, str, substitution.replace(/\$<([^>]+)(>|$)/g, function(match, name, end) {
    \\        if (end === "") return match;
    \\        var group = groups[name];
    \\        return Array.isArray(group) ? "$" + group.join("$") : typeof group === "number" ? "$" + group : "";
    \\      }));
    \\    } else if (typeof substitution === "function") {
    \\      var _this = this;
    \\      return _super[Symbol.replace].call(this, str, function() {
    \\        var args = arguments;
    \\        if (typeof args[args.length - 1] !== "object") {
    \\          var g = buildGroups(args, _this);
    \\          if (g !== undefined) {
    \\            args = [].slice.call(args);
    \\            args.push(g);
    \\          }
    \\        }
    \\        return substitution.apply(this, args);
    \\      });
    \\    }
    \\    return _super[Symbol.replace].call(this, str, substitution);
    \\  };
    \\  function buildGroups(result, re) {
    \\    var g = _groups.get(re);
    \\    if (!g) return result.groups;
    \\    return Object.keys(g).reduce(function(groups, name) {
    \\      var i = g[name];
    \\      if (typeof i === "number") groups[name] = result[i];
    \\      else {
    \\        var k = 0;
    \\        while (result[i[k]] === undefined && k + 1 < i.length) k++;
    \\        groups[name] = result[i[k]];
    \\      }
    \\      return groups;
    \\    }, Object.create(null));
    \\  }
    \\  return __wrapRegExp.apply(this, arguments);
    \\};
    \\
;
pub const WRAP_REGEXP_RUNTIME_MIN = "var " ++ NAMES.WRAP_REGEXP_MIN ++ "=function(){" ++ NAMES.WRAP_REGEXP_MIN ++ "=function(re,groups){return new BabelRegExp(re,undefined,normalizeGroups(groups))};var _super=RegExp.prototype;var _groups=new WeakMap();function BabelRegExp(re,flags,groups){var _this=new RegExp(re,flags);_groups.set(_this,groups||_groups.get(re));return Object.setPrototypeOf(_this,BabelRegExp.prototype)}function normalizeGroups(groups){if(!Array.isArray(groups))return groups;return groups.reduce(function(map,entry){map[entry[0]]=entry[1];return map},Object.create(null))}Object.setPrototypeOf(BabelRegExp.prototype,RegExp.prototype);Object.setPrototypeOf(BabelRegExp,RegExp);BabelRegExp.prototype.exec=function(str){var result=_super.exec.call(this,str);if(result){result.groups=buildGroups(result,this);var indices=result.indices;if(indices)indices.groups=buildGroups(indices,this)}return result};BabelRegExp.prototype[Symbol.replace]=function(str,substitution){if(typeof substitution===\"string\"){var groups=_groups.get(this);if(!groups)return _super[Symbol.replace].call(this,str,substitution);return _super[Symbol.replace].call(this,str,substitution.replace(/\\$<([^>]+)(>|$)/g,function(match,name,end){if(end===\"\")return match;var group=groups[name];return Array.isArray(group)?\"$\"+group.join(\"$\"):typeof group===\"number\"?\"$\"+group:\"\"}))}else if(typeof substitution===\"function\"){var _this=this;return _super[Symbol.replace].call(this,str,function(){var args=arguments;if(typeof args[args.length-1]!==\"object\"){var g=buildGroups(args,_this);if(g!==undefined){args=[].slice.call(args);args.push(g)}}return substitution.apply(this,args)})}return _super[Symbol.replace].call(this,str,substitution)};function buildGroups(result,re){var g=_groups.get(re);if(!g)return result.groups;return Object.keys(g).reduce(function(groups,name){var i=g[name];if(typeof i===\"number\")groups[name]=result[i];else{var k=0;while(result[i[k]]===undefined&&k+1<i.length)k++;groups[name]=result[i[k]]}return groups},Object.create(null))}return " ++ NAMES.WRAP_REGEXP_MIN ++ ".apply(this,arguments)};";

/// __await: async generator 안 await 표현의 wrapper. (#1911)
/// `await x` 는 async generator body 안에서 `yield __await(x)` 로 변환되며,
/// `__asyncGenerator` 의 step() 가 `r.value instanceof __await` 으로 인식해 Promise resolve.
pub const AWAIT_RUNTIME =
    \\var __await = function __awaitCtor(v, s) {
    \\  return this instanceof __awaitCtor ? (this.v = v, this.s = s, this) : new __awaitCtor(v, s);
    \\};
    \\
;
pub const AWAIT_RUNTIME_MIN = "var __await=function __awaitCtor(v,s){return this instanceof __awaitCtor?(this.v=v,this.s=s,this):new __awaitCtor(v,s)};";

/// __asyncGenerator: async generator (`async function*`) → Symbol.asyncIterator 객체 반환.
/// tslib 호환. (#1911) `yield value` 는 그대로 yield, `await x` 는 `yield __await(x)` 로
/// transform 단계에서 변환되어 step() 가 `__await` instance 인 경우 Promise.resolve 후 resume.
pub const ASYNC_GENERATOR_RUNTIME =
    \\var __asyncGenerator = function(thisArg, _arguments, generator) {
    \\  if (!Symbol.asyncIterator) throw new TypeError("Symbol.asyncIterator is not defined.");
    \\  var g = generator.apply(thisArg, _arguments || []), q = [], i;
    \\  return i = {}, verb("next"), verb("throw"), verb("return"),
    \\    i[Symbol.asyncIterator] = function() { return this; }, i;
    \\  function verb(n, f) {
    \\    if (g[n]) i[n] = function(v) { return new Promise(function(a, b) { q.push([n, v, a, b]) > 1 || resume(n, v); }); };
    \\    if (f) i[n] = f(i[n]);
    \\  }
    \\  function resume(n, v) { try { step(n, g[n](v)); } catch (e) { settle(q[0][3], e); } }
    \\  function step(n, r) {
    \\    if (!(r.value instanceof __await)) {
    \\      return Promise.resolve(r.value).then(function(v) { settle(q[0][2], { value: v, done: r.done }); }, reject);
    \\    }
    \\    var m = r.value;
    \\    Promise.resolve(m.v).then(function(y) {
    \\      resume(m.s && n === "return" ? n : "next", m.s ? { value: y.value, done: y.done } : y);
    \\    }, reject);
    \\  }
    \\  function reject(value) { resume("throw", value); }
    \\  function settle(f, v) { if (f(v), q.shift(), q.length) resume(q[0][0], q[0][1]); }
    \\};
    \\
;
/// __publicField: public class field 를 **define 의미론**으로 낮춘다 (#4629).
/// `class C { n = 7 }` 은 `this.n = 7`(assign)이 아니라 `Object.defineProperty` 로
/// own property 를 *만든다* — setter 를 가진 상위 클래스가 있으면 둘의 동작이 갈리고,
/// 초기값 없는 `u;` 도 `'u' in c === true` 여야 한다. `useDefineForClassFields=false`
/// 일 때는 이 헬퍼를 쓰지 않고 기존 assign 경로를 그대로 탄다. 인자가 둘이면 두 번째는 필드 여러 개를
/// 담은 객체 리터럴이다.
pub const PUBLIC_FIELD_RUNTIME =
    \\var __publicField = (function(O) {
    \\  var define = O.defineProperty, keys = O.keys;
    \\  return function field(object, key, value) {
    \\    if (arguments.length > 2) define(object, key, { __proto__: null, value: value, enumerable: true, configurable: true, writable: true });
    \\    else for (var i = 0, names = keys(key); i < names.length; i++) field(object, names[i], key[names[i]]);
    \\    return value;
    \\  };
    \\})({}.constructor);
    \\
;
/// __toPropertyKey: lowered class/object computed keys are converted once at
/// their original evaluation point. Null-prototype scratch objects prevent
/// inherited Object.prototype accessors (for example `get`) from being read
/// as descriptor fields during the native ToPropertyKey operation.
pub const TO_PROPERTY_KEY_RUNTIME =
    \\var __toPropertyKey = (function(O) {
    \\  var create = O.create, define = O.defineProperty, names = O.getOwnPropertyNames, symbols = O.getOwnPropertySymbols;
    \\  return function(key) {
    \\    if (typeof key === "symbol") return key;
    \\    if (key === null || typeof key !== "object" && typeof key !== "function") return key + "";
    \\    var o = create(null);
    \\    define(o, key, create(null));
    \\    key = names(o);
    \\    return key.length ? key[0] : symbols(o)[0];
    \\  };
    \\})({}.constructor);
    \\
;
pub const TO_PROPERTY_KEY_RUNTIME_MIN = "var " ++ NAMES.TO_PROPERTY_KEY_MIN ++ "=(function(t){var o=t.create,e=t.defineProperty,u=t.getOwnPropertyNames,f=t.getOwnPropertySymbols;return function(r){if(typeof r==\"symbol\")return r;if(r===null||typeof r!=\"object\"&&typeof r!=\"function\")return r+\"\";var n=o(null);return e(n,r,o(null)),r=u(n),r.length?r[0]:f(n)[0]}})({}.constructor);";
/// __pow: `a ** b` for a target without `**` whose operands may be BigInts, which
/// `Math.pow` rejects. The call passes `Math` and the helper derives its BigInt
/// constants from the exponent, so a program's own `Math` or `BigInt` binding
/// cannot reach it. `one / zero` throws the RangeError of a negative exponent.
pub const POW_RUNTIME =
    \\var __pow = function(math, a, b) {
    \\  a = -(-a);
    \\  b = -(-b);
    \\  if (typeof a !== "bigint" || typeof b !== "bigint") return math.pow(a, b);
    \\  var zero = b - b, one = -~zero, two = one + one, result = one;
    \\  if (b < zero) return one / zero;
    \\  for (; b > zero; b /= two) {
    \\    if (b % two) result *= a;
    \\    if (b > one) a *= a;
    \\  }
    \\  return result;
    \\};
    \\
;
pub const POW_RUNTIME_MIN = "var " ++ NAMES.POW_MIN ++ "=function(m,a,b){a=-(-a);b=-(-b);if(typeof a!=\"bigint\"||typeof b!=\"bigint\")return m.pow(a,b);var z=b-b,o=-~z,t=o+o,r=o;if(b<z)return o/z;for(;b>z;b/=t){if(b%t)r*=a;if(b>o)a*=a}return r};";
/// __runtimeRequire: what `require` is in a CommonJS file when no import takes its place. The output
/// can run where there is a `require` (Electron, a classic script in Node) or where there is none.
pub const RUNTIME_REQUIRE =
    \\var __runtimeRequire = typeof require === "function" ? require : function(id) {
    \\  var e = new Error("Cannot find module '" + id + "'");
    \\  e.code = "MODULE_NOT_FOUND";
    \\  throw e;
    \\};
    \\
;
pub const RUNTIME_REQUIRE_MIN = "var " ++ NAMES.RUNTIME_REQUIRE_MIN ++ "=typeof require==\"function\"?require:function(i){i=new Error(\"Cannot find module '\"+i+\"'\");i.code=\"MODULE_NOT_FOUND\";throw i};";
pub const PUBLIC_FIELD_RUNTIME_MIN = "var " ++ NAMES.PUBLIC_FIELD_MIN ++ "=(function(n){var f=n.defineProperty,o=n.keys;return function i(u,e,l){if(arguments.length>2)f(u,e,{__proto__:null,value:l,enumerable:!0,configurable:!0,writable:!0});else for(var r=0,t=o(e);r<t.length;r++)i(u,t[r],e[t[r]]);return l}})({}.constructor);";

/// __yieldStar: async generator 안의 `yield* X` 를 위임한다 (esbuild 호환).
///
/// `yield* X` 를 그대로 두면 `__asyncGenerator` 의 **동기** inner generator 가 async
/// iterable 에 `Symbol.iterator` 를 찾다 죽는다. 이 헬퍼는 대상(동기/비동기 모두)을
/// 동기 `yield*` 가 이해하는 iterable 로 감싸되, 비동기 대상일 땐 한 번은
/// `__await(promise, 1)` 마커를 내보내고(바깥 step 이 Promise 를 풀도록) 다음 호출에
/// 그 결과를 그대로 흘린다.
///
/// 🔑 `__await` 의 **두 번째 필드**(`s`)가 "이 await 는 `yield*` 에서 왔다" 를 나른다.
/// 그 표시가 있으면 `__asyncGenerator` 가 resolved 값을 `{done, value}` 객체 그대로
/// 되돌려 주므로, 위임의 **완료값**(`return(v)` 의 `v`)이 끊기지 않는다. tslib 의
/// `__asyncDelegator` 는 이 표시가 없어 `.return(v)` 의 value 를 잃었다 (#4700).
pub const YIELD_STAR_RUNTIME =
    \\var __yieldStar = function(value) {
    \\  var obj = value[Symbol.asyncIterator], isAwait = false, method, i = {};
    \\  if (obj == null) {
    \\    obj = value[Symbol.iterator]();
    \\    method = function(k) { i[k] = function(x) { return obj[k](x); }; };
    \\  } else {
    \\    obj = obj.call(value);
    \\    method = function(k) {
    \\      i[k] = function(v) {
    \\        if (isAwait) { isAwait = false; if (k === "throw") throw v; return v; }
    \\        isAwait = true;
    \\        return { done: false, value: __await(new Promise(function(resolve) {
    \\          var x = obj[k](v);
    \\          if (!(x instanceof Object)) throw new TypeError("Object expected");
    \\          resolve(x);
    \\        }), 1) };
    \\      };
    \\    };
    \\  }
    \\  i[Symbol.iterator] = function() { return i; };
    \\  method("next");
    \\  if ("throw" in obj) method("throw"); else i["throw"] = function(x) { throw x; };
    \\  if ("return" in obj) method("return");
    \\  return i;
    \\};
    \\
;
pub const YIELD_STAR_RUNTIME_MIN = "var " ++ NAMES.YIELD_STAR_MIN ++ "=function(value){var obj=value[Symbol.asyncIterator],isAwait=false,method,i={};if(obj==null){obj=value[Symbol.iterator]();method=function(k){i[k]=function(x){return obj[k](x)}}}else{obj=obj.call(value);method=function(k){i[k]=function(v){if(isAwait){isAwait=false;if(k===\"throw\")throw v;return v}isAwait=true;return{done:false,value:__await(new Promise(function(resolve){var x=obj[k](v);if(!(x instanceof Object))throw new TypeError(\"Object expected\");resolve(x)}),1)}}}}i[Symbol.iterator]=function(){return i};method(\"next\");if(\"throw\" in obj)method(\"throw\");else i[\"throw\"]=function(x){throw x};if(\"return\" in obj)method(\"return\");return i};";

pub const ASYNC_GENERATOR_RUNTIME_MIN = "var __asyncGenerator=function(thisArg,_arguments,generator){if(!Symbol.asyncIterator)throw new TypeError(\"Symbol.asyncIterator is not defined.\");var g=generator.apply(thisArg,_arguments||[]),q=[],i;return i={},verb(\"next\"),verb(\"throw\"),verb(\"return\"),i[Symbol.asyncIterator]=function(){return this},i;function verb(n,f){if(g[n])i[n]=function(v){return new Promise(function(a,b){q.push([n,v,a,b])>1||resume(n,v)})};if(f)i[n]=f(i[n])}function resume(n,v){try{step(n,g[n](v))}catch(e){settle(q[0][3],e)}}function step(n,r){if(!(r.value instanceof __await))return Promise.resolve(r.value).then(function(v){settle(q[0][2],{value:v,done:r.done})},reject);var m=r.value;Promise.resolve(m.v).then(function(y){resume(m.s&&n===\"return\"?n:\"next\",m.s?{value:y.value,done:y.done}:y)},reject)}function reject(value){resume(\"throw\",value)}function settle(f,v){if(f(v),q.shift(),q.length)resume(q[0][0],q[0][1])}};";

/// __values: iterable → iterator 변환 (ES2015 yield* / for-of helper). tslib 호환.
/// `Symbol.iterator` 호출 가능하면 그 결과 반환. 없으면 `length` 기반 array-like fallback.
/// (#1910) `yield* 'abc'` 같이 raw iterable 을 generator state machine 의 op[5] 가 받을 때
/// `.next` 호출 가능한 iterator 로 wrap 필요.
pub const VALUES_RUNTIME =
    \\var __values = function(o) {
    \\  var s = typeof Symbol === "function" && Symbol.iterator, m = s && o[s], i = 0;
    \\  if (m) return m.call(o);
    \\  if (o && typeof o.length === "number") return {
    \\    next: function() {
    \\      if (o && i >= o.length) o = void 0;
    \\      return { value: o && o[i++], done: !o };
    \\    }
    \\  };
    \\  throw new TypeError(s ? "Object is not iterable." : "Symbol.iterator is not defined.");
    \\};
    \\
;
pub const VALUES_RUNTIME_MIN = "var __values=function(o){var s=typeof Symbol===\"function\"&&Symbol.iterator,m=s&&o[s],i=0;if(m)return m.call(o);if(o&&typeof o.length===\"number\")return{next:function(){if(o&&i>=o.length)o=void 0;return{value:o&&o[i++],done:!o}}};throw new TypeError(s?\"Object is not iterable.\":\"Symbol.iterator is not defined.\")};";

/// __taggedTemplateLiteral: tagged template literal의 template 객체 생성 (ES2015).
/// cooked 배열에 raw 프로퍼티를 추가하여 Object.freeze로 불변 처리.
/// raw가 cooked와 동일하면 생략 가능 (두 번째 인자 없이 호출).
pub const TAGGED_TEMPLATE_RUNTIME = "var __taggedTemplateLiteral = function(cooked, raw) {\n\tif (!raw) raw = cooked.slice(0);\n\treturn Object.freeze(Object.defineProperty(cooked, \"raw\", { value: Object.freeze(raw) }));\n};\n";
pub const TAGGED_TEMPLATE_RUNTIME_MIN = "var " ++ NAMES.TAGGED_TEMPLATE_MIN ++ "=function(cooked,raw){if(!raw)raw=cooked.slice(0);return Object.freeze(Object.defineProperty(cooked,\"raw\",{value:Object.freeze(raw)}))};";

/// __rest: object destructuring rest (ES2018). TypeScript __rest 호환.
/// exclude 배열에 없는 own 프로퍼티 + Symbol 프로퍼티 복사.
/// `e[]` in-place String 정규화: computed key 가 number/Symbol 일 수 있어 indexOf 비교 전에 String 화 (Symbol 제외).
/// transformer 가 매 호출마다 새 array literal 을 만드므로 (es2015_destructuring.buildRestCall) cache 충돌 없음.
pub const REST_RUNTIME =
    \\var __rest = function(s, e) {
    \\  var t = {};
    \\  for (var i = 0; i < e.length; i++) e[i] = typeof e[i] === "symbol" ? e[i] : String(e[i]);
    \\  for (var p in s) if (Object.prototype.hasOwnProperty.call(s, p) && e.indexOf(p) < 0) t[p] = s[p];
    \\  if (typeof Object.getOwnPropertySymbols === "function")
    \\    for (var i = 0, symbols = Object.getOwnPropertySymbols(s); i < symbols.length; i++)
    \\      if (e.indexOf(symbols[i]) < 0 && Object.prototype.propertyIsEnumerable.call(s, symbols[i]))
    \\        t[symbols[i]] = s[symbols[i]];
    \\  return t;
    \\};
    \\
;
pub const REST_RUNTIME_MIN = "var " ++ NAMES.REST_MIN ++ "=function(s,e){var t={};for(var i=0;i<e.length;i++)e[i]=typeof e[i]===\"symbol\"?e[i]:String(e[i]);for(var p in s)if(Object.prototype.hasOwnProperty.call(s,p)&&e.indexOf(p)<0)t[p]=s[p];if(typeof Object.getOwnPropertySymbols===\"function\")for(var i=0,symbols=Object.getOwnPropertySymbols(s);i<symbols.length;i++)if(e.indexOf(symbols[i])<0&&Object.prototype.propertyIsEnumerable.call(s,symbols[i]))t[symbols[i]]=s[symbols[i]];return t};";

// ============================================================
// Asset Loader
// ============================================================

/// __toBinary: base64 문자열 → Uint8Array 변환 (binary 로더용, rolldown 호환).
/// atob()로 디코딩 후 각 charCode를 Uint8Array에 복사.
pub const TO_BINARY_RUNTIME =
    \\var __toBinary = function(b64) {
    \\  var str = atob(b64), arr = new Uint8Array(str.length);
    \\  for (var i = 0; i < str.length; i++) arr[i] = str.charCodeAt(i);
    \\  return arr;
    \\};
    \\
;
pub const TO_BINARY_RUNTIME_MIN = "var " ++ NAMES.TO_BINARY_MIN ++ "=function(b64){var str=atob(b64),arr=new Uint8Array(str.length);for(var i=0;i<str.length;i++)arr[i]=str.charCodeAt(i);return arr};";

/// Emit the bundler's binary helper under the exact name selected for its
/// graph-level SymbolId. The helper has no self-references, so write the name
/// at the declaration site instead of rewriting a finished template.
pub fn appendToBinaryRuntimeNamed(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    minify: bool,
    local_name: []const u8,
) !void {
    try buf.appendSlice(allocator, "var ");
    try buf.appendSlice(allocator, local_name);
    if (minify) {
        try buf.appendSlice(allocator, "=function(b64){var str=atob(b64),arr=new Uint8Array(str.length);for(var i=0;i<str.length;i++)arr[i]=str.charCodeAt(i);return arr};");
    } else {
        try buf.appendSlice(allocator, " = function(b64) {\n");
        try buf.appendSlice(allocator, "  var str = atob(b64), arr = new Uint8Array(str.length);\n");
        try buf.appendSlice(allocator, "  for (var i = 0; i < str.length; i++) arr[i] = str.charCodeAt(i);\n");
        try buf.appendSlice(allocator, "  return arr;\n};\n");
    }
}

/// __name: 함수/클래스의 .name 프로퍼티를 보존 (esbuild --keep-names 호환).
/// minify로 식별자가 축약되어도 원래 이름을 .name에 설정.
// The standalone preamble shares a scope with user declarations. Obtain the
// intrinsic through an object literal so a source binding named Object cannot
// intercept it, and capture it before the module body executes. As with other
// runtime helpers, this assumes the builtin prototype has not been replaced
// before this module starts. The factory itself uses ES5 syntax.
/// `__name(fn, name[, prefix])`. A runtime computed key (#5527) may be a
/// symbol (SetFunctionName: "[description]") or a primitive; an object key is
/// left unnamed so its toString is not called a second time. The getter of a symbol's
/// description is found through the symbol keys of RegExp, since reading
/// `globalThis.Symbol` may run code. Old engines have no symbols, or no such getter.
pub const KEEP_NAMES_RUNTIME =
    \\var __name = (function(ObjectConstructor) {
    \\  var define = ObjectConstructor.defineProperty, prototype = ObjectConstructor.getPrototypeOf;
    \\  var symbols = ObjectConstructor.getOwnPropertySymbols;
    \\  symbols = prototype && symbols ? symbols(prototype(/./)) : [];
    \\  var describe = symbols.length ? ObjectConstructor.getOwnPropertyDescriptor(prototype(symbols[0]), "description") : null;
    \\  describe = describe && describe.get;
    \\  describe = describe && describe.call.bind(describe);
    \\  return function(target, value, prefix) {
    \\    if (typeof value === "symbol") {
    \\      value = describe ? describe(value) : value.description;
    \\      value = value === void 0 ? "" : "[" + value + "]";
    \\    } else if (value !== null && (typeof value === "object" || typeof value === "function")) return target;
    \\    return define(target, "name", { __proto__: null, value: prefix ? prefix + " " + value : "" + value, configurable: true });
    \\  };
    \\})({}.constructor);
    \\
;
pub const KEEP_NAMES_RUNTIME_MIN =
    "var " ++ NAMES.NAME_MIN ++ "=(function(O){var d=O.defineProperty,g=O.getPrototypeOf,s=O.getOwnPropertySymbols;s=g&&s?s(g(/./)):[];s=s.length?O.getOwnPropertyDescriptor(g(s[0]),\"description\"):null;s=s&&s.get;s=s&&s.call.bind(s);return function(t,v,p){if(typeof v==\"symbol\"){v=s?s(v):v.description;v=v===void 0?\"\":\"[\"+v+\"]\"}else if(v!==null&&(typeof v==\"object\"||typeof v==\"function\"))return t;return d(t,\"name\",{__proto__:null,value:p?p+\" \"+v:\"\"+v,configurable:true})}})(({}).constructor);";

/// A genuine ES5 setter stays non-constructible and has no own prototype.
/// Invoke the lowered source body without exposing its ordinary-function ABI.
pub const NATIVE_SETTER_RUNTIME =
    \\var __nativeSetter = (function(O) {
    \\  var create = O.create, define = O.defineProperty, desc = O.getOwnPropertyDescriptor;
    \\  var invoke = (function() {}).call.bind((function() {}).apply);
    \\  return function(target, arity) {
    \\    var setter = desc({ set value(v) { "use strict"; return invoke(target, this, arguments); } }, "value").set;
    \\    var lengthDescriptor = create(null);
    \\    lengthDescriptor.value = arity;
    \\    lengthDescriptor.configurable = true;
    \\    define(setter, "length", lengthDescriptor);
    \\    var nameDescriptor = create(null);
    \\    nameDescriptor.value = target.name;
    \\    nameDescriptor.configurable = true;
    \\    return define(setter, "name", nameDescriptor);
    \\  };
    \\})(({}).constructor);
    \\
;
pub const NATIVE_SETTER_RUNTIME_MIN = "var " ++ NAMES.NATIVE_SETTER_MIN ++ "=(function(O){var c=O.create,d=O.defineProperty,e=O.getOwnPropertyDescriptor,i=(function(){}).call.bind((function(){}).apply);return function(t,a){var f=e({set value(v){\"use strict\";return i(t,this,arguments)}},\"value\").set,l=c(null);l.value=a;l.configurable=true;d(f,\"length\",l);var n=c(null);n.value=t.name;n.configurable=true;return d(f,\"name\",n)}})(({}).constructor);";

/// Carry a converted computed key across its property's value evaluation so an
/// immediately created captured arrow can receive the name inferred by the
/// original object-literal property without introducing object spread syntax.
pub const NAMED_PROPERTY_RUNTIME =
    \\var __namedProperty = (function() {
    \\  var keys = [];
    \\  var pushKey = [].constructor.prototype.push.bind(keys);
    \\  var popKey = [].constructor.prototype.pop.bind(keys);
    \\  return function(begin, value) {
    \\    if (begin) {
    \\      pushKey(value);
    \\      return value;
    \\    }
    \\    var key = popKey();
    \\    __name(value, key);
    \\    return value;
    \\  };
    \\})();
    \\
;
pub const NAMED_PROPERTY_RUNTIME_MIN = "var " ++ NAMES.NAMED_PROPERTY_MIN ++ "=(function(){var k=[],p=[].constructor.prototype.push.bind(k),o=[].constructor.prototype.pop.bind(k);return function(b,v){if(b){p(v);return v}var n=o();" ++ NAMES.NAME_MIN ++ "(v,n);return v}})();";

/// The same as a module of its own, with `__name` inside.
pub const NAMED_PROPERTY_MODULE = withNameInside(NAMED_PROPERTY_RUNTIME, KEEP_NAMES_RUNTIME);
pub const NAMED_PROPERTY_MODULE_MIN = withNameInside(NAMED_PROPERTY_RUNTIME_MIN, KEEP_NAMES_RUNTIME_MIN);

fn withNameInside(comptime text: []const u8, comptime name: []const u8) []const u8 {
    const body = std.mem.indexOfScalar(u8, text, '{').? + 1;
    return text[0..body] ++ name ++ text[body..];
}

// ============================================================
// Private Method (ES2022 downlevel)
// ============================================================

/// __classPrivateMethodInit: WeakSet brand check + add (SWC 호환).
/// private method가 있는 class의 constructor에서 호출.
/// 이미 등록된 인스턴스면 TypeError (재초기화 방지).
pub const PRIVATE_METHOD_INIT_RUNTIME =
    \\var __classPrivateMethodInit = function(obj, privateSet) {
    \\  if (privateSet.has(obj)) throw new TypeError("Cannot initialize the same private elements twice on an object");
    \\  privateSet.add(obj);
    \\};
    \\
;
// MIN 변형은 진단 메시지 축약 (esbuild/terser 관행 — TypeError 타입·throw
// 조건 동일, message 텍스트는 비계약. dev 변형은 descriptive 유지).
pub const PRIVATE_METHOD_INIT_RUNTIME_MIN = "var " ++ NAMES.PRIVATE_METHOD_INIT_MIN ++ "=function(obj,privateSet){if(privateSet.has(obj))throw new TypeError(\"private re-init\");privateSet.add(obj)};";

/// __classPrivateMethodGet: brand check + private method 접근 (SWC 호환).
/// this.#method() 호출 시 brand check 후 함수 참조 반환.
pub const PRIVATE_METHOD_GET_RUNTIME =
    \\var __classPrivateMethodGet = function(receiver, privateSet, fn) {
    \\  if (!privateSet.has(receiver)) throw new TypeError("attempted to get private field on non-instance");
    \\  return fn;
    \\};
    \\
;
// #1751: trailing `;` — 뒤따르는 `var __xxx=...` 와 문법 구분 필수.
pub const PRIVATE_METHOD_GET_RUNTIME_MIN = "var " ++ NAMES.PRIVATE_METHOD_GET_MIN ++ "=function(receiver,privateSet,fn){if(!privateSet.has(receiver))throw new TypeError(\"private brand\");return fn};";

// ============================================================
// Static Private Field (ES2022 downlevel)
// ============================================================

/// __classCheckPrivateStaticAccess: receiver가 classConstructor와 동일한지 확인.
/// static private field 접근 시 brand check.
///
/// __classCheckPrivateStaticFieldDescriptor: descriptor가 정의되었는지 확인.
/// 선언 전 접근 방지 (TDZ).
///
/// __classStaticPrivateFieldSpecGet: static private field 읽기.
/// descriptor.kind가 accessor이면 getter 호출, data이면 descriptor.value 반환.
///
/// __classStaticPrivateFieldSpecSet: static private field 쓰기.
/// descriptor.kind가 accessor이면 setter 호출, writable data이면 value 대입.
pub const STATIC_PRIVATE_FIELD_RUNTIME =
    \\var __classCheckPrivateStaticAccess = function(receiver, classConstructor) {
    \\  if (receiver !== classConstructor)
    \\    throw new TypeError("Private static access of wrong provenance");
    \\};
    \\var __classCheckPrivateStaticFieldDescriptor = function(descriptor, action) {
    \\  if (descriptor === undefined)
    \\    throw new TypeError("attempted to " + action + " private static field before its declaration");
    \\};
    \\var __classStaticPrivateFieldSpecGet = function(receiver, classConstructor, descriptor) {
    \\  __classCheckPrivateStaticAccess(receiver, classConstructor);
    \\  __classCheckPrivateStaticFieldDescriptor(descriptor, "get");
    \\  if (descriptor.kind === 1) {
    \\    if (descriptor.get === void 0) throw new TypeError("Private static accessor has no getter");
    \\    return descriptor.get.call(receiver);
    \\  }
    \\  return descriptor.value;
    \\};
    \\var __classStaticPrivateFieldSpecSet = function(receiver, classConstructor, descriptor, value) {
    \\  __classCheckPrivateStaticAccess(receiver, classConstructor);
    \\  __classCheckPrivateStaticFieldDescriptor(descriptor, "set");
    \\  if (descriptor.kind === 1) {
    \\    if (descriptor.set === void 0) throw new TypeError("Private static accessor has no setter");
    \\    descriptor.set.call(receiver, value);
    \\  } else if (descriptor.writable) descriptor.value = value;
    \\  else throw new TypeError("Private static member is read-only");
    \\  return value;
    \\};
    \\
;
pub const STATIC_PRIVATE_FIELD_RUNTIME_MIN =
    "var " ++ NAMES.STATIC_PRIVATE_ACCESS_MIN ++ "=function(receiver,classConstructor){if(receiver!==classConstructor)throw new TypeError(\"private static\")};" ++
    "var " ++ NAMES.STATIC_PRIVATE_DESC_MIN ++ "=function(descriptor,action){if(descriptor===undefined)throw new TypeError(\"private static \"+action)};" ++
    "var " ++ NAMES.STATIC_PRIVATE_GET_MIN ++ "=function(receiver,classConstructor,descriptor){" ++
    NAMES.STATIC_PRIVATE_ACCESS_MIN ++ "(receiver,classConstructor);" ++
    NAMES.STATIC_PRIVATE_DESC_MIN ++ "(descriptor,\"get\");" ++
    "if(descriptor.kind===1){if(descriptor.get===void 0)throw new TypeError(\"private static getter\");return descriptor.get.call(receiver)}return descriptor.value};" ++
    "var " ++ NAMES.STATIC_PRIVATE_SET_MIN ++ "=function(receiver,classConstructor,descriptor,value){" ++
    NAMES.STATIC_PRIVATE_ACCESS_MIN ++ "(receiver,classConstructor);" ++
    NAMES.STATIC_PRIVATE_DESC_MIN ++ "(descriptor,\"set\");" ++
    "if(descriptor.kind===1){if(descriptor.set===void 0)throw new TypeError(\"private static setter\");descriptor.set.call(receiver,value)}else if(descriptor.writable)descriptor.value=value;else throw new TypeError(\"private static read-only\");return value};";

/// __classPrivateFieldSet: instance private field 쓰기 + 값 반환.
/// `wm.set(obj, value)` 는 WeakMap을 반환하므로 expression 값이 값 자체가 되도록 helper 사용.
/// 통합 spec: `this.#x = v` expression value === v, `this.#x += 5` === new value.
const PRIVATE_FIELD_SET_FACTORY =
    \\(function() {
    \\  var call=(function(){}).call, invoke=call.bind((function(){}).apply), has;
    \\  try { if(typeof WeakMap==="function")has=WeakMap.prototype.has; } catch(captureError) {}
    \\  return function(wm,obj,value) {
    \\    if(!invoke(has||wm.has,wm,[obj]))(void 0)();
    \\    wm.set(obj,value);
    \\    return value;
    \\  };
    \\})()
;
pub const PRIVATE_FIELD_SET_RUNTIME = "var __zntcClassPrivateFieldSet = " ++ PRIVATE_FIELD_SET_FACTORY ++ ";\n";
pub const PRIVATE_FIELD_SET_RUNTIME_MIN = "var " ++ NAMES.PRIVATE_FIELD_SET_MIN ++ "=" ++ PRIVATE_FIELD_SET_FACTORY ++ ";";

// ============================================================
// HMR (Dev Server)
// ============================================================

/// HMR 런타임: 모듈별 $RefreshReg$ save/restore + globalEvalWithSourceUrl 기반.
/// dev mode 번들 상단에 주입된다.
///
/// 구조:
///   __commonJS/__esm → __zntc_modules[id]에 자동 등록 (reset 기능 포함)
///   __zntc_make_hot(id) → import.meta.hot 호환 API (refresh, refreshUtils 포함)
///   __zntc_apply_update([{id, code}]) → globalEvalWithSourceUrl/eval + accept 콜백
///   __zntc_isReactRefreshBoundary(exports) → 모든 export가 React 컴포넌트인지 확인
///   __zntc_enqueueUpdate() → 50ms debounce로 performReactRefresh 배칭
///   모듈별 $RefreshReg$/$RefreshSig$ save/restore (emitter에서 주입)
pub const HMR_RUNTIME =
    \\// issue #3869 — Proxy wrap. CSS module (.module.zntc.css) side-effect
    \\// import 가 transpile 시 .fn() 호출로 변환되나 bundler 가 CSS module
    \\// 의 __esm wrap entry 등록 안 함 → undefined.fn() TypeError → script 중단.
    \\// /code-review max #2/#6: noop fallback 을 .css key 만 한정 — JS module
    \\// 의 missing entry 는 undefined 유지하여 기존 fallthrough 동작 (HMR update
    \\// 의 silent loss / dev 의 noisy TypeError 진단 가시성) 보존.
    \\var __zntc_g = typeof globalThis !== "undefined" ? globalThis : typeof global !== "undefined" ? global : typeof window !== "undefined" ? window : this;
    \\var __zntc_modules = __zntc_g.__zntc_modules || (__zntc_g.__zntc_modules = typeof Proxy !== "undefined"
    \\  ? new Proxy({}, { get: function(t, k) {
    \\      if (Object.prototype.hasOwnProperty.call(t, k)) return t[k];
    \\      if (typeof k === "string" && k.length >= 4 && k.slice(-4) === ".css") {
    \\        return { fn: function() {}, exports: {} };
    \\      }
    \\      return undefined;
    \\    } })
    \\  : {});
    \\var __zntc_hot_cbs = {};
    \\var __zntc_hot_data = {};
    \\function __zntc_schedule(fn) {
    \\  if (typeof setTimeout === "function") setTimeout(fn, 0);
    \\  else fn();
    \\}
    \\var __zntc_reload = function(reason) {
    \\  __zntc_schedule(function() {
    \\    var why = reason || "ZNTC HMR fallback";
    \\    if (typeof require === "function") {
    \\      try {
    \\        var rn = require("react-native");
    \\        if (rn && rn.DevSettings && typeof rn.DevSettings.reload === "function") {
    \\          rn.DevSettings.reload(why);
    \\          return;
    \\        }
    \\      } catch (_e) {}
    \\    }
    \\    if (typeof location !== "undefined" && location && typeof location.reload === "function") {
    \\      location.reload();
    \\      return;
    \\    }
    \\    if (__zntc_g.nativeModuleProxy && __zntc_g.nativeModuleProxy.DevSettings) {
    \\      var ds = __zntc_g.nativeModuleProxy.DevSettings;
    \\      if (typeof ds.reloadWithReason === "function") ds.reloadWithReason(why);
    \\      else if (typeof ds.reload === "function") ds.reload();
    \\    }
    \\  });
    \\};
    \\// react-refresh/runtime resolve: 번들 모듈 레지스트리(__zntc_modules[__zntc_refresh_id])
    \\// 를 우선 사용 — RN(Hermes)엔 전역 require 가 없어 setUpReactRefresh 가 require 한 것과
    \\// 동일 인스턴스를 공유해야 한다. 전역 require() 는 브라우저/fallback 경로.
    \\function __zntc_resolveRefresh() {
    \\  if (__zntc_g.__ReactRefresh) return __zntc_g.__ReactRefresh;
    \\  var __rid = __zntc_g.__zntc_refresh_id;
    \\  if (__rid && __zntc_g.__zntc_modules) {
    \\    try {
    \\      var __e = __zntc_g.__zntc_modules[__rid];
    \\      if (__e) {
    \\        var __fr = __e.fn ? __e.fn() : null;   // cjs: module.exports 반환
    \\        var __re = __e.exports || __fr;        // esm: exports 객체
    \\        if (__re && __re.injectIntoGlobalHook) { __zntc_g.__ReactRefresh = __re; __zntc_g.__REACT_REFRESH_RUNTIME__ = __re; __re.injectIntoGlobalHook(__zntc_g); return __re; }
    \\      }
    \\    } catch(_e) {}
    \\  }
    \\  try { var r = require("react-refresh/runtime"); __zntc_g.__ReactRefresh = r; __zntc_g.__REACT_REFRESH_RUNTIME__ = r; return r; } catch(e) {}
    \\  return null;
    \\}
    \\// isReactRefreshBoundary: 모든 export가 React 컴포넌트면 true.
    \\// mixed export 모듈은 HMR 대상에서 제외 → full reload.
    \\function __zntc_isReactRefreshBoundary(moduleExports) {
    \\  var rt = __zntc_g.__ReactRefresh || __zntc_resolveRefresh();
    \\  if (!rt) return false;
    \\  if (rt.isLikelyComponentType(moduleExports)) return true;
    \\  if (moduleExports == null || typeof moduleExports !== "object") return false;
    \\  var hasExports = false;
    \\  for (var key in moduleExports) {
    \\    if (key === "__esModule") continue;
    \\    hasExports = true;
    \\    if (!rt.isLikelyComponentType(moduleExports[key])) return false;
    \\  }
    \\  return hasExports;
    \\}
    \\// enqueueUpdate: 50ms debounce로 performReactRefresh 배칭.
    \\// 여러 모듈 업데이트를 한 번의 React refresh 사이클로 처리.
    \\var __zntc_refreshTimer;
    \\function __zntc_enqueueUpdate() {
    \\  if (__zntc_refreshTimer != null) return;
    \\  __zntc_refreshTimer = setTimeout(function() {
    \\    __zntc_refreshTimer = null;
    \\    var rt = __zntc_g.__ReactRefresh || __zntc_resolveRefresh();
    \\    if (rt) rt.performReactRefresh();
    \\  }, 50);
    \\}
    \\// ids: what the module calls its imports -> their module IDs.
    \\function __zntc_make_hot(id, ids) {
    \\  if (!__zntc_hot_cbs[id]) __zntc_hot_cbs[id] = {};
    \\  return {
    \\    get data() { return __zntc_hot_data[id]; },
    \\    accept: function(deps, cb) {
    \\      var cbs = __zntc_hot_cbs[id];
    \\      if (typeof deps === "string" || Array.isArray(deps)) {
    \\        (cbs.deps || (cbs.deps = [])).push({
    \\          ids: [].concat(deps).map(function(name) { return ids && ids[name] || name; }),
    \\          one: typeof deps === "string",
    \\          cb: cb
    \\        });
    \\        return;
    \\      }
    \\      cbs.accept = typeof deps === "function" ? deps : cb || true;
    \\    },
    \\    dispose: function(cb) { __zntc_hot_cbs[id].dispose = cb; },
    \\    prune: function(cb) { __zntc_hot_cbs[id].prune = cb; },
    \\    invalidate: function() { __zntc_reload(); },
    \\    get refresh() { return __zntc_g.__ReactRefresh || __zntc_resolveRefresh(); },
    \\    refreshUtils: {
    \\      isReactRefreshBoundary: __zntc_isReactRefreshBoundary,
    \\      enqueueUpdate: __zntc_enqueueUpdate
    \\    }
    \\  };
    \\}
    \\// __commonJS/__esm HMR 래핑: 모듈을 __zntc_modules에 자동 등록.
    \\// 기존 __commonJS/__esm을 래핑하여 reset 기능 추가.
    \\var __zntc_orig_commonJS = typeof __zntc_hmr_commonjs_factory__ !== "undefined" ? __zntc_hmr_commonjs_factory__ : null;
    \\var __zntc_orig_esm = typeof __zntc_hmr_esm_factory__ !== "undefined" ? __zntc_hmr_esm_factory__ : null;
    \\// 한 번이라도 실행된 모듈과, 갱신이 알려 준 "누가 이 모듈을 import 하는가".
    \\__zntc_make_hot.ran = {};
    \\__zntc_make_hot.importers = {};
    \\// 모듈이 들어 있던 스크립트의 주소. 따로 평가되는 갱신 코드는 그 스크립트의 변수를 볼 수 없다.
    \\__zntc_make_hot.urls = {};
    \\// 이름이 실행 중에 생기는 모듈도 있다(CommonJS 를 export * 할 때). 다시 실행하기 전에 그런 이름을 지운다.
    \\__zntc_make_hot.track = function(id, factory, exportsObj) {
    \\  var script = __zntc_g.document && __zntc_g.document.currentScript;
    \\  if (script && script.src) __zntc_make_hot.urls[id] = script.src;
    \\  var run = factory[id], known = exportsObj && Object.getOwnPropertyNames(exportsObj);
    \\  function show() { __zntc_make_hot.show(id); }
    \\  factory[id] = function() {
    \\    __zntc_make_hot.ran[id] = true;
    \\    if (!known) return run.apply(this, arguments);
    \\    Object.getOwnPropertyNames(exportsObj).forEach(function(name) { if (known.indexOf(name) < 0) delete exportsObj[name]; });
    \\    var result = run.apply(this, arguments);
    \\    show();
    \\    if (result && typeof result.then === "function") result.then(show, show);
    \\    return result;
    \\  };
    \\};
    \\// 이미 실행된 코드는 처음 만든 exports 객체에서 읽는다. 그래서 그 객체가 계속 이 모듈의 exports 이고,
    \\// 가장 새 코드가 만든 객체(made)가 내보내는 것을 보여 준다.
    \\__zntc_make_hot.show = function(id) {
    \\  var entry = __zntc_modules[id], first = entry && entry.exports, made = entry && entry.made;
    \\  if (!made || first === made) return;
    \\  Object.getOwnPropertyNames(first).forEach(function(name) { if (!Object.prototype.hasOwnProperty.call(made, name)) delete first[name]; });
    \\  Object.getOwnPropertyNames(made).forEach(function(name) {
    \\    Object.defineProperty(first, name, {
    \\      enumerable: Object.prototype.propertyIsEnumerable.call(made, name), configurable: true, get: function() { return made[name]; }
    \\    });
    \\  });
    \\};
    \\// 갱신을 적용하는 동안에는 새 코드를 쓸지 정할 때까지 등록을 미룬다.
    \\__zntc_make_hot.register = function(run) {
    \\  if (__zntc_make_hot.pending) __zntc_make_hot.pending.push(run); else run();
    \\};
    \\// 다른 모듈의 등록을 읽는 일은 그 갱신의 모듈이 모두 등록된 뒤에 한다. 새 모듈도 있기 때문이다.
    \\__zntc_make_hot.link = function(run) {
    \\  if (__zntc_make_hot.links) __zntc_make_hot.links.push(run); else run();
    \\};
    \\// 한 파일로 된 번들에서는 모듈마다 함수가 하나씩 있다. 모듈은 자기가 쓰는 exports 객체를 번호로 받는다.
    \\__zntc_make_hot.objects = [];
    \\__zntc_make_hot.scope = function(numbers, run) {
    \\  run.apply(null, numbers.map(function(n) { return __zntc_make_hot.objects[n] || (__zntc_make_hot.objects[n] = {}); }));
    \\};
    \\// 번들의 코드는 모듈을 번호로 부른다: ids[번호] 가 모듈의 ID 다. 번호는 그 번들에서만 통하므로
    \\// 갱신하는 코드는 자기 표를 가지고 온다. 함수는 부를 때마다 찾는다. 갱신이 바꾸기 때문이다.
    \\__zntc_make_hot.ids = [];
    \\__zntc_make_hot.number = function(number, id) {
    \\  if (number && !__zntc_make_hot.pending) __zntc_make_hot.ids[number] = id;
    \\};
    \\__zntc_make_hot.guard = function(fn) { return fn(); };
    \\__zntc_make_hot.fn = function(ids) { return function(number) { return __zntc_modules[ids[number]].fn; }; };
    \\__zntc_make_hot.run = function(fn) { return function(number) { return __zntc_make_hot.guard(fn(number)); }; };
    \\var __zntc_fn = __zntc_make_hot.fn(__zntc_make_hot.ids);
    \\var __zntc_run = __zntc_make_hot.run(__zntc_fn);
    \\if (__zntc_orig_commonJS) __zntc_hmr_commonjs_factory__ = function(cb, number) {
    \\  var id = Object.keys(cb)[0];
    \\  __zntc_make_hot.number(number, id);
    \\  __zntc_make_hot.track(id, cb);
    \\  var fn = __zntc_orig_commonJS(cb);
    \\  __zntc_make_hot.register(function() {
    \\    __zntc_modules[id] = { type: "cjs", fn: fn, reset: function() {
    \\      fn = __zntc_orig_commonJS(cb);
    \\      __zntc_modules[id].fn = fn;
    \\    }};
    \\  });
    \\  return fn;
    \\};
    \\if (__zntc_orig_esm) __zntc_hmr_esm_factory__ = function(fn, number, exportsObj) {
    \\  var id = Object.keys(fn)[0];
    \\  __zntc_make_hot.number(number, id);
    \\  __zntc_make_hot.track(id, fn, exportsObj);
    \\  var init = __zntc_orig_esm(fn);
    \\  __zntc_make_hot.register(function() {
    \\    var old = __zntc_modules[id] && __zntc_modules[id].exports;
    \\    __zntc_modules[id] = { type: "esm", fn: init, exports: old && exportsObj ? old : exportsObj, made: exportsObj, reset: function() {
    \\      init = __zntc_orig_esm(fn);
    \\      __zntc_modules[id].fn = init;
    \\    }};
    \\    __zntc_make_hot.link(function() { __zntc_make_hot.show(id); });
    \\  });
    \\  return init;
    \\};
    \\// HMR 업데이트: globalEvalWithSourceUrl (RN) 또는 indirect eval (브라우저).
    \\// per-module IIFE에 런타임 헬퍼 로컬 alias가 포함되므로 파라미터 전달 불필요.
    \\function __zntc_apply_update(updates) {
    \\  // require() 는 ES 모듈마다 같은 객체를 준다. 갱신 뒤에는 이름이 달라질 수 있어서 새로 만든다.
    \\  if (typeof __toCommonJS !== "undefined") __toCommonJS.known = null;
    \\  var pending = __zntc_make_hot.pending = [], links = __zntc_make_hot.links = [], stale = {}, order = [], runs = [];
    \\  function fail(e) { console.error("[zntc] HMR update failed:", e); __zntc_reload(); }
    \\  // 바뀐 모듈에서 import 하는 쪽으로 올라가며 변경을 받을 모듈을 찾는다. 지나온 모듈은 다시
    \\  // 실행한다. 받는 모듈이 없는 길이 하나라도 있으면 그쪽에는 옛 값이 남으므로 false 다.
    \\  function climb(id) {
    \\    var cbs = __zntc_hot_cbs[id] || {}, importers = __zntc_make_hot.importers[id] || [];
    \\    if (stale[id] || !(__zntc_make_hot.ran[id] || cbs.accept)) return true;
    \\    stale[id] = true;
    \\    order.push(id);
    \\    if (cbs.accept) {
    \\      runs.push({ id: id, done: cbs.accept });
    \\      return true;
    \\    }
    \\    return importers.length > 0 && importers.every(function(importer) {
    \\      var deps = ((__zntc_hot_cbs[importer] || {}).deps || []).filter(function(dep) { return dep.ids.indexOf(id) >= 0; });
    \\      if (!deps.length) return climb(importer);
    \\      deps.forEach(function(dep) {
    \\        runs.push({ id: id, done: dep.cb && function(current) {
    \\          dep.cb(dep.one ? current : dep.ids.map(function(other) { return other === id ? current : void 0; }));
    \\        } });
    \\      });
    \\      return true;
    \\    });
    \\  }
    \\  // 주소를 적어 두지 않은 ES 모듈 번들이다. 다시 읽은 번들에는 주소가 있다.
    \\  if (__zntc_g.__zntc_url === null && updates.some(function(update) { return update.code.indexOf(".__zntc_url") >= 0; })) { __zntc_make_hot.pending = __zntc_make_hot.links = null; __zntc_reload(); return; }
    \\  try {
    \\    // 여기서는 모듈의 본문이 실행되지 않는다.
    \\    updates.forEach(function(update) {
    \\      var evalFn = __zntc_g.globalEvalWithSourceUrl;
    \\      if (evalFn) evalFn(update.code, "hmr-update:" + update.id);
    \\      else (0, eval)(update.code);
    \\    });
    \\    __zntc_make_hot.pending = null;
    \\    var taken = updates.every(function(update) { return climb(update.id); });
    \\    // 서로 import 하기만 하는 모듈들 위에는 받을 모듈이 없다.
    \\    if (!taken || (order.length && !runs.length)) { __zntc_make_hot.links = null; __zntc_reload(); return; }
    \\    order.forEach(function(id) {
    \\      var dispose = (__zntc_hot_cbs[id] || {}).dispose;
    \\      // 다시 실행되면서 새로 등록한다.
    \\      __zntc_hot_cbs[id] = {};
    \\      if (dispose) dispose(__zntc_hot_data[id] = {});
    \\    });
    \\    pending.forEach(function(register) { register(); });
    \\    __zntc_make_hot.links = null;
    \\    links.forEach(function(link) { link(); });
    \\    order.forEach(function(id) {
    \\      var entry = __zntc_modules[id];
    \\      if (entry && entry.reset) entry.reset();
    \\    });
    \\    runs.forEach(function(run) {
    \\      var entry = __zntc_modules[run.id], ran = entry.fn();
    \\      function done() { if (typeof run.done === "function") run.done(entry.exports || ran || {}); }
    \\      if (entry.type === "esm" && ran && typeof ran.then === "function") ran.then(done).catch(fail);
    \\      else done();
    \\    });
    \\  } catch(e) { __zntc_make_hot.pending = __zntc_make_hot.links = null; fail(e); }
    \\}
    \\// 글로벌 $RefreshReg$/$RefreshSig$ + HMR API + 런타임 헬퍼 전역 노출.
    \\// Metro 와 동등하게 IIFE 안 function scope 에서 globalThis assignment 수행.
    \\// top-level 의 `globalThis.X = ...` 구문은 Hermes 가 (특히 iOS 26+) spec global
    \\// (`Location`, `TextEncoderStream` 등) placeholder lazy registration 을 trigger
    \\// 할 수 있으므로 IIFE 로 scope 격리. Metro bundle 의 `(function(global){ ...
    \\// global.__r = metroRequire; ... })(globalThis)` 패턴과 동등.
    \\(function(g) {
    \\  'use strict';
    \\  g.$RefreshReg$ = function() {};
    \\  g.$RefreshSig$ = function() { return function(type) { return type; }; };
    \\  g.__zntc_apply_update = __zntc_apply_update;
    \\  // import.meta.url 이 없는 클래식 스크립트와 따로 평가되는 갱신 코드가 쓰는 주소.
    \\  var doc = g.document;
    \\  g.__zntc_url = (doc && ((doc.currentScript && doc.currentScript.src) || doc.baseURI)) || (g.location && g.location.href) || "";
    \\  g.__zntc_reload = __zntc_reload;
    \\  g.__zntc_make_hot = __zntc_make_hot;
    \\  g.__zntc_modules = __zntc_modules;
    \\  g.__zntc_resolveRefresh = __zntc_resolveRefresh;
    \\  g.__zntc_isReactRefreshBoundary = __zntc_isReactRefreshBoundary;
    \\  g.__zntc_enqueueUpdate = __zntc_enqueueUpdate;
    \\  if (typeof __zntc_hmr_esm_factory__ !== "undefined") g.__esm = __zntc_hmr_esm_factory__;
    \\  if (typeof __export !== "undefined") g.__export = __export;
    \\  if (typeof __zntc_hmr_commonjs_factory__ !== "undefined") g.__commonJS = __zntc_hmr_commonjs_factory__;
    \\  if (typeof __defProp !== "undefined") g.__defProp = __defProp;
    \\  if (typeof __toESM !== "undefined") g.__toESM = __toESM;
    \\  if (typeof __toCommonJS !== "undefined") g.__toCommonJS = __toCommonJS;
    \\  if (typeof __copyProps !== "undefined") g.__copyProps = __copyProps;
    \\})(__zntc_g);
    \\
;

/// HMR_CHUNK_REGISTER (RFC_LAZY_DEV_MODULE_HMR PR-2): dev_split 의 **비-entry 청크**
/// (shared/dynamic)가 자기 모듈을 글로벌 `__zntc_modules` 에 등록하게 하는 최소 prelude.
/// = 글로벌 `__zntc_modules`(멱등 `||`) + `__commonJS`/`__esm` wrap(청크-로컬 factory 를
/// 재할당해 등록). entry 청크/단일번들은 `HMR_RUNTIME`(register+core 전부)을 쓰므로 이건
/// 비-entry 전용. ⚠️ 글로벌 `__zntc_modules`(`__zntc_g.__zntc_modules || (...)`) + wrap
/// 로직은 **3곳에 미러**다: `HMR_RUNTIME`, `HMR_RUNTIME_MIN`, 그리고 여기. 한 곳을
/// 바꾸면 셋 다 동반 수정(특히 글로벌-백킹 `||` 패턴이 한 곳이라도 빠지면 minify
/// 경로에서 entry/비-entry 레지스트리가 갈려 cross-chunk lookup 이 깨진다).
/// 후속 cleanup = 공통 wrap 상수(HMR_REGISTRY_CORE) 추출 후 세 곳이 compose.
/// ⚠️ minify + dev 는 아직 지원 경로가 아니다: 압축 CJS/ESM wrapper 는 모듈 ID keyed object
/// 대신 익명 callback 을 쓰므로 HMR registry 가 ID 를 얻지 못한다. 템플릿 별칭 정합은
/// 유지하지만, 이것만으로 dev minification 의 등록 모델까지 지원되는 것은 아니다.
/// 청크 factory 안에서 `var __esm`(emitChunkRuntimeHelpers 가 정의) **뒤**에 주입돼야
/// orig 를 캡처해 재래핑. 글로벌이라 청크 평가 순서 무관.
pub const HMR_CHUNK_REGISTER =
    \\var __zntc_g = typeof globalThis !== "undefined" ? globalThis : typeof global !== "undefined" ? global : typeof window !== "undefined" ? window : this;
    \\var __zntc_modules = __zntc_g.__zntc_modules || (__zntc_g.__zntc_modules = typeof Proxy !== "undefined"
    \\  ? new Proxy({}, { get: function(t, k) {
    \\      if (Object.prototype.hasOwnProperty.call(t, k)) return t[k];
    \\      if (typeof k === "string" && k.length >= 4 && k.slice(-4) === ".css") {
    \\        return { fn: function() {}, exports: {} };
    \\      }
    \\      return undefined;
    \\    } })
    \\  : {});
    \\var __zntc_orig_commonJS = typeof __zntc_hmr_commonjs_factory__ !== "undefined" ? __zntc_hmr_commonjs_factory__ : null;
    \\var __zntc_orig_esm = typeof __zntc_hmr_esm_factory__ !== "undefined" ? __zntc_hmr_esm_factory__ : null;
    \\if (__zntc_orig_commonJS) __zntc_hmr_commonjs_factory__ = function(cb, mod) {
    \\  var id = Object.keys(cb)[0];
    \\  if (__zntc_g.__zntc_make_hot) __zntc_g.__zntc_make_hot.track(id, cb);
    \\  var fn = __zntc_orig_commonJS(cb, mod);
    \\  __zntc_modules[id] = { type: "cjs", fn: fn, reset: function() {
    \\    fn = __zntc_orig_commonJS(cb);
    \\    __zntc_modules[id].fn = fn;
    \\  }};
    \\  return fn;
    \\};
    \\if (__zntc_orig_esm) __zntc_hmr_esm_factory__ = function(fn, res, exportsObj) {
    \\  var id = Object.keys(fn)[0];
    \\  if (__zntc_g.__zntc_make_hot) __zntc_g.__zntc_make_hot.track(id, fn, exportsObj);
    \\  var init = __zntc_orig_esm(fn, res);
    \\  var old = __zntc_modules[id] && __zntc_modules[id].exports;
    \\  __zntc_modules[id] = { type: "esm", fn: init, exports: old && exportsObj ? old : exportsObj, made: exportsObj, reset: function() {
    \\    init = __zntc_orig_esm(fn);
    \\    __zntc_modules[id].fn = init;
    \\  }};
    \\  if (__zntc_g.__zntc_make_hot) __zntc_g.__zntc_make_hot.show(id);
    \\  return init;
    \\};
    \\
;

pub const HMR_RUNTIME_MIN =
    \\var __zntc_g=typeof globalThis!=="undefined"?globalThis:typeof global!=="undefined"?global:typeof window!=="undefined"?window:this,__zntc_modules=__zntc_g.__zntc_modules||(__zntc_g.__zntc_modules=typeof Proxy!=="undefined"?new Proxy({},{get:function(t,k){if(Object.prototype.hasOwnProperty.call(t,k))return t[k];if(typeof k==="string"&&k.length>=4&&k.slice(-4)===".css")return{fn:function(){},exports:{}};return undefined}}):{}),__zntc_hot_cbs={},__zntc_hot_data={};function __zntc_schedule(f){typeof setTimeout=="function"?setTimeout(f,0):f()}var __zntc_reload=function(reason){__zntc_schedule(function(){var why=reason||"ZNTC HMR fallback";if(typeof require=="function")try{var rn=require("react-native");if(rn&&rn.DevSettings&&typeof rn.DevSettings.reload=="function"){rn.DevSettings.reload(why);return}}catch(_e){}if(typeof location!="undefined"&&location&&typeof location.reload=="function"){location.reload();return}if(__zntc_g.nativeModuleProxy&&__zntc_g.nativeModuleProxy.DevSettings){var ds=__zntc_g.nativeModuleProxy.DevSettings;if(typeof ds.reloadWithReason=="function")ds.reloadWithReason(why);else if(typeof ds.reload=="function")ds.reload()}})};function __zntc_resolveRefresh(){if(__zntc_g.__ReactRefresh)return __zntc_g.__ReactRefresh;var __rid=__zntc_g.__zntc_refresh_id;if(__rid&&__zntc_g.__zntc_modules){try{var __e=__zntc_g.__zntc_modules[__rid];if(__e){var __fr=__e.fn?__e.fn():null;var __re=__e.exports||__fr;if(__re&&__re.injectIntoGlobalHook){__zntc_g.__ReactRefresh=__re;__zntc_g.__REACT_REFRESH_RUNTIME__=__re;__re.injectIntoGlobalHook(__zntc_g);return __re}}}catch(_e){}}try{var r=require("react-refresh/runtime");__zntc_g.__ReactRefresh=r;__zntc_g.__REACT_REFRESH_RUNTIME__=r;return r}catch(e){}return null}function __zntc_isReactRefreshBoundary(m){var rt=__zntc_g.__ReactRefresh||__zntc_resolveRefresh();if(!rt)return false;if(rt.isLikelyComponentType(m))return true;if(m==null||typeof m!="object")return false;var h=false;for(var k in m){if(k==="__esModule")continue;h=true;if(!rt.isLikelyComponentType(m[k]))return false}return h}var __zntc_refreshTimer;function __zntc_enqueueUpdate(){if(__zntc_refreshTimer!=null)return;__zntc_refreshTimer=setTimeout(function(){__zntc_refreshTimer=null;var rt=__zntc_g.__ReactRefresh||__zntc_resolveRefresh();if(rt)rt.performReactRefresh()},50)}function __zntc_make_hot(id,ids){if(!__zntc_hot_cbs[id])__zntc_hot_cbs[id]={};return{get data(){return __zntc_hot_data[id]},accept:function(d,c){var h=__zntc_hot_cbs[id];if(typeof d==="string"||Array.isArray(d)){(h.deps||(h.deps=[])).push({ids:[].concat(d).map(function(n){return ids&&ids[n]||n}),one:typeof d==="string",cb:c});return}h.accept=typeof d==="function"?d:c||true},dispose:function(c){__zntc_hot_cbs[id].dispose=c},prune:function(c){__zntc_hot_cbs[id].prune=c},invalidate:function(){__zntc_reload()},get refresh(){return __zntc_g.__ReactRefresh||__zntc_resolveRefresh()},refreshUtils:{isReactRefreshBoundary:__zntc_isReactRefreshBoundary,enqueueUpdate:__zntc_enqueueUpdate}}}var __zntc_oc=typeof __zntc_hmr_commonjs_factory__!="undefined"?__zntc_hmr_commonjs_factory__:null,__zntc_oe=typeof __zntc_hmr_esm_factory__!="undefined"?__zntc_hmr_esm_factory__:null;__zntc_make_hot.ran={};__zntc_make_hot.importers={};__zntc_make_hot.urls={};__zntc_make_hot.track=function(id,f,eo){var c=__zntc_g.document&&__zntc_g.document.currentScript;if(c&&c.src)__zntc_make_hot.urls[id]=c.src;var r=f[id],k=eo&&Object.getOwnPropertyNames(eo);function s(){__zntc_make_hot.show(id)}f[id]=function(){__zntc_make_hot.ran[id]=true;if(!k)return r.apply(this,arguments);Object.getOwnPropertyNames(eo).forEach(function(n){if(k.indexOf(n)<0)delete eo[n]});var x=r.apply(this,arguments);s();if(x&&typeof x.then==="function")x.then(s,s);return x}};__zntc_make_hot.show=function(id){var e=__zntc_modules[id],o=e&&e.exports,m=e&&e.made;if(!m||o===m)return;Object.getOwnPropertyNames(o).forEach(function(n){if(!Object.prototype.hasOwnProperty.call(m,n))delete o[n]});Object.getOwnPropertyNames(m).forEach(function(n){Object.defineProperty(o,n,{enumerable:Object.prototype.propertyIsEnumerable.call(m,n),configurable:true,get:function(){return m[n]}})})};__zntc_make_hot.register=function(r){if(__zntc_make_hot.pending)__zntc_make_hot.pending.push(r);else r()};__zntc_make_hot.link=function(r){if(__zntc_make_hot.links)__zntc_make_hot.links.push(r);else r()};__zntc_make_hot.objects=[];__zntc_make_hot.scope=function(l,r){r.apply(null,l.map(function(n){return __zntc_make_hot.objects[n]||(__zntc_make_hot.objects[n]={})}))};__zntc_make_hot.ids=[];__zntc_make_hot.number=function(n,id){if(n&&!__zntc_make_hot.pending)__zntc_make_hot.ids[n]=id};__zntc_make_hot.guard=function(f){return f()};__zntc_make_hot.fn=function(l){return function(n){return __zntc_modules[l[n]].fn}};__zntc_make_hot.run=function(f){return function(n){return __zntc_make_hot.guard(f(n))}};var __zntc_fn=__zntc_make_hot.fn(__zntc_make_hot.ids),__zntc_run=__zntc_make_hot.run(__zntc_fn);if(__zntc_oc)__zntc_hmr_commonjs_factory__=function(cb,num){var id=Object.keys(cb)[0];__zntc_make_hot.number(num,id);__zntc_make_hot.track(id,cb);var fn=__zntc_oc(cb);__zntc_make_hot.register(function(){__zntc_modules[id]={type:"cjs",fn:fn,reset:function(){fn=__zntc_oc(cb);__zntc_modules[id].fn=fn}}});return fn};if(__zntc_oe)__zntc_hmr_esm_factory__=function(fn,num,eo){var id=Object.keys(fn)[0];__zntc_make_hot.number(num,id);__zntc_make_hot.track(id,fn,eo);var init=__zntc_oe(fn);__zntc_make_hot.register(function(){var old=__zntc_modules[id]&&__zntc_modules[id].exports;__zntc_modules[id]={type:"esm",fn:init,exports:old&&eo?old:eo,made:eo,reset:function(){init=__zntc_oe(fn);__zntc_modules[id].fn=init}};__zntc_make_hot.link(function(){__zntc_make_hot.show(id)})});return init};function __zntc_apply_update(u){if(typeof __toCommonJS!=="undefined")__toCommonJS.known=null;var p=__zntc_make_hot.pending=[],l=__zntc_make_hot.links=[],s={},o=[],r=[];function f(e){console.error("[zntc] HMR update failed:",e);__zntc_reload()}function c(id){var h=__zntc_hot_cbs[id]||{},m=__zntc_make_hot.importers[id]||[];if(s[id]||!(__zntc_make_hot.ran[id]||h.accept))return true;s[id]=true;o.push(id);if(h.accept){r.push({id:id,done:h.accept});return true}return m.length>0&&m.every(function(i){var d=((__zntc_hot_cbs[i]||{}).deps||[]).filter(function(d){return d.ids.indexOf(id)>=0});if(!d.length)return c(i);d.forEach(function(d){r.push({id:id,done:d.cb&&function(x){d.cb(d.one?x:d.ids.map(function(o){return o===id?x:void 0}))}})});return true})}if(__zntc_g.__zntc_url===null&&u.some(function(x){return x.code.indexOf(".__zntc_url")>=0})){__zntc_make_hot.pending=__zntc_make_hot.links=null;__zntc_reload();return}try{u.forEach(function(x){var ev=__zntc_g.globalEvalWithSourceUrl;if(ev)ev(x.code,"hmr-update:"+x.id);else(0,eval)(x.code)});__zntc_make_hot.pending=null;if(!u.every(function(x){return c(x.id)})||o.length&&!r.length){__zntc_make_hot.links=null;__zntc_reload();return}o.forEach(function(id){var d=(__zntc_hot_cbs[id]||{}).dispose;__zntc_hot_cbs[id]={};if(d)d(__zntc_hot_data[id]={})});p.forEach(function(x){x()});__zntc_make_hot.links=null;l.forEach(function(x){x()});o.forEach(function(id){var e=__zntc_modules[id];if(e&&e.reset)e.reset()});r.forEach(function(x){var e=__zntc_modules[x.id],n=e.fn();function d(){if(typeof x.done==="function")x.done(e.exports||n||{})}if(e.type==="esm"&&n&&typeof n.then==="function")n.then(d).catch(f);else d()})}catch(e){__zntc_make_hot.pending=__zntc_make_hot.links=null;f(e)}}(function(g){"use strict";g.$RefreshReg$=function(){};g.$RefreshSig$=function(){return function(t){return t}};g.__zntc_apply_update=__zntc_apply_update;var d=g.document;g.__zntc_url=d&&(d.currentScript&&d.currentScript.src||d.baseURI)||g.location&&g.location.href||"";g.__zntc_reload=__zntc_reload;g.__zntc_make_hot=__zntc_make_hot;g.__zntc_modules=__zntc_modules;g.__zntc_resolveRefresh=__zntc_resolveRefresh;g.__zntc_isReactRefreshBoundary=__zntc_isReactRefreshBoundary;g.__zntc_enqueueUpdate=__zntc_enqueueUpdate;if(typeof __zntc_hmr_esm_factory__!="undefined")g.__esm=__zntc_hmr_esm_factory__;if(typeof __export!="undefined")g.__export=__export;if(typeof __zntc_hmr_commonjs_factory__!="undefined")g.__commonJS=__zntc_hmr_commonjs_factory__;if(typeof __defProp!="undefined")g.__defProp=__defProp;if(typeof __toESM!="undefined")g.__toESM=__toESM;if(typeof __toCommonJS!="undefined")g.__toCommonJS=__toCommonJS;if(typeof __copyProps!="undefined")g.__copyProps=__copyProps})(__zntc_g)
;

/// HMR 런타임의 줄 수 (소스맵 오프셋 계산용, comptime)
pub const HMR_RUNTIME_LINES = blk: {
    @setEvalBranchQuota(10000);
    break :blk @as(u32, std.mem.count(u8, HMR_RUNTIME, "\n"));
};

/// React Refresh 스텁: HMR 런타임 없이도 $RefreshReg$/$RefreshSig$ ReferenceError 방지.
/// dev mode + react_refresh에서 번들 prologue에 주입.
pub const REFRESH_STUB =
    "var $RefreshReg$ = function() {};\n" ++
    "var $RefreshSig$ = function() { return function(type) { return type; }; };\n";

/// `entry_error_guard` 활성 시 prologue 에 주입. `__zntc_guarded(fn)` helper —
/// 각 module init 호출 site (entry trigger / linker preamble / re-export / side-effect
/// init) 가 통과. Metro 의 `metro-runtime/src/polyfills/require.js` `guardedLoadModule`
/// 과 같은 의미를 유지한다:
///
/// - outermost 호출이고 `global.ErrorUtils` 가 있으면 try/catch 후
///   `ErrorUtils.reportFatalError(e)` 로 전달한다.
/// - 이미 guard 안이거나 `ErrorUtils` 가 없으면 unguarded 로 실행해 예외를 그대로
///   다시 던진다.
///
/// RN 초기화 중 `InitializeCore` 이전 예외를 silent swallow 하면 `setUpXHR` /
/// `setUpBatchedBridge` 가 건너뛰어 `AbortController`, `HMRClient`, `RCTDeviceEventEmitter`
/// 가 등록되지 않고, 후속 `AppRegistry.registerComponent` 미호출처럼 보이는 2차 오류로
/// 번진다. 따라서 Metro 와 동일하게 ErrorUtils 미설치 구간에서는 반드시 throw 를 보존한다.
///
/// 별도 `console.error` setter intercept (`emitConsoleErrorIntercept`) 는 RN preset 자동
/// 활성 안 함 — `silent_console_error_patterns` 옵션이 비어있으면 emit X. trigger 가
/// expo winter polyfill (TextEncoderStream/TextDecoderStream/Location) ↔ iOS native
/// immutable 충돌처럼 specific 환경에서만 발생하므로, consumer (bungae 등) 가 환경 감지
/// 후 패턴 주입. vanilla RN CLI 빌드는 dead code 0.
pub const GUARDED_RUNTIME =
    \\var __zntc_in_guard = false;
    \\var __zntc_guard_global = typeof global !== "undefined" ? global :
    \\  typeof globalThis !== "undefined" ? globalThis :
    \\  typeof self !== "undefined" ? self :
    \\  typeof window !== "undefined" ? window : void 0;
    \\function __zntc_guarded(fn) {
    \\  if (!__zntc_in_guard && __zntc_guard_global && __zntc_guard_global.ErrorUtils) {
    \\    __zntc_in_guard = true;
    \\    var returnValue;
    \\    try {
    \\      returnValue = fn();
    \\    } catch (e) {
    \\      __zntc_guard_global.ErrorUtils.reportFatalError(e);
    \\    }
    \\    __zntc_in_guard = false;
    \\    return returnValue;
    \\  }
    \\  return fn();
    \\}
    \\
;

pub const GUARDED_RUNTIME_MIN =
    "var $zi=false,$zgG=typeof global!==\"undefined\"?global:typeof globalThis!==\"undefined\"?globalThis:typeof self!==\"undefined\"?self:typeof window!==\"undefined\"?window:void 0;function $zg(fn){if(!$zi&&$zgG&&$zgG.ErrorUtils){$zi=true;var r;try{r=fn()}catch(e){$zgG.ErrorUtils.reportFatalError(e)}$zi=false;return r}return fn()}\n";

/// `silent_console_error_patterns` 가 비어있지 않을 때 prologue 에 주입.
/// `Object.defineProperty(console, "error", { set })` setter intercept — RN
/// `setUpDeveloperTools` 가 console.error 를 LogBox/ExceptionsManager 로 wrap 하지만
/// 우리 setter 가 그 위에 한 번 더 wrap 을 덧씌워 영구 outermost 필터 유지.
///
/// 현재 알려진 trigger:
/// - expo `installGlobal.ts:96` — winter polyfill (TextEncoderStream/TextDecoderStream/
///   Location) 이 iOS native immutable global 위에 redefine 시도 → console.error (throw 안 함)
/// - vanilla RN `Libraries/Utilities/PolyfillFunctions.js:41` — 동일 메시지 형식이지만
///   RN core 가 polyfill 하는 globals (Promise/setTimeout/URL 등) 가 iOS native immutable
///   대상과 안 겹쳐 실측에선 trigger 안 됨. 미래 OS 가 RN core polyfill 영역도 immutable 로
///   깔면 그때 trigger 가능.
///
/// 패턴은 사용자가 RegExp source string 으로 주입. ZNTC 는 expo 모름.
pub fn emitConsoleErrorInterceptInto(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    patterns: []const []const u8,
    minify: bool,
) !void {
    if (patterns.len == 0) return;
    if (minify) {
        try buf.appendSlice(allocator, "(function(){if(typeof console===\"undefined\"||typeof console.error!==\"function\")return;var I=[");
        for (patterns, 0..) |p, i| {
            if (i > 0) try buf.append(allocator, ',');
            try buf.append(allocator, '/');
            try buf.appendSlice(allocator, p);
            try buf.append(allocator, '/');
        }
        try buf.appendSlice(allocator, "];function w(fn){return function(){var f=arguments[0];if(typeof f===\"string\"){for(var i=0;i<I.length;i++){if(I[i].test(f))return}}return fn.apply(this,arguments)}}var c=w(console.error);try{Object.defineProperty(console,\"error\",{configurable:true,get:function(){return c},set:function(fn){c=w(fn)}})}catch(e){}})();\n");
        return;
    }
    try buf.appendSlice(allocator,
        \\(function() {
        \\  if (typeof console === "undefined" || typeof console.error !== "function") return;
        \\  var IGNORE = [
    );
    try buf.append(allocator, '\n');
    for (patterns, 0..) |p, i| {
        try buf.appendSlice(allocator, "    /");
        try buf.appendSlice(allocator, p);
        try buf.append(allocator, '/');
        if (i + 1 < patterns.len) try buf.append(allocator, ',');
        try buf.append(allocator, '\n');
    }
    try buf.appendSlice(allocator,
        \\  ];
        \\  function wrap(fn) {
        \\    return function() {
        \\      var first = arguments[0];
        \\      if (typeof first === "string") {
        \\        for (var i = 0; i < IGNORE.length; i++) {
        \\          if (IGNORE[i].test(first)) return;
        \\        }
        \\      }
        \\      return fn.apply(this, arguments);
        \\    };
        \\  }
        \\  var current = wrap(console.error);
        \\  try {
        \\    Object.defineProperty(console, "error", {
        \\      configurable: true,
        \\      get: function() { return current; },
        \\      set: function(fn) { current = wrap(fn); }
        \\    });
        \\  } catch (e) {}
        \\})();
        \\
    );
}

pub const GUARD_FN_NAME = "__zntc_guarded";
pub const GUARD_FN_NAME_MIN = "$zg";

/// Split chunks exchange the guard helper through its stable exported binding;
/// raw preamble strings cannot follow an identifier rename across that boundary.
pub fn guardFunctionName(minify_whitespace: bool, code_splitting: bool) []const u8 {
    return if (minify_whitespace and !code_splitting) GUARD_FN_NAME_MIN else GUARD_FN_NAME;
}

pub fn guardedRuntime(minify_whitespace: bool, code_splitting: bool) []const u8 {
    return if (std.mem.eql(u8, guardFunctionName(minify_whitespace, code_splitting), GUARD_FN_NAME_MIN))
        GUARDED_RUNTIME_MIN
    else
        GUARDED_RUNTIME;
}
pub const INIT_CALL_END = ";\n";

// ============================================================
// Using (Explicit Resource Management, ES2025)
// ============================================================

/// __using: 리소스를 dispose 스택에 등록 (esbuild 호환).
/// __callDispose: 스택의 리소스를 역순으로 dispose (esbuild 호환).
pub const USING_RUNTIME =
    \\var __using = ((disposeSymbol, apply, TypeErrorCtor) => (stack, value, async, guard) => {
    \\  if (value != null) {
    \\    if (typeof value !== "object" && typeof value !== "function") throw new (guard ? TypeErrorCtor : TypeError)("Object expected");
    \\    var dispose, inner;
    \\    if (async) dispose = value[Symbol.asyncDispose];
    \\    if (dispose === void 0) {
    \\      dispose = value[guard ? disposeSymbol : Symbol.dispose];
    \\      if (async) inner = dispose;
    \\    }
    \\    if (typeof dispose !== "function") throw new (guard ? TypeErrorCtor : TypeError)("Object not disposable");
    \\    if (inner) dispose = function() { try { inner.call(this); } catch (e) { return Promise.reject(e); } };
    \\    if (!guard) stack.push([async, dispose, value]);
    \\  } else if (async) {
    \\    stack.push([async]);
    \\  }
    \\  return guard ? { value: value, [disposeSymbol]: function() { if (dispose) { var method = dispose; dispose = void 0; apply(method, value, []); } } } : value;
    \\})(typeof Symbol === "function" ? Symbol.dispose : void 0, typeof Reflect === "object" && Reflect !== null ? Reflect.apply : void 0, typeof TypeError === "function" ? TypeError : void 0);
    \\var __callDispose = (stack, error, hasError) => {
    \\  var E = typeof SuppressedError === "function" ? SuppressedError : function(e, s, m) {
    \\    var err = new Error(m);
    \\    err.error = e;
    \\    err.suppressed = s;
    \\    return err;
    \\  };
    \\  var fail = (e) => error = hasError ? new E(e, error, "An error was suppressed during disposal") : (hasError = true, e);
    \\  var next = (it) => {
    \\    while (it = stack.pop()) {
    \\      try {
    \\        var result = it[1] && it[1].call(it[2]);
    \\        if (it[0]) return Promise.resolve(result).then(next, (e) => { fail(e); return next(); });
    \\      } catch (e) {
    \\        fail(e);
    \\      }
    \\    }
    \\    if (hasError) throw error;
    \\  };
    \\  return next();
    \\};
    \\
;
pub const USING_RUNTIME_MIN = "var " ++ NAMES.USING_MIN ++ "=((disposeSymbol,apply,TypeErrorCtor)=>(stack,value,async,guard)=>{if(value!=null){if(typeof value!==\"object\"&&typeof value!==\"function\")throw new(guard?TypeErrorCtor:TypeError)(\"Object expected\");var dispose,inner;if(async)dispose=value[Symbol.asyncDispose];if(dispose===void 0){dispose=value[guard?disposeSymbol:Symbol.dispose];if(async)inner=dispose}if(typeof dispose!==\"function\")throw new(guard?TypeErrorCtor:TypeError)(\"Object not disposable\");if(inner)dispose=function(){try{inner.call(this)}catch(e){return Promise.reject(e)}};if(!guard)stack.push([async,dispose,value])}else if(async){stack.push([async])}return guard?{value:value,[disposeSymbol]:function(){if(dispose){var method=dispose;dispose=void 0;apply(method,value,[])}}}:value})(typeof Symbol===\"function\"?Symbol.dispose:void 0,typeof Reflect===\"object\"&&Reflect!==null?Reflect.apply:void 0,typeof TypeError===\"function\"?TypeError:void 0);var " ++ NAMES.CALL_DISPOSE_MIN ++ "=(stack,error,hasError)=>{var E=typeof SuppressedError===\"function\"?SuppressedError:function(e,s,m){var err=new Error(m);err.error=e;err.suppressed=s;return err};var fail=(e)=>error=hasError?new E(e,error,\"An error was suppressed during disposal\"):(hasError=true,e);var next=(it)=>{while(it=stack.pop()){try{var result=it[1]&&it[1].call(it[2]);if(it[0])return Promise.resolve(result).then(next,(e)=>{fail(e);return next()})}catch(e){fail(e)}}if(hasError)throw error};return next()};";

/// __using/__callDispose ES5 호환: arrow → function.
pub const USING_RUNTIME_ES5 =
    \\var __using = function(stack, value, async) {
    \\  if (value != null) {
    \\    if (typeof value !== "object" && typeof value !== "function") throw new TypeError("Object expected");
    \\    var dispose, inner;
    \\    if (async) dispose = value[Symbol.asyncDispose];
    \\    if (dispose === void 0) {
    \\      dispose = value[Symbol.dispose];
    \\      if (async) inner = dispose;
    \\    }
    \\    if (typeof dispose !== "function") throw new TypeError("Object not disposable");
    \\    if (inner) dispose = function() { try { inner.call(this); } catch (e) { return Promise.reject(e); } };
    \\    stack.push([async, dispose, value]);
    \\  } else if (async) {
    \\    stack.push([async]);
    \\  }
    \\  return value;
    \\};
    \\var __callDispose = function(stack, error, hasError) {
    \\  var E = typeof SuppressedError === "function" ? SuppressedError : function(e, s, m) {
    \\    var err = new Error(m);
    \\    err.error = e;
    \\    err.suppressed = s;
    \\    return err;
    \\  };
    \\  var fail = function(e) { error = hasError ? new E(e, error, "An error was suppressed during disposal") : (hasError = true, e); };
    \\  var next = function(it) {
    \\    while (it = stack.pop()) {
    \\      try {
    \\        var result = it[1] && it[1].call(it[2]);
    \\        if (it[0]) return Promise.resolve(result).then(next, function(e) { fail(e); return next(); });
    \\      } catch (e) {
    \\        fail(e);
    \\      }
    \\    }
    \\    if (hasError) throw error;
    \\  };
    \\  return next();
    \\};
    \\
;
pub const USING_RUNTIME_ES5_MIN = "var " ++ NAMES.USING_MIN ++ "=function(stack,value,async){if(value!=null){if(typeof value!==\"object\"&&typeof value!==\"function\")throw new TypeError(\"Object expected\");var dispose,inner;if(async)dispose=value[Symbol.asyncDispose];if(dispose===void 0){dispose=value[Symbol.dispose];if(async)inner=dispose}if(typeof dispose!==\"function\")throw new TypeError(\"Object not disposable\");if(inner)dispose=function(){try{inner.call(this)}catch(e){return Promise.reject(e)}};stack.push([async,dispose,value])}else if(async){stack.push([async])}return value};var " ++ NAMES.CALL_DISPOSE_MIN ++ "=function(stack,error,hasError){var E=typeof SuppressedError===\"function\"?SuppressedError:function(e,s,m){var err=new Error(m);err.error=e;err.suppressed=s;return err};var fail=function(e){error=hasError?new E(e,error,\"An error was suppressed during disposal\"):(hasError=true,e)};var next=function(it){while(it=stack.pop()){try{var result=it[1]&&it[1].call(it[2]);if(it[0])return Promise.resolve(result).then(next,function(e){fail(e);return next()})}catch(e){fail(e)}}if(hasError)throw error};return next()};";

// ============================================================
// Spread Array (ES2015)
// ============================================================

/// __toConsumableArray: spread 배열 변환 (SWC 호환).
/// 배열이면 직접 복사, iterable이면 Array.from(), array-like면 수동 복사.
/// [...map.values()] → [].concat(__toConsumableArray(map.values()))
pub const SPREAD_ARRAY_RUNTIME =
    \\var __arrayLikeToArray = function(arr, len) {
    \\  if (len == null || len > arr.length) len = arr.length;
    \\  for (var i = 0, arr2 = new Array(len); i < len; i++) arr2[i] = arr[i];
    \\  return arr2;
    \\};
    \\var __toConsumableArray = function(arr) {
    \\  if (Array.isArray(arr)) return __arrayLikeToArray(arr);
    \\  if (typeof Symbol !== "undefined" && arr[Symbol.iterator] != null) return Array.from(arr);
    \\  if (arr && typeof arr.length === "number") return __arrayLikeToArray(arr);
    \\  throw new TypeError("Invalid attempt to spread non-iterable instance.");
    \\};
    \\
;
pub const SPREAD_ARRAY_RUNTIME_MIN =
    "var " ++ NAMES.ARRAY_LIKE_TO_ARRAY_MIN ++ "=function(arr,len){if(len==null||len>arr.length)len=arr.length;for(var i=0,arr2=new Array(len);i<len;i++)arr2[i]=arr[i];return arr2};" ++
    "var " ++ NAMES.TO_CONSUMABLE_ARRAY_MIN ++ "=function(arr){" ++
    "if(Array.isArray(arr))return " ++ NAMES.ARRAY_LIKE_TO_ARRAY_MIN ++ "(arr);" ++
    "if(typeof Symbol!==\"undefined\"&&arr[Symbol.iterator]!=null)return Array.from(arr);" ++
    "if(arr&&typeof arr.length===\"number\")return " ++ NAMES.ARRAY_LIKE_TO_ARRAY_MIN ++ "(arr);" ++
    "throw new TypeError(\"Invalid attempt to spread non-iterable instance.\")};";

/// Emit standalone inline helpers with the exact local spelling selected for
/// the `__extends` helper SymbolId. Other helper templates still use their
/// canonical spellings and may be resolved by the standalone preamble path.
pub fn appendRuntimeHelpersWithExtendsLocalName(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    helpers: RuntimeHelpers,
    minify: bool,
    es5_compat: bool,
    extends_local_name: ?[]const u8,
) !void {
    return appendRuntimeHelpersWithStandaloneLocalNames(
        buf,
        allocator,
        helpers,
        minify,
        es5_compat,
        .{ .extends = extends_local_name },
    );
}

/// Emit standalone inline helpers with exact local spellings for declarations
/// and cross-helper references.
pub fn appendRuntimeHelpersWithStandaloneLocalNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    helpers: RuntimeHelpers,
    minify: bool,
    es5_compat: bool,
    local_names: StandaloneRuntimeHelperLocalNames,
) !void {
    return appendRuntimeHelpersInternal(buf, allocator, helpers, minify, es5_compat, local_names);
}

fn appendGeneratorRuntimeWithLocalName(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    local_name: []const u8,
    minify: bool,
) !void {
    const template = if (minify) GENERATOR_RUNTIME_MIN else GENERATOR_RUNTIME;
    const default_name = helperName("__generator", minify);
    try appendRuntimeTemplateWithLocalName(buf, allocator, template, default_name, local_name);
}

fn appendRestRuntimeWithLocalName(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    local_name: []const u8,
    minify: bool,
) !void {
    const template = if (minify) REST_RUNTIME_MIN else REST_RUNTIME;
    const default_name = helperName("__rest", minify);
    try appendRuntimeTemplateWithLocalName(buf, allocator, template, default_name, local_name);
}

fn appendTaggedTemplateRuntimeWithLocalName(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    local_name: []const u8,
    minify: bool,
) !void {
    const template = if (minify) TAGGED_TEMPLATE_RUNTIME_MIN else TAGGED_TEMPLATE_RUNTIME;
    const default_name = helperName("__taggedTemplateLiteral", minify);
    try appendRuntimeTemplateWithLocalName(buf, allocator, template, default_name, local_name);
}

fn appendRuntimeTemplateWithLocalName(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    template: []const u8,
    default_name: []const u8,
    local_name: []const u8,
) !void {
    if (std.mem.eql(u8, local_name, default_name)) return buf.appendSlice(allocator, template);

    const name_start = "var ".len;
    std.debug.assert(std.mem.startsWith(u8, template[name_start..], default_name));

    try buf.appendSlice(allocator, template[0..name_start]);
    try buf.appendSlice(allocator, local_name);
    try buf.appendSlice(allocator, template[name_start + default_name.len ..]);
}

/// Emit a runtime helper whose own template refers back to its top-level local.
/// The wrap-regexp template uses its name in executable code only, so replace
/// every self-reference together with the declaration from the selected SID.
const RuntimeTemplateNameReplacement = struct {
    default_name: []const u8,
    local_name: []const u8,
};

fn isRuntimeIdentifierChar(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or char == '$';
}

/// Replace complete ASCII helper identifier spellings in static templates.
/// The selected async-generator templates contain no matching names in strings.
fn appendRuntimeTemplateWithLocalNamesAndReferences(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    template: []const u8,
    replacements: []const RuntimeTemplateNameReplacement,
) !void {
    var has_replacements = false;
    for (replacements) |replacement| {
        if (!std.mem.eql(u8, replacement.local_name, replacement.default_name)) {
            has_replacements = true;
            break;
        }
    }
    if (!has_replacements) return buf.appendSlice(allocator, template);

    var offset: usize = 0;
    var copied_until: usize = 0;
    while (offset < template.len) {
        var matched: ?RuntimeTemplateNameReplacement = null;
        for (replacements) |replacement| {
            if (replacement.local_name.len == 0 or
                !std.mem.startsWith(u8, template[offset..], replacement.default_name)) continue;
            const after = offset + replacement.default_name.len;
            const has_identifier_before = offset > 0 and isRuntimeIdentifierChar(template[offset - 1]);
            const has_identifier_after = after < template.len and isRuntimeIdentifierChar(template[after]);
            if (!has_identifier_before and !has_identifier_after) {
                matched = replacement;
                break;
            }
        }
        if (matched) |replacement| {
            try buf.appendSlice(allocator, template[copied_until..offset]);
            try buf.appendSlice(allocator, replacement.local_name);
            offset += replacement.default_name.len;
            copied_until = offset;
        } else {
            offset += 1;
        }
    }
    try buf.appendSlice(allocator, template[copied_until..]);
}

fn appendRuntimeTemplateWithLocalNameAndReferences(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    template: []const u8,
    default_name: []const u8,
    local_name: []const u8,
) !void {
    const replacements = [_]RuntimeTemplateNameReplacement{
        .{ .default_name = default_name, .local_name = local_name },
    };
    try appendRuntimeTemplateWithLocalNamesAndReferences(buf, allocator, template, &replacements);
}

// ============================================================
// Append Helper
// ============================================================

/// 런타임 헬퍼 문자열을 ArrayList에 주입한다.
/// standalone 트랜스파일(main.zig)에서도 사용할 수 있도록 pub으로 노출.
pub fn appendRuntimeHelpers(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, helpers: RuntimeHelpers, minify: bool, es5_compat: bool) !void {
    return appendRuntimeHelpersInternal(buf, allocator, helpers, minify, es5_compat, .{});
}

fn appendRuntimeHelpersInternal(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    helpers: RuntimeHelpers,
    minify: bool,
    es5_compat: bool,
    local_names: StandaloneRuntimeHelperLocalNames,
) !void {
    if (helpers.extends) {
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) EXTENDS_RUNTIME_MIN else EXTENDS_RUNTIME,
            helperName("__extends", minify),
            local_names.extends orelse helperName("__extends", minify),
        );
    }
    if (helpers.generator) {
        try appendGeneratorRuntimeWithLocalName(
            buf,
            allocator,
            local_names.generator orelse helperName("__generator", minify),
            minify,
        );
    }
    if (helpers.rest) {
        try appendRestRuntimeWithLocalName(
            buf,
            allocator,
            local_names.rest orelse helperName("__rest", minify),
            minify,
        );
    }
    if (helpers.async_helper) {
        const template = async_runtimes[@intFromBool(local_names.strict_output)][@intFromBool(es5_compat)][@intFromBool(minify)];
        const default_name = helperName("__async", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            template,
            default_name,
            local_names.async_helper orelse default_name,
        );
    }
    if (helpers.async_values) {
        const default_name = helperName("__asyncValues", minify);
        const values_name = helperName("__values", minify);
        const replacements = [_]RuntimeTemplateNameReplacement{
            .{
                .default_name = default_name,
                .local_name = local_names.async_values orelse default_name,
            },
            .{
                .default_name = values_name,
                .local_name = local_names.values orelse values_name,
            },
        };
        try appendRuntimeTemplateWithLocalNamesAndReferences(
            buf,
            allocator,
            if (minify) ASYNC_VALUES_RUNTIME_MIN else ASYNC_VALUES_RUNTIME,
            &replacements,
        );
    }
    // __values 는 yield* / for-of / __asyncValues fallback 모두 사용 — async_values 가 켜져 있으면
    // 그 안에서 typeof __values 체크하므로 함께 emit 필요.
    if (helpers.values or helpers.async_values) {
        const default_name = helperName("__values", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) VALUES_RUNTIME_MIN else VALUES_RUNTIME,
            default_name,
            local_names.values orelse default_name,
        );
    }
    // __await 는 async generator step() 안에서 instanceof check 사용 — async_generator 가
    // 켜져 있으면 함께 emit. (#1911)
    if (helpers.await_helper or helpers.async_generator or helpers.yield_star) {
        const default_name = helperName("__await", minify);
        try appendRuntimeTemplateWithLocalNameAndReferences(
            buf,
            allocator,
            if (minify) AWAIT_RUNTIME_MIN else AWAIT_RUNTIME,
            default_name,
            local_names.await_helper orelse default_name,
        );
    }
    if (helpers.async_generator) {
        const async_generator_name = helperName("__asyncGenerator", minify);
        const await_name = helperName("__await", minify);
        const replacements = [_]RuntimeTemplateNameReplacement{
            .{
                .default_name = async_generator_name,
                .local_name = local_names.async_generator orelse async_generator_name,
            },
            .{
                .default_name = await_name,
                .local_name = local_names.await_helper orelse await_name,
            },
        };
        try appendRuntimeTemplateWithLocalNamesAndReferences(
            buf,
            allocator,
            if (minify) ASYNC_GENERATOR_RUNTIME_MIN else ASYNC_GENERATOR_RUNTIME,
            &replacements,
        );
    }
    // __yieldStar 는 __await 를 부르므로 그 뒤에 온다(위 await_helper 분기가 이미 emit).
    if (helpers.yield_star) {
        const yield_star_name = helperName("__yieldStar", minify);
        const await_name = helperName("__await", minify);
        const replacements = [_]RuntimeTemplateNameReplacement{
            .{
                .default_name = yield_star_name,
                .local_name = local_names.yield_star orelse yield_star_name,
            },
            .{
                .default_name = await_name,
                .local_name = local_names.await_helper orelse await_name,
            },
        };
        try appendRuntimeTemplateWithLocalNamesAndReferences(
            buf,
            allocator,
            if (minify) YIELD_STAR_RUNTIME_MIN else YIELD_STAR_RUNTIME,
            &replacements,
        );
    }
    if (local_names.suspension_invoke) |local| {
        try appendRuntimeTemplateWithLocalName(buf, allocator, if (minify) SUSPENSION_INVOKE_RUNTIME_MIN else SUSPENSION_INVOKE_RUNTIME, helperName("__suspensionInvoke", minify), local);
    }
    if (helpers.public_field) {
        const default_name = helperName("__publicField", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) PUBLIC_FIELD_RUNTIME_MIN else PUBLIC_FIELD_RUNTIME,
            default_name,
            local_names.public_field orelse default_name,
        );
    }
    if (helpers.to_property_key) {
        const default_name = helperName("__toPropertyKey", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) TO_PROPERTY_KEY_RUNTIME_MIN else TO_PROPERTY_KEY_RUNTIME,
            default_name,
            local_names.to_property_key orelse default_name,
        );
    }
    if (helpers.pow) {
        const default_name = helperName("__pow", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) POW_RUNTIME_MIN else POW_RUNTIME,
            default_name,
            local_names.pow orelse default_name,
        );
    }
    if (helpers.to_binary) {
        try buf.appendSlice(allocator, if (minify) TO_BINARY_RUNTIME_MIN else TO_BINARY_RUNTIME);
    }
    if (helpers.wrap_regex) {
        const default_name = helperName("__wrapRegExp", minify);
        try appendRuntimeTemplateWithLocalNameAndReferences(
            buf,
            allocator,
            if (minify) WRAP_REGEXP_RUNTIME_MIN else WRAP_REGEXP_RUNTIME,
            default_name,
            local_names.wrap_regex orelse default_name,
        );
    }
    if (helpers.keep_names) {
        const default_name = helperName("__name", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) KEEP_NAMES_RUNTIME_MIN else KEEP_NAMES_RUNTIME,
            default_name,
            local_names.keep_names orelse default_name,
        );
    }
    if (local_names.native_setter) |local| {
        try appendRuntimeTemplateWithLocalName(buf, allocator, if (minify) NATIVE_SETTER_RUNTIME_MIN else NATIVE_SETTER_RUNTIME, helperName("__nativeSetter", minify), local);
    }
    if (helpers.native_parameter_named_property) {
        const default_name = helperName("__namedProperty", minify);
        const replacements = [_]RuntimeTemplateNameReplacement{
            .{ .default_name = default_name, .local_name = local_names.native_parameter_named_property orelse default_name },
            .{ .default_name = helperName("__name", minify), .local_name = local_names.keep_names orelse helperName("__name", minify) },
        };
        try appendRuntimeTemplateWithLocalNamesAndReferences(
            buf,
            allocator,
            if (minify) NAMED_PROPERTY_RUNTIME_MIN else NAMED_PROPERTY_RUNTIME,
            &replacements,
        );
    }
    if (helpers.class_private_method_init) {
        const default_name = helperName("__classPrivateMethodInit", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) PRIVATE_METHOD_INIT_RUNTIME_MIN else PRIVATE_METHOD_INIT_RUNTIME,
            default_name,
            local_names.class_private_method_init orelse default_name,
        );
    }
    if (helpers.class_private_method_get) {
        const default_name = helperName("__classPrivateMethodGet", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) PRIVATE_METHOD_GET_RUNTIME_MIN else PRIVATE_METHOD_GET_RUNTIME,
            default_name,
            local_names.class_private_method_get orelse default_name,
        );
    }
    if (local_names.spread_values) |local| {
        try appendRuntimeTemplateWithLocalName(buf, allocator, if (local_names.spread_intrinsics_isolated) (if (minify) SPREAD_VALUES_ISOLATED_RUNTIME_MIN else SPREAD_VALUES_ISOLATED_RUNTIME) else (if (minify) SPREAD_VALUES_RUNTIME_MIN else SPREAD_VALUES_RUNTIME), helperName("__spreadValues", minify), local);
    }
    if (local_names.spread_props) |local| {
        try appendRuntimeTemplateWithLocalName(buf, allocator, if (local_names.spread_intrinsics_isolated) (if (minify) SPREAD_PROPS_ISOLATED_RUNTIME_MIN else SPREAD_PROPS_ISOLATED_RUNTIME) else (if (minify) SPREAD_PROPS_RUNTIME_MIN else SPREAD_PROPS_RUNTIME), helperName("__spreadProps", minify), local);
    }
    if (helpers.class_call_check) {
        const default_name = helperName("__classCallCheck", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) CLASS_CALL_CHECK_RUNTIME_MIN else CLASS_CALL_CHECK_RUNTIME,
            default_name,
            local_names.class_call_check orelse default_name,
        );
    }
    if (local_names.class_methods) |local|
        try appendRuntimeTemplateWithLocalName(buf, allocator, if (minify) CLASS_METHODS_RUNTIME_MIN else CLASS_METHODS_RUNTIME, helperName("__classMethods", minify), local);
    if (helpers.class_call_check) {
        if (local_names.class_define_property) |local| {
            try appendRuntimeTemplateWithLocalName(
                buf,
                allocator,
                if (minify) CLASS_DEFINE_PROPERTY_RUNTIME_MIN else CLASS_DEFINE_PROPERTY_RUNTIME,
                helperName("__classDefineProperty", minify),
                local,
            );
        }
    }
    if (helpers.class_static_private_field) {
        const access_name = helperName("__classCheckPrivateStaticAccess", minify);
        const descriptor_name = helperName("__classCheckPrivateStaticFieldDescriptor", minify);
        const get_name = helperName("__classStaticPrivateFieldSpecGet", minify);
        const set_name = helperName("__classStaticPrivateFieldSpecSet", minify);
        const replacements = [_]RuntimeTemplateNameReplacement{
            .{ .default_name = access_name, .local_name = local_names.class_static_private_access orelse access_name },
            .{ .default_name = descriptor_name, .local_name = local_names.class_static_private_descriptor orelse descriptor_name },
            .{ .default_name = get_name, .local_name = local_names.class_static_private_get orelse get_name },
            .{ .default_name = set_name, .local_name = local_names.class_static_private_set orelse set_name },
        };
        try appendRuntimeTemplateWithLocalNamesAndReferences(
            buf,
            allocator,
            if (minify) STATIC_PRIVATE_FIELD_RUNTIME_MIN else STATIC_PRIVATE_FIELD_RUNTIME,
            &replacements,
        );
    }
    if (helpers.class_private_field_set) {
        const default_name = helperName("__classPrivateFieldSet", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) PRIVATE_FIELD_SET_RUNTIME_MIN else PRIVATE_FIELD_SET_RUNTIME,
            default_name,
            local_names.class_private_field_set orelse default_name,
        );
    }
    if (helpers.call_super) {
        const default_name = helperName("__callSuper", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) CALL_SUPER_RUNTIME_MIN else CALL_SUPER_RUNTIME,
            default_name,
            local_names.call_super orelse default_name,
        );
    }
    if (helpers.super_get) {
        const default_name = helperName("__superGet", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) SUPER_GET_RUNTIME_MIN else SUPER_GET_RUNTIME,
            default_name,
            local_names.super_get orelse default_name,
        );
    }
    if (helpers.super_set) {
        const default_name = helperName("__superSet", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) SUPER_SET_RUNTIME_MIN else SUPER_SET_RUNTIME,
            default_name,
            local_names.super_set orelse default_name,
        );
    }
    if (helpers.derived_constructor) {
        const initialized_name = helperName("__assertThisInitialized", minify);
        const uninitialized_name = helperName("__assertThisUninitialized", minify);
        const constructor_return_name = helperName("__possibleConstructorReturn", minify);
        const native_ctor_this_name = helperName("__nativeCtorThis", minify);
        const replacements = [_]RuntimeTemplateNameReplacement{
            .{ .default_name = initialized_name, .local_name = local_names.assert_this_initialized orelse initialized_name },
            .{ .default_name = uninitialized_name, .local_name = local_names.assert_this_uninitialized orelse uninitialized_name },
            .{ .default_name = constructor_return_name, .local_name = local_names.possible_constructor_return orelse constructor_return_name },
            .{ .default_name = native_ctor_this_name, .local_name = local_names.native_ctor_this orelse native_ctor_this_name },
        };
        try appendRuntimeTemplateWithLocalNamesAndReferences(
            buf,
            allocator,
            if (minify) DERIVED_CONSTRUCTOR_RUNTIME_MIN else DERIVED_CONSTRUCTOR_RUNTIME,
            &replacements,
        );
    }
    if (helpers.tdz) {
        const default_name = helperName("__tdz", minify);
        try appendRuntimeTemplateWithLocalNameAndReferences(
            buf,
            allocator,
            if (minify) TDZ_RUNTIME_MIN else TDZ_RUNTIME,
            default_name,
            local_names.tdz orelse default_name,
        );
    }
    if (helpers.read) {
        const default_name = helperName("__read", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) READ_RUNTIME_MIN else READ_RUNTIME,
            default_name,
            local_names.read orelse default_name,
        );
    }
    if (helpers.tagged_template_literal) {
        try appendTaggedTemplateRuntimeWithLocalName(
            buf,
            allocator,
            local_names.tagged_template_literal orelse helperName("__taggedTemplateLiteral", minify),
            minify,
        );
    }
    if (helpers.using_ctx) {
        const using_name = helperName("__using", minify);
        const call_dispose_name = helperName("__callDispose", minify);
        const replacements = [_]RuntimeTemplateNameReplacement{
            .{ .default_name = using_name, .local_name = local_names.using orelse using_name },
            .{ .default_name = call_dispose_name, .local_name = local_names.call_dispose orelse call_dispose_name },
        };
        const template = if (es5_compat)
            (if (minify) USING_RUNTIME_ES5_MIN else USING_RUNTIME_ES5)
        else
            (if (minify) USING_RUNTIME_MIN else USING_RUNTIME);
        try appendRuntimeTemplateWithLocalNamesAndReferences(buf, allocator, template, &replacements);
    }
    if (helpers.es_decorator) {
        const es_decorate_name = helperName("__esDecorate", minify);
        const run_initializers_name = helperName("__runInitializers", minify);
        const set_function_name_name = helperName("__setFunctionName", minify);
        const prop_key_name = helperName("__propKey", minify);
        const replacements = [_]RuntimeTemplateNameReplacement{
            .{ .default_name = es_decorate_name, .local_name = local_names.es_decorate orelse es_decorate_name },
            .{ .default_name = run_initializers_name, .local_name = local_names.run_initializers orelse run_initializers_name },
            .{ .default_name = set_function_name_name, .local_name = local_names.set_function_name orelse set_function_name_name },
            .{ .default_name = prop_key_name, .local_name = local_names.prop_key orelse prop_key_name },
        };
        try appendRuntimeTemplateWithLocalNamesAndReferences(
            buf,
            allocator,
            if (minify) ES_DECORATOR_RUNTIME_MIN else ES_DECORATOR_RUNTIME,
            &replacements,
        );
    }
    if (helpers.legacy_decorator) {
        const get_own_prop_desc_name = helperName("__getOwnPropDesc", minify);
        const decorate_class_name = helperName("__decorateClass", minify);
        const decorate_param_name = helperName("__decorateParam", minify);
        const def_prop_2_name = helperName("__defProp2", minify);
        const replacements = [_]RuntimeTemplateNameReplacement{
            .{ .default_name = def_prop_2_name, .local_name = local_names.def_prop_2 orelse def_prop_2_name },
            .{ .default_name = get_own_prop_desc_name, .local_name = local_names.get_own_prop_desc orelse get_own_prop_desc_name },
            .{ .default_name = decorate_class_name, .local_name = local_names.decorate_class orelse decorate_class_name },
            .{ .default_name = decorate_param_name, .local_name = local_names.decorate_param orelse decorate_param_name },
        };
        try appendRuntimeTemplateWithLocalNamesAndReferences(
            buf,
            allocator,
            if (minify) DECORATOR_RUNTIME_MIN else DECORATOR_RUNTIME,
            &replacements,
        );
    }
    if (helpers.metadata) {
        const default_name = helperName("__metadata", minify);
        try appendRuntimeTemplateWithLocalName(
            buf,
            allocator,
            if (minify) METADATA_RUNTIME_MIN else METADATA_RUNTIME,
            default_name,
            local_names.metadata orelse default_name,
        );
    }
    if (helpers.spread_array) {
        const array_like_name = helperName("__arrayLikeToArray", minify);
        const to_consumable_name = helperName("__toConsumableArray", minify);
        const replacements = [_]RuntimeTemplateNameReplacement{
            .{ .default_name = array_like_name, .local_name = local_names.array_like_to_array orelse array_like_name },
            .{ .default_name = to_consumable_name, .local_name = local_names.to_consumable_array orelse to_consumable_name },
        };
        try appendRuntimeTemplateWithLocalNamesAndReferences(
            buf,
            allocator,
            if (minify) SPREAD_ARRAY_RUNTIME_MIN else SPREAD_ARRAY_RUNTIME,
            &replacements,
        );
    }
}

/// `var init_a = __esm(() => {` … `});`: a module's function on its way to `__esm` or `__commonJS`.
pub const Wrapper = struct {
    variable: []const u8,
    factory: []const u8,
    params: []const []const u8 = &.{},
    is_async: bool = false,
    /// The id of the module in a development build, whose registry reads it from the function's
    /// name: `__esm({ "a.js"() {` … `} });`.
    id: ?[]const u8 = null,
    /// What the code of the bundle calls the module, 0 for its id.
    number: u32 = 0,
    arrow: bool,
    /// Does the target know methods in objects?
    shorthand: bool,
    /// Compact just the generated callback. Keep the line break before
    /// source code so its indentation and source map positions stay intact.
    compact_callback: bool = false,
    minify: bool,

    pub fn open(self: Wrapper, buf: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
        const space: []const u8 = if (self.minify) "" else " ";
        try buf.print(allocator, "var {s}{s}={s}{s}(", .{ self.variable, space, space, self.factory });
        if (self.id != null) try buf.appendSlice(allocator, if (self.minify) "{" else "{\n\t");
        if (self.id) |id| if (!self.shorthand) try buf.print(allocator, "\"{s}\":{s}", .{ id, space });
        if (self.is_async) try buf.appendSlice(allocator, "async ");
        if (self.id == null) {
            if (!self.arrow) try buf.appendSlice(allocator, "function");
        } else if (self.shorthand) {
            try buf.print(allocator, "\"{s}\"", .{self.id.?});
        } else try buf.appendSlice(allocator, "function");
        try buf.append(allocator, '(');
        for (self.params, 0..) |param, i| {
            if (i > 0) try buf.print(allocator, ",{s}", .{space});
            try buf.appendSlice(allocator, param);
        }
        try buf.append(allocator, ')');
        const compact = self.minify or self.compact_callback;
        if (self.id == null and self.arrow) try buf.appendSlice(allocator, if (compact) "=>" else " =>");
        try buf.appendSlice(allocator, if (self.minify) "{" else if (compact) "{\n" else " {\n");
    }

    /// `exports` is the exports object, for the registry of a development build.
    pub fn close(self: Wrapper, buf: *std.ArrayList(u8), allocator: std.mem.Allocator, exports: ?[]const u8) !void {
        if (!self.minify) try buf.append(allocator, '\n');
        if (self.id != null) try buf.appendSlice(allocator, if (self.minify) "}" else "\t}\n");
        try buf.append(allocator, '}');
        const comma: []const u8 = if (self.minify) "," else ", ";
        if (self.number != 0) try buf.print(allocator, "{s}{d}", .{ comma, self.number }) else if (exports != null) try buf.print(allocator, "{s}void 0", .{comma});
        if (exports) |name| try buf.print(allocator, "{s}{s}", .{ comma, name });
        try buf.appendSlice(allocator, if (self.minify) ");" else ");\n");
    }
};

/// Emit the raw CJS runtime using exact helper-local names selected from the
/// graph's synthetic SymbolIDs. Default names preserve the existing byte form.
pub fn appendCommonJsFactoryRuntimeWithNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    minify: bool,
    es5_syntax: bool,
    configurable: bool,
    named: bool,
    factory_name: []const u8,
    internal_names: names_mod.CjsRuntimeInternalNames,
) !void {
    const fn_syntax = es5_syntax or configurable;
    const default_name = if (minify and !named) NAMES.CJS_FACTORY_MIN else "__commonJS";
    const source = if (named)
        CJS_RUNTIME_NAMED
    else if (minify)
        (if (fn_syntax) CJS_RUNTIME_ES5_MIN else CJS_RUNTIME_MIN)
    else
        (if (fn_syntax) CJS_RUNTIME_ES5 else CJS_RUNTIME);
    const default_internal_names: names_mod.CjsRuntimeInternalNames = .{};
    if (std.mem.eql(u8, internal_names.callback_parameter, default_internal_names.callback_parameter) and
        std.mem.eql(u8, internal_names.module_parameter, default_internal_names.module_parameter) and
        std.mem.eql(u8, internal_names.catch_parameter, default_internal_names.catch_parameter) and
        std.mem.eql(u8, internal_names.require_function, default_internal_names.require_function))
    {
        try appendRuntimeWithNamedIdentifier(buf, allocator, source, default_name, factory_name);
        return;
    }

    try appendCjsRuntimeWithNames(buf, allocator, source, default_name, factory_name, internal_names);
}

const RuntimeIdentifierReplacement = struct {
    from: []const u8,
    to: []const u8,
};

fn appendCjsRuntimeWithNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    source: []const u8,
    default_factory_name: []const u8,
    factory_name: []const u8,
    internal_names: names_mod.CjsRuntimeInternalNames,
) !void {
    const replacements = [_]RuntimeIdentifierReplacement{
        .{ .from = default_factory_name, .to = factory_name },
        .{ .from = "cb", .to = internal_names.callback_parameter },
        .{ .from = "mod", .to = internal_names.module_parameter },
        .{ .from = "e", .to = internal_names.catch_parameter },
        .{ .from = "__require", .to = internal_names.require_function },
    };
    try appendRuntimeWithIdentifierReplacements(buf, allocator, source, &replacements);
}

fn appendRuntimeWithIdentifierReplacements(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    source: []const u8,
    replacements: []const RuntimeIdentifierReplacement,
) !void {
    var cursor: usize = 0;
    var copied_until: usize = 0;
    var previous_significant_char: u8 = 0;
    while (cursor < source.len) {
        const c = source[cursor];
        if (c == '\'' or c == '"' or c == '`') {
            const quote = c;
            cursor += 1;
            while (cursor < source.len) {
                if (source[cursor] == '\\') {
                    cursor = @min(cursor + 2, source.len);
                    continue;
                }
                if (source[cursor] == quote) {
                    cursor += 1;
                    break;
                }
                cursor += 1;
            }
            previous_significant_char = quote;
            continue;
        }
        if (c == '/' and cursor + 1 < source.len) {
            if (source[cursor + 1] == '/') {
                cursor += 2;
                while (cursor < source.len and source[cursor] != '\n') : (cursor += 1) {}
                continue;
            }
            if (source[cursor + 1] == '*') {
                cursor += 2;
                while (cursor + 1 < source.len and !(source[cursor] == '*' and source[cursor + 1] == '/')) : (cursor += 1) {}
                cursor = @min(cursor + 2, source.len);
                continue;
            }
        }
        if (!isJsIdentifierStart(c)) {
            if (!std.ascii.isWhitespace(c)) previous_significant_char = c;
            cursor += 1;
            continue;
        }

        const start = cursor;
        cursor += 1;
        while (cursor < source.len and isJsIdentifierContinue(source[cursor])) : (cursor += 1) {}
        const token = source[start..cursor];
        // A helper spelling used as a member key (for example `g.__export` in
        // the HMR bridge) is data, not a reference to the helper binding.
        if (previous_significant_char != '.') {
            for (replacements) |replacement| {
                if (!std.mem.eql(u8, token, replacement.from)) continue;
                try buf.appendSlice(allocator, source[copied_until..start]);
                try buf.appendSlice(allocator, replacement.to);
                copied_until = cursor;
                break;
            }
        }
        previous_significant_char = 'a';
    }
    try buf.appendSlice(allocator, source[copied_until..]);
}

/// `source` calls the helpers by their long names, also when it is minified.
fn appendRuntimeWithEsmInteropNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    source: []const u8,
    names: names_mod.EsmInteropRuntimeNames,
) !void {
    try appendRuntimeWithEsmInteropAndInternalNames(buf, allocator, source, false, names, &.{});
}

fn appendRuntimeWithEsmInteropAndInternalNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    source: []const u8,
    minify: bool,
    names: names_mod.EsmInteropRuntimeNames,
    internal_replacements: []const RuntimeIdentifierReplacement,
) !void {
    var replacements: [names_mod.ESM_INTEROP_RUNTIME_HELPERS.len + 14]RuntimeIdentifierReplacement = undefined;
    inline for (names_mod.ESM_INTEROP_RUNTIME_HELPERS, 0..) |helper, index| {
        const base_name = names_mod.esmInteropRuntimeHelperBaseName(helper);
        replacements[index] = .{
            .from = names_mod.helperName(base_name, minify),
            .to = names.get(helper),
        };
    }
    @memcpy(replacements[names_mod.ESM_INTEROP_RUNTIME_HELPERS.len..][0..internal_replacements.len], internal_replacements);
    try appendRuntimeWithIdentifierReplacements(buf, allocator, source, replacements[0 .. names_mod.ESM_INTEROP_RUNTIME_HELPERS.len + internal_replacements.len]);
}

fn isJsIdentifierStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c >= 0x80;
}

fn isJsIdentifierContinue(c: u8) bool {
    return isJsIdentifierStart(c) or std.ascii.isDigit(c);
}

fn appendRuntimeWithNamedIdentifier(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    source: []const u8,
    default_name: []const u8,
    selected_name: []const u8,
) !void {
    if (std.mem.eql(u8, selected_name, default_name)) {
        try buf.appendSlice(allocator, source);
        return;
    }
    const name_at = std.mem.indexOf(u8, source, default_name) orelse unreachable;
    try buf.appendSlice(allocator, source[0..name_at]);
    try buf.appendSlice(allocator, selected_name);
    try buf.appendSlice(allocator, source[name_at + default_name.len ..]);
}

/// ESM namespace interop 헬퍼 (__toESM 와 __copyProps/__defProp 등 Object.* 별칭).
/// configurable(의미) 이 우선 — RN 은 그 변종이 이미 function 문법이다. 그 다음이
/// es5_syntax(문법) (#4630).
pub fn appendToEsmRuntime(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, minify: bool, es5_syntax: bool, configurable: bool) !void {
    try appendToEsmRuntimeWithInternalNames(buf, allocator, minify, es5_syntax, configurable, false, names_mod.defaultEsmInteropRuntimeNames(minify), .{});
}

/// Emit the CJS-to-ESM runtime using the graph-wide names selected for each
/// raw helper binding.
pub fn appendToEsmRuntimeWithNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    minify: bool,
    es5_syntax: bool,
    configurable: bool,
    names: names_mod.EsmInteropRuntimeNames,
) !void {
    try appendToEsmRuntimeWithInternalNames(buf, allocator, minify, es5_syntax, configurable, false, names, .{});
}

/// The form of `__copyProps` in `text` that leaves out the name in its third argument. Only a wrapped
/// file with `export *` of a CommonJS file passes one: `export *` does not pass on a `default`.
pub fn leavingOutName(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const Edit = struct { []const u8, []const u8 };
    const plain = [_]Edit{
        .{ "if (!__hasOwn.call(to, key))", "if (key !== desc && !__hasOwn.call(to, key))" },
        .{ "!(desc = __getOwnPropDesc(from, key)) || desc.enumerable", "(__getOwnPropDesc(from, key) || { enumerable: true }).enumerable" },
    };
    const min = [_]Edit{
        .{ "if(!" ++ NAMES.HAS_OWN_MIN ++ ".call(to,key))", "if(key!==desc&&!" ++ NAMES.HAS_OWN_MIN ++ ".call(to,key))" },
        .{ "!(desc=" ++ NAMES.GET_OWN_PROP_DESC_MIN ++ "(from,key))||desc.enumerable", "(" ++ NAMES.GET_OWN_PROP_DESC_MIN ++ "(from,key)||{enumerable:true}).enumerable" },
    };
    const edits = if (std.mem.indexOf(u8, text, plain[0][0]) != null) plain else min;
    std.debug.assert(std.mem.count(u8, text, edits[0][0]) == 1 and std.mem.count(u8, text, edits[1][0]) == 1);
    const guarded = try std.mem.replaceOwned(u8, allocator, text, edits[0][0], edits[0][1]);
    defer allocator.free(guarded);
    return std.mem.replaceOwned(u8, allocator, guarded, edits[1][0], edits[1][1]);
}

/// Emit the ESM interop helpers with exact identities for both helper names and
/// lexical bindings inside their raw templates.
pub fn appendToEsmRuntimeWithInternalNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    minify: bool,
    es5_syntax: bool,
    configurable: bool,
    leaves_out_name: bool,
    names: names_mod.EsmInteropRuntimeNames,
    internal_names: names_mod.EsmInteropRuntimeInternalNames,
) !void {
    const shortest = if (configurable) blk: {
        break :blk if (minify) TOESM_RUNTIME_CONFIGURABLE_MIN else TOESM_RUNTIME_CONFIGURABLE;
    } else if (es5_syntax) blk: {
        break :blk if (minify) TOESM_RUNTIME_ES5_MIN else TOESM_RUNTIME_ES5;
    } else blk: {
        break :blk if (minify) TOESM_RUNTIME_MIN else TOESM_RUNTIME;
    };
    const source = if (leaves_out_name) try leavingOutName(allocator, shortest) else shortest;
    defer if (leaves_out_name) allocator.free(source);
    const replacements = [_]RuntimeIdentifierReplacement{
        .{ .from = "to", .to = internal_names.copy_props_to },
        .{ .from = "from", .to = internal_names.copy_props_from },
        .{ .from = "desc", .to = internal_names.copy_props_desc },
        .{ .from = "keys", .to = internal_names.copy_props_keys },
        .{ .from = "i", .to = internal_names.copy_props_index },
        .{ .from = "key", .to = internal_names.copy_props_key },
        .{ .from = "k", .to = internal_names.copy_props_closure_key },
        .{ .from = "mod", .to = internal_names.to_esm_module },
        .{ .from = "isNodeMode", .to = internal_names.to_esm_node_mode },
        .{ .from = "target", .to = internal_names.to_esm_target },
    };
    try appendRuntimeWithEsmInteropAndInternalNames(buf, allocator, source, minify, names, &replacements);
}

/// Emit the ESM wrapper runtime using exact graph-selected names for its
/// factory, interop helpers, and lexical locals inside the raw factory body.
pub fn appendEsmWrapRuntimeWithInternalNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    minify: bool,
    es5_syntax: bool,
    configurable: bool,
    named: bool,
    factory_name: []const u8,
    names: names_mod.EsmInteropRuntimeNames,
    internal_names: names_mod.EsmRuntimeInternalNames,
) !void {
    try appendEsmWrapRuntimeWithGraphInternalNames(buf, allocator, minify, es5_syntax, configurable, named, factory_name, names, internal_names, .{});
}

/// Emit only the raw __esm factory. AST-backed interop providers emit their
/// own scoped declarations through ordinary codegen.
pub fn appendEsmFactoryRuntimeWithNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    minify: bool,
    es5_syntax: bool,
    configurable: bool,
    named: bool,
    factory_name: []const u8,
    internal_names: names_mod.EsmRuntimeInternalNames,
) !void {
    // __esm 은 서술자를 만들지 않으므로 문법 축만 본다.
    const fn_syntax = es5_syntax or configurable;
    const runtime = if (named)
        ESM_RUNTIME_NAMED
    else if (minify)
        (if (fn_syntax) ESM_RUNTIME_ES5_MIN else ESM_RUNTIME_MIN)
    else
        (if (fn_syntax) ESM_RUNTIME_ES5 else ESM_RUNTIME);
    const default_factory_name = if (minify and !named) NAMES.ESM_FACTORY_MIN else "__esm";
    const default_internal_names: names_mod.EsmRuntimeInternalNames = .{};
    if (std.mem.eql(u8, internal_names.factory_parameter, default_internal_names.factory_parameter) and
        std.mem.eql(u8, internal_names.result_parameter, default_internal_names.result_parameter) and
        std.mem.eql(u8, internal_names.catch_parameter, default_internal_names.catch_parameter) and
        std.mem.eql(u8, internal_names.init_function, default_internal_names.init_function) and
        std.mem.eql(u8, internal_names.factory_local, default_internal_names.factory_local))
    {
        try appendRuntimeWithNamedIdentifier(buf, allocator, runtime, default_factory_name, factory_name);
    } else {
        try appendEsmRuntimeWithNames(buf, allocator, runtime, default_factory_name, factory_name, internal_names);
    }
}

/// Emit the legacy raw wrapper factory and interop helper declarations.
pub fn appendEsmWrapRuntimeWithGraphInternalNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    minify: bool,
    es5_syntax: bool,
    configurable: bool,
    named: bool,
    factory_name: []const u8,
    names: names_mod.EsmInteropRuntimeNames,
    internal_names: names_mod.EsmRuntimeInternalNames,
    interop_internal_names: names_mod.EsmInteropRuntimeInternalNames,
) !void {
    try appendEsmFactoryRuntimeWithNames(buf, allocator, minify, es5_syntax, configurable, named, factory_name, internal_names);

    try appendEsmInteropWrappersWithGraphInternalNames(buf, allocator, minify, es5_syntax, configurable, names, interop_internal_names);
}

/// Shared export/to-CommonJS ABI, without allocating an unused ESM factory instance.
pub fn appendEsmInteropWrappersWithGraphInternalNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    minify: bool,
    es5_syntax: bool,
    configurable: bool,
    names: names_mod.EsmInteropRuntimeNames,
    interop_internal_names: names_mod.EsmInteropRuntimeInternalNames,
) !void {
    const export_runtime = if (configurable)
        (if (minify) EXPORT_RUNTIME_CONFIGURABLE_MIN else EXPORT_RUNTIME_CONFIGURABLE)
    else if (es5_syntax)
        (if (minify) EXPORT_RUNTIME_ES5_MIN else EXPORT_RUNTIME_ES5)
    else
        (if (minify) EXPORT_RUNTIME_MIN else EXPORT_RUNTIME);
    const export_replacements = [_]RuntimeIdentifierReplacement{
        .{ .from = "target", .to = interop_internal_names.export_target },
        .{ .from = "all", .to = interop_internal_names.export_all },
        .{ .from = "name", .to = interop_internal_names.export_name },
    };
    try appendRuntimeWithEsmInteropAndInternalNames(buf, allocator, export_runtime, minify, names, &export_replacements);

    const to_common_js_runtime = if (configurable)
        (if (minify) TOCOMMONJS_RUNTIME_CONFIGURABLE_MIN else TOCOMMONJS_RUNTIME_CONFIGURABLE)
    else if (es5_syntax)
        (if (minify) TOCOMMONJS_RUNTIME_ES5_MIN else TOCOMMONJS_RUNTIME_ES5)
    else
        (if (minify) TOCOMMONJS_RUNTIME_MIN else TOCOMMONJS_RUNTIME);
    const to_common_js_replacements = [_]RuntimeIdentifierReplacement{
        .{ .from = "mod", .to = interop_internal_names.to_common_js_module },
    };
    try appendRuntimeWithEsmInteropAndInternalNames(buf, allocator, to_common_js_runtime, minify, names, &to_common_js_replacements);
}

fn appendEsmRuntimeWithNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    source: []const u8,
    default_factory_name: []const u8,
    factory_name: []const u8,
    internal_names: names_mod.EsmRuntimeInternalNames,
) !void {
    const replacements = [_]RuntimeIdentifierReplacement{
        .{ .from = default_factory_name, .to = factory_name },
        .{ .from = "fn", .to = internal_names.factory_parameter },
        .{ .from = "res", .to = internal_names.result_parameter },
        .{ .from = "e", .to = internal_names.catch_parameter },
        .{ .from = "__init", .to = internal_names.init_function },
        .{ .from = "f", .to = internal_names.factory_local },
    };
    try appendRuntimeWithIdentifierReplacements(buf, allocator, source, &replacements);
}

/// Decorator 런타임을 주입한다.
pub fn appendDecoratorRuntime(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, minify: bool) !void {
    if (minify) {
        try buf.appendSlice(allocator, DECORATOR_RUNTIME_MIN);
    } else {
        try buf.appendSlice(allocator, DECORATOR_RUNTIME);
    }
}

/// Async 런타임을 주입한다.
pub fn appendAsyncRuntime(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, minify: bool, es5_compat: bool) !void {
    if (es5_compat) {
        try buf.appendSlice(allocator, if (minify) ASYNC_RUNTIME_ES5_MIN else ASYNC_RUNTIME_ES5);
    } else {
        try buf.appendSlice(allocator, if (minify) ASYNC_RUNTIME_MIN else ASYNC_RUNTIME);
    }
}

/// HMR 런타임을 주입한다.
pub fn appendHmrRuntime(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, minify: bool) !void {
    const cjs_name = if (minify) NAMES.CJS_FACTORY_MIN else "__commonJS";
    const esm_name = if (minify) NAMES.ESM_FACTORY_MIN else "__esm";
    try appendHmrRuntimeNamed(buf, allocator, minify, cjs_name, esm_name);
}

/// HMR must wrap the same runtime factory identifiers emitted for this bundle.
pub fn appendHmrRuntimeNamed(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    minify: bool,
    cjs_factory_name: []const u8,
    esm_factory_name: []const u8,
) !void {
    try appendHmrRuntimeWithNames(
        buf,
        allocator,
        minify,
        cjs_factory_name,
        esm_factory_name,
        names_mod.defaultEsmInteropRuntimeNames(minify),
    );
}

/// Emit HMR's references to the same ESM interop helper bindings as the bundle.
pub fn appendHmrRuntimeWithNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    minify: bool,
    cjs_factory_name: []const u8,
    esm_factory_name: []const u8,
    esm_interop_names: names_mod.EsmInteropRuntimeNames,
) !void {
    try appendHmrRuntimeWithInternalNames(buf, allocator, minify, cjs_factory_name, esm_factory_name, esm_interop_names, .{});
}

/// Emit HMR with exact names for its graph-owned top-level lexical bindings.
pub fn appendHmrRuntimeWithInternalNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    minify: bool,
    cjs_factory_name: []const u8,
    esm_factory_name: []const u8,
    esm_interop_names: names_mod.EsmInteropRuntimeNames,
    hmr_names: names_mod.HmrRuntimeInternalNames,
) !void {
    const source = if (minify) HMR_RUNTIME_MIN else HMR_RUNTIME;
    var named_template: std.ArrayList(u8) = .empty;
    defer named_template.deinit(allocator);
    try appendHmrTemplateNamed(&named_template, allocator, source, cjs_factory_name, esm_factory_name);
    // appendHmrTemplateNamed adds a statement terminator; preserve that byte
    // while rewriting the raw helper references in the generated template.
    const terminated = if (named_template.items.len > 0 and named_template.items[named_template.items.len - 1] == ';')
        named_template.items[0 .. named_template.items.len - 1]
    else
        named_template.items;

    var internal_named_template: std.ArrayList(u8) = .empty;
    defer internal_named_template.deinit(allocator);
    const internal_replacements = hmrInternalReplacements(hmr_names);
    try appendRuntimeWithIdentifierReplacements(&internal_named_template, allocator, terminated, &internal_replacements);
    try appendRuntimeWithEsmInteropNames(buf, allocator, internal_named_template.items, esm_interop_names);
    try buf.append(allocator, ';');
}

fn hmrInternalReplacements(names: names_mod.HmrRuntimeInternalNames) [18]RuntimeIdentifierReplacement {
    return .{
        .{ .from = "__zntc_g", .to = names.global },
        .{ .from = "__zntc_modules", .to = names.modules },
        .{ .from = "__zntc_hot_cbs", .to = names.hot_callbacks },
        .{ .from = "__zntc_hot_data", .to = names.hot_data },
        .{ .from = "__zntc_schedule", .to = names.schedule },
        .{ .from = "__zntc_reload", .to = names.reload },
        .{ .from = "__zntc_resolveRefresh", .to = names.resolve_refresh },
        .{ .from = "__zntc_isReactRefreshBoundary", .to = names.refresh_boundary },
        .{ .from = "__zntc_refreshTimer", .to = names.refresh_timer },
        .{ .from = "__zntc_enqueueUpdate", .to = names.enqueue_update },
        .{ .from = "__zntc_make_hot", .to = names.make_hot },
        .{ .from = "__zntc_orig_commonJS", .to = names.original_commonjs },
        .{ .from = "__zntc_oc", .to = names.original_commonjs },
        .{ .from = "__zntc_orig_esm", .to = names.original_esm },
        .{ .from = "__zntc_oe", .to = names.original_esm },
        .{ .from = "__zntc_apply_update", .to = names.apply_update },
        .{ .from = "__zntc_fn", .to = names.module_function },
        .{ .from = "__zntc_run", .to = names.run_module },
    };
}

/// Rewrite only HMR lexical references in a compiler-owned template fragment.
/// The scanner leaves property keys such as `g.__zntc_modules` canonical.
pub fn appendHmrInternalNameReferences(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    source: []const u8,
    hmr_names: names_mod.HmrRuntimeInternalNames,
) !void {
    const replacements = hmrInternalReplacements(hmr_names);
    try appendRuntimeWithIdentifierReplacements(buf, allocator, source, &replacements);
}

test "lexical TDZ runtime selected owner renames marker and declaration together" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |minify| {
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(allocator);
        const original = helperName("__tdz", minify);
        try appendRuntimeTemplateWithLocalNameAndReferences(
            &output,
            allocator,
            if (minify) TDZ_RUNTIME_MIN else TDZ_RUNTIME,
            original,
            "selectedTdzOwner",
        );
        try std.testing.expect(std.mem.startsWith(u8, output.items, "var selectedTdzOwner"));
        try std.testing.expect(std.mem.indexOf(u8, output.items, original) == null);
        try std.testing.expect(std.mem.indexOf(u8, output.items, "!==selectedTdzOwner") != null or
            std.mem.indexOf(u8, output.items, "!== selectedTdzOwner") != null);
    }
}

test "HMR helper aliasing preserves canonical global property keys" {
    const allocator = std.testing.allocator;
    var names = names_mod.defaultEsmInteropRuntimeNames(false);
    names.set(.export_helper, "__export$1");
    names.set(.def_prop, "__defProp$1");
    names.set(.to_esm, "__toESM$1");
    names.set(.to_common_js, "__toCommonJS$1");

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    try appendHmrRuntimeWithNames(&output, allocator, false, "__commonJS", "__esm", names);

    try std.testing.expect(std.mem.indexOf(u8, output.items, "g.__export = __export$1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "g.__defProp = __defProp$1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "g.__toESM = __toESM$1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "g.__toCommonJS = __toCommonJS$1;") != null);
}

test "HMR runtime internal aliases preserve public property keys" {
    const allocator = std.testing.allocator;
    var hmr_names: names_mod.HmrRuntimeInternalNames = .{};
    hmr_names.global = "hmr_global_local";
    hmr_names.modules = "hmr_modules_local";
    hmr_names.hot_callbacks = "hmr_callbacks_local";
    hmr_names.hot_data = "hmr_data_local";
    hmr_names.schedule = "hmr_schedule_local";
    hmr_names.reload = "hmr_reload_local";
    hmr_names.resolve_refresh = "hmr_resolve_refresh_local";
    hmr_names.refresh_boundary = "hmr_refresh_boundary_local";
    hmr_names.refresh_timer = "hmr_refresh_timer_local";
    hmr_names.enqueue_update = "hmr_enqueue_update_local";
    hmr_names.make_hot = "hmr_make_hot_local";
    hmr_names.original_commonjs = "hmr_original_commonjs_local";
    hmr_names.original_esm = "hmr_original_esm_local";
    hmr_names.apply_update = "hmr_apply_update_local";

    var runtime: std.ArrayList(u8) = .empty;
    defer runtime.deinit(allocator);
    try appendHmrRuntimeWithInternalNames(
        &runtime,
        allocator,
        false,
        "__commonJS",
        "__esm",
        names_mod.defaultEsmInteropRuntimeNames(false),
        hmr_names,
    );
    try std.testing.expect(std.mem.indexOf(u8, runtime.items, "var hmr_global_local =") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime.items, "var hmr_modules_local = hmr_global_local.__zntc_modules") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime.items, "function hmr_schedule_local") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime.items, "g.__zntc_apply_update = hmr_apply_update_local") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime.items, "var __zntc_g =") == null);
    try std.testing.expect(std.mem.indexOf(u8, runtime.items, "function __zntc_schedule") == null);

    var chunk_register: std.ArrayList(u8) = .empty;
    defer chunk_register.deinit(allocator);
    try appendHmrChunkRegisterWithInternalNames(&chunk_register, allocator, "__commonJS", "__esm", hmr_names);
    try std.testing.expect(std.mem.indexOf(u8, chunk_register.items, "var hmr_global_local =") != null);
    try std.testing.expect(std.mem.indexOf(u8, chunk_register.items, "hmr_global_local.__zntc_modules") != null);
    try std.testing.expect(std.mem.indexOf(u8, chunk_register.items, "var __zntc_modules =") == null);
}

/// Dev-split non-entry chunks only register their local factories with HMR.
pub fn appendHmrChunkRegisterNamed(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    cjs_factory_name: []const u8,
    esm_factory_name: []const u8,
) !void {
    try appendHmrChunkRegisterWithInternalNames(buf, allocator, cjs_factory_name, esm_factory_name, .{});
}

/// Emit a dev-split registration prelude with the same graph-owned names as
/// the entry HMR runtime.
pub fn appendHmrChunkRegisterWithInternalNames(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    cjs_factory_name: []const u8,
    esm_factory_name: []const u8,
    hmr_names: names_mod.HmrRuntimeInternalNames,
) !void {
    var named_template: std.ArrayList(u8) = .empty;
    defer named_template.deinit(allocator);
    var internal_named_template: std.ArrayList(u8) = .empty;
    defer internal_named_template.deinit(allocator);
    try appendHmrTemplateNamed(&named_template, allocator, HMR_CHUNK_REGISTER, cjs_factory_name, esm_factory_name);
    const terminated = if (named_template.items.len > 0 and named_template.items[named_template.items.len - 1] == ';')
        named_template.items[0 .. named_template.items.len - 1]
    else
        named_template.items;
    const replacements = hmrInternalReplacements(hmr_names);
    try appendRuntimeWithIdentifierReplacements(&internal_named_template, allocator, terminated, &replacements);
    try buf.appendSlice(allocator, internal_named_template.items);
    try buf.append(allocator, ';');
}

fn appendHmrTemplateNamed(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    source: []const u8,
    cjs_factory_name: []const u8,
    esm_factory_name: []const u8,
) !void {
    const cjs_marker = "__zntc_hmr_commonjs_factory__";
    const esm_marker = "__zntc_hmr_esm_factory__";
    var cursor: usize = 0;
    while (cursor < source.len) {
        const cjs_rel = std.mem.indexOf(u8, source[cursor..], cjs_marker);
        const esm_rel = std.mem.indexOf(u8, source[cursor..], esm_marker);
        if (cjs_rel == null and esm_rel == null) break;

        const use_cjs = if (cjs_rel) |c| if (esm_rel) |e| c <= e else true else false;
        const rel = if (use_cjs) cjs_rel.? else esm_rel.?;
        const marker = if (use_cjs) cjs_marker else esm_marker;
        const name = if (use_cjs) cjs_factory_name else esm_factory_name;
        const marker_start = cursor + rel;
        try buf.appendSlice(allocator, source[cursor..marker_start]);
        try buf.appendSlice(allocator, name);
        cursor = marker_start + marker.len;
    }
    try buf.appendSlice(allocator, source[cursor..]);
    // HMR_RUNTIME_MIN is an expression without a terminal semicolon. Keep the
    // helper safe to concatenate with the next minified preamble/module token.
    try buf.append(allocator, ';');
}

test "every short name in a runtime text is reserved" {
    const isReserved = @import("../../../../codegen/mangler.zig").isReservedOrGlobal;
    const source = @embedFile("runtime_helpers.zig");
    const isPart = struct {
        fn of(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or c == '$' or c == '_';
        }
    }.of;
    var found: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "//")) continue;
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, line, i, '$')) |start| {
            i = start + 1;
            while (i < line.len and isPart(line[i])) i += 1;
            const name = line[start..i];
            if (name.len < 2 or name.len > 5 or std.ascii.isDigit(name[1]) or (start > 0 and isPart(line[start - 1]))) continue;
            found += 1;
            if (!isReserved(name)) {
                std.debug.print("not in RESERVED_SHORT_NAMES: {s}\n", .{name});
                return error.UnreservedRuntimeName;
            }
        }
    }
    try std.testing.expect(found > 10);
    // The other texts take their names from there.
    inline for (@typeInfo(NAMES).@"struct".decl_names) |name| {
        const value = @field(NAMES, name);
        if (value[0] == '$') try std.testing.expect(isReserved(value));
    }
}

test "guard name selection keeps split raw callsites on the public binding" {
    try std.testing.expectEqualStrings("$zg", guardFunctionName(true, false));
    try std.testing.expectEqualStrings(GUARD_FN_NAME, guardFunctionName(true, true));
    try std.testing.expect(std.mem.indexOf(u8, guardedRuntime(true, true), "function __zntc_guarded") != null);
}

test {
    _ = @import("native_constructor_frame_runtime.zig");
}

test "private field set requires its existing brand before updating the value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]bool{ false, true }) |minify| {
        const helper = if (minify) PRIVATE_FIELD_SET_RUNTIME_MIN else PRIVATE_FIELD_SET_RUNTIME;
        const name = if (minify) NAMES.PRIVATE_FIELD_SET_MIN else "__zntcClassPrivateFieldSet";
        const source = try std.fmt.allocPrint(allocator, "{s}\nconst state=new WeakMap(),owned={{}};state.set(owned,1);" ++
            "function TypeError(){{throw 'source TypeError must not run'}};" ++
            "console.log({s}(state,owned,42),state.get(owned));" ++
            "try{{{s}(state,{{}},9)}}catch(error){{console.log(error.name)}};" ++
            "try{{{s}(state,null,9)}}catch(error){{console.log(error.name)}};", .{ helper, name, name, name });
        const actual = try std.process.run(allocator, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("42 42\nTypeError\nTypeError\n", actual.stdout);
    }
}

/// Private artifact-keyed PM default getter registry.
pub const PM_DEFAULT_RUNTIME = @import("pm_cjs_default_runtime.zig").source;
pub const PM_DEFAULT_RUNTIME_MIN = PM_DEFAULT_RUNTIME;
pub const PM_MODULE_RUNTIME = @import("pm_cjs_module_runtime.zig").source;
