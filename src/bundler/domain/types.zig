//! ZNTC Bundler — 공유 타입 정의
//!
//! 번들러의 모든 모듈이 공유하는 기본 타입.
//! D066 (에러 핸들링), D070 (모듈 ID), D073 (모듈 타입), D079 (import 추출) 설계 반영.

const std = @import("std");
const Span = @import("../../lexer/token.zig").Span;
const plugin = @import("../ports/plugin.zig");
const SourceMapBuilder = @import("../../codegen/sourcemap.zig").SourceMapBuilder;

/// dev mode에서 모듈별 HMR 업데이트 코드 (per-module code).
/// emitter, bundler, incremental 모듈에서 공유.
pub const ModuleDevCode = struct {
    id: []const u8,
    code: []const u8,
    /// Eager 모듈별 standalone source map (V3 JSON). null이면 sourcemap 미수집 혹은 lazy 경로.
    /// HMR 클라이언트가 eval한 코드에 sourceMappingURL data URL로 부착하여
    /// 전체 번들 sourcemap을 재생성하지 않고도 디버거 매핑을 유지한다 (Issue #1248).
    map: ?[]const u8 = null,
    /// Lazy per-module sourcemap builder (Issue #1727 Phase B).
    /// `EmitOptions.lazy_sourcemap = true` 일 때 JSON 을 사전 생성하지 않고 builder 를 이관하여
    /// NAPI getter (`getHmrSourceMap(moduleId)`) 호출 시점에 generateJSON 을 수행한다.
    /// `map` 과 상호 배타 — lazy 경로에선 `sm_builder` 만, eager 경로에선 `map` 만 채워진다.
    sm_builder: ?*SourceMapBuilder = null,
    /// emit 이 이 항목을 변경분으로 표시했는지. false = compiled cache hit(소스 불변) 모듈로,
    /// `code` 는 빈 placeholder 이고 `id` 만 watch 의 graph_changed 감지·캐시 키 정합에 쓰인다.
    /// watch 는 changed=true 만 HMR update 로 올려 변경 안 된 모듈의 phantom update 를 막는다.
    /// 기본 true — initial 빌드/전체 방출(splitting 등 비-게이트 경로) 과 하위호환.
    changed: bool = true,
    /// The module in the graph of the same build.
    module: ModuleIndex = .none,
    /// `PassedExports.seenBy`: the code can change without the text of the module.
    passed_exports: u64 = 0,

    /// 각 항목의 소유 메모리만 해제 (백킹 slice 는 호출자 소유 — 예: ArrayList).
    pub fn freeItems(codes: []const ModuleDevCode, allocator: std.mem.Allocator) void {
        for (codes) |c| {
            allocator.free(c.id);
            allocator.free(c.code);
            if (c.map) |m| allocator.free(m);
            if (c.sm_builder) |sm| sm.destroy(allocator);
        }
    }

    pub fn freeAll(codes: []const ModuleDevCode, allocator: std.mem.Allocator) void {
        freeItems(codes, allocator);
        allocator.free(codes);
    }
};

// ============================================================
// 모듈 ID (D070)
// ============================================================

/// 모듈 그래프에서 모듈을 식별하는 인덱스.
/// NodeIndex, SymbolId, ScopeId와 동일한 u32 enum 패턴.
/// Module Federation 번들 옵션 (#3318 P1-1). zntc.config `mf` 블록의
/// 해석본 — exposes/remotes 는 [{key,value}] 평탄화, shared 는 패키지명만
/// (P1-1 은 경계 식별·표시·안정 ID 만 소비). emit/container 는 P1-2+.
/// `types.zig` 에 둠 — federation.zig·bundler.zig 양쪽 공통(circular 회피).
pub const MfBundleConfig = struct {
    pub const KV = struct { key: []const u8, value: []const u8 };
    pub const SharedEntry = struct {
        name: []const u8,
        singleton: bool = false,
        required_version: ?[]const u8 = null,
        /// `shared.<pkg>.strictVersion`(표준 MF *shareConfig* 개념 —
        /// 표준 sdk ManifestShared 스키마 필드는 아님). manifest 에
        /// additive 게시(producer contract — ManifestShared-typed
        /// consumer 는 무시) + P3-2 빌드타임: strict 선언 + concrete
        /// version 비호환 → 경고 아닌 **fail-fast** 격상(별 PR). 런타임
        /// 강제는 표준 runtime 책임(D1 위임 — share.ts strictVersion→error).
        strict_version: bool = false,
        eager: bool = false,
        /// container 소유 글로벌 식별자(`__mf_shared_<name>`). mfBundleFromDto
        /// 가 1회 생성·소유(freeMfBundle 해제) → P1-2 seam·P1-4 init 은
        /// borrow(재-alloc 0, 누수 0). 단일 규칙=federation.mfSharedGlobalName.
        global_seam: []const u8 = "",
        /// #4-0: 이 shared 가 속할 named share scope. mfBundleFromDto 가
        /// per-shared→번들→"default" 해석 후 항상 owned dup(소유·불변 규칙은
        /// 번들 `share_scope` 와 동일). #4-1 컨테이너 init 다중-scope 해석
        /// (`remoteEntryInitOptions.shareScopeMap[scope]`)에서 소비.
        share_scope: []const u8 = "default",
    };
    name: ?[]const u8 = null,
    /// `{ "./Widget": "./src/Widget.tsx" }` → [{"./Widget","./src/Widget.tsx"}]
    exposes: []const KV = &.{},
    /// `{ remoteA: "remoteA@url" }`
    remotes: []const KV = &.{},
    /// `{ "react": { singleton, requiredVersion, eager } }` → []SharedEntry.
    /// container.init(P1-4)이 host shareScope 에서 이 pkg 를 해석해 글로벌
    /// seam(`__mf_shared_<pkg>`) 채움. 버전 satisfy 판정은 host runtime 책임.
    shared: []const SharedEntry = &.{},
    share_scope: []const u8 = "default",
    /// host shared 협상 순서. emitHostInit 가 `R.init({…,shareStrategy})`
    /// 로 배선 → 표준 @module-federation/runtime 이 협상에 적용(D1 위임).
    /// 기본 "version-first"(runtime default 와 동일). mfBundleFromDto 가
    /// 항상 owned dup(freeMfBundle 대칭, share_scope 동일 패턴).
    share_strategy: []const u8 = "version-first",

    /// Everything in the container that does not come from a module. The places of the exposed files
    /// stay out: they are not in the output, and depend on the folder of the project.
    pub fn containerHash(self: *const MfBundleConfig) u64 {
        var hasher = std.hash.Wyhash.init(0);
        std.hash.autoHashStrat(&hasher, .{ self.name, self.remotes, self.shared, self.share_scope, self.share_strategy }, .Deep);
        for (self.exposes) |expose| std.hash.autoHashStrat(&hasher, expose.key, .Deep);
        return hasher.final();
    }
};

pub const ModuleIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn isNone(self: ModuleIndex) bool {
        return self == .none;
    }

    /// `modules[m.index.toU32()]` 형태의 인덱스 접근용.
    /// `@intFromEnum(m.index)`를 호출부마다 반복하지 않도록 한다 (#1553 항목 2).
    /// `none`에는 호출하지 말 것 — u32::MAX가 반환됨.
    pub inline fn toU32(self: ModuleIndex) u32 {
        return @backingInt(self);
    }

    /// usize 인덱서(ArrayList 등)용 편의.
    pub inline fn toUsize(self: ModuleIndex) usize {
        return @intCast(@backingInt(self));
    }

    /// iteration 시 usize → ModuleIndex 변환. `for (0..graph.moduleCount()) |i|` 패턴용.
    pub inline fn fromUsize(i: usize) ModuleIndex {
        return @fromBackingInt(@intCast(@as(u32, @intCast(i))));
    }
};

// ============================================================
// Alias (resolve.alias)
// ============================================================

/// import 경로 별칭. resolve 시 specifier 앞부분을 치환.
/// 정확 매칭: "react" → "preact/compat"
/// 접두사 매칭: "react/hooks" → "preact/compat/hooks"
///
/// `exact = true` 인 entry 는 prefix 매칭을 건너뛴다 — `from` 과 specifier 가 완전
/// 일치할 때만 적용. `to` 가 디렉토리가 아닌 단일 파일인 경우 prefix 매칭이
/// `from/subpath` → `file.js/subpath` (디렉토리 취급) 으로 깨지므로 명시적 opt-in.
/// `--external-alias` 의 **대체 지정자** 가 방출 가능한 값인지 (#4616).
///
/// 이 값은 `import ... from "<여기>"` / `require("<여기>")` 의 **큰따옴표 문자열 안에 그대로**
/// 들어간다. 원문 `specifier` 는 파서가 이미 받아들인 리터럴에서 왔지만 이건 사용자가 옵션에
/// 직접 쓴 문자열이라, 검증하지 않으면 산출물이 파싱 불가가 되거나 엉뚱한 모듈을 요청한다:
/// - 빈 값 → `import ... from ""` (런타임 `Invalid module specifier`)
/// - `"` 포함 → 문자열 리터럴이 조기 종료돼 **번들 전체가 SyntaxError**
/// - `\` 포함 → `\s` 같은 escape 로 조용히 먹혀 다른 경로를 요청
/// - 개행 → 리터럴 안에서 불법
pub fn isValidExternalAliasTarget(v: []const u8) bool {
    if (v.len == 0) return false;
    for (v) |c| {
        if (c == '"' or c == '\\' or c == '\n' or c == '\r') return false;
    }
    return true;
}

