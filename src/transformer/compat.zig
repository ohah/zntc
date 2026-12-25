/// 브라우저/엔진 타겟 호환성 테이블.
///
/// `--target=chrome80,safari14` 같은 엔진 버전 타겟을 UnsupportedFeatures bitmask로 변환.
/// `--target=es2020` 같은 ES 버전 타겟도 동일한 bitmask로 수렴.
///
/// 데이터 소스: esbuild compat-table.go + kangax/compat-table 교차검증 (2026-03-31 기준)
const std = @import("std");

// ─── 타겟 엔진 ───

pub const Engine = enum(u8) {
    chrome,
    firefox,
    safari,
    edge,
    node,
    deno,
    ios, // iOS Safari
    hermes,

    /// 엔진 이름 문자열 → Engine enum. 대소문자 무시.
    pub fn fromString(s: []const u8) ?Engine {
        const max_len = comptime blk: {
            var m: usize = 0;
            for (@typeInfo(Engine).@"enum".field_names) |name| m = @max(m, name.len);
            break :blk m;
        };
        var buf: [max_len]u8 = undefined;
        if (s.len > buf.len or s.len == 0) return null;
        for (s, 0..) |c, i| {
            buf[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
        }
        const lower = buf[0..s.len];
        return std.meta.stringToEnum(Engine, lower);
    }
};

// ─── ES 버전 타겟 (기존 Target enum 대체) ───

pub const ESTarget = enum(u8) {
    es5,
    es2015,
    es2016,
    es2017,
    es2018,
    es2019,
    es2020,
    es2021,
    es2022,
    es2023,
    es2024,
    es2025,
    esnext,
};

// ─── Feature 인덱스 (UnsupportedFeatures 비트 위치와 1:1 대응) ───

pub const Feature = enum(u6) {
    // ES2015
    arrow,
    class,
    template_literal,
    destructuring,
    for_of,
    spread,
    object_extensions, // computed + shorthand properties (esbuild 동일)
    default_params,
    block_scoping,
    generator,
    new_target,
    // ES2016
    exponentiation,
    // ES2017
    async_await,
    // ES2018
    object_spread,
    // ES2019
    optional_catch_binding,
    // ES2020
    nullish_coalescing,
    optional_chaining,
    // ES2021
    logical_assignment,
    // ES2022
    class_static_block,
    class_private_method,
    class_private_field,
    top_level_await,
    // ES2023
    hashbang,
    // ES2025
    using,
    // Regex feature flags (esbuild 대응: RegExpStickyAndUnicodeFlags / DotAllFlag / NamedCaptureGroups)
    // 다운레벨링은 regex pattern/flag 치환(src/transformer/regex_lower.zig)으로 수행한다.
    regex_sticky, // /y flag (ES2015)
    regex_dotall, // /s flag (ES2018) — `.` → `[\s\S]` + flag strip
    regex_named_groups, // (?<name>...) (ES2018) — positional group으로 strip
    /// `\u{X}` brace unicode escape (ES2015). 문자열/template 내부는 surrogate pair로,
    /// regex 의 `u` flag + `\u{X}` 도 surrogate pair + flag strip (#1388).
    unicode_brace_escape,
    /// ES2025 duplicate named capture group (`(?<y>..)|(?<y>..)`). 미지원 타겟에선
    /// regex_named_groups 와 같은 strip+__wrapRegExp 경로로 다운레벨 (#4199).
    /// NOTE: Feature enum 과 UnsupportedFeatures 필드는 비트 위치가 1:1 — 끝에만 추가.
    regex_duplicate_named_groups,
    /// ES2025 inline modifier group `(?ims-ims:...)` (#4210). s/i enabling 은
    /// 다운레벨, m 은 lookbehind 지원 타겟에서 앵커 재작성, 그 외 잔여는 진단.
    regex_modifiers,
    /// ES2018 lookbehind assertion `(?<=…)`/`(?<!…)`. zntc 는 lookbehind 를 다운레벨
    /// 하지 *않는다* — 이 비트는 "타겟이 lookbehind 를 지원하는가" 쿼리 전용
    /// (#4210 m-modifier 앵커 재작성이 lookbehind 출력에 의존). needsRegexLowering
    /// 에 넣지 않음.
    regex_lookbehind,
    /// ES2018 async generator (`async function*`). ES2017 타겟은 async 와 generator 를
    /// **둘 다 네이티브 지원**하므로 그 두 비트로는 잡히지 않는다 — 독립 비트가 필요하다
    /// (#4628: 이 비트가 없어 es2017 에서만 `async function*` 이 그대로 새어나갔다).
    async_generator,
    /// ES2022 public class field (`class C { n = 7 }`). `class` 비트(ES2015)와 **독립** —
    /// es2015~es2021 은 class 자체는 네이티브지만 필드는 아니다. 예전엔 필드 낮추기가
    /// class→IIFE 낮추기에만 얹혀 있어 그 7개 타겟에서 필드가 그대로 샜다 (#4629).
    class_field,
    /// Stage 3 decorators 의 auto-accessor (`accessor x = 1`). 어느 ES 버전·엔진에도 아직
    /// 없어 esnext 만 그대로 둔다 — esbuild 와 같은 판정 (#5695).
    decorator_auto_accessor,

    /// 이 feature가 도입된 ES 버전.
    pub fn esVersion(self: Feature) ESTarget {
        return switch (self) {
            .arrow, .class, .template_literal, .destructuring, .for_of, .spread, .object_extensions, .default_params, .block_scoping, .generator, .new_target, .regex_sticky, .unicode_brace_escape => .es2015,
            .exponentiation => .es2016,
            .async_await => .es2017,
            .object_spread, .regex_dotall, .regex_named_groups, .regex_lookbehind, .async_generator => .es2018,
            .optional_catch_binding => .es2019,
            .nullish_coalescing, .optional_chaining => .es2020,
            .logical_assignment => .es2021,
            .class_static_block, .class_private_method, .class_private_field, .top_level_await, .class_field => .es2022,
            .hashbang => .es2023,
            .using, .regex_duplicate_named_groups, .regex_modifiers => .es2025,
            .decorator_auto_accessor => .esnext,
        };
    }
};

const feature_info = @typeInfo(Feature).@"enum";
const feature_names = feature_info.field_names;
const feature_values = feature_info.field_values;

// ─── Unsupported Features bitmask ───
// 각 비트가 true이면 해당 feature를 다운레벨링해야 함.

/// `UnsupportedFeatures` 의 정수 표현. 폭을 여기 한 곳에만 두어, feature 를 추가하다
/// 여유 비트가 떨어져도 `@bitCast` 호출부를 전수 수정하지 않게 한다 — u32 시절엔
/// 호출부가 폭을 `@as(u32, @bitCast(..))` 처럼 직접 적고 있어 확장이 곧 전면 수정이었다.
/// JS 경계(`targetToUnsupported`, options.unsupported)는 이 값을 `number` 로 실어
/// 나른다. 53비트를 넘지 않는 한 double 이 정확히 담으므로 표면 타입은 그대로다.
pub const Bits = u64;

/// JSON(`zntc.config.json`)·JS(NAPI `options.unsupported`) 경계를 건너는 표현 폭.
/// 그 경계의 운반체는 JS `number` = IEEE double 이라 정수는 2^53-1 까지만 정확하다.
/// 와이어 타입을 `Bits`(u64) 로 적으면 emit_schema 가 `@typeInfo` 반사로 JS 가
/// 표현조차 못 하는 상한(2^64-1)을 스키마에 광고한다 — 폭을 따로 둔다.
pub const WireBits = u53;

comptime {
    // feature 가 늘어 폭을 넘기는 순간 컴파일을 멈춘다 — 조용히 상위 비트를 잃는
    // 쪽이 훨씬 나쁘다(비트가 잘린 마스크는 "그 feature 는 지원됨" 으로 읽힌다).
    if (feature_names.len > @bitSizeOf(Bits))
        @compileError("feature 수가 Bits 폭을 넘었다 — Bits 를 넓힐 것");
    if (feature_names.len > @bitSizeOf(WireBits))
        @compileError("feature 수가 JS 안전정수 폭(WireBits)을 넘었다 — 마스크를 둘로 쪼개거나 bigint 로 옮겨야 한다");
}

pub const UnsupportedFeatures = packed struct(Bits) {
    // ES2015
    arrow: bool = false,
    class: bool = false,
    template_literal: bool = false,
    destructuring: bool = false,
    for_of: bool = false,
    spread: bool = false,
    object_extensions: bool = false, // computed + shorthand properties
    default_params: bool = false,
    block_scoping: bool = false,
    generator: bool = false,
    new_target: bool = false,
    // ES2016
    exponentiation: bool = false,
    // ES2017
    async_await: bool = false,
    // ES2018
    object_spread: bool = false,
    // ES2019
    optional_catch_binding: bool = false,
    // ES2020
    nullish_coalescing: bool = false,
    optional_chaining: bool = false,
    // ES2021
    logical_assignment: bool = false,
    // ES2022
    class_static_block: bool = false,
    class_private_method: bool = false,
    class_private_field: bool = false,
    /// Top-level await (모듈 최상단 await). ES2022부터 지원. 미지원 타겟에서는
    /// top-level 문장을 async IIFE 로 감싸 wrapping (esbuild 호환). (#1384)
    top_level_await: bool = false,
    // ES2023
    /// hashbang(#!) "타겟이 hashbang 을 지원하는가"를 나타내는 비트. codegen 은 이 비트를 읽지 않고
    /// hashbang 을 항상 보존한다(shebang 은 다운레벨 대상이 아님) — 비트는 compat 매트릭스 대칭/진단용.
    hashbang: bool = false,
    // ES2025
    using: bool = false,
    // Regex features
    regex_sticky: bool = false,
    regex_dotall: bool = false,
    regex_named_groups: bool = false,
    unicode_brace_escape: bool = false,
    regex_duplicate_named_groups: bool = false,
    /// ES2025 inline modifier group `(?ims-ims:...)` (#4210). s/i enabling 다운레벨,
    /// m 은 lookbehind 지원 시 앵커 재작성, 그 외 잔여는 진단.
    regex_modifiers: bool = false,
    /// ES2018 lookbehind `(?<=…)` 미지원 (#4210). 쿼리 전용 — m-modifier 앵커
    /// 재작성(`^`→`(?<=…)`)이 가능한 타겟인지 판별. lowering 트리거 아님.
    regex_lookbehind: bool = false,
    /// ES2018 `async function*`. `async_await`/`generator` 와 **독립** — es2017 은 그 둘이
    /// 네이티브라 둘 중 어느 비트로도 게이트되지 않는다 (#4628).
    async_generator: bool = false,
    /// ES2022 public class field. `class` 와 독립 (#4629).
    class_field: bool = false,
    /// Stage 3 auto-accessor (`accessor x`) — esnext 외 전부 미지원 (#5695).
    decorator_auto_accessor: bool = false,

    /// 나머지 비트는 예약. 새 feature 는 **끝에만** 추가한다 (Feature enum 과 비트
    /// 위치가 1:1 이라 중간 삽입은 기존 비트 의미를 통째로 어긋나게 한다).
    _: u30 = 0,

    /// regex literal lowering 이 필요한 비트가 하나라도 set 인지.
    /// node_dispatch 조기탈출/graph prepass 게이트가 공유 — 새 regex 비트는
    /// 여기 한 곳만 추가하면 된다 (#4199 에서 게이트 2곳 누락이 실제 발생).
    pub fn needsRegexLowering(self: @This()) bool {
        return self.regex_dotall or self.regex_named_groups or self.regex_sticky or
            self.unicode_brace_escape or self.regex_duplicate_named_groups or self.regex_modifiers;
    }

    /// 어떤 feature flag 라도 set 됐는지 (= packed struct 가 zero 가 아닌지).
    /// `.{}` (기본값, 모든 비트 false) 와 명시적으로 어느 비트라도 set 된 상태를 구분할 때 사용.
    pub fn hasAny(self: @This()) bool {
        return @as(Bits, @bitCast(self)) != 0;
    }

    // Feature enum과 UnsupportedFeatures 필드 순서 1:1 대응 검증.
    // Feature 추가/재배치 시 여기서 컴파일 에러가 발생한다.
    comptime {
        const struct_names = @typeInfo(UnsupportedFeatures).@"struct".field_names;
        for (feature_names, feature_values) |name, value| {
            std.debug.assert(std.mem.eql(u8, name, struct_names[value]));
        }
    }

    /// ES2015 feature 중 하나라도 unsupported이면 true.
    pub fn needsAnyES2015(self: UnsupportedFeatures) bool {
        const mask: Bits = (1 << 11) - 1; // 하위 11비트 (arrow ~ new_target)
        return (@as(Bits, @bitCast(self)) & mask) != 0;
    }

    /// 미지원 feature를 합산 (OR). 가장 보수적인 결과.
    pub fn merge(self: UnsupportedFeatures, other: UnsupportedFeatures) UnsupportedFeatures {
        return @bitCast(@as(Bits, @bitCast(self)) | @as(Bits, @bitCast(other)));
    }

    /// class / class_private_field / class_private_method 중 하나라도 unsupported 면 true.
    /// transformer 가 raw private syntax 를 lowering 할 책임이 있는 경우 — codegen 의 invariant
    /// assert 와 emitter/transpile 옵션 전파에 사용.
    pub fn requiresPrivateDownlevel(self: UnsupportedFeatures) bool {
        return self.class or self.class_private_field or self.class_private_method;
    }

    /// 화살표 함수, async/generator 함수, 매개변수 목록을 낮추면 함수 코드가 새로 만든 함수
    /// 안으로 옮겨진다. 그 안에서 `arguments` 는 다른 함수의 것이 된다.
    pub fn movesFunctionCode(self: UnsupportedFeatures) bool {
        return self.arrow or self.async_await or self.async_generator or self.generator or
            self.default_params or self.object_spread;
    }

    pub const PrivateLoweringPlan = struct { methods: bool, fields: bool };

    /// The output contract forbids all raw private syntax once either private
    /// feature needs lowering. Every declaration and reference producer must
    /// share this plan, even when the target supports fields but not methods.
    pub fn privateLoweringPlan(self: UnsupportedFeatures) PrivateLoweringPlan {
        const lower = self.requiresPrivateDownlevel();
        return .{ .methods = lower, .fields = lower };
    }

    /// object literal method shorthand 를 `key: function` 형태로 낮춰야 하는 타겟인지.
    /// object_extensions 미지원이면 전부 변환 대상이고, Hermes/RN 처럼 shorthand 자체는
    /// 지원하지만 async/generator method 만 낮춰야 하는 경우도 포함. node 단위 정밀 판정 전에
    /// 멤버 순회를 건너뛰기 위한 cheap gate.
    pub fn needsObjectMethodDownlevel(self: UnsupportedFeatures) bool {
        return self.object_extensions or self.async_await or self.generator;
    }

    /// `for await (... of ...)` 는 ES2018 문법. 전용 feature 비트가 없어서, ES2018 비트
    /// (object_spread / regex_dotall / regex_named_groups) 중 하나라도 unsupported 면
    /// "타겟이 ES2018 미만" 으로 간주. async_await (ES2017) 도 같이 OR — ES2017 미지원 타겟은
    /// 당연히 ES2018 도 미지원이므로 별도 분기 없이 동일 경로로 처리.
    pub fn needsForAwaitOfDownlevel(self: UnsupportedFeatures) bool {
        return self.async_await or self.object_spread or self.regex_dotall or self.regex_named_groups;
    }
};

// ─── 엔진 버전 ───

pub const EngineVersion = struct {
    engine: Engine,
    major: u16,
    minor: u16 = 0,

    /// "chrome80", "safari14.1", "node16" → EngineVersion.
    pub fn fromString(s: []const u8) ?EngineVersion {
        var digit_start: ?usize = null;
        for (s, 0..) |c, i| {
            if (c >= '0' and c <= '9') {
                digit_start = i;
                break;
            }
        }
        const split = digit_start orelse return null;
        if (split == 0) return null;
        const engine = Engine.fromString(s[0..split]) orelse return null;
        const ver = parseMajorMinor(s[split..]) orelse return null;
        return .{ .engine = engine, .major = ver.major, .minor = ver.minor };
    }
};

/// 버전 비교. a < b 이면 true.
fn versionLessThan(a_major: u16, a_minor: u16, b_major: u16, b_minor: u16) bool {
    if (a_major != b_major) return a_major < b_major;
    return a_minor < b_minor;
}

/// browserslist entry 한 줄 → EngineVersion.
/// 다음 형식 모두 흡수:
///   - 표준 출력: "chrome 100", "ios_saf 14.5"
///   - 사용자 직접 쿼리: "chrome >= 87", "chrome>=87", "chrome 87"
///   - 공백 없는 형식: "chrome87" (`EngineVersion.fromString` 과 동등)
/// 매핑 불가능한 엔진 (samsung, kaios 등) 또는 stat 쿼리 (defaults, > 0.5%) 는 null.
pub fn parseBrowserslistEntry(s: []const u8) ?EngineVersion {
    const trimmed = std.mem.trim(u8, s, " \t");
    if (trimmed.len == 0) return null;

    var name_end: usize = 0;
    while (name_end < trimmed.len) : (name_end += 1) {
        const c = trimmed[name_end];
        if (!((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_')) break;
    }
    if (name_end == 0) return null;
    const name_raw = trimmed[0..name_end];

    // operator (>=, >, <=, <, =, ~) skip — Zig CLI 가 raw query 도 받음.
    // browserslist 패키지 표준 출력에는 operator 가 없지만 사용자 직접 입력에는 흔함.
    var rest = std.mem.trim(u8, trimmed[name_end..], " \t");
    while (rest.len > 0 and (rest[0] == '>' or rest[0] == '<' or rest[0] == '=' or rest[0] == '~')) {
        rest = std.mem.trim(u8, rest[1..], " \t");
    }
    if (rest.len == 0) return null;

    // range "87-89" 는 좌단만 흡수 — 가장 낮은 버전 기준 보수적 downlevel.
    var ver_end: usize = 0;
    while (ver_end < rest.len) : (ver_end += 1) {
        const c = rest[ver_end];
        if (!((c >= '0' and c <= '9') or c == '.')) break;
    }
    if (ver_end == 0) return null;
    const ver_str = rest[0..ver_end];

    // browserslist alias → ZNTC Engine. `Engine.fromString` 이 lowercase 정규화하므로
    // 비교만 case-insensitive 로. Opera (Blink 15+) 는 Chromium 기반이라 chrome 으로 매핑하고
    // 버전도 Chromium 으로 변환 — compat_table 에 opera 를 별도 추가하지 않아도 정확한 feature
    // 매트릭스가 적용됨.
    const is_opera = std.ascii.eqlIgnoreCase(name_raw, "opera") or std.ascii.eqlIgnoreCase(name_raw, "op_mob");
    const engine_str: []const u8 =
        if (std.ascii.eqlIgnoreCase(name_raw, "ios_saf")) "ios" else if (std.ascii.eqlIgnoreCase(name_raw, "and_chr")) "chrome" else if (std.ascii.eqlIgnoreCase(name_raw, "and_ff")) "firefox" else if (is_opera) "chrome" else name_raw;
    const engine = Engine.fromString(engine_str) orelse return null;

    const ver = parseMajorMinor(ver_str) orelse return null;
    const major = if (is_opera) (operaToChromium(ver.major) orelse return null) else ver.major;
    return .{ .engine = engine, .major = major, .minor = ver.minor };
}

/// Opera (Blink) major → 대응 Chromium major.
/// Opera 15+ 는 Blink 엔진으로 전환 — Presto (14 이하) 는 Chrome 매트릭스로 매핑할 수 없어 null.
/// 정확한 매핑은 Opera changelog 기준이지만 (15→28, 36→49, 60→73, 75→88, 80→94),
/// 보수적 근사 (Opera + 14) 로 단순화 — 실제 Chromium 버전보다 약간 낮게 잡혀 over-downlevel.
/// 보수적 over-downlevel 은 안전한 방향 (런타임 미지원 syntax 노출 위험 < 약간의 번들 사이즈).
fn operaToChromium(opera_major: u16) ?u16 {
    if (opera_major < 15) return null;
    return opera_major + 13;
}

/// "100" / "14.5" / "16.11" → {major, minor}. parseInt 실패 시 null.
fn parseMajorMinor(s: []const u8) ?struct { major: u16, minor: u16 } {
    if (std.mem.indexOf(u8, s, ".")) |dot| {
        const major = std.fmt.parseInt(u16, s[0..dot], 10) catch return null;
        const minor = std.fmt.parseInt(u16, s[dot + 1 ..], 10) catch return null;
        return .{ .major = major, .minor = minor };
    }
    const major = std.fmt.parseInt(u16, s, 10) catch return null;
    return .{ .major = major, .minor = 0 };
}

/// browserslist 쿼리 → UnsupportedFeatures bitmask.
/// comma 로 split 후 각 entry 를 `parseBrowserslistEntry` 로 파싱. 하나라도 실패하면 null.
/// stat 기반 쿼리 ("defaults", "last 2 versions", "> 0.5%") 는 caniuse-lite 데이터가 필요해
/// Zig CLI 에서는 미지원 — 호출자가 친절한 에러 메시지로 안내.
pub fn browserslistToUnsupported(query: []const u8) ?UnsupportedFeatures {
    // 64 = browserslist 의 "defaults" 도 ~30 entry, 일반 query 의 안전한 상한.
    var engines: [64]EngineVersion = undefined;
    var count: usize = 0;
    var iter = std.mem.splitScalar(u8, query, ',');
    while (iter.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len == 0) continue;
        const ev = parseBrowserslistEntry(trimmed) orelse return null;
        if (count >= engines.len) return null;
        engines[count] = ev;
        count += 1;
    }
    if (count == 0) return null;
    return unsupportedFeatures(engines[0..count]);
}

// ─── Compat Table ───
// esbuild compat-table.go 기준 (2026-03-31 교차검증)
// 각 엔트리: (feature, engine, major, minor) = "이 엔진의 이 버전부터 지원"
// 엔트리가 없으면 해당 엔진에서 미지원으로 간주.

const CompatEntry = struct {
    feature: Feature,
    engine: Engine,
    major: u16,
    minor: u16 = 0,
};

const compat_table = [_]CompatEntry{
    // ── ES2015: arrow ──
    .{ .feature = .arrow, .engine = .chrome, .major = 49 },
    .{ .feature = .arrow, .engine = .firefox, .major = 45 },
    .{ .feature = .arrow, .engine = .safari, .major = 10 },
    .{ .feature = .arrow, .engine = .edge, .major = 13 },
    .{ .feature = .arrow, .engine = .node, .major = 6 },
    .{ .feature = .arrow, .engine = .deno, .major = 1 },
    .{ .feature = .arrow, .engine = .ios, .major = 10 },
    .{ .feature = .arrow, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2015: class ──
    .{ .feature = .class, .engine = .chrome, .major = 49 },
    .{ .feature = .class, .engine = .firefox, .major = 45 },
    .{ .feature = .class, .engine = .safari, .major = 10 },
    .{ .feature = .class, .engine = .edge, .major = 13 },
    .{ .feature = .class, .engine = .node, .major = 6 },
    .{ .feature = .class, .engine = .deno, .major = 1 },
    .{ .feature = .class, .engine = .ios, .major = 10 },
    .{ .feature = .class, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2015: template_literal ──
    // esbuild는 tagged template caching 기준으로 더 높은 버전 요구
    .{ .feature = .template_literal, .engine = .chrome, .major = 62 },
    .{ .feature = .template_literal, .engine = .firefox, .major = 53 },
    .{ .feature = .template_literal, .engine = .safari, .major = 13 },
    .{ .feature = .template_literal, .engine = .edge, .major = 79 },
    .{ .feature = .template_literal, .engine = .node, .major = 8, .minor = 10 },
    .{ .feature = .template_literal, .engine = .deno, .major = 1 },
    .{ .feature = .template_literal, .engine = .ios, .major = 13 },
    .{ .feature = .template_literal, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2015: destructuring ──
    .{ .feature = .destructuring, .engine = .chrome, .major = 51 },
    .{ .feature = .destructuring, .engine = .firefox, .major = 53 },
    .{ .feature = .destructuring, .engine = .safari, .major = 10 },
    .{ .feature = .destructuring, .engine = .edge, .major = 18 },
    .{ .feature = .destructuring, .engine = .node, .major = 6, .minor = 5 },
    .{ .feature = .destructuring, .engine = .deno, .major = 1 },
    .{ .feature = .destructuring, .engine = .ios, .major = 10 },
    .{ .feature = .destructuring, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2015: for_of ──
    .{ .feature = .for_of, .engine = .chrome, .major = 51 },
    .{ .feature = .for_of, .engine = .firefox, .major = 53 },
    .{ .feature = .for_of, .engine = .safari, .major = 10 },
    .{ .feature = .for_of, .engine = .edge, .major = 15 },
    .{ .feature = .for_of, .engine = .node, .major = 6, .minor = 5 },
    .{ .feature = .for_of, .engine = .deno, .major = 1 },
    .{ .feature = .for_of, .engine = .ios, .major = 10 },
    .{ .feature = .for_of, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2015: spread ──
    .{ .feature = .spread, .engine = .chrome, .major = 46 },
    .{ .feature = .spread, .engine = .firefox, .major = 36 },
    .{ .feature = .spread, .engine = .safari, .major = 10 },
    .{ .feature = .spread, .engine = .edge, .major = 13 },
    .{ .feature = .spread, .engine = .node, .major = 5 },
    .{ .feature = .spread, .engine = .deno, .major = 1 },
    .{ .feature = .spread, .engine = .ios, .major = 10 },
    .{ .feature = .spread, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2015: object_extensions (computed + shorthand) ──
    .{ .feature = .object_extensions, .engine = .chrome, .major = 44 },
    .{ .feature = .object_extensions, .engine = .firefox, .major = 34 },
    .{ .feature = .object_extensions, .engine = .safari, .major = 10 },
    .{ .feature = .object_extensions, .engine = .edge, .major = 12 },
    .{ .feature = .object_extensions, .engine = .node, .major = 4 },
    .{ .feature = .object_extensions, .engine = .deno, .major = 1 },
    .{ .feature = .object_extensions, .engine = .ios, .major = 10 },
    .{ .feature = .object_extensions, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2015: default_params ──
    .{ .feature = .default_params, .engine = .chrome, .major = 49 },
    .{ .feature = .default_params, .engine = .firefox, .major = 53 },
    .{ .feature = .default_params, .engine = .safari, .major = 10 },
    .{ .feature = .default_params, .engine = .edge, .major = 14 },
    .{ .feature = .default_params, .engine = .node, .major = 6 },
    .{ .feature = .default_params, .engine = .deno, .major = 1 },
    .{ .feature = .default_params, .engine = .ios, .major = 10 },
    .{ .feature = .default_params, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2015: block_scoping ──
    .{ .feature = .block_scoping, .engine = .chrome, .major = 49 },
    .{ .feature = .block_scoping, .engine = .firefox, .major = 51 },
    .{ .feature = .block_scoping, .engine = .safari, .major = 11 },
    .{ .feature = .block_scoping, .engine = .edge, .major = 14 },
    .{ .feature = .block_scoping, .engine = .node, .major = 6 },
    .{ .feature = .block_scoping, .engine = .deno, .major = 1 },
    .{ .feature = .block_scoping, .engine = .ios, .major = 11 },
    .{ .feature = .block_scoping, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2015: generator ──
    .{ .feature = .generator, .engine = .chrome, .major = 50 },
    .{ .feature = .generator, .engine = .firefox, .major = 53 },
    .{ .feature = .generator, .engine = .safari, .major = 10 },
    .{ .feature = .generator, .engine = .edge, .major = 13 },
    .{ .feature = .generator, .engine = .node, .major = 6 },
    .{ .feature = .generator, .engine = .deno, .major = 1 },
    .{ .feature = .generator, .engine = .ios, .major = 10 },
    .{ .feature = .generator, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2015: new.target ──
    .{ .feature = .new_target, .engine = .chrome, .major = 46 },
    .{ .feature = .new_target, .engine = .firefox, .major = 41 },
    .{ .feature = .new_target, .engine = .safari, .major = 10 },
    .{ .feature = .new_target, .engine = .edge, .major = 13 },
    .{ .feature = .new_target, .engine = .node, .major = 5 },
    .{ .feature = .new_target, .engine = .deno, .major = 1 },
    .{ .feature = .new_target, .engine = .ios, .major = 10 },
    .{ .feature = .new_target, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2016: exponentiation (**) ──
    .{ .feature = .exponentiation, .engine = .chrome, .major = 52 },
    .{ .feature = .exponentiation, .engine = .firefox, .major = 52 },
    .{ .feature = .exponentiation, .engine = .safari, .major = 10, .minor = 1 },
    .{ .feature = .exponentiation, .engine = .edge, .major = 14 },
    .{ .feature = .exponentiation, .engine = .node, .major = 7 },
    .{ .feature = .exponentiation, .engine = .deno, .major = 1 },
    .{ .feature = .exponentiation, .engine = .ios, .major = 10, .minor = 3 },
    .{ .feature = .exponentiation, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2017: async_await ──
    .{ .feature = .async_await, .engine = .chrome, .major = 55 },
    .{ .feature = .async_await, .engine = .firefox, .major = 52 },
    .{ .feature = .async_await, .engine = .safari, .major = 11 },
    .{ .feature = .async_await, .engine = .edge, .major = 15 },
    .{ .feature = .async_await, .engine = .node, .major = 7, .minor = 6 },
    .{ .feature = .async_await, .engine = .deno, .major = 1 },
    .{ .feature = .async_await, .engine = .ios, .major = 11 },
    // hermes 0.7 = 0/16 미지원, hermes 0.12 = 16/16 (compat-table.github.io 검증)
    .{ .feature = .async_await, .engine = .hermes, .major = 0, .minor = 12 },

    // ── ES2018: object_spread ──
    .{ .feature = .object_spread, .engine = .chrome, .major = 60 },
    .{ .feature = .object_spread, .engine = .firefox, .major = 55 },
    .{ .feature = .object_spread, .engine = .safari, .major = 11, .minor = 1 },
    .{ .feature = .object_spread, .engine = .edge, .major = 79 },
    .{ .feature = .object_spread, .engine = .node, .major = 8, .minor = 3 },
    .{ .feature = .object_spread, .engine = .deno, .major = 1 },
    .{ .feature = .object_spread, .engine = .ios, .major = 11, .minor = 3 },
    .{ .feature = .object_spread, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2018: async_generator (`async function*` / `for await`) ──
    // hermes 는 의도적으로 뺀다 — async generator 지원 근거가 없어 "표에 없으면 미지원"
    // 규칙으로 보수적 다운레벨한다(잘못 네이티브로 두면 파싱 자체가 깨진다).
    .{ .feature = .async_generator, .engine = .chrome, .major = 63 },
    .{ .feature = .async_generator, .engine = .firefox, .major = 57 },
    .{ .feature = .async_generator, .engine = .safari, .major = 12 },
    .{ .feature = .async_generator, .engine = .edge, .major = 79 },
    .{ .feature = .async_generator, .engine = .node, .major = 10 },
    .{ .feature = .async_generator, .engine = .deno, .major = 1 },
    .{ .feature = .async_generator, .engine = .ios, .major = 12 },

    // ── ES2022: class_field (public instance/static field) ──
    // hermes 는 표에 없으면 미지원 규칙으로 보수적 다운레벨한다.
    .{ .feature = .class_field, .engine = .chrome, .major = 72 },
    .{ .feature = .class_field, .engine = .firefox, .major = 69 },
    .{ .feature = .class_field, .engine = .safari, .major = 14, .minor = 1 },
    .{ .feature = .class_field, .engine = .edge, .major = 79 },
    .{ .feature = .class_field, .engine = .node, .major = 12 },
    .{ .feature = .class_field, .engine = .deno, .major = 1 },
    .{ .feature = .class_field, .engine = .ios, .major = 14, .minor = 5 },

    // ── ES2019: optional_catch_binding ──
    .{ .feature = .optional_catch_binding, .engine = .chrome, .major = 66 },
    .{ .feature = .optional_catch_binding, .engine = .firefox, .major = 58 },
    .{ .feature = .optional_catch_binding, .engine = .safari, .major = 11, .minor = 1 },
    .{ .feature = .optional_catch_binding, .engine = .edge, .major = 79 },
    .{ .feature = .optional_catch_binding, .engine = .node, .major = 10 },
    .{ .feature = .optional_catch_binding, .engine = .deno, .major = 1 },
    .{ .feature = .optional_catch_binding, .engine = .ios, .major = 11, .minor = 3 },
    .{ .feature = .optional_catch_binding, .engine = .hermes, .major = 0, .minor = 12 },

    // ── ES2020: nullish_coalescing (??) ──
    .{ .feature = .nullish_coalescing, .engine = .chrome, .major = 80 },
    .{ .feature = .nullish_coalescing, .engine = .firefox, .major = 72 },
    .{ .feature = .nullish_coalescing, .engine = .safari, .major = 13, .minor = 1 },
    .{ .feature = .nullish_coalescing, .engine = .edge, .major = 80 },
    .{ .feature = .nullish_coalescing, .engine = .node, .major = 14 },
    .{ .feature = .nullish_coalescing, .engine = .deno, .major = 1 },
    .{ .feature = .nullish_coalescing, .engine = .ios, .major = 13, .minor = 4 },
    .{ .feature = .nullish_coalescing, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2020: optional_chaining (?.) ──
    .{ .feature = .optional_chaining, .engine = .chrome, .major = 91 },
    .{ .feature = .optional_chaining, .engine = .firefox, .major = 74 },
    .{ .feature = .optional_chaining, .engine = .safari, .major = 13, .minor = 1 },
    .{ .feature = .optional_chaining, .engine = .edge, .major = 91 },
    .{ .feature = .optional_chaining, .engine = .node, .major = 16, .minor = 9 },
    .{ .feature = .optional_chaining, .engine = .deno, .major = 1, .minor = 9 },
    .{ .feature = .optional_chaining, .engine = .ios, .major = 13, .minor = 4 },
    .{ .feature = .optional_chaining, .engine = .hermes, .major = 0, .minor = 12 },

    // ── ES2021: logical_assignment (??=, ||=, &&=) ──
    .{ .feature = .logical_assignment, .engine = .chrome, .major = 85 },
    .{ .feature = .logical_assignment, .engine = .firefox, .major = 79 },
    .{ .feature = .logical_assignment, .engine = .safari, .major = 14 },
    .{ .feature = .logical_assignment, .engine = .edge, .major = 85 },
    .{ .feature = .logical_assignment, .engine = .node, .major = 15 },
    .{ .feature = .logical_assignment, .engine = .deno, .major = 1, .minor = 2 },
    .{ .feature = .logical_assignment, .engine = .ios, .major = 14 },
    .{ .feature = .logical_assignment, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2022: class_static_block ──
    .{ .feature = .class_static_block, .engine = .chrome, .major = 91 },
    .{ .feature = .class_static_block, .engine = .firefox, .major = 93 },
    .{ .feature = .class_static_block, .engine = .safari, .major = 16, .minor = 4 },
    .{ .feature = .class_static_block, .engine = .edge, .major = 94 },
    .{ .feature = .class_static_block, .engine = .node, .major = 16, .minor = 11 },
    .{ .feature = .class_static_block, .engine = .deno, .major = 1, .minor = 14 },
    .{ .feature = .class_static_block, .engine = .ios, .major = 16, .minor = 4 },

    // ── ES2022: class_private_method ──
    // Private methods (#method): Chrome 84, Firefox 90, Safari 15
    .{ .feature = .class_private_method, .engine = .chrome, .major = 84 },
    .{ .feature = .class_private_method, .engine = .firefox, .major = 90 },
    .{ .feature = .class_private_method, .engine = .safari, .major = 15 },
    .{ .feature = .class_private_method, .engine = .edge, .major = 84 },
    .{ .feature = .class_private_method, .engine = .node, .major = 14, .minor = 6 },
    .{ .feature = .class_private_method, .engine = .deno, .major = 1 },
    .{ .feature = .class_private_method, .engine = .ios, .major = 15 },
    // hermes: private methods 미지원 → compat_table에 없음 → 항상 다운레벨링

    // ── ES2022: class_private_field ──
    // Private instance fields (#field): Chrome 74, Firefox 90, Safari 14.1
    .{ .feature = .class_private_field, .engine = .chrome, .major = 74 },
    .{ .feature = .class_private_field, .engine = .firefox, .major = 90 },
    .{ .feature = .class_private_field, .engine = .safari, .major = 14, .minor = 1 },
    .{ .feature = .class_private_field, .engine = .edge, .major = 79 },
    .{ .feature = .class_private_field, .engine = .node, .major = 12 },
    .{ .feature = .class_private_field, .engine = .deno, .major = 1 },
    .{ .feature = .class_private_field, .engine = .ios, .major = 14, .minor = 5 },
    // hermes: private fields 미지원 → 항상 다운레벨링

    // ── ES2022: top_level_await ──
    // Top-level await (ES modules): Chrome 89, Firefox 89, Safari 15, Node 14.8
    .{ .feature = .top_level_await, .engine = .chrome, .major = 89 },
    .{ .feature = .top_level_await, .engine = .firefox, .major = 89 },
    .{ .feature = .top_level_await, .engine = .safari, .major = 15 },
    .{ .feature = .top_level_await, .engine = .edge, .major = 89 },
    .{ .feature = .top_level_await, .engine = .node, .major = 14, .minor = 8 },
    .{ .feature = .top_level_await, .engine = .deno, .major = 1 },
    .{ .feature = .top_level_await, .engine = .ios, .major = 15 },
    // hermes: 미지원 → 항상 다운레벨링

    // ── ES2023: hashbang (#!) ──
    .{ .feature = .hashbang, .engine = .chrome, .major = 74 },
    .{ .feature = .hashbang, .engine = .firefox, .major = 67 },
    .{ .feature = .hashbang, .engine = .safari, .major = 13, .minor = 1 },
    .{ .feature = .hashbang, .engine = .edge, .major = 79 },
    .{ .feature = .hashbang, .engine = .node, .major = 12 },
    .{ .feature = .hashbang, .engine = .deno, .major = 1 },
    .{ .feature = .hashbang, .engine = .ios, .major = 13, .minor = 4 },
    .{ .feature = .hashbang, .engine = .hermes, .major = 0 },

    // ── ES2025: using (Explicit Resource Management) ──
    .{ .feature = .using, .engine = .chrome, .major = 134 },
    .{ .feature = .using, .engine = .firefox, .major = 132 },
    .{ .feature = .using, .engine = .safari, .major = 18, .minor = 2 },
    .{ .feature = .using, .engine = .node, .major = 22 },
    .{ .feature = .using, .engine = .deno, .major = 1, .minor = 38 },

    // ── ES2025: duplicate named capture groups (#4199) ── (hermes row 없음 = 미지원)
    .{ .feature = .regex_duplicate_named_groups, .engine = .chrome, .major = 125 },
    .{ .feature = .regex_duplicate_named_groups, .engine = .edge, .major = 125 },
    .{ .feature = .regex_duplicate_named_groups, .engine = .firefox, .major = 129 },
    .{ .feature = .regex_duplicate_named_groups, .engine = .safari, .major = 17, .minor = 4 },
    .{ .feature = .regex_duplicate_named_groups, .engine = .ios, .major = 17, .minor = 4 },
    .{ .feature = .regex_duplicate_named_groups, .engine = .node, .major = 23 },
    .{ .feature = .regex_duplicate_named_groups, .engine = .deno, .major = 1, .minor = 44 },
    // edge, ios, hermes: 미지원 → compat_table에 없음 → 항상 다운레벨링

    // ── ES2025: regex inline modifiers `(?ims-ims:...)` (#4210) ──
    // BCD: safari 가 26 으로 늦음(dup-named 의 17.4 와 다름). hermes 미지원.
    .{ .feature = .regex_modifiers, .engine = .chrome, .major = 125 },
    .{ .feature = .regex_modifiers, .engine = .edge, .major = 125 },
    .{ .feature = .regex_modifiers, .engine = .firefox, .major = 132 },
    .{ .feature = .regex_modifiers, .engine = .safari, .major = 26 },
    .{ .feature = .regex_modifiers, .engine = .ios, .major = 26 },
    .{ .feature = .regex_modifiers, .engine = .node, .major = 23 },
    .{ .feature = .regex_modifiers, .engine = .deno, .major = 1, .minor = 44 },

    // ── ES2018: lookbehind assertion `(?<=…)` (#4210 m-modifier 앵커 재작성 의존) ──
    // BCD: safari 가 16.4 로 늦음(named-group 11.1 과 다름 → 프록시 불가). hermes 미지원.
    .{ .feature = .regex_lookbehind, .engine = .chrome, .major = 62 },
    .{ .feature = .regex_lookbehind, .engine = .edge, .major = 79 },
    .{ .feature = .regex_lookbehind, .engine = .firefox, .major = 78 },
    .{ .feature = .regex_lookbehind, .engine = .safari, .major = 16, .minor = 4 },
    .{ .feature = .regex_lookbehind, .engine = .ios, .major = 16, .minor = 4 },
    .{ .feature = .regex_lookbehind, .engine = .node, .major = 8, .minor = 10 },
    .{ .feature = .regex_lookbehind, .engine = .deno, .major = 1 },

    // ── ES2015: regex_sticky (/y) ──
    .{ .feature = .regex_sticky, .engine = .chrome, .major = 49 },
    .{ .feature = .regex_sticky, .engine = .firefox, .major = 3 },
    .{ .feature = .regex_sticky, .engine = .safari, .major = 10 },
    .{ .feature = .regex_sticky, .engine = .edge, .major = 13 },
    .{ .feature = .regex_sticky, .engine = .node, .major = 6 },
    .{ .feature = .regex_sticky, .engine = .deno, .major = 1 },
    .{ .feature = .regex_sticky, .engine = .ios, .major = 10 },
    .{ .feature = .regex_sticky, .engine = .hermes, .major = 0, .minor = 7 },

    // ── ES2018: regex_dotall (/s) ──
    .{ .feature = .regex_dotall, .engine = .chrome, .major = 62 },
    .{ .feature = .regex_dotall, .engine = .firefox, .major = 78 },
    .{ .feature = .regex_dotall, .engine = .safari, .major = 11, .minor = 1 },
    .{ .feature = .regex_dotall, .engine = .edge, .major = 79 },
    .{ .feature = .regex_dotall, .engine = .node, .major = 8, .minor = 10 },
    .{ .feature = .regex_dotall, .engine = .deno, .major = 1 },
    .{ .feature = .regex_dotall, .engine = .ios, .major = 11, .minor = 3 },
    // hermes: 미지원

    // ── ES2015: unicode_brace_escape (`\u{XXXX}`) ──
    // 문자열/regex의 brace unicode escape. ES2015 도입.
    .{ .feature = .unicode_brace_escape, .engine = .chrome, .major = 44 },
    .{ .feature = .unicode_brace_escape, .engine = .firefox, .major = 53 },
    .{ .feature = .unicode_brace_escape, .engine = .safari, .major = 10 },
    .{ .feature = .unicode_brace_escape, .engine = .edge, .major = 12 },
    .{ .feature = .unicode_brace_escape, .engine = .node, .major = 4 },
    .{ .feature = .unicode_brace_escape, .engine = .deno, .major = 1 },
    .{ .feature = .unicode_brace_escape, .engine = .ios, .major = 10 },
    .{ .feature = .unicode_brace_escape, .engine = .hermes, .major = 0 },

    // ── ES2018: regex_named_groups ──
    .{ .feature = .regex_named_groups, .engine = .chrome, .major = 64 },
    .{ .feature = .regex_named_groups, .engine = .firefox, .major = 78 },
    .{ .feature = .regex_named_groups, .engine = .safari, .major = 11, .minor = 1 },
    .{ .feature = .regex_named_groups, .engine = .edge, .major = 79 },
    .{ .feature = .regex_named_groups, .engine = .node, .major = 10 },
    .{ .feature = .regex_named_groups, .engine = .deno, .major = 1 },
    .{ .feature = .regex_named_groups, .engine = .ios, .major = 11, .minor = 3 },
    // hermes: 미지원
};

// ─── 변환 함수 ───

/// comptime: 특정 엔진이 특정 feature를 지원하기 시작하는 최소 버전.
/// compat_table에 없으면 null (= 해당 엔진에서 미지원).
fn getMinVersion(engine: Engine, feature: Feature) ?struct { major: u16, minor: u16 } {
    for (compat_table) |entry| {
        if (entry.feature == feature and entry.engine == engine) {
            return .{ .major = entry.major, .minor = entry.minor };
        }
    }
    return null;
}

/// React Native (Hermes) preset.
/// 명시되지 않은 features 는 native keep (default false).
pub fn fromHermesPreset() UnsupportedFeatures {
    // NOTE: regex_duplicate_named_groups 비트는 별도 set 안 함 — 아래
    // regex_named_groups=true 가 strip 경로를 superset 으로 커버 (#4199).
    return .{
        // 호환 마진 다운레벨링 (closure 의미 / state machine 종속 / Hermes runtime 버그 회피)
        .arrow = true, // #1299: object property arrow ternary 뒤 prop 누락
        .class = true,
        .block_scoping = true,
        .generator = true,
        .async_await = true,
        .async_generator = true,
        .decorator_auto_accessor = true,
        .new_target = true,
        // Hermes 미지원
        .class_static_block = true,
        .class_private_method = true,
        .class_private_field = true,
        .top_level_await = true,
        .using = true,
        .regex_dotall = true,
        .regex_named_groups = true,
        .unicode_brace_escape = true,
    };
}

// ─── React Native 버전별 다운레벨 매트릭스 (`--rn-version`) ───
//
// `--platform=react-native` 단독은 기존대로 `fromHermesPreset()` (blunt, 사실상 ES5).
// `--rn-version <spec>` 을 함께 주면 RN 버전별 정밀 매트릭스가 적용된다.
//
// 진실 소스: reactnative.dev/docs/<ver>/javascript-environment 의 "Syntax Transformers" 목록.
// 단, 그 버전의 hermesc 가 거부하는 문법은 목록에 있어도 다운레벨한다 (RN_BEFORE_084_SUPPORTED).
// 목록에 있는 기능(class/async/destructuring/optional-chaining 등)은 네이티브로 두고, 목록에
// 없는 기능만 다운레벨한다. fromHermesPreset(blunt) 과는 *독립적으로* 도출된 집합 — 일부 regex
// 기능(lookbehind/dup-named/modifiers)은 문서에 없어 blunt 보다 더 많이 다운레벨할 수 있다
// (= fromHermesPreset 의 부분집합이 아니다).
//
// 추가로 알려진 Hermes 런타임 버그 안전망(RN_SAFETY_NET)을 항상 merge 한다. 이 둘은 Hermes
// 가 *문법*은 지원하지만 런타임 평가 버그가 있어 다운레벨이 필요(semantic-preserving 절대원칙):
//   - arrow: object-literal 의 arrow-ternary 평가 뒤 후속 prop 누락 (#1299)
//   - block_scoping: `for (let …)` 가 object literal 평가를 깨뜨려 후속 prop 누락 (#1299)

/// #1299 — Hermes 런타임 버그 회피용 항상-다운레벨 집합. RN 버전과 무관하게 merge.
/// (특정 RN/Hermes 버전에서 수정 확인되면 버전 게이트로 완화 가능 — 현재는 증거 없어 전 버전 유지.)
const RN_SAFETY_NET = UnsupportedFeatures{ .arrow = true, .block_scoping = true };

/// padding 비트(`_`)를 제외한, 정의된 feature 비트만 남기는 마스크.
/// feature 개수를 손으로 적으면 feature 를 추가할 때 반드시 어긋난다(그 순간
/// RN 매트릭스가 새 feature 를 조용히 "지원"으로 계산한다) — enum 에서 센다.
const ALL_FEATURES_MASK: Bits = (@as(Bits, 1) << feature_names.len) - 1;

/// RN 문서(reactnative.dev/docs/<ver>/javascript-environment)의 "Syntax Transformers"
/// 목록에 있는 = "지원"(네이티브 유지, 다운레벨 안 함) 기능. set=지원.
/// 목록에 *없는* 기능은 다운레벨한다 (Hermes 가 실제로 지원해도 문서 기준을 따름 — 사용자 결정).
///   - generator / new_target / logical_assignment: 문서 미기재 → 다운레벨.
///   - regex_lookbehind: 문서 미기재 → unsupported 유지(query-only). Hermes lookbehind 지원이
///     미검증이라 lookbehind 기반 m-modifier 재작성을 *비활성*하는 게 안전(broken regex 방지).
///   - hashbang: JS 문법 기능이 아니라 문서에 없음 → 여기서 "supported"로 표시해 strip 하지 않음
///     (fromHermesPreset 과 동일 동작; 복소 여집합이 의도치 않게 shebang 을 제거하는 것 방지).
/// 문서 확인(2026-06-15): 0.70 ~ 0.85 + latest 의 목록이 전부 byte 동일.
const RN_DOC_SUPPORTED = UnsupportedFeatures{
    .arrow = true, // ES2015 Arrow functions
    .block_scoping = true, // ES2015 Block scoping / Constants
    .spread = true, // ES2015 Call spread / Rest Params
    .class = true, // ES2015 Classes
    .class_field = true, // ES2022 public Class Fields — RN 문서가 "Classes" 항목에 포함
    .object_extensions = true, // ES2015 Computed / Concise method / Shorthand
    .destructuring = true, // ES2015 Destructuring
    .for_of = true, // ES2015 for…of
    .default_params = true, // ES2015 Parameters (default/rest/destructure)
    .regex_sticky = true, // ES2015 Sticky Regex /y
    .template_literal = true, // ES2015 Template Literals
    .unicode_brace_escape = true, // ES2015 Literals \u{} / Unicode Regex /u
    .exponentiation = true, // ES2016 Exponentiation **
    .async_await = true, // ES2017 Async Functions
    .object_spread = true, // ES2018 Object Spread
    .optional_catch_binding = true, // ES2019 Optional Catch Binding
    .nullish_coalescing = true, // ES2020 Nullish Coalescing ??
    .optional_chaining = true, // ES2020 Optional Chaining ?.
    .hashbang = true, // 문서 외 — shebang 은 strip 안 함 (fromHermesPreset 정합)
};

/// 문서는 모든 버전에 class 와 async function 을 적었지만, RN 0.83 까지의 hermesc 는 둘을
/// 컴파일하지 못한다 (`invalid statement encountered`, `async functions are unsupported`).
/// 0.70 / 0.74 / 0.77 ~ 0.89 의 hermesc 로 확인(2026-12-25).
const RN_BEFORE_084_SUPPORTED = blk: {
    var supported = RN_DOC_SUPPORTED;
    supported.class = false;
    supported.class_field = false;
    supported.async_await = false;
    break :blk supported;
};

/// RN minor 버전별 "지원 기능" 변경점 (오름차순). 사이 버전은 직전 변경점을 상속한다
/// (compat_table 과 동일한 sparse 표현 — 모든 minor 를 커버하되 변경점만 기록).
/// 첫 엔트리(0.70) = 지원 최저 RN. 그 미만은 가장 보수적으로 0.70 데이터로 클램프.
const RnSupportChangePoint = struct { minor: u16, supported: UnsupportedFeatures };
const rn_support_changepoints = [_]RnSupportChangePoint{
    .{ .minor = 70, .supported = RN_BEFORE_084_SUPPORTED },
    .{ .minor = 84, .supported = RN_DOC_SUPPORTED },
};

/// (major, minor) → 지원 기능 집합. 가장 높은 `minor <= 요청` 변경점을 상속.
/// 최저 변경점 미만이면 최저로 클램프(가장 보수적), major>0(미래 RN 1.x)이면 최신 변경점.
fn rnSupportedFor(major: u16, minor: u16) UnsupportedFeatures {
    if (major == 0 and minor < rn_support_changepoints[0].minor) {
        return rn_support_changepoints[0].supported;
    }
    var result = rn_support_changepoints[0].supported;
    for (rn_support_changepoints) |cp| {
        if (major > 0 or minor >= cp.minor) result = cp.supported;
    }
    return result;
}

/// RN 버전(major.minor) → UnsupportedFeatures.
/// = (지원 기능의 여집합) + #1299 안전망(arrow/block_scoping 강제 다운레벨).
pub fn fromReactNativeVersion(major: u16, minor: u16) UnsupportedFeatures {
    const supported = @as(Bits, @bitCast(rnSupportedFor(major, minor)));
    const unsupported = (~supported) & ALL_FEATURES_MASK;
    return (@as(UnsupportedFeatures, @bitCast(unsupported))).merge(RN_SAFETY_NET);
}

/// `major.minor[.patch]` 파싱 (patch 무시). digit/dot 외 문자가 있으면 null.
/// RN 버전은 항상 `major.minor` 형식 — 점 없는 단일 정수("74")는 거부한다(0.74 오인 방지).
fn parseRnVersion(s: []const u8) ?struct { major: u16, minor: u16 } {
    if (s.len == 0) return null;
    for (s) |c| {
        if (!((c >= '0' and c <= '9') or c == '.')) return null;
    }
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse return null; // 점 필수
    if (dot == 0) return null; // ".74" — major 비어있음
    const major = std.fmt.parseInt(u16, s[0..dot], 10) catch return null;
    const rest = s[dot + 1 ..];
    const minor_end = std.mem.indexOfScalar(u8, rest, '.') orelse rest.len;
    if (minor_end == 0) return null; // "0." — minor 비어있음
    const minor = std.fmt.parseInt(u16, rest[0..minor_end], 10) catch return null;
    return .{ .major = major, .minor = minor };
}

/// `--rn-version` 스펙 문자열 → UnsupportedFeatures. 파싱 실패 시 null.
/// 연산자 의미(안전 우선):
///   - `>=` / `>` / `==` / 연산자 없음 → 그 버전 floor (newer 는 superset 이므로 안전)
///   - `<=` / `<` → 가장 보수적(테이블 최저) — "그 버전 *이하* 어디서든 동작" 보장
pub fn fromReactNativeVersionSpec(spec: []const u8) ?UnsupportedFeatures {
    var s = std.mem.trim(u8, spec, " \t");
    if (s.len == 0) return null;

    var conservative_upper = false; // `<=` / `<` 는 하한 미상 → 최보수
    if (std.mem.startsWith(u8, s, ">=")) {
        s = s[2..];
    } else if (std.mem.startsWith(u8, s, "<=")) {
        s = s[2..];
        conservative_upper = true;
    } else if (std.mem.startsWith(u8, s, "==")) {
        s = s[2..];
    } else if (std.mem.startsWith(u8, s, ">")) {
        s = s[1..];
    } else if (std.mem.startsWith(u8, s, "<")) {
        s = s[1..];
        conservative_upper = true;
    }
    s = std.mem.trim(u8, s, " \t");

    const ver = parseRnVersion(s) orelse return null;
    if (conservative_upper) return fromReactNativeVersion(0, 0); // 최저로 클램프
    return fromReactNativeVersion(ver.major, ver.minor);
}

/// ESTarget → UnsupportedFeatures.
/// 타겟 ES 버전보다 높은 버전에서 도입된 feature를 unsupported로 설정.
pub fn fromESTarget(target: ESTarget) UnsupportedFeatures {
    const t = @backingInt(target);
    var bits: Bits = 0;
    inline for (feature_values) |value| {
        const feature: Feature = @fromBackingInt(@intCast(value));
        // feature의 도입 버전이 타겟보다 높으면 다운레벨링 필요
        if (t < @backingInt(feature.esVersion())) {
            bits |= (@as(Bits, 1) << value);
        }
    }
    return @bitCast(bits);
}

/// 엔진 버전 목록 → UnsupportedFeatures.
/// 미지원 feature의 union: 하나라도 미지원이면 해당 feature를 다운레벨링.
pub fn unsupportedFeatures(targets: []const EngineVersion) UnsupportedFeatures {
    var result: Bits = 0;

    for (targets) |target| {
        var engine_unsupported: Bits = 0;

        inline for (feature_values) |value| {
            const feature: Feature = @fromBackingInt(@intCast(value));
            const min_ver = getMinVersion(target.engine, feature);

            const is_unsupported = if (min_ver) |mv|
                versionLessThan(target.major, target.minor, mv.major, mv.minor)
            else
                true; // compat table에 없으면 해당 엔진에서 미지원

            if (is_unsupported) {
                engine_unsupported |= (@as(Bits, 1) << value);
            }
        }

        result |= engine_unsupported;
    }

    return @bitCast(result);
}

// ─── 테스트 ───

test "fromHermesPreset lowers async generators with async and generator state machines" {
    const features = fromHermesPreset();
    try std.testing.expect(features.generator);
    try std.testing.expect(features.async_await);
    try std.testing.expect(features.async_generator);
}

test "fromESTarget — esnext는 모두 false" {
    const f = fromESTarget(.esnext);
    try std.testing.expectEqual(@as(Bits, 0), @as(Bits, @bitCast(f)));
}

test "fromESTarget — es5는 모든 feature true" {
    const f = fromESTarget(.es5);
    try std.testing.expect(f.arrow);
    try std.testing.expect(f.class);
    try std.testing.expect(f.template_literal);
    try std.testing.expect(f.destructuring);
    try std.testing.expect(f.for_of);
    try std.testing.expect(f.spread);
    try std.testing.expect(f.object_extensions);
    try std.testing.expect(f.default_params);
    try std.testing.expect(f.block_scoping);
    try std.testing.expect(f.generator);
    try std.testing.expect(f.exponentiation);
    try std.testing.expect(f.async_await);
    try std.testing.expect(f.object_spread);
    try std.testing.expect(f.optional_catch_binding);
    try std.testing.expect(f.nullish_coalescing);
    try std.testing.expect(f.optional_chaining);
    try std.testing.expect(f.logical_assignment);
    try std.testing.expect(f.class_static_block);
    try std.testing.expect(f.class_private_method);
    try std.testing.expect(f.using);
}

test "fromESTarget — es2020은 ES2020까지 지원, ES2021 이상 미지원" {
    const f = fromESTarget(.es2020);
    // ES2020까지 지원 → false
    try std.testing.expect(!f.nullish_coalescing);
    try std.testing.expect(!f.optional_chaining);
    try std.testing.expect(!f.arrow);
    try std.testing.expect(!f.exponentiation);
    try std.testing.expect(!f.async_await);
    try std.testing.expect(!f.object_spread);
    try std.testing.expect(!f.optional_catch_binding);
    // ES2021 이상 미지원 → true
    try std.testing.expect(f.logical_assignment);
    try std.testing.expect(f.class_static_block);
    try std.testing.expect(f.class_private_method);
}

test "unsupportedFeatures — chrome80" {
    const f = unsupportedFeatures(&.{
        .{ .engine = .chrome, .major = 80 },
    });
    // Chrome 80은 arrow(49), class(49) 등 ES2015 지원
    try std.testing.expect(!f.arrow);
    try std.testing.expect(!f.class);
    // Chrome 80은 nullish coalescing(80) 지원
    try std.testing.expect(!f.nullish_coalescing);
    // Chrome 80은 optional chaining(91) 미지원
    try std.testing.expect(f.optional_chaining);
    // Chrome 80은 class static block(91) 미지원
    try std.testing.expect(f.class_static_block);
    // Chrome 80 < 84 → private method 미지원
    try std.testing.expect(f.class_private_method);
}

test "unsupportedFeatures — chrome80,safari14 교집합" {
    const f = unsupportedFeatures(&.{
        .{ .engine = .chrome, .major = 80 },
        .{ .engine = .safari, .major = 14 },
    });
    // 둘 다 arrow 지원
    try std.testing.expect(!f.arrow);
    // Chrome 80: optional chaining 미지원 → 전체 결과도 미지원
    try std.testing.expect(f.optional_chaining);
    // Safari 14: class static block(16.4) 미지원 → 전체 결과도 미지원
    try std.testing.expect(f.class_static_block);
    // 둘 다 logical assignment 미지원 (Chrome 85, Safari 14)
    // Chrome 80 < 85 → 미지원
    try std.testing.expect(f.logical_assignment);
    // Safari 14 < 15 → private method 미지원
    try std.testing.expect(f.class_private_method);
}

test "unsupportedFeatures — hermes 0.12 지원/미지원 구분" {
    const f = unsupportedFeatures(&.{
        .{ .engine = .hermes, .major = 0, .minor = 12 },
    });
    // hermes 0.7+: ES2015 (arrow/class/template_literal 등) 지원
    try std.testing.expect(!f.arrow);
    try std.testing.expect(!f.class);
    try std.testing.expect(!f.template_literal);
    // hermes 0.12: async_await + optional_chaining 지원
    try std.testing.expect(!f.async_await);
    try std.testing.expect(!f.for_of);
    try std.testing.expect(!f.optional_chaining);
    // hermes: private methods 미지원 (compat table에 없음)
    try std.testing.expect(f.class_private_method);
}

test "needsAnyES2015 — es2020은 false" {
    const f = fromESTarget(.es2020);
    try std.testing.expect(!f.needsAnyES2015());
}

test "needsAnyES2015 — es5는 true" {
    const f = fromESTarget(.es5);
    try std.testing.expect(f.needsAnyES2015());
}

test "merge — 두 bitmask 합산" {
    const a = UnsupportedFeatures{ .arrow = true };
    const b = UnsupportedFeatures{ .class = true };
    const merged = a.merge(b);
    try std.testing.expect(merged.arrow);
    try std.testing.expect(merged.class);
    try std.testing.expect(!merged.template_literal);
}

test "Engine.fromString — 정상 케이스" {
    try std.testing.expectEqual(Engine.chrome, Engine.fromString("chrome").?);
    try std.testing.expectEqual(Engine.chrome, Engine.fromString("Chrome").?);
    try std.testing.expectEqual(Engine.safari, Engine.fromString("safari").?);
    try std.testing.expectEqual(Engine.node, Engine.fromString("node").?);
    try std.testing.expectEqual(Engine.hermes, Engine.fromString("hermes").?);
    try std.testing.expectEqual(Engine.ios, Engine.fromString("ios").?);
    try std.testing.expectEqual(Engine.deno, Engine.fromString("deno").?);
}

test "Engine.fromString — 에러 케이스" {
    try std.testing.expectEqual(@as(?Engine, null), Engine.fromString("unknown"));
    try std.testing.expectEqual(@as(?Engine, null), Engine.fromString(""));
    try std.testing.expectEqual(@as(?Engine, null), Engine.fromString("verylongenginenameover10"));
}

// ─── fromESTarget 경계값 테스트 ───

test "fromESTarget — es2015는 ES2015만 지원" {
    const f = fromESTarget(.es2015);
    // ES2015 자체는 지원 → false
    try std.testing.expect(!f.arrow);
    try std.testing.expect(!f.class);
    try std.testing.expect(!f.generator);
    // ES2016부터는 미지원 → true
    try std.testing.expect(f.exponentiation);
    try std.testing.expect(f.async_await);
    try std.testing.expect(f.nullish_coalescing);
}

test "fromESTarget — es2016은 exponentiation 지원" {
    const f = fromESTarget(.es2016);
    try std.testing.expect(!f.arrow);
    try std.testing.expect(!f.exponentiation);
    try std.testing.expect(f.async_await); // ES2017부터
}

test "fromESTarget — es2022는 class_static_block, class_private_method 지원" {
    const f = fromESTarget(.es2022);
    try std.testing.expect(!f.class_static_block);
    try std.testing.expect(!f.class_private_method);
    try std.testing.expect(!f.logical_assignment);
    try std.testing.expect(!f.optional_chaining);
    // es2022에서 ES2023+ 미지원
    try std.testing.expect(f.hashbang);
    try std.testing.expect(f.using);
}

// ─── 엔진 버전 경계값 테스트 ───

test "unsupportedFeatures — chrome49 경계: arrow 지원 시작" {
    // chrome 48 < 49 → arrow 미지원
    const f48 = unsupportedFeatures(&.{.{ .engine = .chrome, .major = 48 }});
    try std.testing.expect(f48.arrow);
    // chrome 49 >= 49 → arrow 지원
    const f49 = unsupportedFeatures(&.{.{ .engine = .chrome, .major = 49 }});
    try std.testing.expect(!f49.arrow);
}

test "unsupportedFeatures — chrome91 경계: optional chaining + class static block" {
    const f90 = unsupportedFeatures(&.{.{ .engine = .chrome, .major = 90 }});
    try std.testing.expect(f90.optional_chaining); // 91 미만 → 미지원
    try std.testing.expect(f90.class_static_block);

    const f91 = unsupportedFeatures(&.{.{ .engine = .chrome, .major = 91 }});
    try std.testing.expect(!f91.optional_chaining); // 91 이상 → 지원
    try std.testing.expect(!f91.class_static_block);
}

test "unsupportedFeatures — safari minor 버전 경계 (10.0 vs 10.1)" {
    // safari 10.0: exponentiation(10.1) 미지원
    const f10_0 = unsupportedFeatures(&.{.{ .engine = .safari, .major = 10, .minor = 0 }});
    try std.testing.expect(f10_0.exponentiation);
    try std.testing.expect(!f10_0.arrow); // arrow(10) 지원

    // safari 10.1: exponentiation 지원
    const f10_1 = unsupportedFeatures(&.{.{ .engine = .safari, .major = 10, .minor = 1 }});
    try std.testing.expect(!f10_1.exponentiation);
}

test "unsupportedFeatures — node16.9 경계: optional chaining" {
    // node 16.8 < 16.9 → optional chaining 미지원
    const f16_8 = unsupportedFeatures(&.{.{ .engine = .node, .major = 16, .minor = 8 }});
    try std.testing.expect(f16_8.optional_chaining);

    // node 16.9 → optional chaining 지원
    const f16_9 = unsupportedFeatures(&.{.{ .engine = .node, .major = 16, .minor = 9 }});
    try std.testing.expect(!f16_9.optional_chaining);
}

// ─── 복합 엔진 타겟 ───

test "unsupportedFeatures — 3개 엔진 교집합" {
    const f = unsupportedFeatures(&.{
        .{ .engine = .chrome, .major = 91 },
        .{ .engine = .safari, .major = 14 },
        .{ .engine = .node, .major = 16 },
    });
    // chrome91: 모두 지원 (class_static_block 포함)
    // safari14: class_static_block(16.4) 미지원
    // node16: class_static_block(16.11) 미지원, optional_chaining(16.9) 미지원
    try std.testing.expect(!f.arrow);
    try std.testing.expect(!f.nullish_coalescing);
    try std.testing.expect(f.class_static_block); // safari + node 모두 미지원
    try std.testing.expect(f.optional_chaining); // node16.0 < 16.9
    try std.testing.expect(f.using); // 모든 엔진이 using 미지원
}

test "unsupportedFeatures — 최신 엔진은 모두 지원" {
    const f = unsupportedFeatures(&.{
        .{ .engine = .chrome, .major = 134 },
        .{ .engine = .firefox, .major = 132 },
        // safari 26: regex_modifiers (#4210) 가 safari 26 부터라 이전 버전은
        // 모든 feature 지원이 아니다 (dup-named 의 17.4 와 다른 경계).
        .{ .engine = .safari, .major = 26 },
    });
    // No engine runs auto-accessors yet (#5695).
    try std.testing.expectEqual(@as(Bits, @bitCast(UnsupportedFeatures{ .decorator_auto_accessor = true })), @as(Bits, @bitCast(f)));
}

test "unsupportedFeatures — hermes 0.7 지원/미지원 구분" {
    const f = unsupportedFeatures(&.{
        .{ .engine = .hermes, .major = 0, .minor = 7 },
    });
    // hermes 0.7에서 지원하는 것들 (ES2015 baseline + ES2016~2020 일부)
    try std.testing.expect(!f.arrow);
    try std.testing.expect(!f.class);
    try std.testing.expect(!f.template_literal);
    try std.testing.expect(!f.destructuring);
    try std.testing.expect(!f.default_params);
    try std.testing.expect(!f.block_scoping);
    try std.testing.expect(!f.generator);
    try std.testing.expect(!f.new_target);
    try std.testing.expect(!f.for_of);
    try std.testing.expect(!f.spread);
    try std.testing.expect(!f.object_extensions);
    try std.testing.expect(!f.exponentiation);
    try std.testing.expect(!f.object_spread);
    try std.testing.expect(!f.nullish_coalescing);
    try std.testing.expect(!f.logical_assignment);
    // hermes 0.7 < 0.12 → async_await / optional_chaining 미지원
    try std.testing.expect(f.async_await);
    try std.testing.expect(f.optional_chaining);
    // hermes 미지원 (compat table에 없음)
    try std.testing.expect(f.class_static_block);
    try std.testing.expect(f.class_private_method);
}

test "unsupportedFeatures — 단일 엔진 + hermes 교집합은 hermes 미지원이 지배" {
    const f = unsupportedFeatures(&.{
        .{ .engine = .chrome, .major = 100 },
        .{ .engine = .hermes, .major = 0, .minor = 12 },
    });
    // chrome100 + hermes 0.12 둘 다 ES2015 + ES2020 지원
    try std.testing.expect(!f.arrow);
    try std.testing.expect(!f.class);
    try std.testing.expect(!f.optional_chaining);
    // hermes 가 미지원하는 features 는 결과도 미지원 (지배)
    try std.testing.expect(f.class_private_method);
    try std.testing.expect(f.class_private_field);
    try std.testing.expect(f.top_level_await);
}

// ─── versionLessThan 엣지 케이스 ───

test "unsupportedFeatures — 정확히 같은 버전은 지원" {
    // deno 1.0 = arrow 최소 지원 버전 → 지원
    const f = unsupportedFeatures(&.{.{ .engine = .deno, .major = 1, .minor = 0 }});
    try std.testing.expect(!f.arrow);
    try std.testing.expect(!f.class);
}

test "unsupportedFeatures — 빈 타겟은 모두 지원" {
    const f = unsupportedFeatures(&.{});
    try std.testing.expectEqual(@as(Bits, 0), @as(Bits, @bitCast(f)));
}

// ─── EngineVersion.fromString 테스트 ───

test "EngineVersion.fromString — 정상 케이스" {
    const ev1 = EngineVersion.fromString("chrome80").?;
    try std.testing.expectEqual(Engine.chrome, ev1.engine);
    try std.testing.expectEqual(@as(u16, 80), ev1.major);
    try std.testing.expectEqual(@as(u16, 0), ev1.minor);

    const ev2 = EngineVersion.fromString("safari14.1").?;
    try std.testing.expectEqual(Engine.safari, ev2.engine);
    try std.testing.expectEqual(@as(u16, 14), ev2.major);
    try std.testing.expectEqual(@as(u16, 1), ev2.minor);

    const ev3 = EngineVersion.fromString("node16.11").?;
    try std.testing.expectEqual(Engine.node, ev3.engine);
    try std.testing.expectEqual(@as(u16, 16), ev3.major);
    try std.testing.expectEqual(@as(u16, 11), ev3.minor);
}

test "EngineVersion.fromString — 에러 케이스" {
    try std.testing.expectEqual(@as(?EngineVersion, null), EngineVersion.fromString(""));
    try std.testing.expectEqual(@as(?EngineVersion, null), EngineVersion.fromString("80"));
    try std.testing.expectEqual(@as(?EngineVersion, null), EngineVersion.fromString("chrome"));
    try std.testing.expectEqual(@as(?EngineVersion, null), EngineVersion.fromString("unknown80"));
}

test "parseBrowserslistEntry — 표준 출력 형식" {
    const ev1 = parseBrowserslistEntry("chrome 100").?;
    try std.testing.expectEqual(Engine.chrome, ev1.engine);
    try std.testing.expectEqual(@as(u16, 100), ev1.major);

    const ev2 = parseBrowserslistEntry("ios_saf 14.5").?;
    try std.testing.expectEqual(Engine.ios, ev2.engine);
    try std.testing.expectEqual(@as(u16, 14), ev2.major);
    try std.testing.expectEqual(@as(u16, 5), ev2.minor);

    const ev3 = parseBrowserslistEntry("and_chr 100").?;
    try std.testing.expectEqual(Engine.chrome, ev3.engine);
}

test "parseBrowserslistEntry — operator + 공백" {
    const ev1 = parseBrowserslistEntry("chrome >= 87").?;
    try std.testing.expectEqual(Engine.chrome, ev1.engine);
    try std.testing.expectEqual(@as(u16, 87), ev1.major);

    const ev2 = parseBrowserslistEntry("firefox>78").?;
    try std.testing.expectEqual(Engine.firefox, ev2.engine);
    try std.testing.expectEqual(@as(u16, 78), ev2.major);

    // EngineVersion.fromString 호환 (공백/operator 없음)
    const ev3 = parseBrowserslistEntry("chrome80").?;
    try std.testing.expectEqual(Engine.chrome, ev3.engine);
    try std.testing.expectEqual(@as(u16, 80), ev3.major);
}

test "parseBrowserslistEntry — 미매핑/잘못된 syntax 는 null" {
    try std.testing.expectEqual(@as(?EngineVersion, null), parseBrowserslistEntry(""));
    try std.testing.expectEqual(@as(?EngineVersion, null), parseBrowserslistEntry("defaults"));
    try std.testing.expectEqual(@as(?EngineVersion, null), parseBrowserslistEntry("> 0.5%"));
    try std.testing.expectEqual(@as(?EngineVersion, null), parseBrowserslistEntry("samsung 14"));
}

test "parseBrowserslistEntry — opera 는 Chromium alias" {
    // Opera 80 → Chromium 93 (보수적 +13). chrome 엔진으로 매핑.
    const ev1 = parseBrowserslistEntry("opera 80").?;
    try std.testing.expectEqual(Engine.chrome, ev1.engine);
    try std.testing.expectEqual(@as(u16, 93), ev1.major);

    // op_mob 도 같은 매핑.
    const ev2 = parseBrowserslistEntry("op_mob 75").?;
    try std.testing.expectEqual(Engine.chrome, ev2.engine);
    try std.testing.expectEqual(@as(u16, 88), ev2.major);

    // Opera 15 (Blink 시작) → Chromium 28.
    const ev3 = parseBrowserslistEntry("opera 15").?;
    try std.testing.expectEqual(Engine.chrome, ev3.engine);
    try std.testing.expectEqual(@as(u16, 28), ev3.major);

    // Presto (Opera 14 이하) 는 Chrome 매트릭스로 매핑 불가 → null.
    try std.testing.expectEqual(@as(?EngineVersion, null), parseBrowserslistEntry("opera 12"));
}

test "browserslistToUnsupported — 다중 엔진 union" {
    // chrome 91 + firefox 79: 양쪽 다 optional_chaining 지원, 양쪽 다 logical_assignment 지원
    const f1 = browserslistToUnsupported("chrome >= 91, firefox 79").?;
    try std.testing.expect(!f1.optional_chaining);
    try std.testing.expect(!f1.logical_assignment);

    // chrome 87 + firefox 78: firefox 78 < 79 → logical_assignment 미지원 → union 도 미지원
    const f2 = browserslistToUnsupported("chrome 87, firefox 78").?;
    try std.testing.expect(f2.logical_assignment);
    // chrome 87 < 91 → optional_chaining 미지원
    try std.testing.expect(f2.optional_chaining);
}

test "browserslistToUnsupported — stat 쿼리는 null" {
    try std.testing.expectEqual(@as(?UnsupportedFeatures, null), browserslistToUnsupported("defaults"));
    try std.testing.expectEqual(@as(?UnsupportedFeatures, null), browserslistToUnsupported("last 2 versions"));
}

test "regex_modifiers — es2024는 미지원, es2025는 지원 (#4210)" {
    try std.testing.expect(fromESTarget(.es2024).regex_modifiers);
    try std.testing.expect(!fromESTarget(.es2025).regex_modifiers);
    try std.testing.expect(!fromESTarget(.esnext).regex_modifiers);
    // es5 = 모든 feature 미지원에 포함
    try std.testing.expect(fromESTarget(.es5).regex_modifiers);
}

test "regex_modifiers — safari 26 경계 (dup-named 의 17.4 와 다름, #4210)" {
    // Safari 25 < 26 → modifiers 미지원이지만 dup-named(17.4)는 지원
    const s25 = unsupportedFeatures(&.{.{ .engine = .safari, .major = 25 }});
    try std.testing.expect(s25.regex_modifiers);
    try std.testing.expect(!s25.regex_duplicate_named_groups);
    // Safari 26 → 둘 다 지원
    const s26 = unsupportedFeatures(&.{.{ .engine = .safari, .major = 26 }});
    try std.testing.expect(!s26.regex_modifiers);
    // node 22 < 23 → 미지원, node 23 → 지원
    try std.testing.expect(unsupportedFeatures(&.{.{ .engine = .node, .major = 22 }}).regex_modifiers);
    try std.testing.expect(!unsupportedFeatures(&.{.{ .engine = .node, .major = 23 }}).regex_modifiers);
    // hermes: compat table 미등록 → 항상 미지원
    try std.testing.expect(unsupportedFeatures(&.{.{ .engine = .hermes, .major = 0, .minor = 12 }}).regex_modifiers);
}

test "regex_lookbehind — safari 16.4 경계 + es2018 (#4210 m-anchor 게이트)" {
    // es2017 미지원, es2018 지원 (m-modifier 앵커 재작성 가능 여부)
    try std.testing.expect(fromESTarget(.es2017).regex_lookbehind);
    try std.testing.expect(!fromESTarget(.es2018).regex_lookbehind);
    try std.testing.expect(fromESTarget(.es5).regex_lookbehind);
    // Safari 16.3 < 16.4 → lookbehind 미지원 (named-group 11.1 과 경계 다름)
    const s163 = unsupportedFeatures(&.{.{ .engine = .safari, .major = 16, .minor = 3 }});
    try std.testing.expect(s163.regex_lookbehind);
    try std.testing.expect(!s163.regex_named_groups); // named 는 11.1 부터 지원
    const s164 = unsupportedFeatures(&.{.{ .engine = .safari, .major = 16, .minor = 4 }});
    try std.testing.expect(!s164.regex_lookbehind);
    // hermes: 미등록 → 미지원(m-modifier bail)
    try std.testing.expect(unsupportedFeatures(&.{.{ .engine = .hermes, .major = 0, .minor = 12 }}).regex_lookbehind);
    // regex_lookbehind 는 lowering 트리거가 아님 — needsRegexLowering 에 미포함.
    try std.testing.expect(!(UnsupportedFeatures{ .regex_lookbehind = true }).needsRegexLowering());
}

// ─── React Native 버전 타겟 (`--rn-version`) ───
//
// `--platform=react-native` 단독은 기존대로 `fromHermesPreset()` (보수적, 사실상 ES5).
// `--rn-version` 을 함께 주면 RN 버전별 정밀 매트릭스(`fromReactNativeVersion`)가 적용된다:
//   - @react-native/babel-preset (hermes-stable profile) 패리티 = Hermes 네이티브 지원
//     기능은 그대로 두고 실제 갭만 다운레벨.
//   - + 알려진 Hermes 런타임 버그 안전망 {arrow, block_scoping} (#1299) 은 항상 유지.
// 연산자 의미(안전 우선): `>=`/`>`/`==`/bare → 그 버전 floor, `<=`/`<` → 가장 보수적(테이블 최저).

test "RN spec — bare / >= / == 는 동일 floor 로 해석" {
    const bare = fromReactNativeVersionSpec("0.74").?;
    const gte = fromReactNativeVersionSpec(">=0.74").?;
    const eq = fromReactNativeVersionSpec("==0.74").?;
    try std.testing.expectEqual(@as(Bits, @bitCast(bare)), @as(Bits, @bitCast(gte)));
    try std.testing.expectEqual(@as(Bits, @bitCast(bare)), @as(Bits, @bitCast(eq)));
}

test "RN spec — 공백/연산자 변형 + 잘못된 입력" {
    try std.testing.expect(fromReactNativeVersionSpec(">= 0.74") != null);
    try std.testing.expect(fromReactNativeVersionSpec(" 0.80 ") != null);
    try std.testing.expect(fromReactNativeVersionSpec("<=0.84") != null);
    // 잘못된 입력 → null (CLI 가 친절한 에러로 안내)
    try std.testing.expectEqual(@as(?UnsupportedFeatures, null), fromReactNativeVersionSpec(""));
    try std.testing.expectEqual(@as(?UnsupportedFeatures, null), fromReactNativeVersionSpec("garbage"));
    try std.testing.expectEqual(@as(?UnsupportedFeatures, null), fromReactNativeVersionSpec("0.x"));
    try std.testing.expectEqual(@as(?UnsupportedFeatures, null), fromReactNativeVersionSpec(">=abc"));
    // 점 없는 단일 정수는 거부 (RN 은 항상 0.minor — "74" 를 0.74 로 오인하지 않도록)
    try std.testing.expectEqual(@as(?UnsupportedFeatures, null), fromReactNativeVersionSpec("74"));
    try std.testing.expectEqual(@as(?UnsupportedFeatures, null), fromReactNativeVersionSpec(".74"));
    try std.testing.expectEqual(@as(?UnsupportedFeatures, null), fromReactNativeVersionSpec("0."));
}

test "RN target — arrow/block_scoping 안전망은 모든 버전에서 항상 유지 (#1299)" {
    inline for (.{ "0.70", "0.74", "0.80", "0.84", "0.99" }) |v| {
        const f = fromReactNativeVersionSpec(v).?;
        try std.testing.expect(f.arrow); // Hermes object-literal arrow-ternary 버그 회피
        try std.testing.expect(f.block_scoping); // Hermes for-let 평가 버그 회피
    }
}

test "RN target — using / top_level_await 는 모든 RN 버전에서 미지원" {
    inline for (.{ "0.70", "0.84" }) |v| {
        const f = fromReactNativeVersionSpec(v).?;
        try std.testing.expect(f.using); // ES2025, Hermes 미구현
        try std.testing.expect(f.top_level_await); // Hermes 미구현 (Metro IIFE 래핑)
    }
}

test "RN target — 문서에 있는 지원 기능은 네이티브 유지 (listed = supported)" {
    // 진실 소스 = reactnative.dev/docs/0.84/javascript-environment 의 Syntax Transformers.
    // 목록에 있는 기능은 다운레벨하지 않는다 (fromHermesPreset 과 달리 ES5 로 안 내림).
    const f = fromReactNativeVersionSpec("0.84").?;
    try std.testing.expect(!f.class); // ES2015 Classes
    try std.testing.expect(!f.async_await); // ES2017
    try std.testing.expect(!f.optional_chaining); // ES2020
    try std.testing.expect(!f.nullish_coalescing); // ES2020
    try std.testing.expect(!f.exponentiation); // ES2016
    try std.testing.expect(!f.object_spread); // ES2018
    try std.testing.expect(!f.optional_catch_binding); // ES2019
}

test "RN target — 0.84 전의 hermesc 가 거부하는 class 와 async function 은 다운레벨" {
    inline for (.{ "0.70", "0.79", "0.83.9", ">=0.80", "<=0.89" }) |v| {
        const f = fromReactNativeVersionSpec(v).?;
        try std.testing.expect(f.class and f.class_field and f.async_await);
        try std.testing.expect(!f.destructuring and !f.spread and !f.optional_chaining);
    }
    inline for (.{ "0.84", "0.89", "1.0" }) |v| {
        const f = fromReactNativeVersionSpec(v).?;
        try std.testing.expect(!f.class and !f.class_field and !f.async_await);
    }
}

test "RN target — 문서에 없는 기능은 다운레벨 (listed 외 = transpile)" {
    const f = fromReactNativeVersionSpec("0.84").?;
    try std.testing.expect(f.logical_assignment); // ES2021 — 문서 미기재
    try std.testing.expect(f.class_static_block); // static block (≠ ES2022 static property)
    try std.testing.expect(f.top_level_await); // 문서 미기재
    try std.testing.expect(f.using); // ES2025 — 문서 미기재
}

test "RN target — 단조성: 구버전 unsupported ⊇ 신버전 unsupported" {
    const old = @as(Bits, @bitCast(fromReactNativeVersion(0, 70)));
    const new = @as(Bits, @bitCast(fromReactNativeVersion(0, 84)));
    try std.testing.expectEqual(new, old & new); // new ⊆ old
}

test "RN target — 범위 밖 클램프" {
    // 최저(0.70) 미만 → 가장 보수적 = 0.70 과 동일
    try std.testing.expectEqual(
        @as(Bits, @bitCast(fromReactNativeVersion(0, 70))),
        @as(Bits, @bitCast(fromReactNativeVersionSpec("0.50").?)),
    );
    // 최신 초과 → 최신 테이블 엔트리(0.85)와 동일
    try std.testing.expectEqual(
        @as(Bits, @bitCast(fromReactNativeVersion(0, 85))),
        @as(Bits, @bitCast(fromReactNativeVersionSpec("0.999").?)),
    );
}

test "RN target — <= / < 는 가장 보수적(테이블 최저)" {
    const oldest = @as(Bits, @bitCast(fromReactNativeVersion(0, 70)));
    try std.testing.expectEqual(oldest, @as(Bits, @bitCast(fromReactNativeVersionSpec("<=0.84").?)));
    try std.testing.expectEqual(oldest, @as(Bits, @bitCast(fromReactNativeVersionSpec("<0.84").?)));
}

test "common private lowering plan closes partial feature combinations" {
    const cases = [_]UnsupportedFeatures{ .{}, .{ .class = true }, .{ .class_private_method = true }, .{ .class_private_field = true }, .{ .class_private_method = true, .class_private_field = true } };
    for (cases) |features| {
        const plan = features.privateLoweringPlan();
        const expected = features.class or features.class_private_method or features.class_private_field;
        try std.testing.expectEqual(expected, plan.methods);
        try std.testing.expectEqual(expected, plan.fields);
    }
}
