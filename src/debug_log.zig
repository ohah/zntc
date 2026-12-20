//! ZNTC 디버그 로그 인프라.
//!
//! 카테고리별 토글 가능한 진단 로그. `ZNTC_DEBUG` env 또는 NAPI option
//! (`BundleOptions.debug`) 으로 활성화. 비활성 카테고리는 `enabled()` 의 분기
//! 한 번만 통과하므로 hot path 영향 최소.
//!
//! ### 사용법
//! ```zig
//! const debug_log = @import("debug_log.zig");
//!
//! debug_log.print(.compiled_cache, "hits={d} misses={d}\n", .{ hits, misses });
//! // 또는 format 계산이 비싸면:
//! if (debug_log.enabled(.compiled_cache)) {
//!     const expensive = try computeSummary();
//!     defer allocator.free(expensive);
//!     debug_log.print(.compiled_cache, "{s}\n", .{expensive});
//! }
//! ```
//!
//! ### 카테고리 추가
//! `Category` enum 에 이름 추가 → 끝. wildcard 는 지원하지 않음 (쉼표 구분 명시만).
//!
//! ### env 형식
//! `ZNTC_DEBUG=compiled_cache,hmr` — 쉼표 구분. 공백/대소문자 무시.

const std = @import("std");
const env_flag = @import("env_flag.zig");

pub const Category = @import("debug_category.zig").Category;

pub fn snapshotMask() u64 {
    return enabled_mask.load(.monotonic);
}

pub fn clockIo() ?std.Io {
    return dlog_io;
}

// 활성 카테고리 bitmask. enum 값을 비트 인덱스로 사용.
// N-API builds may add debug categories from multiple threads.
// wasm32 lacks native 64-bit atomics. All categories fit in one word.
comptime {
    if (@typeInfo(Category).@"enum".field_names.len > @bitSizeOf(usize))
        @compileError("debug categories exceed the target's atomic word size");
}
var enabled_mask: std.atomic.Value(usize) = .init(0);

/// 활성 여부 조회. hot path 에서 호출 가능 (single u64 AND).
pub fn enabled(cat: Category) bool {
    const bit = @as(u64, 1) << @backingInt(cat);
    return (snapshotMask() & bit) != 0;
}

/// 쉼표 구분 카테고리 이름 목록을 mask 에 합집합으로 추가. 기존 활성은 유지.
/// env / NAPI / CLI 어느 진입점에서 호출해도 동일 동작.
pub fn addFromCsv(csv: []const u8) void {
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |name| {
        if (Category.fromString(name)) |c| {
            _ = enabled_mask.fetchOr(@as(usize, 1) << @backingInt(c), .monotonic);
        }
    }
}

/// 문자열 리스트를 mask 에 합집합으로 추가 (NAPI option 용).
pub fn addCategories(names: []const []const u8) void {
    for (names) |name| {
        if (Category.fromString(name)) |c| {
            _ = enabled_mask.fetchOr(@as(usize, 1) << @backingInt(c), .monotonic);
        }
    }
}

/// 프로세스 시작 시 1회 호출. `ZNTC_DEBUG` env 를 읽어 mask 초기화.
/// CLI main / NAPI entry 양쪽에서 호출 — 중복 호출 해도 idempotent.
/// Zig 0.16: monotonic clock 측정이 io 를 요구한다. debug_log 는 instrumentation
/// 전역 모듈이라 audit hot path 마다 io 를 파라미터로 끌어들이지 않고
/// `initFromEnv(io)` 에서 1회 저장한 모듈-전역 io 를 쓴다.
var dlog_io: ?std.Io = null;

/// monotonic 경과 측정용 clock (구 std.time.Timer 대체).
const monotonic_clock: std.Io.Clock = .awake;

pub fn initFromEnv(io: std.Io) void {
    dlog_io = io;
    // Zig 0.16: std.process.getEnvVarOwned 제거 → libc getenv 기반 env_flag.get
    // (borrowed slice, allocator 불필요).
    if (env_flag.get("ZNTC_DEBUG")) |v| addFromCsv(v);
}

/// 테스트/재설정용. 전체 비활성.
pub fn resetForTest() void {
    enabled_mask.store(0, .monotonic);
}

/// 카테고리 prefix 를 붙여 stderr 로 출력. 비활성이면 no-op.
/// 호출 예: `print(.compiled_cache, "hits={d}\n", .{count})`
/// `cat` 은 comptime — prefix 를 comptime concat 하여 호출 사이트별 zero-cost.
pub fn print(comptime cat: Category, comptime fmt: []const u8, args: anytype) void {
    if (!enabled(cat)) return;
    std.debug.print("[" ++ @tagName(cat) ++ "] " ++ fmt, args);
}

/// per-call 분포 측정용 보조 구조체. 카테고리 비활성 시 `on=false`, `timer=null`
/// — `if (audit.on)` 한 줄 분기로 모든 audit 작업 (값 계산 + 출력) 을 게이트해
/// hot path 의 disabled-path 비용을 최소화한다. enabled 시에만 `Timer.start` 호출.
pub const AuditScope = struct {
    on: bool,
    start_ts: ?std.Io.Timestamp,

    pub inline fn elapsedNs(self: *AuditScope) u64 {
        if (self.start_ts) |start| {
            const io = dlog_io orelse return 0;
            return @intCast(@max(0, start.untilNow(io, monotonic_clock).toNanoseconds()));
        }
        return 0;
    }
};

pub inline fn auditScope(comptime cat: Category) AuditScope {
    const on = enabled(cat);
    return .{
        .on = on,
        .start_ts = if (on) (if (dlog_io) |io| std.Io.Timestamp.now(io, monotonic_clock) else null) else null,
    };
}

// ===========================================================================
// Tests
// ===========================================================================

test "Category.fromString 매칭" {
    try std.testing.expect(Category.fromString("compiled_cache") == .compiled_cache);
    try std.testing.expect(Category.fromString("COMPILED_CACHE") == .compiled_cache);
    try std.testing.expect(Category.fromString("runtime_polyfills") == .runtime_polyfills);
    try std.testing.expect(Category.fromString("  compiled_cache  ") == .compiled_cache);
    try std.testing.expect(Category.fromString("nonexistent") == null);
    try std.testing.expect(Category.fromString("") == null);
}

test "addFromCsv: 여러 카테고리 + 알 수 없는 이름은 무시" {
    resetForTest();
    defer resetForTest();

    addFromCsv("compiled_cache, unknown ,compiled_cache");
    try std.testing.expect(enabled(.compiled_cache));
}

test "addFromCsv: 공백만 있는 항목은 무시" {
    resetForTest();
    defer resetForTest();

    addFromCsv(" , ,");
    try std.testing.expect(!enabled(.compiled_cache));
}

test "enabled: 기본값은 false" {
    resetForTest();
    defer resetForTest();

    try std.testing.expect(!enabled(.compiled_cache));
}