pub const AliasEntry = struct {
    from: []const u8,
    to: []const u8,
    exact: bool = false,
};

/// A host may build an app from a private copy whose files it can rewrite. Paths
/// in the configuration and files outside the app still lead to the originals.
/// Resolving those to the copy keeps every module in the bundle once.
pub const SourceCopy = struct {
    /// Every spelling of the app's root, such as one through a link.
    originals: []const []const u8 = &.{},
    /// Real path of the copy.
    root: []const u8 = "",
    /// The copy lies below `base`, which stands for `top`, the root of the file system.
    base: []const u8 = "",
    top: []const u8 = "",

    /// Directory in `base` for what the host makes of stylesheets around the app. Each result
    /// has the path of its source, followed by one of the suffixes.
    const prepared_dir = std.fs.path.sep_str ++ ".zntc-prepared" ++ std.fs.path.sep_str;
    pub const prepared_css = ".zntc.css";
    pub const prepared_module = ".zntc.js";

    pub fn preparedPath(self: SourceCopy, allocator: std.mem.Allocator, source: []const u8, suffix: []const u8) error{OutOfMemory}!?[]const u8 {
        if (self.base.len == 0) return null;
        // Links around the copy lead out of it, but a path can still be spelled through them.
        const place = if (!std.mem.startsWith(u8, source, self.base))
            if (std.mem.startsWith(u8, source, self.top)) source[self.top.len..] else return null
        else if (std.mem.startsWith(u8, source[self.base.len..], prepared_dir))
            return null
        else
            source[@min(source.len, self.base.len + 1)..];
        return try std.mem.concat(allocator, u8, &.{ self.base, prepared_dir, place, suffix });
    }

    /// Relative names in a prepared stylesheet mean the neighbours of its source. Null for any
    /// other directory.
    pub fn sourceDir(self: SourceCopy, allocator: std.mem.Allocator, dir: []const u8) error{OutOfMemory}!?[]const u8 {
        if (self.base.len == 0 or !std.mem.startsWith(u8, dir, self.base)) return null;
        const rest = dir[self.base.len..];
        if (!std.mem.startsWith(u8, rest, prepared_dir)) return null;
        return try std.mem.concat(allocator, u8, &.{ self.top, rest[prepared_dir.len..] });
    }

    pub fn isSass(path: []const u8) bool {
        const ext = std.fs.path.extension(path);
        return std.mem.eql(u8, ext, ".scss") or std.mem.eql(u8, ext, ".sass");
    }
};

/// Fallback 엔트리 (webpack `resolve.fallback` / Metro `resolver.extraNodeModules` 호환).
/// alias와 달리 일반 해석이 **실패했을 때만** 적용된다 — 설치된 실제 패키지가 있으면 그것이 우선.
/// `to == null`이면 빈 모듈로 대체 (webpack `false` 의미).
pub const FallbackEntry = struct {
    from: []const u8,
    to: ?[]const u8,
};

/// IIFE 포맷 external 전역 매핑 (rollup `output.globals` 호환, #1824).
/// `specifier` (예: "react") → `global_name` (예: "React"). IIFE prologue 의
/// factory 호출 인자로 그대로 사용된다: `var Lib = (function(react){...})(React);`
/// UMD/AMD 는 기존대로 `specifierToParamName` 만으로도 동작하며, 이 매핑은
/// IIFE 에서 "어떤 external 을 어떤 전역에서 읽을지" 를 명시한다.
pub const GlobalEntry = struct {
    specifier: []const u8,
    global_name: []const u8,

    /// `entries` 에서 `specifier` 에 대응되는 전역 이름을 linear search.
    /// 매핑은 보통 수 개 (`--globals react=React react-dom=ReactDOM`) 라
    /// HashMap overhead 보다 linear 가 더 싸다.
    pub fn lookup(entries: []const GlobalEntry, specifier: []const u8) ?[]const u8 {
        for (entries) |g| {
            if (std.mem.eql(u8, g.specifier, specifier)) return g.global_name;
        }
        return null;
    }
};

/// Rollup `manualChunks(id, meta)` 호환 콜백.
/// 모듈 절대경로 `id` 를 받아 청크 이름을 반환하면 그 이름의 manual 청크로 묶인다.
/// null 반환이면 기존 auto 분배. resolver 로 동적 생성된 청크는 `ManualChunkEntry`
/// record 와 동일 파이프라인 (bit 할당 / BFS / transitive dep 포함) 을 탄다.
///
/// `ctx` 는 caller 가 원하는 상태 (TSFN 핸들, 카운터 등) 를 전달.
/// `graph` 는 ModuleLookup opaque — `getModuleInfo` 로 meta 조회용. null 이면 meta 미지원.
pub const ManualChunksResolveFn = *const fn (
    ctx: ?*anyopaque,
    id: []const u8,
    graph: ?*const anyopaque,
    hook_ctx: *plugin.HookContext,
) plugin.PluginError!?[]const u8;

/// Rollup `manualChunks(id, meta)` 의 `meta.getModuleInfo(id)` 반환 타입.
/// 모든 slice 는 graph 수명 동안 borrowed — 추가 alloc/free 없음.
/// NAPI 레이어는 ModuleIndex 배열을 `getModulePathByIndex` 로 순회해 JS string 배열을 만든다.
pub const ModuleInfo = struct {
    id: []const u8,
    importers: []const ModuleIndex,
    dynamic_importers: []const ModuleIndex,
    imported_ids: []const ModuleIndex,
    dynamically_imported_ids: []const ModuleIndex,
    is_entry: bool,
    /// `external` 패턴 매칭으로 번들에 포함되지 않는 모듈인지 여부 (Rollup `isExternal` 호환).
    is_external: bool,
    /// 모듈이 side effect 를 가질 수 있는지 (Rollup `hasModuleSideEffects` 호환).
    has_module_side_effects: bool,
    /// 모듈 source 코드 (Rollup `code` 호환). external / asset / 미파싱 모듈은 null.
    code: ?[]const u8,
    /// tree-shake 후 번들에 포함된 모듈인지 (Rollup `isIncluded` 호환).
    is_included: bool,
    /// 모듈이 export 하는 이름 목록 (Rollup `exports` 호환). default / re-export 별표 모두 포함.
    /// `Module.exported_names` 의 borrow — graph 에서 이미 평탄 투영됨 (#1883).
    /// external 모듈은 빈 슬라이스.
    exports: []const []const u8,
    /// Plugin 이 정의한 synthetic named exports (Rollup `syntheticNamedExports` 호환).
    /// ZNTC 는 plugin 시스템 확장 (#1880) 까지 항상 false. 노출 시그니처만 맞춤.
    synthetic_named_exports: bool,
    /// `this.emitFile` 의 `implicitlyLoadedAfterOneOf` 옵션 결과 (Rollup 호환).
    /// ZNTC 는 plugin context API (#1880) 까지 항상 빈 배열.
    implicitly_loaded_after_one_of: []const ModuleIndex,
    /// 위와 반대 방향 — 이 모듈을 implicitly 로드 후에 로드돼야 하는 모듈들.
    implicitly_loaded_before: []const ModuleIndex,
    /// plugin 이 load hook 에서 부여한 meta (JSON 문자열, Rollup `meta` 호환).
    /// null = 미설정 → JS 측에서 빈 객체 `{}` 로 노출 (#1880 PR2).
    meta: ?[]const u8,
};

/// The manual-chunks callback borrows only these two queries. The graph
/// adapter supplies them once per chunk plan and owns all returned slices.
pub const ModuleLookup = struct {
    context: *const anyopaque,
    info: *const fn (*const anyopaque, []const u8) ?ModuleInfo,
    path: *const fn (*const anyopaque, ModuleIndex) ?[]const u8,
};

pub fn getModuleInfo(opaque_lookup: ?*const anyopaque, id: []const u8) ?ModuleInfo {
    const lookup: *const ModuleLookup = @ptrCast(@alignCast(opaque_lookup orelse return null));
    return lookup.info(lookup.context, id);
}

pub fn getModulePathByIndex(opaque_lookup: ?*const anyopaque, idx: ModuleIndex) ?[]const u8 {
    const lookup: *const ModuleLookup = @ptrCast(@alignCast(opaque_lookup orelse return null));
    return lookup.path(lookup.context, idx);
}

/// 사용자 정의 청크 분할 — Rollup `manualChunks` record form 호환 (#1027).
/// Rollup `{ "vendor": ["lodash", "react"] }` 를 네이티브 슬라이스로 1:1 매핑.
/// 모듈 절대경로에 `patterns` 중 하나가 substring 으로 포함되면 `name` 청크에 할당.
///
/// 매칭된 모듈은 pseudo-entry 로 BFS 에 참여 → transitive dependency 도 자동으로
/// 같은 청크에 따라가고, dynamic import target 도 async chunk 대신 manual 청크에 포함.
/// regex / 순환 의존 diagnostic 은 미구현 (function form 은 `ManualChunksResolveFn`).
pub const ManualChunkEntry = struct {
    name: []const u8,
    patterns: []const []const u8,

    /// 모듈 경로가 어느 entry 에 매칭되는지 찾는다. 없으면 null.
    /// 다중 매칭 시 **먼저 선언된 엔트리** 우선 (사용자 의도 반영).
    pub fn lookup(entries: []const ManualChunkEntry, module_path: []const u8) ?usize {
        for (entries, 0..) |e, i| {
            for (e.patterns) |p| {
                if (std.mem.indexOf(u8, module_path, p) != null) return i;
            }
        }
        return null;
    }
};

// ============================================================
// Import 종류
// ============================================================

/// import문의 종류. 모듈 그래프 엣지 분류에 사용.
pub const ImportKind = enum {
    /// import x from "./foo" / import { a } from "./foo"
    static_import,
    /// import("./foo")
    dynamic_import,
    /// export { x } from "./foo" / export * from "./foo"
    re_export,
    /// import "./foo" (specifier만, 바인딩 없음)
    side_effect,
    /// require("./foo") (CJS)
    require,
    /// new Worker(new URL('./worker.ts', import.meta.url))
    worker,
    /// import.meta.glob("./pages/*.tsx") — Vite 호환
    glob,
    /// require.context("./pages", true, /\.tsx$/, "sync") — webpack/Metro 호환 (#1579)
    require_context,
    /// CSS 본문의 `url(./font.woff2)` / `image-set("a.png" 1x)` 참조 (#4466).
    ///
    /// JS 실행 의존성이 *아니다* — 대상 asset 모듈은 그래프에 등록되어 파일로
    /// emit 되지만, `Module.dependencies` 에는 링크되지 않는다 (resolve_imports
    /// 의 recordResolvedDep 참고). 링크하면 asset 모듈(parseAssetModule 이
    /// module_type 을 .js 로 바꾼다)이 JS 청크 도달성 BFS 에 걸려 죽은
    /// `__commonJS` 래퍼로 번들에 실린다.
    css_url,

    /// CSS 의 `@import "./base.css"` (#4611).
    ///
    /// JS 의 `import "./x.css"` / `import "normalize.css"` 와 **kind 를 나눈다.** 둘 다
    /// 예전엔 `.side_effect` 였는데, 그러면 해석 규칙을 구분할 수 없다 — CSS `@import` 의
    /// base 는 스타일시트 자신의 URL 이라 `url()` 과 같은 URL 참조인 반면, JS 의 bare
    /// `import "normalize.css"` 는 진짜 npm 패키지 지정자다.
    ///
    /// 평가 순서·tree-shaking·external 그룹핑 등 **나머지 동작은 `.side_effect` 와 같다.**
    /// 갈라지는 건 resolve 순서 하나뿐이다 (`isUrlRelativeKind`).
    css_import,

    /// `new URL("./logo.png", import.meta.url)`. Like `css_url`, the file is emitted but it is
    /// no dependency of the JS that names it.
    asset_url,

    /// The target is a file that is emitted and referred to by its URL, not a module that runs.
    pub fn isAssetUrl(self: ImportKind) bool {
        return self == .css_url or self == .asset_url;
    }

    /// importer 본문보다 먼저 평가 효과가 발생해야 하는 정적 ESM 의존성 종류.
    /// `export { x } from`/`export * from`(re_export)도 source 모듈의 side effect 를
    /// eager 초기화해야 하므로 포함한다.
    pub fn isEagerEvalDependency(self: ImportKind) bool {
        return self == .static_import or self == .side_effect or self == .re_export or
            self == .css_import;
    }
};

/// require.context mode. Metro/webpack 명세상 4가지.
pub const RequireContextMode = enum {
    /// 즉시 모든 매칭 파일 require (default, Expo Router 등)
    sync,
    /// dynamic import 로 포함하지만 번들엔 동기 로드 (sync 와 사실상 동일)
    eager,
    /// 각 파일이 개별 chunk (code splitting 필요)
    lazy,
    /// 전체가 하나의 chunk
    lazy_once,
};

// ============================================================
// Export 방식 (CJS/ESM 판별)
// ============================================================

/// 모듈의 export 방식. CJS/ESM 판별에 사용 (esbuild ExportsKind).
pub const ExportsKind = enum {
    /// 아직 결정되지 않음 (script, no module system)
    none,
    /// CommonJS (require, module.exports, exports.x)
    commonjs,
    /// ESM (import/export)
    esm,
    /// ESM + CJS 혼용 (export * from cjs 등)
    esm_with_dynamic_fallback,

    pub fn isEsm(self: ExportsKind) bool {
        return self == .esm or self == .esm_with_dynamic_fallback;
    }
};

/// 모듈 래핑 방식 (esbuild WrapKind).
pub const WrapKind = enum {
    /// 래핑 없음 — ESM 모듈, 스코프 호이스팅 적용
    none,
    /// CJS 래핑 — var require_foo = __commonJS({ ... })
    cjs,
    /// ESM 래핑 — var init_foo = __esm({ ... })
    /// ESM 모듈이 require()로 소비될 때 사용. 지연 초기화 + live binding 보존.
    /// top-level var/function은 래퍼 밖으로 호이스팅, 초기화 코드만 __esm 안에.
    /// CJS 참조: (init_foo(), __toCommonJS(foo_exports))
    /// ESM 참조: init_foo(); 직접 변수 참조
    esm,

    /// 래핑되는 모듈인지 (cjs 또는 esm). scope hoisting 대상이 아님.
    pub fn isWrapped(self: WrapKind) bool {
        return self != .none;
    }
};

/// CJS → ESM interop 모드 (Rolldown Interop).
/// importer의 모듈 정의 형식에 따라 __toESM 호출 방식이 결정됨.
pub const Interop = enum {
    /// __toESM(require_foo()) — __esModule 플래그 존중
    babel,
    /// __toESM(require_foo(), 1) — Node.js ESM 명세 호환 (항상 default: mod 설정)
    node,
};

/// 모듈 정의 형식 (Rolldown ModuleDefFormat).
/// 파일 확장자 · package.json `"type"` · package.json `"module"` 필드로 결정.
/// 두 가지 서로 다른 질문에 답한다 — 섞어 쓰면 #4659 가 재발한다:
///   - `isEsm()`     : 이 파일을 ESM 구문으로 파싱/취급할까?
///   - `isNodeEsm()` : Node 가 이 파일을 ESM 으로 볼까? (CJS interop 모드 판정)
pub const ModuleDefFormat = enum {
    /// 형식 미확정
    unknown,
    /// .cjs 확장자
    cjs,
    /// .cts 확장자
    cts,
    /// package.json "type": "commonjs"
    cjs_package_json,
    /// .mjs 확장자
    esm_mjs,
    /// .mts 확장자
    esm_mts,
    /// package.json "type": "module"
    esm_package_json,
    /// package.json `"module"` 필드를 통해 해석된 ESM 빌드.
    ///
    /// ⚠️ `"module"` 은 **번들러 관례**("여기 ESM 빌드가 있다")이지 Node 의 `"type": "module"`
    /// 이 아니다. Node 는 `"module"` 필드를 읽지 않으므로, 이 파일은 Node 기준으로는 여전히
    /// CJS 다. 따라서 **ESM 으로 파싱**은 하되(`isEsm`), CJS default import 의 Node interop
    /// 의미(`import d from 'cjs'` → `d = module.exports`)는 **적용하지 않는다**(`isNodeEsm`).
    /// 이 구분이 없으면 `@mui/material` 처럼 `"module"` 로 ESM 빌드를 노출하는 패키지가
    /// Babel 형식 CJS(`__esModule` + `exports.default`)를 default import 할 때 함수 대신
    /// 네임스페이스 객체를 받는다 (#4659).
    esm_module_field,

    /// ESM 구문으로 **파싱/취급**할 형식인가. `"module"` 필드 해석분도 포함한다.
    pub fn isEsm(self: ModuleDefFormat) bool {
        return self == .esm_mjs or self == .esm_mts or self == .esm_package_json or
            self == .esm_module_field;
    }

    /// **Node 가** ESM 으로 보는 형식인가. CJS interop 모드(`__toESM(x, 1)`) 판정 전용 —
    /// `"module"` 필드는 Node 가 읽지 않으므로 제외한다. `isEsm` 과 헷갈리지 말 것.
    pub fn isNodeEsm(self: ModuleDefFormat) bool {
        return self == .esm_mjs or self == .esm_mts or self == .esm_package_json;
    }

    pub fn isCommonjs(self: ModuleDefFormat) bool {
        return self == .cjs or self == .cts or self == .cjs_package_json;
    }
};

// ============================================================
// 청크 인덱스 (Code Splitting)
// ============================================================

/// 청크 그래프에서 청크를 식별하는 인덱스.
pub const ChunkIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn isNone(self: ChunkIndex) bool {
        return self == .none;
    }
};

// ============================================================
// 모듈 타입 (D073)
// ============================================================

/// 파일 확장자 또는 설정에 의해 결정되는 모듈 타입.
/// ParserAndGenerator 패턴(rspack)의 기반.
pub const ModuleType = enum {
    js,
    jsx,
    ts,
    tsx,
    json,
    css,
    asset,
    unknown,

    pub const ParserFlags = struct {
        is_ts: bool,
        is_jsx: bool,
    };

    /// 파일 확장자로부터 모듈 타입을 추론한다.
    pub fn fromExtension(ext: []const u8) ModuleType {
        if (std.mem.eql(u8, ext, ".js") or
            std.mem.eql(u8, ext, ".mjs") or
            std.mem.eql(u8, ext, ".cjs"))
        {
            return .js;
        }
        if (std.mem.eql(u8, ext, ".jsx")) return .jsx;
        if (std.mem.eql(u8, ext, ".ts") or
            std.mem.eql(u8, ext, ".mts") or
            std.mem.eql(u8, ext, ".cts"))
        {
            return .ts;
        }
        if (std.mem.eql(u8, ext, ".tsx")) return .tsx;
        if (std.mem.eql(u8, ext, ".json")) return .json;
        if (std.mem.eql(u8, ext, ".css")) return .css;
        return .unknown;
    }

    pub fn fromLoaderString(s: []const u8) ?ModuleType {
        if (std.mem.eql(u8, s, "js")) return .js;
        if (std.mem.eql(u8, s, "jsx")) return .jsx;
        if (std.mem.eql(u8, s, "ts")) return .ts;
        if (std.mem.eql(u8, s, "tsx")) return .tsx;
        return null;
    }

    pub fn isJavaScriptLike(self: ModuleType) bool {
        return switch (self) {
            .js, .jsx, .ts, .tsx => true,
            else => false,
        };
    }

    /// Whether the module becomes statements of a JavaScript output. JSON does: it is
    /// parsed into an ESM AST and shares every later step with a script.
    pub fn emitsJavaScript(self: ModuleType) bool {
        return self.isJavaScriptLike() or self == .json;
    }

    pub fn isTypeScript(self: ModuleType) bool {
        return switch (self) {
            .ts, .tsx => true,
            else => false,
        };
    }

    pub fn isJsx(self: ModuleType) bool {
        return switch (self) {
            .jsx, .tsx => true,
            else => false,
        };
    }

    pub fn toParserFlags(self: ModuleType) ParserFlags {
        return .{
            .is_ts = self.isTypeScript(),
            .is_jsx = self.isJsx(),
        };
    }
};

// ============================================================
// Legal Comments
// ============================================================

/// 라이센스 주석 (@license, @preserve, /*!) 처리 모드.
pub const LegalComments = enum {
    /// 번들은 eof, 개발용 번들은 none
    default,
    /// 모든 legal 주석 제거
    none,
    /// 원래 위치에 보존
    @"inline",
    /// 출력 파일 끝에 모아서 출력
    eof,
    /// `<출력 파일>.LEGAL.txt` 로 옮기고 출력 파일 끝에 그 이름을 적음
    linked,
    /// `<출력 파일>.LEGAL.txt` 로만 추출
    external,

    /// `.default` 를 실제 모드로 해석. 그 외는 그대로.
    pub fn resolveDefault(self: LegalComments, dev_mode: bool) LegalComments {
        if (self != .default) return self;
        return if (dev_mode) .none else .eof;
    }

    pub fn fromString(s: []const u8) ?LegalComments {
        if (std.mem.eql(u8, s, "none")) return .none;
        if (std.mem.eql(u8, s, "inline")) return .@"inline";
        if (std.mem.eql(u8, s, "eof")) return .eof;
        if (std.mem.eql(u8, s, "linked")) return .linked;
        if (std.mem.eql(u8, s, "external")) return .external;
        return null;
    }
};

// ============================================================
// 출력 포맷
// ============================================================

/// 번들 출력 모듈 포맷.
pub const Format = enum {
    esm,
    cjs,
    iife,
    umd,
    amd,

    /// IIFE 계열 포맷 (iife, umd, amd) — 함수 래핑 필요
    pub fn isWrappedFormat(self: Format) bool {
        return switch (self) {
            .iife, .umd, .amd => true,
            .esm, .cjs => false,
        };
    }
};

/// 단일 output emit 설정 — 같은 module graph 에서 N format reemit 시 per-output 분리.
/// 빈 슬라이스 (`BundleOptions.output = &.{}`) 면 `BundleOptions.format`/`globals` 등을
/// fallback 으로 사용 (단일 default config 합성).
pub const OutputConfig = struct {
    format: Format = .esm,
    /// `--globals SPEC=GLOBAL` 매핑 (IIFE/UMD/AMD external → factory param 이름).
    /// rollup `output.globals` 호환.
    globals: []const GlobalEntry = &.{},
};

/// Multi-format emit 의 단일 결과. `BundleResult.outputs_by_format` 의 element.
/// 모든 필드는 allocator 소유. `BundleResult.deinit` 가 일괄 해제.
pub const FormatOutput = struct {
    format: Format,
    output: []const u8,
    sourcemap: ?[]const u8 = null,
};

// ============================================================
// 로더 (Asset Loader)
// ============================================================

/// `--asset-inline-limit` 기본값 (byte). 이 크기 이하의 asset 은 별도 파일 대신
/// data URL 로 인라인된다. Vite `assetsInlineLimit` 과 동일한 4KB (#4466).
///
/// 4KB 근거: base64 는 원본의 약 4/3 크기라 4KB 자산이 ~5.5KB 텍스트가 된다.
/// 그보다 크면 CSS/JS 를 부풀려 첫 페인트를 늦추는 쪽이 손해다.
pub const default_asset_inline_limit: u32 = 4096;

/// 모듈의 로딩 방식. ModuleType(파일의 본질)과 별개로,
/// 번들러가 파일을 어떻게 처리할지 결정한다.
/// --loader:.png=file 같은 CLI 옵션으로 확장자별 오버라이드 가능.
/// 플러그인 API의 load 훅과 1:1 대응 (docs/PLUGINS.md 참고).
pub const Loader = enum {
    /// 기본값 — JS/TS 파싱 파이프라인
    javascript,
    /// JSON 모듈 (기존 처리)
    json,
    /// CSS (미구현, 향후 CSS 번들링)
    css,
    /// 파일을 출력 디렉토리에 복사하고 URL 문자열을 export.
    /// export default "/assets/logo-a1b2c3.png"
    file,
    /// 파일을 base64 data URL로 인라인.
    /// export default "data:image/png;base64,..."
    dataurl,
    /// 파일을 base64 string 으로 인라인 (data URL prefix 없음).
    /// export default "iVBORw0KG..."
    base64,
    /// 파일을 UTF-8 문자열로 export.
    /// export default "file contents..."
    text,
    /// 파일을 base64 인코딩 + __toBinary 런타임 헬퍼로 Uint8Array export.
    /// export default __toBinary("base64...")
    binary,
    /// file과 동일하되 원본 디렉토리 구조를 유지.
    copy,
    /// 빈 모듈 (무시)
    empty,
    /// 알 수 없는 로더 (에러 발생)
    none,

    /// 기본 `.file` 로더가 붙는 바이너리 자산 확장자 (소문자, dot 포함).
    /// 폰트/이미지/미디어 — Vite `KNOWN_ASSET_TYPES` 와 동일 집합.
    ///
    /// 이 목록에 없는 확장자는 여전히 `.none` → `--loader:.ext=<type>` 로 명시해야
    /// 한다. 여기 있는 확장자는 명시 override 가 없으면 `.file` + inline-limit
    /// (`--asset-inline-limit`, 기본 4096B) 적용 대상이다 (#4466).
    pub const default_asset_extensions = [_][]const u8{
        // 이미지
        ".png",  ".jpg",   ".jpeg", ".jfif", ".pjpeg",       ".pjp",
        ".gif",  ".svg",   ".ico",  ".webp", ".avif",        ".bmp",
        // 폰트 — CSS `@font-face { src: url(...) }` 의 주 대상
        ".woff", ".woff2", ".eot",  ".ttf",  ".otf",
        // 미디어
                ".mp4",
        ".webm", ".ogg",   ".mp3",  ".wav",  ".flac",        ".aac",
        ".opus", ".mov",   ".m4a",  ".vtt",
        // 기타
         ".webmanifest", ".pdf",
    };

    /// 확장자에서 기본 로더를 추론한다.
    /// JS/JSON/CSS/TXT 는 해당 로더, 알려진 바이너리 자산은 .file,
    /// 나머지는 .none (--loader로 명시 필요).
    ///
    /// 확장자 비교는 ASCII case-insensitive — `LOGO.PNG` 도 자산으로 인식한다
    /// (파일시스템이 대소문자를 보존하는 macOS/Windows 대비).
    pub fn fromExtension(ext: []const u8) Loader {
        if (std.mem.eql(u8, ext, ".ts") or
            std.mem.eql(u8, ext, ".tsx") or
            std.mem.eql(u8, ext, ".js") or
            std.mem.eql(u8, ext, ".jsx") or
            std.mem.eql(u8, ext, ".mjs") or
            std.mem.eql(u8, ext, ".mts") or
            std.mem.eql(u8, ext, ".cjs") or
            std.mem.eql(u8, ext, ".cts"))
        {
            return .javascript;
        }
        if (std.mem.eql(u8, ext, ".json")) return .json;
        if (std.mem.eql(u8, ext, ".css")) return .css;
        if (std.mem.eql(u8, ext, ".txt")) return .text;
        for (default_asset_extensions) |asset_ext| {
            if (std.ascii.eqlIgnoreCase(ext, asset_ext)) return .file;
        }
        return .none;
    }

    /// 문자열에서 Loader enum으로 변환 (CLI 파싱용).
    /// JS 계열 문자열(js/jsx/ts/tsx)은 ParsedLoader가 module_type으로 처리한다.
    pub fn fromString(s: []const u8) ?Loader {
        if (std.mem.eql(u8, s, "file")) return .file;
        if (std.mem.eql(u8, s, "dataurl")) return .dataurl;
        if (std.mem.eql(u8, s, "base64")) return .base64;
        if (std.mem.eql(u8, s, "text")) return .text;
        if (std.mem.eql(u8, s, "binary")) return .binary;
        if (std.mem.eql(u8, s, "copy")) return .copy;
        if (std.mem.eql(u8, s, "json")) return .json;
        if (std.mem.eql(u8, s, "css")) return .css;
        if (std.mem.eql(u8, s, "empty")) return .empty;
        return null;
    }

    /// asset 로더인지 (file/dataurl/base64/text/binary/copy/empty).
    /// JS/JSON/CSS가 아닌 로더.
    pub fn isAsset(self: Loader) bool {
        return switch (self) {
            .file, .dataurl, .base64, .text, .binary, .copy, .empty => true,
            else => false,
        };
    }
};

pub const ParsedLoader = struct {
    loader: Loader,
    module_type: ?ModuleType = null,
    /// 사용자가 `--loader:.ext=…` 로 **명시**한 로더인가. 확장자 기본 테이블에서
    /// 추론된 것이면 false.
    ///
    /// `--asset-inline-limit` 은 명시 지정을 존중해 이 값이 true 면 인라인하지
    /// 않는다 — `--loader:.png=file` 을 준 사용자가 작은 png 를 data URL 로
    /// 돌려받으면 놀라기 때문 (#4466).
    explicit: bool = false,

    pub fn fromExtension(ext: []const u8) ParsedLoader {
        const loader = Loader.fromExtension(ext);
        return .{
            .loader = loader,
            .module_type = if (loader == .javascript) ModuleType.fromExtension(ext) else null,
        };
    }

    pub fn fromString(s: []const u8) ?ParsedLoader {
        if (ModuleType.fromLoaderString(s)) |module_type| {
            return .{ .loader = .javascript, .module_type = module_type, .explicit = true };
        }
        const loader = Loader.fromString(s) orelse return null;
        return .{
            .loader = loader,
            .module_type = null,
            .explicit = true,
        };
    }
};

/// --loader:.ext=type CLI 옵션 하나를 나타내는 쌍.
pub const LoaderOverride = struct {
    /// 확장자 (dot 포함, 예: ".png")
    ext: []const u8,
    /// 적용할 로더
    loader: Loader,
    /// JS 계열 loader 문자열이 선택한 source type.
    module_type: ?ModuleType = null,
};

// ============================================================
// Import 레코드 (D079)
// ============================================================

/// AST에서 추출한 단일 import/export 정보.
/// import_scanner가 AST 순회로 수집하고, 모듈 그래프가 resolve에 사용.
pub const ImportRecord = struct {
    /// external emit 에 쓸 지정자 — `--external-alias` 대상이면 그 이름, 아니면 원문 (#4616).
    pub fn externalName(self: *const @This()) []const u8 {
        return self.external_specifier orelse self.specifier;
    }

    /// Exact current static module-source literal. Parser/scanner constructors
    /// capture it directly; syntax refresh transfers the current AST anchor.
    source_node: @import("../../parser/ast.zig").NodeIndex = .none,
    /// Exact source import() expression, assigned when its AST node is created.
    call_node: @import("../../parser/ast.zig").NodeIndex = .none,
    callsite_lowered: bool = false,
    /// No import in the source: linking added it for code it generated in this module.
    added_by_linker: bool = false,
    /// Exact compiler-created PM namespace callsite; no name-based recovery.
    pm_namespace_projection: ?struct {
        path_node: @import("../../parser/ast.zig").NodeIndex,
        init_node: @import("../../parser/ast.zig").NodeIndex,
        namespace_node: @import("../../parser/ast.zig").NodeIndex,
        asynchronous_node: @import("../../parser/ast.zig").NodeIndex,
        target_owner: @import("graph/module.zig").SemanticOwnerToken,
        target_init: @import("../../semantic/symbol.zig").SymbolId,
        target_namespace: @import("../../semantic/symbol.zig").SymbolId,

        helper_read: @import("../../parser/ast.zig").NodeIndex,
        call_node: @import("../../parser/ast.zig").NodeIndex,
        helper_local: @import("../../semantic/symbol.zig").SymbolId,
        scope: @import("../../semantic/scope.zig").ScopeId,
        helper_owner: @import("graph/module.zig").SemanticOwnerToken,
    } = null,

    /// 원본 import 경로 (예: "./foo", "react", "../utils")
    specifier: []const u8,
    /// import 종류
    kind: ImportKind,
    /// 소스 코드에서의 위치 (에러 메시지용)
    span: Span,
    /// worker: new URL(...) 전체 범위 (리라이트 대상)
    url_span: ?Span = null,
    /// worker: `new Worker(url, { type: 'module' })` — ESM 으로 방출한다 (#4603).
    worker_module: bool = false,
    /// resolve 완료 후 채워지는 모듈 인덱스
    resolved: ModuleIndex = .none,
    /// resolve는 성공했지만 `sideEffects:false` lazy barrel 최적화로 target module graph
    /// 등록만 미룬 record. 성공 resolve와 실제 unresolved를 구분해 IIFE emit 진단이
    /// unused re-export를 오탐하지 않도록 한다.
    is_lazy_resolved: bool = false,
    /// TypeScript import whose bindings are all used only as types in the
    /// source: TypeScript drops the whole import, so its module is neither
    /// resolved nor evaluated (like `import type`, #5581).
    ts_elided: bool = false,
    /// Known source-level result for tree-shaker evaluation: every binding in
    /// this import record is type-only. Kept separate from `ts_elided` because
    /// `verbatimModuleSyntax` preserves the emitted import while its bindings
    /// still do not require TypeScript evaluation semantics. Null means the
    /// parse-time reference fallback must decide.
    ts_all_bindings_type_only: ?bool = null,
    /// --external로 명시적으로 제외된 모듈 (resolve 실패와 구분)
    is_external: bool = false,
    /// external 로 방출할 때 쓸 **대체 지정자** (`--external-alias:K=V`, #4616).
    ///
    /// rollup `output.paths` / webpack object-form `externals` 대응. null 이면 원문을 쓴다.
    ///
    /// ⚠️ 원문 `specifier` 를 덮어쓰지 않고 **별도 필드**로 둔다. 원문은 worker_map 키와
    /// CSS span 치환의 조회 키라, 고치면 lookup 이 어긋나 원문이 그대로 방출된다(= 404).
    /// #4604 1차 시도가 정확히 이걸로 깨졌다. 그래프 identity 도 원문 기준을 유지한다
    /// (rollup 도 `output.paths` 는 emit 만 바꾸고 module id 는 그대로다).
    external_specifier: ?[]const u8 = null,
    /// resolve 가 hard-error 로 확정 실패한 record. 성공(resolved 설정)·external·
    /// lazy 와 마찬가지로 "재resolve 불필요" 상태 마커. 이게 없으면
    /// shouldResolveRecordForModule / resolveModuleImports 가 resolved==.none 만 보고
    /// 이미 실패 처리된 record 를 미처리로 오판해 재resolve → 진단 중복 출력 (#3966 후속).
    resolve_failed: bool = false,
    /// 이 record 의 해석 실패가 사용자 `--alias`/`--fallback` 대상의 실패였다 (#4606).
    /// browser 의 Node 빌트인 빈 모듈 대체가 명시 매핑까지 삼키지 않게 한다.
    mapped_target_missing: bool = false,
    /// try-block 안의 `require("xxx")` 또는 동적 `import("xxx")` —
    /// resolve 실패 시 hard error 가 아니라 warning 으로 격하하고 stub 으로 대체.
    /// follow-redirects/debug.js 같은 Metro 식 optional dep 패턴 지원
    /// (try { require("debug") } catch {}).
    is_optional: bool = false,
    /// glob: eager import 여부 (import.meta.glob의 { eager: true } 옵션)
    glob_eager: bool = false,
    /// glob: import할 export 이름 (import.meta.glob의 { import: "default" } 옵션)
    glob_import_name: ?[]const u8 = null,
    /// glob: 확장된 매칭 파일 목록 (resolve 후 graph가 설정)
    glob_matches: ?[]const []const u8 = null,
    /// require.context: recursive flag (default true) — `require.context(dir, recursive)` 두 번째 인자
    context_recursive: bool = true,
    /// require.context: filter regex 패턴 본문 (slashes 제외, default `^\./.*$`).
    /// `/foo\.tsx?$/i` 의 `foo\.tsx?$` 부분.
    context_filter: ?[]const u8 = null,
    /// require.context: filter regex flags (default 빈 string).
    /// `/foo/im` 의 `im` 부분. flags 차이로 dependency identity 가 달라진다 (Metro 동작).
    context_filter_flags: ?[]const u8 = null,
    /// require.context: code splitting mode (default sync)
    context_mode: RequireContextMode = .sync,
    /// require.context: invalid arguments 발견 시 reason. graph 단계에서 BundlerDiagnostic 으로
    /// 변환되어 사용자에게 표시. null 이면 valid.
    context_invalid_reason: ?[]const u8 = null,
    /// dynamic import(): specifier 가 비-literal(변수/템플릿/연결)이라 정적 분석
    /// 불가 시 reason. graph resolve 단계에서 warning diagnostic 으로 변환.
    /// 이 record 는 resolved=.none 유지 → chunk/codegen 이 무시(원본 import()
    /// 가 네이티브 런타임 import() 로 그대로 passthrough). null = literal/valid.
    dynamic_invalid_reason: ?[]const u8 = null,
    /// `import()`: the second argument says nothing but attributes.
    has_attributes: bool = false,
    /// How `with { type: "…" }` asks for the file to be read.
    attribute_type: ?@import("../../parser/scan_results.zig").ImportAttributeType = null,
    /// `import defer` or `import.defer()`. The bundle evaluates the module right away.
    is_deferred: bool = false,
    /// require.context: 매칭된 파일 목록. host plugin (`resolveContext`) 또는 내장 fallback 이
    /// graph 단계에서 채운다. codegen 이 이 목록을 보고 webpackContext 함수를 emit (Phase 3).
    /// null = 아직 평가 안 됨, &.{} = 매칭 0개 (empty context).
    context_matches: ?[]const []const u8 = null,
    /// require.context: context_matches 와 1:1 매핑되는 resolved abs path. Phase 4 의
    /// `applyContextDepResults` 가 채움 (parse_arena 소유). codegen 의 webpackContext IIFE 가
    /// 매치별 `__zntc_modules[<abs_path>].fn()` 호출에 사용. RN/Hermes runtime 이 raw `require()` 를
    /// 못 받기 때문에 wrapper module 호출로 emit (#1579 Phase 4 follow-up).
    /// element 가 null = 해당 매치 resolve 실패 (codegen 이 throw stub 으로 emit).
    context_resolved_paths: []const ?[]const u8 = &.{},
    /// require.context: context_resolved_paths 와 1:1. emitter 가 emit 직전에 linker 로
    /// 계산한 매치 모듈의 init-call 참조 문자열 — `(init_X(),__toCommonJS(exports_X))`.
    /// code_splitting / production 단일번들에서 `__zntc_modules[id]`(단일번들 dev HMR 전용,
    /// 청크 경계 미지원)를 대체한다(issue #4039 + production require.context). null = 미계산
    /// (dev 단일번들 → codegen 이 `__zntc_modules` fallback). emit 후 emitter 가 free.
    context_init_refs: []const ?[]const u8 = &.{},
    /// require/dynamic import call 이 function/arrow/method/getter body 안에 있어
    /// 호출 시점에만 평가되는 lazy callback 인지. RN core `index.js` 의
    /// `get DevSettings() { return require(...).default }` 같은 lazy getter 패턴
    /// (#2681). graph reachability 분석이 이 flag 를 보고 호출 사이트가 reachable
    /// 일 때만 source 모듈을 included 처리.
    in_lazy_callback: bool = false,
    /// CSS `@import` 의 specifier 끝 이후 ~ `;` 직전 까지의 raw tail
    /// (예: ` print`, ` layer(reset)`, ` supports(display:flex) screen`).
    /// `is_external` external @import 보존 시 그대로 재출력해 media-query/
    /// layer/supports semantic 을 유지 (esbuild parity). JS record 는 미사용
    /// — 빈 string default.
    css_condition_tail: []const u8 = "",
    /// `.css_url` / `.asset_url` 전용 — specifier 뒤에 붙어 있던 `?query` / `#fragment`
    /// 원문 (예: `url(./f.ttf?#iefix)` → `"?#iefix"`, `url(./i.svg#icon)` →
    /// `"#icon"`). specifier 는 suffix 를 뗀 파일 경로라 resolve 가 성공하고,
    /// emit 시 재작성된 URL 뒤에 이 suffix 를 그대로 다시 붙인다 (#4466).
    /// IE9 `?#iefix` 훅과 SVG fragment 참조를 보존하기 위함. JS record 는 미사용.
    css_url_suffix: []const u8 = "",
    /// `.asset_url`: the module of the file. `resolved` stays empty, since everything that
    /// follows it takes the target for JS that runs.
    asset_path: ?[]const u8 = null,
};

// ============================================================
// 번들러 진단 정보 (D066)
// ============================================================

/// 번들러 에러/경고.
/// esbuild의 suggestion + Bun의 step enum 설계.
pub const BundlerDiagnostic = struct {
    /// Source location sealed while an isolated worker graph still owns its
    /// source. Never interpret worker offsets against a parent module's text.
    pub const CapturedLocation = struct {
        span: Span,
        source_length: usize,
        line: u32,
        column: u32,
    };
    captured_location: ?CapturedLocation = null,
    /// The producer could not supply a required output (e.g. a Worker
    /// script). Even an unresolved_import cannot be left external then.
    blocks_output: bool = false,

    /// 에러 코드 (프로그래밍적 처리용)
    code: ErrorCode,
    /// 심각도
    severity: Severity,
    /// 에러 메시지
    message: []const u8,
    /// 에러가 발생한 파일 경로
    file_path: []const u8,
    /// 소스 코드에서의 위치
    span: Span,
    /// 어느 단계에서 발생했는지 (Bun ParseTask.Error.Step 참고)
    step: Step,
    /// 해결 제안 (예: "Did you mean './foo.js'?")
    suggestion: ?[]const u8 = null,
    /// Where a plugin hook threw.
    stack: ?[]const u8 = null,

    pub const ErrorCode = enum {
        /// import 경로를 resolve할 수 없음
        unresolved_import,
        /// export 이름을 찾을 수 없음
        missing_export,
        /// 한 이름이 2개 이상의 서로 다른 `export *` 소스에서 도달 — ESM spec(ResolveExport
        /// ambiguity)상 접근 불가. named import = error, namespace 멤버 = undefined. #3982
        ambiguous_export,
        /// import 바인딩/namespace 멤버 변형(`marker = v`/`ns.x = v`/`delete ns.x`). ESM:
        /// import 바인딩 read-only, namespace 객체 sealed. esbuild/rolldown parity (#4020).
        assign_to_import,
        /// 순환 참조 감지
        circular_dependency,
        /// re-export source가 자기 자신으로 resolve (alias/plugin 잘못)
        circular_reexport,
        /// 파일 파싱 실패
        parse_error,
        /// 파일 읽기 실패
        read_error,
        /// resolve 중 메모리 부족
        resolve_error,
        /// JSON 파싱 실패
        json_parse_error,
        /// 확장자에 대한 로더 미설정 (esbuild 호환: "No loader is configured for ...")
        no_loader,
        /// require.context 인자가 invalid (Phase 1 의 context_invalid_reason 노출). #1579
        require_context_invalid,
        /// require.context 매칭 핸들러 미구현 (host plugin resolveContext hook 없음). #1579 / #1771
        require_context_no_handler,
        /// JS/native plugin hook throw/reject 실패. #1902
        plugin_error,
        /// `output.exports = "default"` 모드 + named export 섞임. Rollup 도 동일 케이스 throw. #2159
        output_exports_conflict,
        /// `import defer` of a module that the bundle evaluates right away. warning severity.
        import_defer_ignored,
        /// The format does not fit the extension of the output or another option. warning severity.
        output_format_conflict,
        /// `with { type: "css" }` of a stylesheet that cannot be constructed.
        css_import_unsupported,
        /// CJS 모듈이 top-level await 를 쓰는 모듈을 **동기 require** 로 소비 (#4598).
        /// Node 도 같은 위상을 `ERR_REQUIRE_ASYNC_MODULE` 로 거부한다 — 동기 require 는
        /// 비동기 초기화를 기다릴 수단이 없어 초기화 전 exports 를 읽는다.
        require_async_module,
        /// `@jsx` / `@jsxFrag` pragma 가 있는데 effective JSX runtime 이 automatic — classic
        /// factory 가 무시됨 (D026). warning severity.
        jsx_pragma_ignored,
        /// ES2025 regex inline modifier `(?ims-ims:...)` 를 미지원 타겟에서 사용 — lowering
        /// 부재로 verbatim 패스스루, 구형 엔진 SyntaxError (#4210). warning severity.
        regex_modifier_unsupported,
        /// dynamic eval/with 가 보이는 program-level Math binding 때문에 exponentiation
        /// lowering 을 보존함 — configured target 에서 `**` syntax 가 남을 수 있음.
        exponentiation_dynamic_scope,
        /// `with` 안의 lexical capture lowering 을 보존함 — configured target 에서
        /// arrow/class/object-method syntax 가 남을 수 있음.
        arrow_dynamic_scope,
        /// 동적 direct eval 에 노출될 capture alias 때문에 arrow lowering 을 보존함.
        arrow_dynamic_eval,
        /// Moving a static initializer would change its direct-eval/with environment.
        static_initializer_dynamic_scope,
        /// Dynamic capture retention cannot keep target-unsupported private syntax.
        arrow_private_dynamic_scope,
        loop_dynamic_scope,
        generator_native_lexical_resume,
        generator_native_lexical_nesting,
        class_heritage_eval,
        /// strict 코드의 직접 eval 이 낮춘 화살표·async·generator 안에서 `arguments` 를 읽음. warning severity.
        lowered_eval_arguments,
        /// 직접 eval 이 있는 모듈의 최상위 이름을 다른 모듈과 겹쳐서 바꿈 — eval 은 원래 이름으로
        /// 다른 모듈의 값을 읽는다. warning severity.
        eval_reads_renamed_binding,
        /// sloppy 모듈의 `with` 문이 ESM 출력(모듈로 로드하면 strict)에 들어감 (#5455). warning severity.
        with_in_esm_output,
        /// export 선언 안 top-level await 를 async 함수 없는 타겟에서 번들 — 기다릴
        /// 수단이 없어 낮출 수 없다 (#5564). error severity (transpile 의 ZNTC0001 과 동일).
        top_level_await_target,
        /// Computed accessor object retained in its actual with environment.
        object_accessor_with_scope,
        object_accessor_eval_scope,
    };

    pub const Severity = enum {
        @"error",
        warning,
        info,
    };

    pub const Step = enum {
        resolve,
        parse,
        transform,
        link,
        emit,
    };
};

// ============================================================
// 공유 유틸리티
// ============================================================

/// []const u8 문자열을 사전순으로 비교하는 comparator.
/// 결정론적 출력을 위한 정렬에 사용 (cross-chunk import/export 이름 등).
pub fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// 모듈 경로에서 prefix_xxx 형태의 변수명을 생성한다.
/// 공통 로직: node_modules 이후 경로 추출 → 확장자 제거 → 비식별자 문자를 _로 치환.
fn makeVarNameWithPrefix(allocator: std.mem.Allocator, path: []const u8, prefix: []const u8) ![]const u8 {
    const nm = "node_modules" ++ std.fs.path.sep_str;
    const significant = if (std.mem.lastIndexOf(u8, path, nm)) |pos|
        path[pos + nm.len ..]
    else
        std.fs.path.basename(path);

    const without_ext = if (std.mem.lastIndexOf(u8, significant, ".")) |dot|
        significant[0..dot]
    else
        significant;

    var name: std.ArrayList(u8) = .empty;
    try name.appendSlice(allocator, prefix);
    for (without_ext) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_') {
            try name.append(allocator, c);
        } else {
            try name.append(allocator, '_');
        }
    }
    return name.toOwnedSlice(allocator);
}

/// CJS 래핑용 변수명. "lib/foo-bar.cjs" → "require_foo_bar"
pub fn makeRequireVarName(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    return makeVarNameWithPrefix(allocator, path, "require_");
}

/// WrapESM 모듈의 init 함수 변수명 생성 (e.g. "init_foo_bar")
pub fn makeInitVarName(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    return makeVarNameWithPrefix(allocator, path, "init_");
}

/// WrapESM 모듈의 exports namespace 변수명 생성 (e.g. "foo_bar_exports")
pub fn makeExportsVarName(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    return makeVarNameWithPrefix(allocator, path, "exports_");
}

/// (#4587 target a) preserve-modules CJS 라이브 바인딩 소비자의 namespace holder 변수명
/// (`const ns_foo = require("./foo.js")`). "lib/foo-bar.mjs" → "ns_foo_bar".
pub fn makeNsVarName(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    return makeVarNameWithPrefix(allocator, path, "ns_");
}

/// dev mode: `(__zntc_modules["<dev_id>"].fn(), __toCommonJS(__zntc_modules["<dev_id>"].exports))`
/// HMR에서 new Function()이 번들 스코프 밖에서 실행되므로 레지스트리 동적 lookup 사용.
/// require_rewrites(metadata.zig) 및 default re-export(esm_wrap.zig)에서 공유.
pub fn fmtDevRequireExpr(allocator: std.mem.Allocator, dev_id: []const u8, to_common_js_name: []const u8) ![]const u8 {
    return fmtDevRequireExprNamed(allocator, dev_id, "__zntc_modules", to_common_js_name);
}

pub fn fmtDevRequireExprNamed(allocator: std.mem.Allocator, dev_id: []const u8, modules_name: []const u8, to_common_js_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "({s}[\"{s}\"].fn(), {s}({s}[\"{s}\"].exports))", .{ modules_name, dev_id, to_common_js_name, modules_name, dev_id });
}

/// dev mode: `__zntc_modules["<dev_id>"].fn` — factory function reference (호출 없음).
/// callee 자리에 그대로 끼워 넣을 때 사용 (e.g. `<ref>().Animated.Value`).
pub fn fmtDevRequireRef(allocator: std.mem.Allocator, dev_id: []const u8) ![]const u8 {
    return fmtDevRequireRefNamed(allocator, dev_id, "__zntc_modules");
}

pub fn fmtDevRequireRefNamed(allocator: std.mem.Allocator, dev_id: []const u8, modules_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}[\"{s}\"].fn", .{ modules_name, dev_id });
}

/// dev mode: `(__zntc_modules["<dev_id>"].fn())` — paren-wrapped call expression.
/// require_rewrites 등 expression 위치에 직접 치환할 때 사용.
pub fn fmtDevRequireCallExpr(allocator: std.mem.Allocator, dev_id: []const u8) ![]const u8 {
    return fmtDevRequireCallExprNamed(allocator, dev_id, "__zntc_modules");
}

pub fn fmtDevRequireCallExprNamed(allocator: std.mem.Allocator, dev_id: []const u8, modules_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "({s}[\"{s}\"].fn())", .{ modules_name, dev_id });
}

/// npm 패키지 specifier를 UMD/AMD factory 매개변수명으로 변환.
/// "react" → "React", "react-dom" → "ReactDOM", "lodash/fp" → "LodashFp"
/// PascalCase 변환 + 특수문자 제거. 호출자가 반환값을 소유.
pub fn specifierToParamName(allocator: std.mem.Allocator, specifier: []const u8) ![]const u8 {
    // 스코프 패키지: @scope/name → name 부분만 사용
    const base = if (std.mem.indexOfScalar(u8, specifier, '/')) |slash| blk: {
        if (specifier.len > 0 and specifier[0] == '@') {
            break :blk specifier[slash + 1 ..];
        }
        break :blk specifier;
    } else specifier;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var capitalize_next = true; // PascalCase: 첫 글자 대문자
    for (base) |c| {
        // Every byte that cannot be in a name ends a word, like the colon of `node:path`.
        if (c < 0x80 and !std.ascii.isAlphanumeric(c) and c != '_' and c != '$') {
            capitalize_next = true;
            continue;
        }
        if (buf.items.len == 0 and std.ascii.isDigit(c)) try buf.append(allocator, '_');
        if (capitalize_next) {
            try buf.append(allocator, std.ascii.toUpper(c));
            capitalize_next = false;
        } else {
            try buf.append(allocator, c);
        }
    }
    if (buf.items.len == 0) try buf.append(allocator, '_');
    return try buf.toOwnedSlice(allocator);
}

/// Span을 u64 키로 변환. 번들러 전역에서 식별자/노드를 고유 식별하는 데 사용.
/// binding_scanner, linker 등에서 동일 함수를 공유하여 키 불일치 방지.
pub fn spanKey(span: Span) u64 {
    return @as(u64, span.start) << 32 | span.end;
}

/// 복합 키 바이트를 `dst`에 기록: [4 bytes module_index][0x00][name bytes].
/// `dst.len == 5 + name.len` 이어야 한다. `makeModuleKey`/`ModuleKey.make` 공용.
fn writeModuleKeyInto(dst: []u8, module_index: u32, name: []const u8) void {
    @memcpy(dst[0..4], std.mem.asBytes(&module_index));
    dst[4] = 0;
    @memcpy(dst[5..], name);
}

/// 모듈 인덱스 + 이름 → 복합 키 (힙 할당). linker/tree_shaker의 export 맵에서 사용.
/// 형식: [4 bytes module_index][0x00][name bytes]
pub fn makeModuleKey(allocator: std.mem.Allocator, module_index: u32, name: []const u8) ![]const u8 {
    const buf = try allocator.alloc(u8, 5 + name.len);
    writeModuleKeyInto(buf, module_index, name);
    return buf;
}

/// 모듈 인덱스 + 이름 → 복합 키 (조회/저장용 임시 키). 키 형식은 `makeModuleKey`와 동일:
/// [4 bytes module_index][0x00][name bytes].
///
/// 이름이 내부 스택 버퍼(251바이트)에 맞으면 **할당 없이** 버퍼를 쓰고, 초과하면 heap으로
/// spill 한다. export/import 이름은 문자열 리터럴(`export { x as "..." }`)로 길이 제한이
/// 없으므로, 고정 버퍼 + `std.debug.assert`(fast에서 소거됨) 만으로는 stack-smashing
/// 위험이 있었다. spill 된 메모리는 `deinit`으로 해제해야 한다.
///
/// 사용 패턴:
/// ```
/// var mk: types.ModuleKey = .{};
/// defer mk.deinit(allocator);
/// const key = try mk.make(allocator, module_index, name);
/// ```
pub const ModuleKey = struct {
    /// Starting from `.{}` clears the whole buffer, and every lookup makes a key: with
    /// 4 KiB this took more than a quarter of the time of tree shaking.
    buf: [256]u8 = undefined,
    /// 이름이 버퍼를 초과할 때만 set 되는 heap 할당분. `deinit`에서 해제.
    spill: ?[]u8 = null,

    pub fn make(self: *ModuleKey, allocator: std.mem.Allocator, module_index: u32, name: []const u8) std.mem.Allocator.Error![]const u8 {
        const total = 5 + name.len;
        const dst = if (total <= self.buf.len)
            self.buf[0..total]
        else dst: {
            const spilled = try allocator.alloc(u8, total);
            self.spill = spilled;
            break :dst spilled;
        };
        writeModuleKeyInto(dst, module_index, name);
        return dst;
    }

    /// `make`의 **조회 전용** 편의판: OOM 시 빈 키를 반환한다. 실제 키는 최소 5바이트라
    /// 빈 키는 어떤 키와도 일치하지 않으므로 해시맵 조회에서 항상 miss → 안전한 폴백.
    /// 캐시/맵에 *저장*하는 경로엔 쓰지 말 것(빈 키로 저장하면 충돌) — `make` + 명시적 처리.
    pub fn makeOrEmpty(self: *ModuleKey, allocator: std.mem.Allocator, module_index: u32, name: []const u8) []const u8 {
        return self.make(allocator, module_index, name) catch &[_]u8{};
    }

    pub fn deinit(self: *ModuleKey, allocator: std.mem.Allocator) void {
        if (self.spill) |spilled| {
            allocator.free(spilled);
            self.spill = null;
        }
    }
};

/// Vite 식 query-suffix import (#4467).
///
/// `import txt from "./a.txt?raw"` 처럼 specifier 뒤에 붙는 query 로 로딩 방식을
/// 지정하는 관용구. Vite 생태계 문서·레시피가 널리 쓴다 (monaco 의 워커 셋업 등).
///
/// 표준 대체가 있는 것도 있지만(`?url` ≈ `new URL(f, import.meta.url)`), 라이브러리
/// 문서가 이 형태를 전제해서 마이그레이션 마찰이 된다.
pub const ViteQuery = enum {
    /// `?raw` — 파일 내용을 문자열로 인라인 (default export).
    raw,
    /// `?url` — 자산으로 방출하고 URL 문자열을 export. inline-limit 무시(항상 URL).
    url,
    /// `?inline` — data URL 로 인라인.
    inline_,
    /// `?worker` — Worker 생성자 함수를 default export.
    worker,
    /// `?sharedworker` — SharedWorker 생성자 함수를 default export.
    /// `.worker` 와 합치면 `sw.port` 가 없는 일반 Worker 가 나가 조용히 깨진다.
    shared_worker,

    /// specifier / path 의 query 에서 Vite suffix 를 뽑는다. 없으면 null.
    ///
    /// query 는 `&` 로 여러 토큰이 올 수 있다 (`?worker&inline`). 알려진 토큰을
    /// 하나라도 만나면 그것으로 판정하며, worker 가 가장 강하다(다른 토큰과 조합돼도
    /// worker 로 취급 — Vite 동일).
    pub fn fromPath(path: []const u8) ?ViteQuery {
        const q = std.mem.indexOfScalar(u8, path, '?') orelse return null;
        const end = std.mem.indexOfScalarPos(u8, path, q, '#') orelse path.len;
        if (q + 1 >= end) return null;
        const query = path[q + 1 .. end];

        var found: ?ViteQuery = null;
        var it = std.mem.tokenizeScalar(u8, query, '&');
        while (it.next()) |tok| {
            // `?worker` 는 다른 토큰과 조합돼도(`?worker&inline`) worker 가 이긴다.
            if (std.mem.eql(u8, tok, "worker")) return .worker;
            if (std.mem.eql(u8, tok, "sharedworker")) return .shared_worker;
            if (found != null) continue;
            if (std.mem.eql(u8, tok, "raw")) found = .raw;
            if (std.mem.eql(u8, tok, "url")) found = .url;
            if (std.mem.eql(u8, tok, "inline")) found = .inline_;
        }
        return found;
    }

    /// 이 query 가 강제하는 로더. `.worker` 는 로더가 아니라 별도 가상 모듈이라 null.
    pub fn loader(self: ViteQuery) ?Loader {
        return switch (self) {
            .raw => .text,
            .url => .file,
            .inline_ => .dataurl,
            .worker, .shared_worker => null,
        };
    }

    /// 이 query 가 만드는 Worker 생성자 이름. worker 계열이 아니면 null.
    pub fn workerConstructor(self: ViteQuery) ?[]const u8 {
        return switch (self) {
            .worker => "Worker",
            .shared_worker => "SharedWorker",
            else => null,
        };
    }
};

/// `with { type: "…" }` of an import. A file that is read in another way than usual is another
/// module, so its path carries the type as a query, like `?raw` does.
pub const PathAttribute = struct {
    pub const Type = @import("../../parser/scan_results.zig").ImportAttributeType;
    const key = "with=";

    pub fn fromPath(path: []const u8) ?Type {
        const at = std.mem.lastIndexOf(u8, path, key) orelse return null;
        if (at == 0 or (path[at - 1] != '?' and path[at - 1] != '&')) return null;
        return std.meta.stringToEnum(Type, path[at + key.len ..]);
    }

    /// Caller owns the result.
    pub fn append(allocator: std.mem.Allocator, path: []const u8, attribute: Type) ![]const u8 {
        const separator = if (std.mem.indexOfScalar(u8, path, '?') == null) "?" else "&";
        return std.mem.concat(allocator, u8, &.{ path, separator, key, @tagName(attribute) });
    }

    pub fn loader(attribute: Type) Loader {
        return switch (attribute) {
            // The text of a stylesheet becomes the argument of a constructed one.
            .text, .css => .text,
            .bytes => .binary,
            .json => .json,
        };
    }
};

/// `?query` / `#fragment` 를 뗀 순수 경로. resolver 가 파일시스템을 치기 전에 쓴다.
pub fn stripPathQuery(path: []const u8) []const u8 {
    const cut = std.mem.indexOfAny(u8, path, "?#") orelse return path;
    return path[0..cut];
}

test "ViteQuery.fromPath" {
    try std.testing.expectEqual(ViteQuery.raw, ViteQuery.fromPath("./a.txt?raw").?);
    try std.testing.expectEqual(ViteQuery.url, ViteQuery.fromPath("./a.png?url").?);
    try std.testing.expectEqual(ViteQuery.inline_, ViteQuery.fromPath("./a.svg?inline").?);
    try std.testing.expectEqual(ViteQuery.worker, ViteQuery.fromPath("./w.js?worker").?);
    // worker 가 조합에서 이긴다
    try std.testing.expectEqual(ViteQuery.worker, ViteQuery.fromPath("./w.js?worker&inline").?);
    try std.testing.expectEqual(ViteQuery.shared_worker, ViteQuery.fromPath("./w.js?sharedworker").?);
    // 알려지지 않은 query 는 null — vue SFC 등 기존 관용구를 건드리지 않는다
    try std.testing.expect(ViteQuery.fromPath("./App.vue?vue&type=style&lang.css") == null);
    try std.testing.expect(ViteQuery.fromPath("./a.txt") == null);
    try std.testing.expect(ViteQuery.fromPath("./a.txt?") == null);
}

test "stripPathQuery" {
    try std.testing.expectEqualStrings("./a.txt", stripPathQuery("./a.txt?raw"));
    try std.testing.expectEqualStrings("./a.txt", stripPathQuery("./a.txt#x"));
    try std.testing.expectEqualStrings("./a.txt", stripPathQuery("./a.txt?raw#x"));
    try std.testing.expectEqualStrings("./a.txt", stripPathQuery("./a.txt"));
}

/// CJS / UMD 출력 시 entry export 형식 — Rollup `output.exports` 호환 (#2159).
///
///  - `auto` (default): default-only → `module.exports = X` 단일, named-only → `exports.X = X`,
///                       mixed → 양쪽 + `__esModule` flag (interop)
///  - `named`         : 항상 named (`exports.X = X` + `__esModule` flag if has default)
///  - `default_`      : `module.exports = X` 단일 — default-only 일 때만, named 섞이면 에러
///  - `none`          : export 출력 안 함
///
/// ESM 출력에서는 무시 (`export { ... }` 그대로 emit). `default_` trailing underscore 는 Zig keyword 회피.
pub const OutputExports = enum {
    auto,
    named,
    default_,
    none,

    /// CLI / NAPI string 입력을 enum 으로 변환. invalid 면 null.
    /// `default` ↔ `.default_` 매핑은 Zig keyword 회피 (`SourceMapMode.inline_` 동일 패턴).
    pub fn fromString(s: []const u8) ?OutputExports {
        if (std.mem.eql(u8, s, "auto")) return .auto;
        if (std.mem.eql(u8, s, "named")) return .named;
        if (std.mem.eql(u8, s, "default")) return .default_;
        if (std.mem.eql(u8, s, "none")) return .none;
        return null;
    }
};
