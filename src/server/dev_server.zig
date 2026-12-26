const std = @import("std");
const spin = @import("../util/spin_lock.zig");
const builtin = @import("builtin");
const http = std.http;
const access = @import("access.zig");
const mime = @import("mime.zig");
const url_path = @import("../util/url_path.zig");
const DevWatch = @import("dev_watch.zig").DevWatch;
const tls = @import("tls.zig");
const lib = @import("../root.zig");
const Bundler = lib.bundler.Bundler;
const BundleOptions = lib.bundler.BundleOptions;
const BundleResult = lib.bundler.BundleResult;
const watch_config = @import("watch_config.zig");
const plugin_mod = lib.bundler.plugin;
const server_events = @import("events.zig");

const WsClients = server_events.WsClients;
const ErrorState = server_events.ErrorState;
pub const SseSink = server_events.SseSink;
const SseClients = server_events.SseClients;
pub const EventType = server_events.EventType;
const writeJsonEscaped = lib.string_escape.writeEscaped;

/// 0.16: `std.fs.File.DeprecatedWriter` 제거. critical 진단/배너는 io 가 없는
/// 경로(thread 진입 전 init 등)에서도 찍어야 하므로, io 불필요한
/// `std.debug.print`(잠금 stderr) 로 위임하는 얇은 shim. `getLog().print(fmt, args)
/// catch {}` 호출 형태를 그대로 유지하려고 `print` 가 `!void` 를 반환한다.
const DebugLog = struct {
    pub fn print(_: DebugLog, comptime fmt: []const u8, args: anytype) error{}!void {
        std.debug.print(fmt, args);
    }
};
fn getLog() DebugLog {
    return .{};
}

// Windows 의 getsockname 은 libc 가 아니라 ws2_32 가 stdcall 규약으로 export 한다.
// `std.c.getsockname` 은 `extern "c"`(cdecl) 라 x86-windows-msvc(32-bit) 에서 심볼이
// `_getsockname` 으로 mangle 되는데 ws2_32 는 `_getsockname@12`(stdcall) 만 제공 →
// undefined symbol. (x64/arm64-windows 는 데코레이션이 없어 우연히 매칭돼 통과.)
// winapi(=x86 에서 stdcall) 규약으로 ws2_32 와 직접 매칭하는 선언을 둔다. Windows 의
// namelen 인자는 `int*`(i32) — POSIX 의 socklen_t 와 폭이 같아 값은 동일.
const ws2_32_getsockname = if (builtin.target.os.tag == .windows)
    struct {
        extern "ws2_32" fn getsockname(s: std.posix.fd_t, name: *std.c.sockaddr, namelen: *i32) callconv(.winapi) c_int;
    }.getsockname
else {};

/// listen 소켓의 실제 bound port 조회. 0.16 `std.Io.net.Server` 는 bound
/// address 를 노출하지 않아(listen_address 필드 제거), port 0 (OS-assigned
/// ephemeral) 케이스를 위해 `getsockname` 으로 직접 조회한다. 실패 시
/// fallback(옵션 지정 port) 을 그대로 반환 — 비-ephemeral 경로는 무영향.
fn socketBoundPort(handle: std.posix.fd_t, fallback: u16) u16 {
    var addr: std.c.sockaddr.in = undefined;
    if (builtin.target.os.tag == .windows) {
        var addrlen: i32 = @sizeOf(std.c.sockaddr.in);
        if (ws2_32_getsockname(handle, @ptrCast(&addr), &addrlen) != 0) return fallback;
    } else {
        var addrlen: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
        if (std.c.getsockname(handle, @ptrCast(&addr), &addrlen) != 0) return fallback;
    }
    // sockaddr.in.port 는 network byte order(big-endian).
    return std.mem.bigToNative(u16, addr.port);
}

pub const DevServer = struct {
    /// Routine log helper — `quiet=true` 면 silent. instance method 안에서 사용.
    /// CLI 환경 (default quiet=false) 은 그대로 출력, NAPI embed 는 silent.
    ///
    /// ── CANONICAL SCOPE LIST ─────────────────────────────────────────────────
    /// quiet 가드되는 routine progress 카테고리 (단일 진실 소스):
    ///   1. request access (200/500)
    ///   2. HMR
    ///   3. WS
    ///   4. watcher
    ///   5. sse
    ///   6. bundle progress
    ///   7. cache reset
    ///
    /// 카테고리 추가/제거 시 본 리스트를 갱신 + 다음 사이트도 sync 필수:
    ///   - dev_server.zig `Options.quiet` field doc (직접 enumerate)
    ///   - packages/core/src/napi/serve_entry.zig napiStartDevServer 주석
    ///   - packages/core/index.ts `StartDevServerOptions.quiet` TSDoc
    /// 세 사이트는 본 canonical 리스트를 가리키는 "see" 참조만 유지.
    ///
    /// **scope 외 (quiet 와 무관 항상 stderr)**: critical 진단 — init failure (cert
    /// 로드/디렉토리/overlay sentinel), start fatal (host parse / listen fail / watch
    /// thread spawn), deinit UAF 경고. caller 가 직접 `getLog().print(...)` 호출. 사용자가
    /// quiet=true 줘도 진단 못 보면 NAPI throwError 의 generic 메시지로는 root cause
    /// 추적 불가.
    pub fn routineLog(self: *const DevServer, comptime fmt: []const u8, args: anytype) void {
        if (self.quiet) return;
        getLog().print(fmt, args) catch {};
    }

    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    root_path: []const u8,
    /// 실제 listen 중인 port. listen 전엔 init 시점 옵션값, listen 후엔 OS-assigned
    /// port (옵션이 0 이었던 경우) 포함 실제 값. NAPI `getDevServerPort` 가 이 필드 노출.
    port: u16,
    host: []const u8,
    allowed_hosts: []const []const u8,
    open: bool,
    /// stderr 출력 silence. NAPI embed 등 외부 logger 가 있을 때 true.
    quiet: bool,
    tcp_server: ?std.Io.net.Server,
    entry_point: ?[]const u8,
    /// The entry point first, then every other module script of the page.
    abs_entries: []const []const u8,
    ws_clients: WsClients = .{},
    sse_clients: SseClients = .{},
    /// 모노토닉 이벤트 시퀀스 (SSE payload의 id 필드).
    event_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// event_seq fallback 보호용 — 32-bit 타깃은 64-bit atomic 미지원이라
    /// `loadSeq`/`nextSeq`가 atomic 대신 이 mutex로 직렬화한다 (아래 헬퍼 참조).
    seq_mutex: spin.SpinLock = .{},
    error_state: ErrorState = .{},
    /// Control API `/reset-cache`가 설정; watch 스레드가 다음 iteration에서 소비.
    cache_reset_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// shutdown() 호출 시 set; acceptLoop가 다음 iteration에서 종료.
    shutdown_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// listen 완료 + self.port 갱신 완료 신호 (release / acquire 로 cross-thread
    /// publish). `getDevServerPort` 가 acquire 로 읽기 — port 0 (OS-assigned) 의 실
    /// 값을 다른 thread 에서 안전 조회.
    listen_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// 현재 살아있는 connection (handleConnection thread) 수. deinit 가 0 까지 wait —
    /// handleConnection 의 fetchAdd/Sub 가 path 분기 전이라 모든 connection (plain
    /// HTTP / SSE / HMR WS) 통일 카운팅.
    active_connections: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// entry 모드의 watch 스레드(`DevWatch.run`) 핸들. `start()` 가 채우고 `deinit()` 이 join.
    /// **#4063**: 예전엔 detach 라 deinit 이 frees 후에도 watch 스레드가 살아 self.* 를 건드려
    /// UAF(segfault 0xF0). 이제 핸들을 보관해 shutdown 신호 후 join → 모든 자원 해제 전에 종료 보장.
    watch_thread: ?std.Thread = null,
    /// **#4066**: 활성 connection 의 socket fd 레지스트리. `shutdown()` 이 이들을 SHUT_RDWR 해
    /// keep-alive 로 blocking read 중인 `handleConnection` 을 깨운다 — 안 그러면 listen close/
    /// self-connect 가 accept 만 깨우고 수립된 connection 은 2s deinit timeout 너머 잔존 → freed
    /// 자원 접근 UAF. register/deregister 는 `handleConnection` 이 `mutex` 안에서 수행.
    conn_registry: struct {
        mutex: spin.SpinLock = .{},
        streams: std.ArrayListUnmanaged(std.Io.net.Stream) = .empty,
    } = .{},
    plugins: []const plugin_mod.Plugin = &.{},
    proxy: []const ProxyRule = &.{},
    base_path: []const u8 = "/",
    define: []const @import("../transformer/transformer.zig").DefineEntry = &.{},
    /// asset 옵션 — `zntc dev` 도 build 와 동일하게 `--loader:.ext=type` /
    /// `--asset-names` / `--asset-inline-limit` 을 존중해야 한다 (#4466). 안 그러면
    /// dev 와 build 가 서로 다른 자산을 만들어 "dev 에선 되는데 build 하면 깨진다".
    loader_overrides: []const lib.bundler.types.LoaderOverride = &.{},
    /// Options of the build that this server does not decide itself.
    bundle: BundleOptions,
    /// Nothing that a page gets was read before this time, by the clock that stamps files.
    started: i96,
    asset_names: []const u8 = "[name]-[hash]",
    asset_inline_limit: u32 = lib.bundler.types.default_asset_inline_limit,
    config_source: ?watch_config.Source = null,
    jsx_runtime: @import("../codegen/codegen.zig").JsxRuntime = .classic,
    jsx_import_source: []const u8 = "react",
    jsx_factory: []const u8 = "React.createElement",
    jsx_fragment: []const u8 = "React.Fragment",
    sourcemap_cache: struct {
        mutex: spin.SpinLock = .{},
        data: ?[]const u8 = null,
    } = .{},
    /// 번들러 asset 출력(file 로더 자산 + CSS 청크)의 **메모리** 캐시 — path → contents
    /// (#4466). 둘 다 allocator 소유.
    ///
    /// CSS 의 `url()` 은 이제 `/codicon-a1b2c3d4.ttf` 같은 방출 자산을 가리키는데, dev
    /// 서버는 root_dir 의 정적 파일만 서빙하므로 이게 없으면 404 → dev 에서만 폰트/
    /// 아이콘이 깨진다 (prod 빌드는 정상).
    ///
    /// **디스크에 쓰지 않는다.** root_dir 은 `zntc --serve` 에선 사용자의 *소스*
    /// 디렉토리다. 번들 산출물(`main.css`, worker 청크, plugin emitFile, mf-manifest)
    /// 을 거기 쓰면 이름이 겹치는 손수 작성한 소스 파일을 truncate 로 덮어써 날려
    /// 버린다. 그래서 메모리에 들고 있다가 요청 시 응답한다.
    asset_cache: struct {
        mutex: spin.SpinLock = .{},
        map: std.StringHashMapUnmanaged([]const u8) = .empty,
    } = .{},
    /// dev overlay client — raw template (overlay_client_template) 의 `__ZNTC_HMR_*__`
    /// sentinel 을 protocol 상수로 치환한 결과. init 에서 1회 생성, deinit 에서 free.
    /// JS 측 packages/web/runtime/dev-overlay-client.mjs 와 같은 source/치환표 사용 (#2538 4-3).
    /// default 미제공 — partial-init 인스턴스가 serveAppDevClient 로 빈 body 응답하는
    /// silent regression 차단.
    overlay_client: []u8,
    /// TLS context — `--certfile`/`--keyfile` 양쪽 다 설정된 경우만. null 이면 plain
    /// HTTP. dev server scope 라 1개 cert 만 — SNI multi-cert 는 별도 epic (#2538 4-2).
    tls_ctx: ?tls.TlsContext = null,
    /// PR-3b-iii: lazy compilation 활성 여부 (`Options.lazy_compilation` 사본). true 면
    /// serveBundle 이 dev_split(code_splitting+lazy)로 빌드해 *entry 청크만* 서빙하고,
    /// 동적 import 타겟은 `/<stem>-<pathhash>.js` 라우트에서 on-demand 컴파일한다(RFC A안 (B)).
    lazy_compilation: bool = false,
    /// lazy on-demand 상태 — entry 빌드가 수집한 seed 경로 + 컴파일된 청크 캐시.
    lazy_state: LazyState = .{},

    pub const ProxyRule = struct {
        /// 매칭할 경로 prefix (예: "/api")
        path: []const u8,
        /// 프록시 대상 (예: "http://localhost:8080")
        target: []const u8,
        /// target에서 추출한 host (예: "localhost")
        target_host: []const u8,
        /// target에서 추출한 port
        target_port: u16,

        /// `--proxy PATH=TARGET` 의 target(`http(s)://host[:port]`)에서 host/port 추출.
        /// 명시 port 가 없으면 scheme 기본값(https=443, 그 외=80). host/target 은 입력 슬라이스
        /// borrow — caller 가 수명 보장. cli/options.zig·cli/app.zig 공유(중복·발산 제거).
        pub fn fromTarget(path: []const u8, target: []const u8) ProxyRule {
            const default_port: u16 = if (std.mem.startsWith(u8, target, "https://")) 443 else 80;
            const after_scheme = if (std.mem.indexOf(u8, target, "://")) |s| target[s + 3 ..] else target;
            var host: []const u8 = after_scheme;
            var port: u16 = default_port;
            if (std.mem.indexOf(u8, after_scheme, ":")) |colon| {
                host = after_scheme[0..colon];
                port = std.fmt.parseInt(u16, after_scheme[colon + 1 ..], 10) catch default_port;
            }
            return .{ .path = path, .target = target, .target_host = host, .target_port = port };
        }
    };

    /// PR-3b-iii: lazy on-demand 컴파일 상태. entry 빌드가 채운 seed 경로 목록(역참조용)과
    /// 이미 컴파일한 청크 바이트 캐시를 보유한다. 모든 필드는 `mutex` 로 보호 — 여러
    /// connection thread 가 동시에 lazy 청크를 요청할 수 있다.
    pub const LazyState = struct {
        mutex: spin.SpinLock = .{},
        /// 마지막 entry 빌드의 미파싱 seed 절대경로(`BundleResult.lazy_seed_paths` 사본).
        /// 요청 청크 이름→seed 경로 역참조에 쓴다. allocator 소유.
        seed_paths: []const []const u8 = &.{},
        /// 컴파일된 lazy 청크 캐시: 요청 청크 이름 → 청크 바이트. key/value 모두 allocator 소유.
        chunk_cache: std.StringHashMapUnmanaged([]const u8) = .empty,
        /// PR-4-iii: 무효화 세대 카운터. `invalidateChunks` 마다 +1. on-demand 빌드는 빌드 *전*
        /// 이 값을 캡처하고, 캐시 insert 시 변하지 않았을 때만 저장한다 — 빌드 도중(락 밖) 다른
        /// thread 의 watch 무효화/entry rebuild 가 끼면 그 빌드 바이트는 stale 일 수 있으므로
        /// 빈 캐시를 *재오염* 하지 않게 막는다(TOCTOU staleness 가드).
        epoch: u64 = 0,

        /// seed 목록을 교체한다(이전 빌드 사본 해제 후 새 사본 보유). entry 가 rebuild 될
        /// 때마다 호출 — seed 집합이 바뀌었을 수 있다. `lazy_seed_paths` 는 중복을 포함할 수
        /// 있어(graph.lazy_seeds 가 미dedup) 여기서 dedup 한다(addSeedPaths 와 동일 불변).
        /// caller 가 `mutex` 보유 가정.
        fn setSeedPaths(self: *LazyState, allocator: std.mem.Allocator, paths: []const []const u8) !void {
            var list: std.ArrayListUnmanaged([]const u8) = .empty;
            errdefer {
                for (list.items) |p| allocator.free(p);
                list.deinit(allocator);
            }
            for (paths) |p| {
                if (p.len == 0) continue;
                var seen = false;
                for (list.items) |q| if (std.mem.eql(u8, q, p)) {
                    seen = true;
                    break;
                };
                if (seen) continue;
                const d = try allocator.dupe(u8, p);
                list.append(allocator, d) catch |e| {
                    allocator.free(d); // append 실패 시 미등록 dupe 누수 방지
                    return e;
                };
            }
            const owned = try list.toOwnedSlice(allocator); // 이후 errdefer 는 빈 list 만 — owned 무관
            for (self.seed_paths) |p| allocator.free(p);
            if (self.seed_paths.len > 0) allocator.free(self.seed_paths);
            self.seed_paths = owned;
        }

        /// PR-4-ii (재귀 lazy): 기존 seed 목록에 `new_paths` 중 *아직 없는 것만* 추가(union+dedup).
        /// on-demand 빌드가 발견한 중첩 동적 import 타겟을 누적해 후속 요청이 역참조되게 한다.
        /// 기존 문자열 dupe 는 포인터째 이관(재dupe 안 함), 새 것만 dupe. caller 가 `mutex` 보유 가정.
        fn addSeedPaths(self: *LazyState, allocator: std.mem.Allocator, new_paths: []const []const u8) !void {
            var add_list: std.ArrayListUnmanaged([]const u8) = .empty;
            defer add_list.deinit(allocator);
            for (new_paths) |np| {
                if (np.len == 0) continue;
                var dup = false;
                for (self.seed_paths) |sp| if (std.mem.eql(u8, sp, np)) {
                    dup = true;
                    break;
                };
                if (!dup) for (add_list.items) |al| if (std.mem.eql(u8, al, np)) {
                    dup = true;
                    break;
                };
                if (dup) continue;
                try add_list.append(allocator, np);
            }
            if (add_list.items.len == 0) return;

            const merged = try allocator.alloc([]const u8, self.seed_paths.len + add_list.items.len);
            errdefer allocator.free(merged);
            @memcpy(merged[0..self.seed_paths.len], self.seed_paths); // 기존 포인터 이관
            var n = self.seed_paths.len;
            errdefer for (merged[self.seed_paths.len..n]) |p| allocator.free(p); // 새 dupe 만 롤백
            for (add_list.items) |np| {
                merged[n] = try allocator.dupe(u8, np);
                n += 1;
            }
            if (self.seed_paths.len > 0) allocator.free(self.seed_paths); // 외부 배열만 free(문자열은 이관됨)
            self.seed_paths = merged;
        }

        /// 컴파일된 청크 캐시를 비운다(파일 변경 등으로 stale 시). caller 가 `mutex` 보유 가정.
        /// `epoch` 를 올려 *진행 중* 인 on-demand 빌드가 stale 바이트로 캐시를 재오염하지 못하게 한다.
        fn invalidateChunks(self: *LazyState, allocator: std.mem.Allocator) void {
            var it = self.chunk_cache.iterator();
            while (it.next()) |e| {
                allocator.free(e.key_ptr.*);
                allocator.free(e.value_ptr.*);
            }
            self.chunk_cache.clearRetainingCapacity();
            self.epoch +%= 1;
        }

        fn deinit(self: *LazyState, allocator: std.mem.Allocator) void {
            for (self.seed_paths) |p| allocator.free(p);
            if (self.seed_paths.len > 0) allocator.free(self.seed_paths);
            self.seed_paths = &.{};
            self.invalidateChunks(allocator);
            self.chunk_cache.deinit(allocator);
            self.chunk_cache = .empty;
        }
    };

    pub const Options = struct {
        root_dir: []const u8 = ".",
        port: u16 = 12300,
        host: []const u8 = "localhost",
        /// More names to answer to, and websites that may use the server. Local names and
        /// IP addresses need no entry. `.a.example` includes every name below it.
        allowed_hosts: []const []const u8 = &.{},
        open: bool = false,
        /// Modules that run in one bundle, in this order. None serves files only.
        entry_points: []const []const u8 = &.{},
        plugins: []const plugin_mod.Plugin = &.{},
        proxy: []const ProxyRule = &.{},
        base_path: []const u8 = "/",
        define: []const @import("../transformer/transformer.zig").DefineEntry = &.{},
        loader_overrides: []const lib.bundler.types.LoaderOverride = &.{},
        /// The rest of the build, such as aliases. What this server needs itself wins.
        bundle: BundleOptions = .{ .entry_points = &.{} },
        asset_names: []const u8 = "[name]-[hash]",
        asset_inline_limit: u32 = lib.bundler.types.default_asset_inline_limit,
        config_source: ?watch_config.Source = null,
        jsx_runtime: @import("../codegen/codegen.zig").JsxRuntime = .classic,
        jsx_import_source: []const u8 = "react",
        jsx_factory: []const u8 = "React.createElement",
        jsx_fragment: []const u8 = "React.Fragment",
        /// TLS cert (PEM) 의 file path. `key_path` 와 함께 둘 다 set 되면 HTTPS 활성,
        /// 둘 다 null 이면 plain HTTP. 한쪽만 set 하면 init error (`error.TlsKeyMissing`).
        cert_path: ?[]const u8 = null,
        key_path: ?[]const u8 = null,
        /// banner + routine log silence. **critical** 진단 (init failure,
        /// host/listen fatal, deinit UAF 경고) 은 quiet 와 무관하게 항상 출력.
        /// CLI 기본 false, NAPI embed default true.
        ///
        /// quiet 가드되는 카테고리 전체 리스트는 `DevServer.routineLog` doc 의
        /// CANONICAL SCOPE LIST 참조 (단일 진실 소스).
        quiet: bool = false,
        /// Lazy compilation — 브라우저가 요청하는 청크만 온디맨드로 컴파일해 dev cold-start 단축.
        /// 현재는 스캐폴딩(미소비). 동작은 RFC `docs/RFC_LAZY_COMPILATION.md` 의 PR-2~ 에서 추가.
        lazy_compilation: bool = false,
    };

    const max_file_size: u64 = 50 * 1024 * 1024;
    const bundle_path = "/bundle.js";
    const hmr_path = "/__hmr";
    const sse_path = "/sse/events";
    const reset_cache_path = "/reset-cache";
    const app_dev_client_path = "/__zntc_app_dev_client__";
    /// dev overlay client 의 raw template — `__ZNTC_HMR_*__` sentinel 들이 박힌 상태.
    /// 그대로는 동작하지 않음. init 의 substituteOverlayPlaceholders 가 치환한 결과를
    /// self.overlay_client 에 보유한다. 정본은 한 파일 — JS 측 (@zntc/web) 도 이
    /// 동일 raw 의 사본 (packages/web/runtime/dev-overlay-client.raw.js) 을 읽어
    /// 같은 치환을 적용한다 (#2538 4-3).
    const overlay_client_template = @embedFile("dev_overlay_client.js");

    const js_type = "application/javascript; charset=utf-8";
    const json_type = "application/json; charset=utf-8";

    pub fn init(allocator: std.mem.Allocator, io: std.Io, options: Options) !DevServer {
        // init 의 진단 로그 — `quiet` 와 **무관** 하게 항상 stderr 출력. 사용자가
        // init failure 를 못 보면 NAPI throwError 의 generic 메시지만 받고 어느
        // 경로/cert/key 가 문제인지 진단 못 함. dev-time critical path 라 quiet 영향
        // 외 (start fatal / deinit UAF 경고도 같은 contract).
        const root_dir = std.Io.Dir.cwd().openDir(io, options.root_dir, .{ .iterate = true }) catch |err| {
            getLog().print("zntc: cannot open directory '{s}': {}\n", .{ options.root_dir, err }) catch {};
            return err;
        };
        // 이후 ! 반환은 모두 root_dir 을 닫아야 함 (open 직후 ownership 이 init 에
        // 있어 호출자가 deinit 못 호출). errdefer 한 줄로 통일해 향후 init 후반에
        // 추가될 fallible 자원이 leak 을 발생시키지 않도록 가드 (#2538 4-3 review).
        errdefer {
            var dir_copy = root_dir;
            dir_copy.close(io);
        }

        var abs_entries: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (abs_entries.items) |path| allocator.free(path);
            abs_entries.deinit(allocator);
        }
        for (options.entry_points) |ep| {
            const path = lib.bundler.fs.realpath(io, allocator, ep) catch |err| {
                getLog().print("zntc: cannot resolve entry '{s}': {}\n", .{ ep, err }) catch {};
                return err;
            };
            errdefer allocator.free(path);
            try abs_entries.append(allocator, path);
        }
        const owned_entries = try abs_entries.toOwnedSlice(allocator);
        errdefer {
            for (owned_entries) |path| allocator.free(path);
            allocator.free(owned_entries);
        }

        const overlay_client = substituteOverlayPlaceholders(allocator) catch |err| {
            getLog().print("zntc: failed to prepare dev overlay client: {}\n", .{err}) catch {};
            return err;
        };
        errdefer allocator.free(overlay_client);

        // TLS — cert + key 양쪽 다 set 일 때만 활성. 한쪽만 set 은 명백 misconfig 라
        // 명시적 error 로 빠르게 fail.
        var tls_ctx: ?tls.TlsContext = null;
        if (options.cert_path != null and options.key_path != null) {
            tls_ctx = tls.TlsContext.init(options.cert_path.?, options.key_path.?) catch |err| {
                // zig test 0.16 async runner 는 병렬 실행 중 이 직접-stderr 출력을 무관 test 에
                // 오귀속한다(비결정 CI fail — DevServer.init CertLoadFailed test 의 stderr 가
                // cache_key_test 등에 섞여 "failed: error.CertLoadFailed" 로 보고). test 컴파일에선
                // skip(prod 영향 0). 근본은 zig test stderr 캡처 격리(외부 이슈).
                if (!builtin.is_test)
                    getLog().print("zntc: TLS context init failed: {}\n", .{err}) catch {};
                return err;
            };
        } else if (options.cert_path != null or options.key_path != null) {
            getLog().print("zntc: --certfile 와 --keyfile 은 둘 다 필요 (한쪽만 지정됨)\n", .{}) catch {};
            return error.TlsKeyMissing;
        }
        errdefer if (tls_ctx) |*c| c.deinit();

        return .{
            .allocator = allocator,
            .io = io,
            .root_dir = root_dir,
            .root_path = options.root_dir,
            .port = options.port,
            .host = options.host,
            .allowed_hosts = options.allowed_hosts,
            .open = options.open,
            .quiet = options.quiet,
            .tcp_server = null,
            .entry_point = if (options.entry_points.len == 0) null else options.entry_points[0],
            .abs_entries = owned_entries,
            .plugins = options.plugins,
            .proxy = options.proxy,
            .base_path = options.base_path,
            .define = options.define,
            .loader_overrides = options.loader_overrides,
            .bundle = options.bundle,
            .started = std.Io.Timestamp.now(io, .real).toNanoseconds(),
            .asset_names = options.asset_names,
            .asset_inline_limit = options.asset_inline_limit,
            .config_source = options.config_source,
            .jsx_runtime = options.jsx_runtime,
            .jsx_import_source = options.jsx_import_source,
            .jsx_factory = options.jsx_factory,
            .jsx_fragment = options.jsx_fragment,
            .overlay_client = overlay_client,
            .tls_ctx = tls_ctx,
            .lazy_compilation = options.lazy_compilation,
        };
    }

    pub fn deinit(self: *DevServer) void {
        // shutdown() 호출 — shutdown_requested set + self-connect trigger 로 blocking
        // accept() 를 깨움 (macOS/Linux 에서 listen socket close 만으론 accept 안 깨움).
        // 그 뒤 listen socket 정리.
        self.shutdown();
        // #4063: watch 스레드를 *자원 해제 전* 에 join. shutdown_requested 를 본 그 스레드가
        // 늦어도 한 폴링 주기(500ms) 안에 종료한다. join 후 세션/watcher
        // (self.allocator·self.io 사용) defer 정리도 끝나 있어, 아래 frees 와 충돌(UAF) 없음.
        // join 시점엔 abs_entries/lazy_state/root_dir 모두 아직 유효(아래에서 해제). 스레드가
        // 종료 직전 ws_clients.broadcast/lazy_state.mutex 를 잡아도 짧은 임계영역이라 join 지연은
        // 유한하고, deinit 스레드는 어떤 락도 안 쥐고 join 하므로 deadlock 불가.
        if (self.watch_thread) |t| {
            t.join();
            self.watch_thread = null; // 중복 deinit 시 재join(UB) 방지
        }
        if (self.tcp_server) |*s| s.deinit(self.io);
        // 살아있는 connection (handleConnection thread) 가 종료할 때까지 wait. 최대
        // 2초 (best-effort) — production 은 process exit 직전 deinit 라 그 시점엔
        // thread 종료된 상태가 일반적. 2초 넘어가면 log + 그대로 진행.
        // 0.16: std.time.nanoTimestamp 제거 → Io.Timestamp(awake 단조시계) + toNanoseconds.
        const DEINIT_TIMEOUT_MS: i128 = 2000;
        const start_ns: i128 = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
        const deadline_ns: i128 = start_ns + DEINIT_TIMEOUT_MS * std.time.ns_per_ms;
        var clean = false; // #4066: 좀비 connection 없이 깔끔히 종료됐는지
        while (true) {
            const count = self.active_connections.load(.acquire);
            if (count == 0) {
                clean = true;
                break;
            }
            const now_ns: i128 = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
            if (now_ns >= deadline_ns) {
                // 같은 load 결과 (count) 를 log — re-load 시 사이에 0 으로 떨어졌으면
                // "0 개 아직 살아있음 (UAF 위험)" 같은 모순적 메시지 (F4 retro).
                //
                // **critical**: UAF 가능성 경고 — quiet 와 무관하게 항상 stderr. 사용자가
                // 다음 단계 crash 진단 시 단서 필요 (PR-G4 review F3).
                getLog().print(
                    "  [deinit] connection thread {d} 개 아직 살아있음 — 2초 timeout, deinit 진행 (UAF 위험)\n",
                    .{count},
                ) catch {};
                break;
            }
            // 0.16: std.Thread.sleep 제거 → io.sleep(duration, clock).
            self.io.sleep(std.Io.Duration.fromMilliseconds(10), .awake) catch {};
        }

        for (self.abs_entries) |path| self.allocator.free(path);
        self.allocator.free(self.abs_entries);
        self.lazy_state.deinit(self.allocator);
        {
            var it = self.asset_cache.map.iterator();
            while (it.next()) |e| {
                self.allocator.free(e.key_ptr.*);
                self.allocator.free(e.value_ptr.*);
            }
            self.asset_cache.map.deinit(self.allocator);
        }
        // overlay_client 는 init 에서 반드시 알록된 owned slice (default 미제공).
        self.allocator.free(self.overlay_client);
        if (self.tls_ctx) |*c| c.deinit();
        self.root_dir.close(self.io);
        self.error_state.deinit(self.io, self.allocator);
        // #4066: clean(count==0, 모든 connection deregister 완료) 일 때만 레지스트리 free.
        // timeout 잔존 thread 가 deregister 로 freed 리스트 접근하는 것 차단 — leak 은 비정상
        // 경로(2s 안에 connection 미종료) 한정 + 미미(fd 몇 개분 capacity).
        if (clean) self.conn_registry.streams.deinit(self.allocator);
    }

    /// dev overlay client raw template 의 `__ZNTC_HMR_*__` sentinel 들을
    /// `@zntc/server/protocol` 의 실제 값으로 치환한다. JS 측
    /// `packages/web/runtime/dev-overlay-client.mjs` 의 PLACEHOLDERS 배열과
    /// 같은 표 — 양쪽이 같은 raw 를 같은 치환으로 변환해 같은 client 송신 (#2538 4-3).
    fn substituteOverlayPlaceholders(allocator: std.mem.Allocator) ![]u8 {
        const Sub = struct { token: []const u8, value: []const u8 };
        const subs = [_]Sub{
            .{ .token = "__ZNTC_HMR_WS_PATH__", .value = "/__hmr" },
            .{ .token = "__ZNTC_HMR_MSG_ERROR__", .value = "error" },
            .{ .token = "__ZNTC_HMR_MSG_CLEAR_ERROR__", .value = "clear-error" },
            .{ .token = "__ZNTC_HMR_MSG_UPDATE_START__", .value = "update-start" },
            .{ .token = "__ZNTC_HMR_MSG_UPDATE_DONE__", .value = "update-done" },
            .{ .token = "__ZNTC_HMR_MSG_UPDATE__", .value = "update" },
            .{ .token = "__ZNTC_HMR_MSG_FULL_RELOAD__", .value = "full-reload" },
            .{ .token = "__ZNTC_HMR_MSG_CSS_UPDATE__", .value = "css-update" },
        };

        var current = try allocator.dupe(u8, overlay_client_template);
        errdefer allocator.free(current);
        for (subs) |s| {
            const next_size = std.mem.replacementSize(u8, current, s.token, s.value);
            const next = try allocator.alloc(u8, next_size);
            const count = std.mem.replace(u8, current, s.token, s.value, next);
            // sentinel 이 정본에 없다 = subs 의 token 이 정본과 어긋남 (정본은
            // src/server/dev_overlay_client.js). 단위 test 가 결과를 검증하지만
            // 빌드/init 시점에 즉시 잡히면 디버깅이 명확.
            if (count == 0) {
                allocator.free(next);
                // substituteOverlayPlaceholders 는 init 보조 함수 — self 없음. 사용자
                // 환경 dev-side debug 라 항상 stderr (init failure).
                getLog().print(
                    "zntc: dev overlay client sentinel '{s}' 가 정본에 없음 — subs 표와 src/server/dev_overlay_client.js 동기 확인 필요\n",
                    .{s.token},
                ) catch {};
                return error.OverlaySentinelMissing;
            }
            allocator.free(current);
            current = next;
        }
        return current;
    }

    pub fn start(self: *DevServer, io: std.Io) !void {
        // 0.16: io 는 init 에서 이미 self.io 로 저장됨. caller API 일치를 위해 받되
        // 동일 io 로 재확인 (thread 진입 함수들이 self.io 를 참조).
        self.io = io;
        // host 바인딩: "localhost" → 127.0.0.1, "0.0.0.0" → 모든 인터페이스
        const bind_ip = if (std.mem.eql(u8, self.host, "localhost")) "127.0.0.1" else self.host;
        // **critical**: host parse / listen fail 은 dev server 가 출발 자체 못 함 —
        // quiet 와 무관하게 항상 stderr. NAPI 가 host=어디 port=얼마로 실패했는지
        // 진단 못 보면 caller 가 환경 문제 (port 사용 중 등) 추적 불가.
        // 0.16: std.net 제거 → std.Io.net.IpAddress + io 기반 listen.
        const address = std.Io.net.IpAddress.parseIp4(bind_ip, self.port) catch {
            getLog().print("zntc: invalid host address: {s}\n", .{self.host}) catch {};
            return error.InvalidAddress;
        };
        self.tcp_server = address.listen(io, .{
            .reuse_address = true,
        }) catch |err| {
            getLog().print("zntc: failed to listen on {s}:{d}: {}\n", .{ self.host, self.port, err }) catch {};
            return err;
        };

        // port 0 (OS-assigned ephemeral) 였으면 실제 bound port 로 self.port 갱신
        // — caller (NAPI getDevServerPort 등) 가 실 값 조회 가능. 0.16 std.Io.net.Server
        // 는 bound address accessor 가 없어 getsockname(libc) 으로 직접 조회.
        if (self.tcp_server) |s| {
            self.port = socketBoundPort(s.socket.handle, self.port);
        }
        // F1: atomic release — self.port 쓰기가 reader 의 acquire load 와 happens-
        // before relation 형성. ARM64 (Apple Silicon) 같은 weakly-ordered 환경에서
        // self.port 값이 reorder 되어 옵션 default (0) 로 읽히는 문제 차단.
        self.listen_ready.store(true, .release);

        if (!self.quiet) {
            const w = getLog();
            const scheme: []const u8 = if (self.tls_ctx != null) "https" else "http";
            w.print("\n  zntc dev server\n\n", .{}) catch {};
            w.print("  Local: {s}://{s}:{d}/\n", .{ scheme, self.host, self.port }) catch {};
            if (std.mem.eql(u8, self.host, "0.0.0.0")) {
                w.print("  Network: {s}://0.0.0.0:{d}/\n", .{ scheme, self.port }) catch {};
            }
            w.print("  Root:  {s}\n", .{self.root_path}) catch {};
            if (self.entry_point) |ep| {
                w.print("  Entry: {s}\n", .{ep}) catch {};
            }
            w.print("\n", .{}) catch {};
        }

        // --open: 브라우저 자동 열기
        if (self.open) {
            self.openBrowser();
        }

        // server_ready 이벤트 (SSE 구독자에게 시작 알림)
        {
            var buf: [256]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{{\"type\":\"server_ready\",\"host\":\"{s}\",\"port\":{d}}}", .{ self.host, self.port })) |json| {
                self.publishEvent(EventType.server_ready, json);
            } else |_| {}
        }

        // entry가 있으면 watch 스레드 시작. #4063: detach 대신 핸들을 self 에 보관 →
        // deinit 이 shutdown 신호 후 join 해 자원 해제 전에 종료 보장(UAF 차단).
        if (self.abs_entries.len != 0) {
            self.watch_thread = std.Thread.spawn(.{}, DevWatch.run, .{self}) catch |err| {
                // **critical**: watch thread spawn fail — HMR / file watch 자체 안 됨.
                // 사용자가 진단 봐야 함. quiet 와 무관 stderr.
                getLog().print("zntc: failed to start watch thread: {}\n", .{err}) catch {};
                return err;
            };
        }

        self.acceptLoop();
    }

    /// HTTP 프록시: 클라이언트 요청을 백엔드 서버로 전달 (헤더+바디 포함)
    fn handleProxy(self: *DevServer, request: *http.Server.Request, rule: ProxyRule, headers: *ResponseHeaders) !void {
        const allocator = self.allocator;

        // 0.16: std.net 제거 → std.Io.net. connect 는 mode 필수(.stream).
        const address = std.Io.net.IpAddress.parseIp4(rule.target_host, rule.target_port) catch
            return error.InvalidAddress;
        const backend = address.connect(self.io, .{ .mode = .stream }) catch
            return error.ConnectionRefused;
        defer backend.close(self.io);

        // 요청 구성 (힙 할당 — 스택 오버플로 방지)
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(allocator);

        const method_str = @tagName(request.head.method);
        // 요청 라인
        try req.appendSlice(allocator, method_str);
        try req.append(allocator, ' ');
        try req.appendSlice(allocator, request.head.target);
        try req.appendSlice(allocator, " HTTP/1.1\r\n");

        // Host 헤더 — 표준 포트(80)면 `:port` 생략(엄격한 backend / virtual-host 호환).
        try req.appendSlice(allocator, "Host: ");
        try req.appendSlice(allocator, rule.target_host);
        if (rule.target_port != 80) {
            try req.append(allocator, ':');
            var port_buf: [5]u8 = undefined;
            const port_str = std.fmt.bufPrint(&port_buf, "{d}", .{rule.target_port}) catch unreachable;
            try req.appendSlice(allocator, port_str);
        }
        try req.appendSlice(allocator, "\r\nConnection: close\r\n");

        // 바디 유무는 reader 가 head 문자열을 invalidate 하기 전에 캡처(숫자/enum 필드라 안전).
        const has_body = request.head.content_length != null or request.head.transfer_encoding != .none;

        // 원본 요청 헤더 전달 (Host/Connection 제외). Content-Length/Transfer-Encoding 도 제외 —
        // 바디는 아래에서 디코드(chunked 포함)해 단일 Content-Length 로 다시 보내므로, 원본 framing
        // 헤더를 그대로 두면 backend 가 바디를 잘못 해석한다.
        var header_iter = request.iterateHeaders();
        while (header_iter.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "host")) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "connection")) continue;
            // 항상 제외 — 바디가 있으면 디코드 후 단일 Content-Length 로 재구성, 없으면 어차피 부재.
            if (std.ascii.eqlIgnoreCase(h.name, "content-length")) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) continue;
            try req.appendSlice(allocator, h.name);
            try req.appendSlice(allocator, ": ");
            try req.appendSlice(allocator, h.value);
            try req.appendSlice(allocator, "\r\n");
        }

        // POST/PUT/PATCH 등 바디 전달: client 바디(chunked 면 디코드)를 읽어 단일 Content-Length
        // 로 backend 에 보낸다. (0.16 HTTP API 로 가능 — 과거 0.15.2 제약 주석은 무효.) 주의:
        // readerExpectContinue/None 이 head 문자열을 invalidate 하므로 위 헤더 구성 *뒤* 에 호출.
        var req_body: []const u8 = "";
        var req_body_owned = false;
        defer if (req_body_owned) allocator.free(req_body);
        if (has_body) {
            var body_buf: [4096]u8 = undefined;
            const body_reader = request.readerExpectContinue(&body_buf) catch return error.ProxyBodyReadFailed;
            req_body = body_reader.allocRemaining(allocator, .unlimited) catch return error.ProxyBodyReadFailed;
            req_body_owned = true;
            var len_buf: [20]u8 = undefined;
            const len_str = std.fmt.bufPrint(&len_buf, "{d}", .{req_body.len}) catch unreachable;
            try req.appendSlice(allocator, "Content-Length: ");
            try req.appendSlice(allocator, len_str);
            try req.appendSlice(allocator, "\r\n");
        }

        try req.appendSlice(allocator, "\r\n");
        if (req_body.len > 0) try req.appendSlice(allocator, req_body);

        // 0.16: net.Stream 직접 writeAll/read 제거 → writer/reader 인터페이스.
        var backend_send_buf: [4096]u8 = undefined;
        var backend_writer = backend.writer(self.io, &backend_send_buf);
        try backend_writer.interface.writeAll(req.items);
        try backend_writer.interface.flush();

        // 백엔드 응답 읽기 — Connection: close 라 EOF 까지 allocRemaining (동적 크기).
        var backend_recv_buf: [4096]u8 = undefined;
        var backend_reader = backend.reader(self.io, &backend_recv_buf);
        const response_bytes = backend_reader.interface.allocRemaining(allocator, .unlimited) catch
            return error.EmptyResponse;
        defer allocator.free(response_bytes);

        if (response_bytes.len == 0) return error.EmptyResponse;

        // HTTP 응답 파싱: 헤더에서 Content-Type 추출 + 바디 분리
        const header_end = std.mem.indexOf(u8, response_bytes, "\r\n\r\n");
        if (header_end) |pos| {
            const body = response_bytes[pos + 4 ..];
            const headers_section = response_bytes[0..pos];
            var content_type: []const u8 = "application/json";
            var line_iter = std.mem.splitSequence(u8, headers_section, "\r\n");
            while (line_iter.next()) |line| {
                if (std.ascii.startsWithIgnoreCase(line, "content-type:")) {
                    content_type = std.mem.trimStart(u8, line["content-type:".len..], " ");
                    break;
                }
            }

            // The value ends with this function, the caller may answer once more.
            const common = headers.len;
            defer headers.len = common;
            headers.add("Content-Type", content_type);
            try request.respond(body, .{ .extra_headers = headers.slice() });
        } else {
            try request.respond(response_bytes, .{ .extra_headers = headers.slice() });
        }
    }

    fn openBrowser(self: *DevServer) void {
        const scheme: []const u8 = if (self.tls_ctx != null) "https" else "http";
        const url_buf = std.fmt.allocPrint(self.allocator, "{s}://{s}:{d}/", .{ scheme, self.host, self.port }) catch return;
        defer self.allocator.free(url_buf);
        // macOS: open, Linux: xdg-open. 0.16: Child.init/spawn 제거 →
        // process.spawn(io, options). 반환 Child 는 무시(fire-and-forget) —
        // dev-time 브라우저 오픈은 best-effort, 프로세스 수명 짧음.
        _ = std.process.spawn(self.io, .{ .argv = &.{ "open", url_buf } }) catch {
            // Linux fallback
            _ = std.process.spawn(self.io, .{ .argv = &.{ "xdg-open", url_buf } }) catch {};
        };
    }

    fn acceptLoop(self: *DevServer) void {
        while (true) {
            if (self.shutdown_requested.load(.acquire)) return;
            // 0.16: accept 가 Connection 이 아닌 Stream 직접 반환 (io 인자 필요).
            const stream = self.tcp_server.?.accept(self.io) catch |err| {
                if (self.shutdown_requested.load(.acquire)) return;
                self.routineLog("zntc: accept failed: {}\n", .{err});
                continue;
            };
            // active_connections 를 spawn 전에 증가 — handleConnection 의 fetchAdd 가
            // OS scheduler 지연으로 늦게 실행되면 deinit 의 wait loop 가 counter=0 으로
            // 보고 일찍 통과 → UAF race window. 여기서 카운트 ownership 잡고 spawn
            // 실패 시만 즉시 감소. 성공 시 handleConnection 의 defer fetchSub 가 처리.
            _ = self.active_connections.fetchAdd(1, .acq_rel);
            const thread = std.Thread.spawn(.{ .stack_size = 8 * 1024 * 1024 }, handleConnection, .{ self, stream }) catch {
                _ = self.active_connections.fetchSub(1, .acq_rel);
                stream.close(self.io);
                continue;
            };
            thread.detach();
        }
    }

    /// 외부 (테스트 등)에서 acceptLoop을 종료시킨다.
    /// macOS/Linux에서 close()는 블로킹 중인 accept()를 깨우지 않으므로
    /// self-connect로 accept를 한 번 트리거 → acceptLoop가 다음 iteration에서
    /// shutdown_requested 플래그를 보고 종료. 실제 socket close는 deinit에서.
    pub fn shutdown(self: *DevServer) void {
        self.shutdown_requested.store(true, .release);
        // listen_ready 를 acquire-load 해 start() 워커스레드의 tcp_server/port 쓰기와
        // happens-before 형성 (0.16 은 Server.listen_address 제거로 self.port 를 self-connect
        // 에 쓰는데, 미동기화 시 weakly-ordered 에서 port 가 stale(0) 로 읽혀 엉뚱한 포트로
        // connect → blocking accept 미해제 위험). publish 전이면 self-connect 스킵(아직 listen
        // 안 했으니 깨울 accept 도 없음).
        if (self.tcp_server != null and self.listen_ready.load(.acquire)) {
            // 0.16: Server.listen_address 제거 → self.host/self.port 로 self-connect
            // 재구성해 blocking accept() 를 깨운다 (close 만으론 accept 안 깨움).
            const bind_ip = if (std.mem.eql(u8, self.host, "localhost")) "127.0.0.1" else self.host;
            const addr = std.Io.net.IpAddress.parseIp4(bind_ip, self.port) catch return;
            const stream = addr.connect(self.io, .{ .mode = .stream }) catch return;
            stream.close(self.io);
        }

        // #4066: 기존 keep-alive connection 의 blocking read 를 깨운다. listen close/self-connect
        // 는 accept 만 깨우고 이미 수립된 connection 은 못 깨운다. socket 을 SHUT_RDWR 하면 그 fd
        // 의 blocked read(receiveHead/ws/SSE)가 즉시 EOF/err 반환 → handleConnection 종료 →
        // deinit 의 active_connections wait 가 빠르게 통과(좀비 thread UAF 차단). close 가 아닌
        // shutdown 이라 fd reuse race 없음. mutex 안에서 수행해 owner 의 deregister+close 와
        // 직렬화(shutdown 이 mutex 보유 중엔 owner 가 그 fd 를 deregister·close 못 함).
        // 락을 syscall 들에 걸쳐 보유하지만 dev 서버 connection 수는 소규모(탭 몇 개)라 수용 —
        // 스냅샷 후 락 밖 shutdown 은 fd reuse race 를 되살리므로 일부러 안 함.
        self.conn_registry.mutex.lock();
        defer self.conn_registry.mutex.unlock();
        for (self.conn_registry.streams.items) |s| {
            s.shutdown(self.io, .both) catch {};
        }
    }

    /// #4066: 활성 connection 등록(handleConnection 진입). best-effort — append 실패해도
    /// 2s deinit timeout 이 폴백. caller 가 mutex 미보유.
    fn registerConn(self: *DevServer, stream: std.Io.net.Stream) void {
        self.conn_registry.mutex.lock();
        defer self.conn_registry.mutex.unlock();
        self.conn_registry.streams.append(self.allocator, stream) catch |err|
            self.routineLog("zntc: connection 등록 실패({}) — shutdown 시 못 깨워 2s timeout 폴백\n", .{err});
    }

    /// #4066: connection 등록 해제(handleConnection 종료, stream.close 보다 먼저 실행). socket
    /// handle 로 매칭 — 같은 fd 의 등록분 제거.
    fn deregisterConn(self: *DevServer, stream: std.Io.net.Stream) void {
        self.conn_registry.mutex.lock();
        defer self.conn_registry.mutex.unlock();
        for (self.conn_registry.streams.items, 0..) |s, i| {
            if (s.socket.handle == stream.socket.handle) {
                _ = self.conn_registry.streams.swapRemove(i);
                break;
            }
        }
    }

    fn handleConnection(self: *DevServer, stream: std.Io.net.Stream) void {
        // active_connections 의 fetchAdd 는 acceptLoop 가 이미 수행 (spawn 전 race
        // window 회피). 여기선 defer 로 fetchSub 만 — handleConnection 종료 시 한 번.
        defer _ = self.active_connections.fetchSub(1, .acq_rel);
        defer stream.close(self.io);

        // #4066: shutdown() 이 깨울 수 있도록 fd 등록. deregister 는 defer 역순(뒤에 선언 →
        // 먼저 실행)으로 stream.close *보다 먼저* 실행되어, shutdown 이 SHUT_RDWR 하는 fd 가
        // 아직 열려있음을 보장(닫힌/재사용 fd 오접근 방지).
        self.registerConn(stream);
        defer self.deregisterConn(stream);

        var send_buf: [8192]u8 = undefined;
        // recv_buf: 32KB stack alloc — typical HTTP request header + body 가 다 fit.
        // 이전 256KB heap 은 SSE/HMR WS 같은 long-lived connection 의 entire lifetime
        // 점유 → 100 tab × 2 connection × 256KB = 25MB unused 메모리 burden. 32KB
        // stack alloc 으로 memory 8× 절감 (32KB × 100 = 3.2MB) + heap alloc OOM 위험
        // 제거. 32KB 초과 single-frame 은 readSmallMessage 가 MessageTooBig.
        var recv_buf: [32 * 1024]u8 = undefined;

        if (self.tls_ctx) |*ctx| {
            // HTTPS path — SSL_accept handshake 후 TlsReader/TlsWriter 어댑터로 http.Server.
            // 0.16: net.Stream.handle → stream.socket.handle.
            var tls_conn = tls.TlsConnection.init(ctx, stream.socket.handle) catch |err| {
                self.routineLog("zntc: TLS handshake failed: {}\n", .{err});
                return;
            };
            defer tls_conn.deinit();

            var tls_reader = tls_conn.reader(&recv_buf);
            var tls_writer = tls_conn.writer(&send_buf);
            var server: http.Server = .init(&tls_reader.interface, &tls_writer.interface);
            self.serveOnConnection(&server, &tls_writer.interface);
        } else {
            // plain HTTP path. 0.16: net.Stream.reader/writer 는 io 인자 필요,
            // .interface 는 메서드가 아닌 필드.
            var conn_reader = stream.reader(self.io, &recv_buf);
            var conn_writer = stream.writer(self.io, &send_buf);
            var server: http.Server = .init(&conn_reader.interface, &conn_writer.interface);
            self.serveOnConnection(&server, &conn_writer.interface);
        }
    }

    /// HTTP loop — TLS / plain 양쪽 진입점. http.Server 와 ws upgrade 시 사용할
    /// `*Io.Writer` 만 추상화로 받음. 나머지는 기존 handleConnection 동일.
    fn serveOnConnection(self: *DevServer, server: *http.Server, writer: *std.Io.Writer) void {
        while (true) {
            var request = server.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => return,
                else => {
                    self.routineLog("zntc: receiveHead failed: {}\n", .{err});
                    return;
                },
            };

            // Everything after this compares the name that the address stands for.
            const target = request.head.target;
            const address = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
            const name = url_path.decode(self.allocator, address) catch return;
            defer if (name) |owned| self.allocator.free(owned);
            const path = name orelse address;

            const refused = self.refuse(&request, path) catch return;
            if (refused) continue;

            switch (request.upgradeRequested()) {
                .websocket => |opt_key| {
                    const key = opt_key orelse {
                        self.routineLog("zntc: WebSocket upgrade missing key\n", .{});
                        return;
                    };

                    // 허용 path: /__hmr (HMR broadcast)
                    if (!std.mem.eql(u8, path, hmr_path)) {
                        self.respond(&request, "400 Bad Request", .{ .status = .bad_request }) catch {};
                        return;
                    }

                    var ws = request.respondWebSocket(.{ .key = key }) catch {
                        self.routineLog("zntc: WebSocket handshake failed\n", .{});
                        return;
                    };
                    self.handleWebSocket(&ws, writer);
                    return;
                },
                .other => {
                    self.respond(&request, "400 Bad Request", .{ .status = .bad_request }) catch {};
                    return;
                },
                .none => {},
            }

            self.handleRequest(&request, path, name == null) catch |err| {
                self.routineLog("zntc: request '{s}' failed: {}\n", .{ request.head.target, err });
                return;
            };
        }
    }

    fn handleWebSocket(self: *DevServer, ws: *http.Server.WebSocket, writer: *std.Io.Writer) void {
        self.routineLog("  [ws] client connected\n", .{});

        // 초기 write(connected + error_state)와 broadcast 등록을 ws_clients.mutex 한 임계영역으로
        // 묶는다. 이렇게 하면 (1) 초기 write 가 broadcast(같은 mutex 보유 + 같은 writer write)와
        // 직렬화돼 공유 writer 프레임 인터리브 race 가 없고, (2) write 와 등록이 원자적이라 등록
        // 직전/직후에 일어난 error_state broadcast 를 놓치는 setup-창 miss 도 없다. broadcast 가
        // 이미 mutex 보유 중 blocking write 하는 established 패턴과 동일(Io.Mutex 라 경합 시 sleep).
        // lock 순서는 ws_clients→error_state(sendIfPresent 가 error_state.mutex 중첩) 단방향 —
        // error_state set/clear 와 broadcast 는 항상 순차(중첩 없음)라 역순 경로가 없어 deadlock-safe. #4302
        self.ws_clients.mutex.lockUncancelable(self.io);
        ws.writeMessage("{\"type\":\"connected\"}", .text) catch {
            self.ws_clients.mutex.unlock(self.io);
            self.routineLog("  [ws] failed to send connected message\n", .{});
            return;
        };
        self.error_state.sendIfPresent(self.io, writer);
        self.ws_clients.addLocked(writer);
        self.ws_clients.mutex.unlock(self.io);
        defer self.ws_clients.remove(self.io, writer);

        // 클라이언트 메시지 수신 루프 (ping/pong은 std.http가 자동 처리)
        while (true) {
            const msg = ws.readSmallMessage() catch |err| {
                switch (err) {
                    error.ConnectionClose => {},
                    else => self.routineLog("  [ws] read error: {}\n", .{err}),
                }
                break;
            };

            switch (msg.opcode) {
                .text => {
                    self.routineLog("  [ws] recv: {s}\n", .{msg.data});
                },
                .connection_close => break,
                else => {},
            }
        }

        self.routineLog("  [ws] client disconnected\n", .{});
    }

    /// 변경 모듈 목록에서 HMR update JSON 메시지를 빌드한다.
    pub fn buildHmrUpdateFromModules(
        allocator: std.mem.Allocator,
        modules: []const BundleResult.ModuleDevCode,
    ) ?[]const u8 {
        if (modules.len == 0) return null;

        // 0.16: ArrayList.writer 제거 → Io.Writer.Allocating. defer deinit +
        // toOwnedSlice(성공 시 소유권 이관 → deinit no-op, catch-return-null 경로는 free).
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        const w = &aw.writer;

        w.print("{{\"type\":\"update\",\"modules\":[", .{}) catch return null;
        for (modules, 0..) |m, i| {
            if (i > 0) w.print(",", .{}) catch {};
            w.print("{{\"id\":\"", .{}) catch return null;
            writeJsonEscaped(w, m.id) catch return null;
            w.print("\",\"code\":\"", .{}) catch return null;
            writeJsonEscaped(w, m.code) catch return null;
            w.print("\"}}", .{}) catch return null;
        }
        w.print("]}}", .{}) catch return null;
        return aw.toOwnedSlice() catch return null;
    }

    /// root_dir에서 .css 파일을 재귀 탐색하여 절대 경로 목록에 추가.
    pub fn collectCssFiles(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, dir_path: []const u8, out: *std.ArrayList([]const u8)) void {
        var iter = dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (entry.kind == .directory) {
                if (std.mem.eql(u8, entry.name, "node_modules")) continue;
                if (entry.name.len > 0 and entry.name[0] == '.') continue;
                var sub_dir = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                defer sub_dir.close(io);
                const sub_path = std.fs.path.join(allocator, &.{ dir_path, entry.name }) catch continue;
                defer allocator.free(sub_path);
                collectCssFiles(allocator, io, sub_dir, sub_path, out);
            } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".css")) {
                const full_path = std.fs.path.join(allocator, &.{ dir_path, entry.name }) catch continue;
                out.append(allocator, full_path) catch {};
            }
        }
    }

    /// `/sse/events` — Server-Sent Events 스트림.
    /// long-lived HTTP 응답으로 이벤트 수신자 등록, 연결 종료 시 제거.
    fn handleSse(self: *DevServer, request: *http.Server.Request) !void {
        var headers: ResponseHeaders = .{};
        headers.fill(self, request);
        headers.add("Content-Type", "text/event-stream");
        headers.add("Connection", "keep-alive");
        headers.add("X-Accel-Buffering", "no");

        // respondStreaming + chunked transfer encoding 명시 (Bun fetch 등 클라이언트 호환).
        var body_buf: [1024]u8 = undefined;
        var response = request.respondStreaming(&body_buf, .{
            .respond_options = .{
                .extra_headers = headers.slice(),
                .transfer_encoding = .chunked,
            },
        }) catch return;

        // 초기 ping
        response.writer.writeAll(": connected\n\n") catch return;
        response.writer.flush() catch return;
        response.flush() catch return;

        var sink: SseSink = .{ .writer = &response.writer, .body_writer = &response };
        self.sse_clients.add(self.io, &sink);
        defer self.sse_clients.remove(self.io, &sink);

        // keep-alive: 30초마다 주석 전송. broadcast와 race 방지를 위해 sink mutex 사용.
        // #4066: SSE 는 socket read 가 아니라 io.sleep 으로 대기 → shutdown(.both) 가 안 깨운다.
        // 30s 를 짧게(500ms) 쪼개 sleep 중에도 shutdown_requested 를 폴링 → shutdown 후 ≤500ms
        // 에 종료(안 그러면 connection thread 가 최대 30s 잔존 → 2s deinit timeout 너머 UAF).
        while (!self.shutdown_requested.load(.acquire)) {
            var slept_ms: u64 = 0;
            while (slept_ms < 30_000) {
                if (self.shutdown_requested.load(.acquire)) return;
                // 0.16: std.Thread.sleep 제거 → io.sleep(duration, clock).
                self.io.sleep(std.Io.Duration.fromMilliseconds(500), .awake) catch {};
                slept_ms += 500;
            }
            self.sse_clients.mutex.lockUncancelable(self.io);
            const ok = blk: {
                response.writer.writeAll(": keep-alive\n\n") catch break :blk false;
                response.writer.flush() catch break :blk false;
                response.flush() catch break :blk false;
                break :blk true;
            };
            self.sse_clients.mutex.unlock(self.io);
            if (!ok) break;
        }
    }

    /// 이벤트를 SSE 구독자 전원에 브로드캐스트.
    /// event_seq 는 u64 라 32-bit 네이티브 타깃에서는 lock-free atomic 이 불가능하다
    /// ("expected 32-bit integer type or smaller"). 64-bit & 멀티스레드일 때만 atomic 을
    /// 쓰고, 그 외(32-bit 멀티스레드)는 mutex, single-thread 면 plain 접근으로 fallback —
    /// profile.zig 의 useAtomicCounter 와 동일한 전략이다.
    inline fn seqUsesAtomic() bool {
        return !builtin.single_threaded and
            !builtin.target.cpu.arch.isWasm() and
            @bitSizeOf(u64) <= @bitSizeOf(usize);
    }

    pub fn loadSeq(self: *DevServer) u64 {
        if (comptime seqUsesAtomic()) return self.event_seq.load(.monotonic);
        if (comptime !builtin.single_threaded) self.seq_mutex.lock();
        defer if (comptime !builtin.single_threaded) self.seq_mutex.unlock();
        return self.event_seq.raw;
    }

    fn nextSeq(self: *DevServer) u64 {
        if (comptime seqUsesAtomic()) return self.event_seq.fetchAdd(1, .monotonic) + 1;
        if (comptime !builtin.single_threaded) self.seq_mutex.lock();
        defer if (comptime !builtin.single_threaded) self.seq_mutex.unlock();
        self.event_seq.raw += 1;
        return self.event_seq.raw;
    }

    /// `data_json`은 유효한 JSON 오브젝트 문자열이어야 한다 (이스케이프 호출부 책임).
    pub fn publishEvent(self: *DevServer, event_type: []const u8, data_json: []const u8) void {
        _ = self.nextSeq();
        self.sse_clients.broadcast(self.io, event_type, data_json);
    }

    /// A malformed path names no file, but a backend may still understand it.
    fn handleRequest(self: *DevServer, request: *http.Server.Request, path: []const u8, is_malformed: bool) !void {
        if (request.head.method == .OPTIONS) {
            try self.respond(request, "", .{ .status = .no_content });
            return;
        }

        // 프록시 매칭: 경로 prefix가 일치하면 백엔드로 전달
        for (self.proxy) |rule| {
            const prefix = try url_path.fileName(self.allocator, rule.path);
            defer self.allocator.free(prefix);
            if (std.mem.startsWith(u8, path, prefix)) {
                // Reading the body of the request overwrites its headers.
                var headers: ResponseHeaders = .{};
                headers.fill(self, request);
                self.handleProxy(request, rule, &headers) catch {
                    request.respond("502 Bad Gateway", .{
                        .status = .bad_gateway,
                        .extra_headers = headers.slice(),
                    }) catch {};
                };
                return;
            }
        }

        // 방법 제한 전에 검사하는 라우트 (POST 허용 Control API)
        {
            // /sse/events — GET (event-stream)
            if (std.mem.eql(u8, path, sse_path)) {
                self.handleSse(request) catch {};
                return;
            }

            // Control API: /reset-cache — 모든 HTTP method 허용
            if (std.mem.eql(u8, path, reset_cache_path)) {
                self.cache_reset_requested.store(true, .release);
                self.respond(request, "{\"ok\":true,\"action\":\"reset_cache\"}", .{ .content_type = json_type }) catch {};
                return;
            }
        }

        if (request.head.method != .GET and request.head.method != .HEAD) {
            try self.respond(request, "405 Method Not Allowed", .{ .status = .method_not_allowed });
            return;
        }

        if (is_malformed) {
            try self.respond(request, "400 Bad Request", .{ .status = .bad_request });
            return;
        }
        const raw_path = self.stripBasePath(path);

        const rel_path = sanitizePath(raw_path) orelse {
            try self.respond(request, "403 Forbidden", .{ .status = .forbidden });
            return;
        };

        if (self.entry_point != null) {
            // /@react-refresh — react-refresh/runtime 가상 모듈 (Vite 방식)
            if (std.mem.eql(u8, raw_path, "/@react-refresh")) {
                self.serveReactRefresh(request) catch {};
                return;
            }

            if (std.mem.eql(u8, raw_path, app_dev_client_path)) {
                self.serveAppDevClient(request) catch {};
                return;
            }

            // /bundle.js.map — 캐시된 소스맵 반환
            if (std.mem.eql(u8, raw_path, "/bundle.js.map")) {
                self.serveSourceMap(request) catch {};
                return;
            }

            if (std.mem.eql(u8, raw_path, bundle_path)) {
                self.serveBundle(request) catch |err| {
                    self.routineLog("zntc: bundle failed: {}\n", .{err});
                    self.respond(request, "500 Bundle Error", .{ .status = .internal_server_error }) catch {};
                };
                return;
            }

            // PR-3b-iii: lazy on-demand 청크 라우트. `/<stem>-<pathhash>.js` 가 마지막 entry
            // 빌드의 seed 와 매칭되면 그 seed 를 force-parse 해 단일 청크로 컴파일·서빙한다.
            // 매칭 안 되면 (lazy 아님/일반 정적 파일) static fallback 으로 흘려보낸다.
            if (self.lazy_compilation and self.tryServeLazyChunk(request, rel_path)) {
                return;
            }

            if (std.mem.eql(u8, rel_path, "index.html")) {
                self.serveStaticFile(request, rel_path) catch |err| switch (err) {
                    error.FileNotFound => {
                        try self.serveAutoHtml(request);
                    },
                    else => return err,
                };
                return;
            }
        }

        self.serveStaticFile(request, rel_path) catch |err| switch (err) {
            error.FileNotFound => {
                // 번들러가 방출한 asset (CSS url() 대상 폰트/이미지, CSS 청크) — 소스
                // 파일이 없을 때만 조회해 사용자 파일을 가리지 않는다 (#4466).
                if (try self.serveCachedAsset(request, rel_path)) return;
                // SPA 폴백: 확장자 없는 경로 → index.html (React Router 등)
                if (self.entry_point != null and std.fs.path.extension(rel_path).len == 0) {
                    self.serveStaticFile(request, "index.html") catch |e2| switch (e2) {
                        error.FileNotFound => try self.serveAutoHtml(request),
                        else => return e2,
                    };
                } else {
                    try self.respond(request, "404 Not Found", .{ .status = .not_found });
                }
            },
            else => return err,
        };
    }

    pub fn bundleOptions(self: *const DevServer, entries: []const []const u8) BundleOptions {
        var options = self.bundle;
        options.entry_points = entries;
        options.public_path = if (self.config_source != null and self.config_source.?.app != null) self.base_path else "";
        options.platform = .browser;
        options.dev_mode = true;
        options.root_dir = self.root_path;
        options.react_refresh = true;
        // The page loads one ES module, `/bundle.js`.
        options.format = .esm;
        options.code_splitting = false;
        options.preserve_modules = false;
        options.metafile = false;
        options.analyze = false;
        options.output_filename = "bundle.js";
        options.plugins = self.plugins;
        options.define = self.define;
        options.loader_overrides = self.loader_overrides;
        options.asset_names = self.asset_names;
        options.asset_inline_limit = self.asset_inline_limit;
        options.jsx_runtime = self.jsx_runtime;
        options.jsx_import_source = self.jsx_import_source;
        options.jsx_factory = self.jsx_factory;
        options.jsx_fragment = self.jsx_fragment;
        return options;
    }

    fn serveBundle(self: *DevServer, request: *http.Server.Request) !void {
        const abs_entry = self.abs_entries[0];

        // PR-3b-iii: lazy 모드는 dev_split(code_splitting+lazy)로 빌드해 entry 청크만 서빙.
        if (self.lazy_compilation) return self.serveBundleLazy(request);

        var config = watch_config.State.init(self.allocator, self.config_source);
        defer config.deinit();
        var options = self.bundleOptions(self.abs_entries);
        try config.apply(self.io, &options);
        var bundler = Bundler.init(self.allocator, options);
        defer bundler.deinit();

        var result = try bundler.bundle(self.io);
        defer result.deinit(self.allocator);

        if (result.hasErrors()) {
            return self.respondBuildError(request, &result, abs_entry);
        }
        self.error_state.clear(self.io, self.allocator);
        self.ws_clients.broadcast(self.io, "{\"type\":\"clear-error\"}");

        // CSS url() 이 가리키는 방출 자산을 메모리 캐시에 담는다 (#4466).
        self.cacheAssetOutputs(&result);

        // 소스맵 캐시 업데이트 (소유권 이전 — dupe 불필요)
        if (result.sourcemap) |sm| {
            self.sourcemap_cache.mutex.lock();
            defer self.sourcemap_cache.mutex.unlock();
            if (self.sourcemap_cache.data) |old| self.allocator.free(old);
            self.sourcemap_cache.data = sm;
            result.sourcemap = null; // deinit에서 이중 해제 방지
        }

        try self.respond(request, result.output, .{ .content_type = js_type });

        self.routineLog("  200 {s} (bundled)\n", .{bundle_path});
    }

    /// 번들러 asset 출력을 메모리 캐시에 담아 두어 정적 서빙 fallback 이 응답할 수
    /// 있게 한다 (#4466). 디스크는 건드리지 않는다 — 이유는 `asset_cache` 주석 참고.
    ///
    /// 실패는 무시한다 — 자산 하나 못 담았다고 dev 서버 응답을 세울 이유는 없다.
    fn cacheAssetOutputs(self: *DevServer, result: *const BundleResult) void {
        const outs = result.asset_outputs orelse return;

        self.asset_cache.mutex.lock();
        defer self.asset_cache.mutex.unlock();

        for (outs) |out| {
            const gop = self.asset_cache.map.getOrPut(self.allocator, out.path) catch continue;
            const contents = self.allocator.dupe(u8, out.contents) catch {
                if (!gop.found_existing) _ = self.asset_cache.map.remove(out.path);
                continue;
            };
            if (gop.found_existing) {
                self.allocator.free(gop.value_ptr.*); // 이전 빌드 내용 교체
            } else {
                gop.key_ptr.* = self.allocator.dupe(u8, out.path) catch {
                    self.allocator.free(contents);
                    _ = self.asset_cache.map.remove(out.path);
                    continue;
                };
            }
            gop.value_ptr.* = contents;
        }
    }

    /// 메모리 asset 캐시에서 rel_path 를 서빙. 없으면 false (호출자가 정적 파일/404 로 진행).
    ///
    /// **소스 파일이 우선이다** — 호출자가 root_dir 정적 서빙을 먼저 시도하고, 거기서
    /// FileNotFound 일 때만 여기로 온다. 그래야 사용자가 손수 둔 파일이 동명의 번들
    /// 산출물에 가려지지 않는다.
    fn serveCachedAsset(self: *DevServer, request: *http.Server.Request, rel_path: []const u8) !bool {
        const contents = blk: {
            self.asset_cache.mutex.lock();
            defer self.asset_cache.mutex.unlock();
            const found = self.asset_cache.map.get(rel_path) orelse return false;
            // lock 을 쥔 채 respond(블로킹 IO)하지 않도록 복사본을 들고 나간다.
            break :blk try self.allocator.dupe(u8, found);
        };
        defer self.allocator.free(contents);

        const content_type = mime.fromExtension(rel_path);
        try self.respond(request, contents, .{ .content_type = content_type });
        self.routineLog("  200 /{s} (bundled asset)\n", .{rel_path});
        return true;
    }

    pub fn reportBuildErrors(self: *DevServer, result: *const BundleResult) void {
        self.showError(lib.bundler.report.overlay(self.allocator, result) catch return);
        const reason = lib.bundler.report.text(self.allocator, result) catch return;
        defer self.allocator.free(reason);
        var lines = std.mem.splitScalar(u8, reason, '\n');
        while (lines.next()) |line| self.routineLog("  error: {s}\n", .{line});
    }

    /// A build ended without a result, so that there is no place to name.
    pub fn reportBuildFailure(self: *DevServer, err: anyerror) void {
        const reason = lib.bundler.report.failure(err);
        self.routineLog("  error: bundle failed: {s}\n", .{reason});
        self.showError(lib.bundler.report.failureOverlay(self.allocator, err) catch return);
    }

    /// Takes the message over. It is kept first, so that a page that connects meanwhile gets it.
    fn showError(self: *DevServer, overlay: []const u8) void {
        defer self.allocator.free(overlay);
        self.error_state.setCopy(self.io, self.allocator, overlay) catch {};
        self.ws_clients.broadcast(self.io, overlay);
    }

    /// PR-3b-iii: serveBundle/serveLazyChunk 공용 — 빌드 에러를 진단 주석 JS 로 응답한다
    /// (브라우저가 console.error 로 표면화). overlay/WS 브로드캐스트도 수행.
    fn respondBuildError(self: *DevServer, request: *http.Server.Request, result: *BundleResult, label: []const u8) !void {
        self.reportBuildErrors(result);

        const reason = try lib.bundler.report.text(self.allocator, result);
        defer self.allocator.free(reason);
        var msg: std.Io.Writer.Allocating = .init(self.allocator);
        defer msg.deinit();
        const w = &msg.writer;
        try w.writeAll("// ZNTC Bundle Error\n");
        var lines = std.mem.splitScalar(u8, reason, '\n');
        while (lines.next()) |line| try w.print("// [error] {s}\n", .{line});
        try w.writeAll("console.error('ZNTC: bundle failed, see server logs');\n");
        try self.respond(request, w.buffered(), .{ .status = .internal_server_error, .content_type = js_type });
        self.routineLog("  500 {s} (bundle errors)\n", .{label});
    }

    /// chunk OutputFile 중 `wanted` 절대경로를 `module_ids` 에 포함한 첫 청크 인덱스.
    /// entry 청크(entry 모듈 포함) 또는 lazy 청크(seed 모듈 포함) 식별에 쓴다.
    fn findChunkContaining(outputs: []const lib.bundler.emitter.OutputFile, wanted: []const u8) ?usize {
        for (outputs, 0..) |out, index| if (out.public_entry_facade) |facade| {
            if (std.mem.eql(u8, facade.source_path, wanted)) return index;
        };
        for (outputs, 0..) |o, i| {
            if (o.kind != .chunk) continue;
            for (o.module_ids) |mid| {
                if (std.mem.eql(u8, mid, wanted)) return i;
            }
        }
        return null;
    }

    /// 요청 청크 이름(`<stem>-<pathhash>.js`)을 seed 절대경로로 역참조한다. pathhash =
    /// `truncate(u32, Wyhash(0, seed_path))` 의 8자리 hex (chunk.zig 의 lazy_path_hash 와 동일
    /// 공식). **이름의 마지막 `-` 뒤(없으면 stem 전체) 세그먼트가 정확히 8 hex 이고** seed
    /// 의 hash 와 eql 일 때만 매칭 → `/vendor-deadbeef-styles.js` 같은 정적 자산 오탐 차단
    /// (substring 매칭이 아님). 매칭 없으면 null → static fallback. **순수 함수** — 단위 테스트 대상.
    fn resolveLazySeedPath(seed_paths: []const []const u8, requested_name: []const u8) ?[]const u8 {
        if (!std.mem.endsWith(u8, requested_name, ".js")) return null;
        const stem = requested_name[0 .. requested_name.len - ".js".len];
        // hash 세그먼트 = 마지막 '-' 뒤(stem 에 '-' 없으면 stem 전체). [name]-[hash] / [hash] 패턴 모두 수용.
        const seg = if (std.mem.lastIndexOfScalar(u8, stem, '-')) |i| stem[i + 1 ..] else stem;
        if (seg.len != 8) return null;
        for (seg) |c| if (!std.ascii.isHex(c)) return null;
        for (seed_paths) |sp| {
            var hash_buf: [8]u8 = undefined;
            const h: u32 = @truncate(std.hash.Wyhash.hash(0, sp));
            _ = std.fmt.bufPrint(&hash_buf, "{x:0>8}", .{h}) catch continue;
            // hash 생성은 소문자(`{x}`)지만 isHex 는 대문자도 허용 → 비교도 case-insensitive 로 일관.
            if (std.ascii.eqlIgnoreCase(seg, &hash_buf)) return sp;
        }
        return null;
    }

    /// dev_split(code_splitting+lazy)로 빌드해 **entry 청크만** 서빙한다. 동적 import 타겟은
    /// 미파싱 seed 로 남아 emit-skip → 브라우저가 `__zntc_load_chunk("<stem>-<pathhash>.js")`
    /// 요청 시 `tryServeLazyChunk` 가 on-demand 컴파일. 빌드가 수집한 seed 경로를 lazy_state
    /// 에 저장(역참조용)하고, entry rebuild 라 stale 가능한 청크 캐시를 비운다.
    fn serveBundleLazy(self: *DevServer, request: *http.Server.Request) !void {
        const abs_entry = self.abs_entries[0];
        const entries = [_][]const u8{abs_entry};

        var config = watch_config.State.init(self.allocator, self.config_source);
        defer config.deinit();
        var options = self.bundleOptions(&entries);
        try config.apply(self.io, &options);
        options.code_splitting = true;
        options.lazy_compilation = true;
        // The IIFE chunk registry resolves lazy imports by ID even when
        // the entry is served as /bundle.js.
        options.format = .iife;
        var bundler = Bundler.init(self.allocator, options);
        defer bundler.deinit();

        var result = try bundler.bundle(self.io);
        defer result.deinit(self.allocator);

        if (result.hasErrors()) return self.respondBuildError(request, &result, abs_entry);
        self.cacheAssetOutputs(&result);
        self.error_state.clear(self.io, self.allocator);
        self.ws_clients.broadcast(self.io, "{\"type\":\"clear-error\"}");

        // seed 목록 갱신 + 청크 캐시 무효화 (entry rebuild → 이전 lazy 청크 stale 가능).
        // **MVP 범위**: 무효화는 *이 /bundle.js GET 시점* 에만 일어난다. 브라우저는 파일 변경
        // 시 HMR/full-reload 로 entry 를 다시 받으므로 일반 흐름에선 정합한다. 단 watch 가
        // /bundle.js 재요청 없이 백그라운드 rebuild 하는 경로는 캐시를 비우지 않아 stale 가능 —
        // watch 연동 무효화는 PR-4(HMR + 재귀 lazy) 범위. (RFC §4)
        {
            self.lazy_state.mutex.lock();
            defer self.lazy_state.mutex.unlock();
            self.lazy_state.invalidateChunks(self.allocator);
            try self.lazy_state.setSeedPaths(self.allocator, result.lazy_seed_paths orelse &.{});
        }

        // CSS url() 이 가리키는 방출 자산을 메모리 캐시에 담는다 (#4466).
        self.cacheAssetOutputs(&result);

        const outputs = result.outputs orelse {
            // code_splitting 인데 outputs 가 없으면 비정상 — 단일 output 으로 폴백.
            try self.respond(request, result.output, .{ .content_type = js_type });
            self.routineLog("  200 {s} (lazy entry, single)\n", .{bundle_path});
            return;
        };

        const entry_idx = findChunkContaining(outputs, abs_entry) orelse {
            self.routineLog("  500 {s} (lazy: entry 청크 미발견)\n", .{abs_entry});
            try self.respond(request, "500 Lazy entry chunk not found", .{ .status = .internal_server_error });
            return;
        };

        // entry 청크 소스맵 캐시 (소유권 이전).
        if (try outputs[entry_idx].getSourceMapJSON(self.allocator)) |sm| {
            self.sourcemap_cache.mutex.lock();
            defer self.sourcemap_cache.mutex.unlock();
            if (self.sourcemap_cache.data) |old| self.allocator.free(old);
            self.sourcemap_cache.data = sm;
        }

        try self.respond(request, outputs[entry_idx].contents, .{ .content_type = js_type });
        self.routineLog("  200 {s} (lazy entry, {d} seeds)\n", .{ bundle_path, self.lazy_state.seed_paths.len });
    }

    /// PR-4-i: watch 가 파일 변경으로 rebuild 했을 때 lazy on-demand 청크 캐시를 비운다.
    /// 이미 서빙·캐시된 lazy 청크(예: heavy.ts)가 편집되면 그 캐시 바이트가 stale 이므로
    /// **전체 무효화** → 다음 요청이 fresh 빌드. (dev 캐시라 over-invalidate 안전 — 변경
    /// 모듈→청크 역매핑 없이 단순·확실. per-chunk 정밀 무효화는 후속.) seed 목록은 건드리지
    /// 않는다: HMR update(코드만 변경)는 seed 집합 불변이고, graph 변경(import 추가/삭제)은
    /// full-reload→다음 /bundle.js GET 의 `serveBundleLazy.setSeedPaths` 가 seed 갱신.
    /// lazy_compilation 아니면 no-op. **HTTP 무관 — 단위 테스트 공용.**
    pub fn invalidateLazyChunksOnRebuild(self: *DevServer) void {
        if (!self.lazy_compilation) return;
        self.lazy_state.mutex.lock();
        defer self.lazy_state.mutex.unlock();
        self.lazy_state.invalidateChunks(self.allocator);
    }

    /// `/<stem>-<pathhash>.js` 요청을 처리한다. 마지막 entry 빌드의 seed 와 매칭되면 그
    /// seed 만 force-parse 해 단일 청크로 컴파일·서빙하고 `true` 반환. 매칭 안 되면(lazy
    /// 청크 아님) `false` 반환 → caller 가 static fallback. 응답 실패 등 내부 에러도 삼켜
    /// `true`(처리됨)로 반환 — 라우팅 일관성 유지.
    ///
    /// **동시성**: connection 마다 thread 라 다른 thread 의 `serveBundleLazy` 가 entry rebuild
    /// 로 `seed_paths`/`chunk_cache` 를 교체·해제할 수 있다. 그래서 락 안에서 캐시/seed 를
    /// *사본* 으로 떠내고 락 밖에서 응답·빌드한다(공유 슬라이스를 락 밖에서 잡지 않음 → UAF 차단).
    fn tryServeLazyChunk(self: *DevServer, request: *http.Server.Request, rel_path: []const u8) bool {
        const requested = std.fs.path.basename(rel_path);

        var cached_copy: ?[]u8 = null;
        var seed_copy: ?[]u8 = null;
        {
            self.lazy_state.mutex.lock();
            defer self.lazy_state.mutex.unlock();
            if (self.lazy_state.chunk_cache.get(requested)) |cached| {
                cached_copy = self.allocator.dupe(u8, cached) catch null; // null → 아래서 500
            } else if (resolveLazySeedPath(self.lazy_state.seed_paths, requested)) |sp| {
                seed_copy = self.allocator.dupe(u8, sp) catch null; // null → 아래서 500
            } else {
                return false; // lazy 청크 아님 → static fallback
            }
        }

        // 캐시 히트 — 사본으로 응답.
        if (cached_copy) |bytes| {
            defer self.allocator.free(bytes);
            self.respond(request, bytes, .{ .content_type = js_type }) catch {};
            self.routineLog("  200 /{s} (lazy cache)\n", .{requested});
            return true;
        }

        // 캐시 미스 — seed force-parse 빌드.
        if (seed_copy) |sp| {
            defer self.allocator.free(sp);
            self.serveLazyChunkBuild(request, requested, sp) catch |err| {
                self.routineLog("  500 /{s} (lazy build: {})\n", .{ requested, err });
                self.respond(request, "500 Lazy chunk build error", .{ .status = .internal_server_error }) catch {};
            };
            return true;
        }

        // 여기 도달 = lazy 청크로 식별됐으나 dupe OOM. static fallback 말고 500(처리됨).
        self.respond(request, "500 Lazy chunk OOM", .{ .status = .internal_server_error }) catch {};
        return true;
    }

    /// buildLazyChunkBytes 반환값 — 청크 바이트 + 이 빌드에서 발견한 미파싱 seed 경로(중첩
    /// 동적 import 포함). 둘 다 caller 소유. `deinitLazyChunkBuild` 로 해제.
    const LazyChunkBuild = struct {
        bytes: []u8,
        nested_seeds: []const []const u8,
    };

    fn deinitLazyChunkBuild(self: *DevServer, b: LazyChunkBuild) void {
        self.allocator.free(b.bytes);
        for (b.nested_seeds) |s| self.allocator.free(s);
        if (b.nested_seeds.len > 0) self.allocator.free(b.nested_seeds);
    }

    /// seed 를 force-parse 해 그 동적 청크 바이트 + 이 빌드의 미파싱 seed 목록을 **caller
    /// 소유**로 반환한다. force-parse 한 seed 가 자기 `import()` 를 가지면 그 중첩 타겟이
    /// `lazy_seed_paths` 에 새 seed 로 들어온다(재귀 lazy 입력). entry 는 결정론(shared-off
    /// + export-all, PR-3b-ii)이라 동적 청크는 `__zntc_require("entry.js")` 단방향 조회로 안전.
    /// HTTP 무관 — serveLazyChunkBuild 와 단위 테스트 공용.
    fn buildLazyChunkBytes(self: *DevServer, seed_path: []const u8) !LazyChunkBuild {
        if (self.abs_entries.len == 0) return error.NoEntryPoint;
        const entries = [_][]const u8{self.abs_entries[0]};
        const force_parse = [_][]const u8{seed_path};

        var config = watch_config.State.init(self.allocator, self.config_source);
        defer config.deinit();
        var options = self.bundleOptions(&entries);
        try config.apply(self.io, &options);
        options.code_splitting = true;
        options.lazy_compilation = true;
        // The IIFE chunk registry resolves lazy imports by ID even when
        // the entry is served as /bundle.js.
        options.format = .iife;
        options.lazy_force_parse = &force_parse;
        var bundler = Bundler.init(self.allocator, options);
        defer bundler.deinit();

        var result = try bundler.bundle(self.io);
        defer result.deinit(self.allocator);

        if (result.hasErrors()) return error.LazyChunkBuildFailed;
        self.cacheAssetOutputs(&result);
        const outputs = result.outputs orelse return error.LazyChunkNoOutputs;
        const chunk_idx = findChunkContaining(outputs, seed_path) orelse return error.LazyChunkNotFound;

        const bytes = try self.allocator.dupe(u8, outputs[chunk_idx].contents);
        errdefer self.allocator.free(bytes);

        // 이 빌드의 미파싱 seed 사본(중첩 동적 import 포함) — 재귀 lazy 누적용. 비면 alloc(0)
        // 대신 빈 슬라이스(deinit 의 len>0 가드와 정합).
        const src_seeds = result.lazy_seed_paths orelse &.{};
        const nested: []const []const u8 = if (src_seeds.len == 0) &.{} else blk: {
            const arr = try self.allocator.alloc([]const u8, src_seeds.len);
            errdefer self.allocator.free(arr);
            var n: usize = 0;
            errdefer for (arr[0..n]) |p| self.allocator.free(p);
            for (src_seeds) |s| {
                arr[n] = try self.allocator.dupe(u8, s);
                n += 1;
            }
            break :blk arr;
        };
        return .{ .bytes = bytes, .nested_seeds = nested };
    }

    /// `buildLazyChunkBytes` 로 컴파일한 청크를 서빙하고 `requested` 이름으로 캐시한다.
    /// 캐시에는 *독립 사본* 을 둔다. PR-4-ii: 빌드가 발견한 중첩 seed 를 `lazy_state` 에 누적
    /// (addSeedPaths) → 재귀 동적 import 타겟도 후속 요청에서 역참조된다.
    fn serveLazyChunkBuild(self: *DevServer, request: *http.Server.Request, requested: []const u8, seed_path: []const u8) !void {
        // 빌드 *전* 무효화 세대 캡처 — 빌드 도중(락 밖) watch 무효화/entry rebuild 가 끼면
        // 이 빌드 바이트는 stale 일 수 있으므로 캐시에 넣지 않는다(TOCTOU staleness 가드).
        self.lazy_state.mutex.lock();
        const start_epoch = self.lazy_state.epoch;
        self.lazy_state.mutex.unlock();

        const built = try self.buildLazyChunkBytes(seed_path);
        defer self.deinitLazyChunkBuild(built);

        try self.respond(request, built.bytes, .{ .content_type = js_type });

        // 캐시 저장(독립 사본) + 중첩 seed 누적. race 로 캐시에 이미 있으면 skip.
        self.lazy_state.mutex.lock();
        defer self.lazy_state.mutex.unlock();
        // best-effort: 실패해도 seed_paths 는 errdefer 로 무손상(이번 중첩만 미누적 → 후속 404).
        self.lazy_state.addSeedPaths(self.allocator, built.nested_seeds) catch |e|
            self.routineLog("  [lazy] nested seed 누적 실패({}) — 중첩 청크는 다음 entry 빌드 후 해소\n", .{e});
        // epoch 가 변했으면(빌드 도중 무효화) stale 가능 → 캐시 오염 방지 위해 *저장 skip*.
        // 이번 응답은 이미 보냈고(브라우저는 무효화 시 곧 reload), 다음 요청이 fresh 빌드한다.
        if (self.lazy_state.epoch == start_epoch and !self.lazy_state.chunk_cache.contains(requested)) {
            const key = try self.allocator.dupe(u8, requested);
            errdefer self.allocator.free(key);
            const val = try self.allocator.dupe(u8, built.bytes);
            errdefer self.allocator.free(val);
            try self.lazy_state.chunk_cache.put(self.allocator, key, val);
        }
        self.routineLog("  200 /{s} (lazy built, seed={s})\n", .{ requested, seed_path });
    }

    fn serveSourceMap(self: *DevServer, request: *http.Server.Request) !void {
        self.sourcemap_cache.mutex.lock();
        defer self.sourcemap_cache.mutex.unlock();

        if (self.sourcemap_cache.data) |sm| {
            try self.respond(request, sm, .{ .content_type = json_type });
            self.routineLog("  200 /bundle.js.map\n", .{});
        } else {
            try self.respond(request, "", .{ .status = .not_found });
        }
    }

    fn serveAppDevClient(self: *DevServer, request: *http.Server.Request) !void {
        try self.respond(request, self.overlay_client, .{ .content_type = js_type });
        self.routineLog("  200 {s}\n", .{app_dev_client_path});
    }

    /// /@react-refresh — react-refresh/runtime 가상 모듈 서빙.
    /// node_modules에서 react-refresh/runtime.js를 찾아 글로벌 바인딩 코드로 감싸서 반환.
    /// 설치되어 있지 않으면 noop 폴백을 반환한다.
    fn serveReactRefresh(self: *DevServer, request: *http.Server.Request) !void {
        // ⚠️ react-refresh/runtime.js 는 보통 `if(process.env.NODE_ENV) require('./cjs/...')`
        // 디스패처라 브라우저에서 그대로 못 돈다(require/process.env). dev cjs 본문을 *직접*
        // 읽어 서빙한다(packages/web buildReactRefreshPreamble 와 동일). 없으면 runtime.js
        // (옛 self-contained 버전) fallback, 그것도 없으면 noop.
        // 0.16: readFileAlloc(io, sub_path, gpa, limit) 인자 순서/형태 변경.
        const lim = std.Io.Limit.limited(max_file_size);
        // The bundle has to bring the same one.
        var inputs = lib.bundler.BuildInputs.init(self.allocator);
        defer inputs.deinit();
        const folder = std.fs.path.dirname(self.entry_point orelse "") orelse ".";
        const found = try inputs.readRefresh(lib.bundler.default_inputs.filesystem, self.io, folder);
        const runtime_code = found orelse self.root_dir.readFileAlloc(
            self.io,
            "node_modules/react-refresh/runtime.js",
            self.allocator,
            lim,
        ) catch |err| switch (err) {
            error.FileNotFound => {
                // react-refresh 미설치 → noop 폴백. __ReactRefresh=undefined 로 두면
                // 번들러의 __zntc_resolveRefresh 가 short-circuit(null) → Fast Refresh 비활성.
                const noop =
                    \\// react-refresh not installed — run: npm install react-refresh
                    \\window.__ReactRefresh = undefined;
                ;
                try self.respond(request, noop, .{ .content_type = js_type });
                self.routineLog("  200 /@react-refresh (noop — not installed)\n", .{});
                return;
            },
            else => return err,
        };
        defer self.allocator.free(runtime_code);

        // react-refresh 런타임을 글로벌에 바인딩하는 래퍼. process 셰도우(dev cjs 의 NODE_ENV
        // 가드 통과) + module/exports shim.
        const preamble =
            \\(function() {
            \\var process = { env: { NODE_ENV: "development" } };
            \\var exports = {};
            \\var module = { exports: exports };
            \\
        ;
        // ⚠️ `window.__ReactRefresh` 를 세팅해야 한다 — 번들러의 __zntc_resolveRefresh
        // (runtime_helpers.zig)가 이 글로벌을 *먼저* 읽고 short-circuit 한다. (__REACT_REFRESH_RUNTIME__
        // 만 세팅하면 resolveRefresh 가 브라우저에 없는 require("react-refresh/runtime") 로 빠져 null.)
        const epilogue =
            \\
            \\var rt = module.exports;
            \\window.__ReactRefresh = rt;
            \\window.__REACT_REFRESH_RUNTIME__ = rt;
            \\if (rt && typeof rt.injectIntoGlobalHook === "function") rt.injectIntoGlobalHook(window);
            \\window.$RefreshReg$ = function() {};
            \\window.$RefreshSig$ = function() { return function(t) { return t; }; };
            \\window.__zntc_react_refresh_preamble__ = true;
            \\})();
            \\
        ;

        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(self.allocator);
        try output.appendSlice(self.allocator, preamble);
        try output.appendSlice(self.allocator, runtime_code);
        try output.appendSlice(self.allocator, epilogue);

        try self.respond(request, output.items, .{ .content_type = js_type });
        self.routineLog("  200 /@react-refresh\n", .{});
    }

    fn serveAutoHtml(self: *DevServer, request: *http.Server.Request) !void {
        const html =
            \\<!DOCTYPE html>
            \\<html>
            \\<head><meta charset="utf-8"><title>ZNTC Dev Server</title></head>
            \\<body>
            \\<div id="root"></div>
            \\<script src="/@react-refresh"></script>
            \\<script type="module" src="/__zntc_app_dev_client__"></script>
            \\<script type="module" src="/bundle.js"></script>
            \\</body>
            \\</html>
        ;

        try self.respond(request, html, .{ .content_type = "text/html; charset=utf-8" });

        self.routineLog("  200 / (auto html)\n", .{});
    }

    fn readStaticFile(self: *DevServer, rel_path: []const u8) ![]u8 {
        // An app refresh writes HTML and assets before publishing its JS
        // defines. Do not read a partially rewritten file or lock a response.
        const app = if (self.config_source) |source| source.app else null;
        if (app) |active| active.mutex.lockUncancelable(self.io);
        defer if (app) |active| active.mutex.unlock(self.io);
        if (!try self.isShared(rel_path)) return error.NotShared;
        return self.root_dir.readFileAlloc(self.io, rel_path, self.allocator, std.Io.Limit.limited(max_file_size));
    }

    fn isShared(self: *const DevServer, rel_path: []const u8) !bool {
        if (access.isPrivate(rel_path)) return false;
        var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var file_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try self.root_dir.realPath(self.io, &root_buf)];
        const real = file_buf[0..try self.root_dir.realPathFile(self.io, rel_path, &file_buf)];
        return access.isShared(root, real, rel_path);
    }

    fn serveStaticFile(self: *DevServer, request: *http.Server.Request, rel_path: []const u8) !void {
        // 0.16: openFile + File.readToEndAlloc 제거 → Dir.readFileAlloc(io, ...).
        // 크기 초과 에러는 FileTooBig → StreamTooLong 로 명칭 변경.
        const content = self.readStaticFile(rel_path) catch |err| switch (err) {
            error.NotShared => return self.respond(request,
                \\403 Forbidden
                \\Environment files, keys, certificates, package manager settings, .git and the
                \\configuration of zntc are never served, nor are links that lead out of the served
                \\directory.
                \\
            , .{ .status = .forbidden, .content_type = "text/plain; charset=utf-8" }),
            error.StreamTooLong => {
                try self.respond(request, "413 Payload Too Large", .{ .status = .payload_too_large });
                return;
            },
            else => return err,
        };
        defer self.allocator.free(content);

        const content_type = mime.fromExtension(rel_path);

        if (self.entry_point != null and std.mem.eql(u8, rel_path, "index.html")) {
            const injected = try self.injectAppDevClient(content);
            defer self.allocator.free(injected);
            try self.respond(request, injected, .{ .content_type = content_type });
            self.routineLog("  200 {s}\n", .{rel_path});
            return;
        }

        try self.respond(request, content, .{ .content_type = content_type });

        self.routineLog("  200 {s}\n", .{rel_path});
    }

    fn injectAppDevClient(self: *DevServer, html: []const u8) ![]const u8 {
        if (std.mem.indexOf(u8, html, app_dev_client_path) != null) {
            return try self.allocator.dupe(u8, html);
        }

        const tag = "<script type=\"module\" src=\"" ++ app_dev_client_path ++ "\"></script>\n";
        const insert_at = std.mem.indexOf(u8, html, "</head>") orelse
            std.mem.indexOf(u8, html, "<script") orelse
            html.len;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        try out.appendSlice(self.allocator, html[0..insert_at]);
        try out.appendSlice(self.allocator, tag);
        try out.appendSlice(self.allocator, html[insert_at..]);
        return try out.toOwnedSlice(self.allocator);
    }

    fn stripBasePath(self: *const DevServer, raw_path: []const u8) []const u8 {
        if (self.base_path.len == 0 or std.mem.eql(u8, self.base_path, "/")) return raw_path;
        // Keep the separator for virtual endpoints such as /bundle.js.
        const base = url_path.fileName(self.allocator, self.base_path) catch return raw_path;
        defer self.allocator.free(base);
        const mount = std.mem.trimEnd(u8, base, "/");
        if (!std.mem.startsWith(u8, raw_path, mount)) return raw_path;
        const rest = raw_path[mount.len..];
        if (rest.len == 0) return "/";
        if (rest[0] == '/') return rest;
        return raw_path;
    }

    const Reply = struct {
        status: http.Status = .ok,
        content_type: ?[]const u8 = null,
    };

    /// Answers a request whose body has not been read.
    fn respond(self: *const DevServer, request: *http.Server.Request, body: []const u8, reply: Reply) !void {
        var headers: ResponseHeaders = .{};
        headers.fill(self, request);
        if (reply.content_type) |content_type| headers.add("Content-Type", content_type);
        try request.respond(body, .{ .status = reply.status, .extra_headers = headers.slice() });
    }

    /// The headers of one response. Must not move, they refer to the origin kept here.
    const ResponseHeaders = struct {
        list: [8]http.Header = undefined,
        len: usize = 0,
        origin: [512]u8 = undefined,

        fn fill(self: *ResponseHeaders, server: *const DevServer, request: *const http.Server.Request) void {
            self.add("Cache-Control", "no-cache, no-store, must-revalidate");
            self.add("Vary", "Origin");
            // Gone when an answer failed halfway and an error follows.
            if (request.server.reader.state != .received_head) return;
            const reader = access.Source.read(request.iterateHeaders()).reader(server.names()) orelse return;
            if (reader.len > self.origin.len) return;
            @memcpy(self.origin[0..reader.len], reader);
            self.add("Access-Control-Allow-Origin", self.origin[0..reader.len]);
            self.add("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS");
            self.add("Access-Control-Allow-Headers", "*");
        }

        fn add(self: *ResponseHeaders, name: []const u8, value: []const u8) void {
            self.list[self.len] = .{ .name = name, .value = value };
            self.len += 1;
        }

        fn slice(self: *const ResponseHeaders) []const http.Header {
            return self.list[0..self.len];
        }
    };

    fn names(self: *const DevServer) access.Names {
        return .{ .own = self.host, .extra = self.allowed_hosts };
    }

    /// Answers a request that this server must not serve. False when it may.
    fn refuse(self: *const DevServer, request: *http.Server.Request, path: []const u8) !bool {
        const is_control = for ([_][]const u8{ hmr_path, sse_path, reset_cache_path }) |control| {
            if (std.mem.eql(u8, path, control)) break true;
        } else false;
        const refusal = access.Source.read(request.iterateHeaders()).refusal(self.names(), is_control) orelse return false;

        self.routineLog("  403 {s}\n", .{request.head.target});
        const reason = try switch (refusal) {
            .host => |name| std.fmt.allocPrint(self.allocator,
                \\403 Forbidden
                \\This server does not answer to the host "{s}".
                \\To allow it, start the server with --allowed-hosts={s} (allowedHosts in the API).
                \\
            , .{ name orelse "", name orelse "<host>" }),
            .site => |site| std.fmt.allocPrint(self.allocator,
                \\403 Forbidden
                \\Pages of {s} may not use this server.
                \\To allow them, start the server with --allowed-hosts={s} (allowedHosts in the API).
                \\
            , .{ site orelse "other websites", site orelse "<host of the page>" }),
        };
        defer self.allocator.free(reason);
        try self.respond(request, reason, .{ .status = .forbidden, .content_type = "text/plain; charset=utf-8" });
        return true;
    }
};

/// URL path를 안전한 상대 경로로 변환한다.
/// `..` 세그먼트나 의심스러운 경로는 null을 반환한다.
/// `/` → `index.html`, `/foo/bar` → `foo/bar`
pub fn sanitizePath(raw: []const u8) ?[]const u8 {
    if (raw.len == 0) return "index.html";

    var path = raw;
    while (path.len > 0 and path[0] == '/') {
        path = path[1..];
    }

    if (path.len == 0) return "index.html";

    // null 바이트, 백슬래시 — path traversal 방지
    if (std.mem.indexOfScalar(u8, path, 0) != null) return null;
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return null;

    // `..` 세그먼트 — 디렉토리 탈출 방지
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, "..")) return null;
    }

    return path;
}

// ──────────────────────────────────────────────────────────────────
// Tests
// ──────────────────────────────────────────────────────────────────

test "#4316 ProxyRule.fromTarget: scheme 기본 포트(https=443) + 명시 포트 우선" {
    const testing = std.testing;
    const R = DevServer.ProxyRule;
    // https + port 생략 → 443
    try testing.expectEqual(@as(u16, 443), R.fromTarget("/api", "https://example.com").target_port);
    try testing.expectEqualStrings("example.com", R.fromTarget("/api", "https://example.com").target_host);
    // http + port 생략 → 80
    try testing.expectEqual(@as(u16, 80), R.fromTarget("/api", "http://example.com").target_port);
    // 명시 포트는 scheme 기본값보다 우선
    try testing.expectEqual(@as(u16, 8080), R.fromTarget("/api", "http://localhost:8080").target_port);
    try testing.expectEqual(@as(u16, 9443), R.fromTarget("/api", "https://example.com:9443").target_port);
    try testing.expectEqualStrings("localhost", R.fromTarget("/api", "http://localhost:8080").target_host);
    // scheme 없으면 80 (기존 동작 유지)
    try testing.expectEqual(@as(u16, 80), R.fromTarget("/api", "localhost").target_port);
}

// PR-3b-iii: lazy on-demand 라우트의 역참조 핵심. 요청 청크 이름의 pathhash 8-hex 가
// seed 경로의 truncate(Wyhash) 와 일치하면 그 seed 경로를 돌려준다(chunk_names 패턴 무관).
test "resolveLazySeedPath: 청크 이름의 pathhash 로 seed 역참조" {
    const testing = std.testing;
    const seeds = [_][]const u8{ "/abs/src/heavy.ts", "/abs/src/other.ts" };

    // heavy 의 기대 청크 이름 구성: "<stem>-<8hex>.js" (8hex = truncate(u32, Wyhash(path))).
    var hash_buf: [8]u8 = undefined;
    const h: u32 = @truncate(std.hash.Wyhash.hash(0, seeds[0]));
    _ = std.fmt.bufPrint(&hash_buf, "{x:0>8}", .{h}) catch unreachable;
    var name_buf: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "heavy-{s}.js", .{hash_buf}) catch unreachable;

    const got = DevServer.resolveLazySeedPath(&seeds, name) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(seeds[0], got);

    // #4318: 대문자 hex 요청도 같은 seed 로 역참조. isHex 는 대문자를 허용하므로 비교도
    // case-insensitive 여야 일관(프록시/대소문자 정규화 경유 요청 404 방지).
    var upper_buf: [8]u8 = undefined;
    _ = std.ascii.upperString(&upper_buf, &hash_buf);
    var uname_buf: [64]u8 = undefined;
    const uname = std.fmt.bufPrint(&uname_buf, "heavy-{s}.js", .{upper_buf}) catch unreachable;
    const ugot = DevServer.resolveLazySeedPath(&seeds, uname) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(seeds[0], ugot);

    // 매칭 seed 없는 8-hex → null (static fallback).
    try testing.expect(DevServer.resolveLazySeedPath(&seeds, "stranger-12345678.js") == null);
    // .js 확장자 아님 → null (정적 자산).
    try testing.expect(DevServer.resolveLazySeedPath(&seeds, "heavy-deadbeef.css") == null);
    // 빈 seed 목록 → 항상 null.
    try testing.expect(DevServer.resolveLazySeedPath(&.{}, name) == null);

    // **strict 매칭**: 정확한 hash 가 *마지막 세그먼트가 아니라 stem 중간* 에 있으면 오탐 금지.
    // (substring 매칭이었으면 hijack 됐을 정적 자산 `<hash>-styles.js` 케이스)
    var mid_buf: [64]u8 = undefined;
    const mid = std.fmt.bufPrint(&mid_buf, "{s}-styles.js", .{hash_buf}) catch unreachable; // seg="styles"
    try testing.expect(DevServer.resolveLazySeedPath(&seeds, mid) == null);
    // 마지막 세그먼트가 8자 아님(7 hex) → null.
    try testing.expect(DevServer.resolveLazySeedPath(&seeds, "heavy-deadbee.js") == null);
}

// PR-3b-iii: LazyState 라이프사이클 — setSeedPaths 가 이전 사본 해제+새 사본 보유,
// invalidateChunks 가 캐시 엔트리(key/value) 해제, deinit 이 전부 정리. testing.allocator
// 가 leak/double-free 를 검출한다.
test "LazyState: setSeedPaths/invalidateChunks/deinit 누수·이중해제 없음" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var st: DevServer.LazyState = .{};

    // 1차 seed 세팅. dedup: 중복 입력은 1개로(lazy_seed_paths 는 graph 에서 dup 가능).
    try st.setSeedPaths(alloc, &.{ "/a/x.ts", "/a/y.ts", "/a/x.ts" });
    try testing.expectEqual(@as(usize, 2), st.seed_paths.len); // x,y (중복 x 제거)
    try testing.expectEqualStrings("/a/x.ts", st.seed_paths[0]);

    // 2차 세팅 → 이전 사본 해제(누수 없음) + 교체.
    try st.setSeedPaths(alloc, &.{"/a/z.ts"});
    try testing.expectEqual(@as(usize, 1), st.seed_paths.len);
    try testing.expectEqualStrings("/a/z.ts", st.seed_paths[0]);

    // PR-4-ii addSeedPaths: union+dedup. 기존(/a/z.ts) + 새 2개, 이미 있는 z 는 skip,
    // 배치 내 중복(/a/w.ts x2)도 1개만.
    const old_z_ptr = st.seed_paths[0].ptr; // 포인터째 이관 확인용
    try st.addSeedPaths(alloc, &.{ "/a/z.ts", "/a/w.ts", "/a/w.ts", "/a/q.ts" });
    try testing.expectEqual(@as(usize, 3), st.seed_paths.len); // z(기존) + w + q
    try testing.expectEqualStrings("/a/z.ts", st.seed_paths[0]); // 기존 포인터 이관(앞에 유지)
    try testing.expectEqual(old_z_ptr, st.seed_paths[0].ptr); // 재dupe 안 함 — 같은 주소
    var saw_w = false;
    var saw_q = false;
    for (st.seed_paths) |p| {
        if (std.mem.eql(u8, p, "/a/w.ts")) saw_w = true;
        if (std.mem.eql(u8, p, "/a/q.ts")) saw_q = true;
    }
    try testing.expect(saw_w and saw_q);
    // 전부 기존이면 no-op(길이 불변).
    try st.addSeedPaths(alloc, &.{ "/a/z.ts", "/a/w.ts" });
    try testing.expectEqual(@as(usize, 3), st.seed_paths.len);

    // 청크 캐시에 엔트리 2개(key/value 모두 owned dupe).
    {
        const k1 = try alloc.dupe(u8, "heavy-00000001.js");
        const v1 = try alloc.dupe(u8, "chunk-bytes-1");
        try st.chunk_cache.put(alloc, k1, v1);
        const k2 = try alloc.dupe(u8, "heavy-00000002.js");
        const v2 = try alloc.dupe(u8, "chunk-bytes-2");
        try st.chunk_cache.put(alloc, k2, v2);
    }
    try testing.expectEqual(@as(usize, 2), st.chunk_cache.count());

    // 무효화 → 엔트리 해제 + 비움(capacity 유지). PR-4-iii: epoch +1(TOCTOU staleness 가드).
    const epoch_before = st.epoch;
    st.invalidateChunks(alloc);
    try testing.expectEqual(@as(usize, 0), st.chunk_cache.count());
    try testing.expectEqual(epoch_before +% 1, st.epoch); // 진행 중 빌드가 stale 캐시 못 넣게 함

    // 무효화 후 재사용 가능.
    {
        const k = try alloc.dupe(u8, "heavy-00000003.js");
        const v = try alloc.dupe(u8, "chunk-bytes-3");
        try st.chunk_cache.put(alloc, k, v);
    }
    try testing.expectEqual(@as(usize, 1), st.chunk_cache.count());

    st.deinit(alloc); // seed_paths + chunk_cache 전부 정리.
}

// PR-4-i: watch rebuild 시 lazy 청크 캐시 무효화. lazy_compilation=true 면 캐시를 비우고,
// false 면 no-op(비-lazy 서버는 lazy_state 미사용). seed_paths 는 보존(코드만 변경 케이스).
test "invalidateLazyChunksOnRebuild: lazy 면 청크 캐시 비우고 seed 보존, non-lazy 면 no-op" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    // ── lazy 서버: 캐시 + seed 채운 뒤 무효화 → 청크만 비고 seed 는 남음.
    {
        var server = try DevServer.init(testing.allocator, testing.io, .{
            .root_dir = tmp_path,
            .port = 0,
            .lazy_compilation = true,
        });
        defer server.deinit();
        server.shutdown();

        server.lazy_state.mutex.lock();
        try server.lazy_state.setSeedPaths(testing.allocator, &.{"/a/heavy.ts"});
        const k = try testing.allocator.dupe(u8, "heavy-00000001.js");
        const v = try testing.allocator.dupe(u8, "stale-bytes");
        try server.lazy_state.chunk_cache.put(testing.allocator, k, v);
        server.lazy_state.mutex.unlock();

        server.invalidateLazyChunksOnRebuild();
        try testing.expectEqual(@as(usize, 0), server.lazy_state.chunk_cache.count());
        try testing.expectEqual(@as(usize, 1), server.lazy_state.seed_paths.len); // seed 보존

        // 멱등: 이미 빈 캐시에 재호출해도 안전(no-op, seed 그대로).
        server.invalidateLazyChunksOnRebuild();
        try testing.expectEqual(@as(usize, 0), server.lazy_state.chunk_cache.count());
        try testing.expectEqual(@as(usize, 1), server.lazy_state.seed_paths.len);
    }

    // ── non-lazy 서버: invalidate 는 no-op (캐시 비어있고 lazy_state 미사용).
    {
        var server = try DevServer.init(testing.allocator, testing.io, .{
            .root_dir = tmp_path,
            .port = 0,
            .lazy_compilation = false,
        });
        defer server.deinit();
        server.shutdown();
        server.invalidateLazyChunksOnRebuild(); // gate 로 즉시 반환 — crash 없음.
        try testing.expectEqual(@as(usize, 0), server.lazy_state.chunk_cache.count());
    }
}

// PR-3b-iii: dev server on-demand 컴파일 end-to-end (HTTP 제외). seed(heavy)를 force-parse 해
// 동적 청크를 빌드하면 heavy 본문 + entry 로의 단방향 require(`__zntc_require`)가 들어있어야
// 한다 — entry 결정론(shared-off + export-all)이라 동적 청크가 entry 심볼을 단방향 조회.
test "buildLazyChunkBytes: seed force-parse → 동적 청크 (entry 단방향 require)" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shared.ts", .data = "export const v = 'SHARED_V';" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "heavy.ts", .data = "import { v } from './shared';\nexport const h = 'HEAVY_' + v;" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "entry.ts", .data = "import { v as sv } from './shared';\nasync function go(){ const m = await import('./heavy'); console.log(m.h); }\nconsole.log(sv);\ngo();" });

    const entry_abs = try tmp.dir.realPathFileAlloc(testing.io, "entry.ts", testing.allocator);
    defer testing.allocator.free(entry_abs);
    const heavy_abs = try tmp.dir.realPathFileAlloc(testing.io, "heavy.ts", testing.allocator);
    defer testing.allocator.free(heavy_abs);

    var server = try DevServer.init(testing.allocator, testing.io, .{
        .root_dir = tmp_path,
        .entry_points = &.{entry_abs},
        .port = 0,
        .lazy_compilation = true,
    });
    defer server.deinit();
    server.shutdown();

    const built = try server.buildLazyChunkBytes(heavy_abs);
    defer server.deinitLazyChunkBuild(built);
    const bytes = built.bytes;

    try testing.expect(std.mem.indexOf(u8, bytes, "HEAVY_") != null);
    // IIFE registry: heavy 는 "heavy.js" 로 등록하고 entry 를 단방향 require(네트워크 fetch
    // 아님). 역방향 정적 참조 없음 → entry 결정론과 정합.
    try testing.expect(std.mem.indexOf(u8, bytes, "__zntc_require(\"entry.js\")") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "__zntc_register") != null);

    // ── 루프 클로저: entry 가 부르는 __zntc_load_chunk("<name>") URL 이 reverse-lookup 으로
    // heavy seed 로 되돌아와야 한다(브라우저 요청 URL ↔ 라우트 매칭의 핵심 정합). entry 를
    // force-parse 없이 빌드(serveBundleLazy 와 같은 옵션) → load_chunk 이름 추출 → 역참조.
    {
        var bnd = Bundler.init(testing.allocator, .{
            .entry_points = &.{entry_abs},
            .platform = .browser,
            .dev_mode = true,
            .root_dir = tmp_path,
            .code_splitting = true,
            .lazy_compilation = true,
            .format = .iife,
        });
        defer bnd.deinit();
        var result = try bnd.bundle(testing.io);
        defer result.deinit(testing.allocator);
        const outs = result.outputs orelse return error.TestUnexpectedResult;
        const seeds = result.lazy_seed_paths orelse return error.TestUnexpectedResult;

        var chunk_name: ?[]const u8 = null;
        for (outs) |o| {
            const lc = std.mem.indexOf(u8, o.contents, "__zntc_load_chunk(\"") orelse continue;
            const start = lc + "__zntc_load_chunk(\"".len;
            const end = std.mem.indexOfScalarPos(u8, o.contents, start, '"') orelse continue;
            chunk_name = o.contents[start..end];
            break;
        }
        const name = chunk_name orelse return error.TestUnexpectedResult;
        const resolved = DevServer.resolveLazySeedPath(seeds, name) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(heavy_abs, resolved);
    }

    // ── PR-4-i 린치핀: watch loop 의 **eager** 빌드(lazy_compilation/code_splitting 없음)는
    // 동적 import 타겟(heavy.ts)도 normal addModule 로 파싱·watch 한다. 그래서 lazy seed
    // 모듈을 편집해도 watch rebuild 의 changed_modules 에 잡혀 무효화가 발동한다. eager 빌드의
    // module_paths 에 heavy 가 포함되는지로 증명(없으면 무효화 게이트가 영영 안 fire → 버그).
    {
        var bnd = Bundler.init(testing.allocator, .{
            .entry_points = &.{entry_abs},
            .platform = .browser,
            .dev_mode = true, // watch loop 와 동일 — code_splitting/lazy_compilation 없음(eager)
        });
        defer bnd.deinit();
        var result = try bnd.bundle(testing.io);
        defer result.deinit(testing.allocator);
        const paths = result.module_paths orelse return error.TestUnexpectedResult;
        var has_heavy = false;
        for (paths) |p| if (std.mem.eql(u8, p, heavy_abs)) {
            has_heavy = true;
        };
        try testing.expect(has_heavy); // eager watch 가 lazy seed 모듈을 본다 → 편집 시 무효화 발동
    }
}

// PR-4-ii: 재귀 lazy — heavy 가 자기 `import('./deeper')` 를 가질 때, heavy 를 on-demand
// 빌드(force-parse)하면 deeper 가 중첩 seed 로 `built.nested_seeds` 에 노출되어야 한다.
// dev server 가 이를 addSeedPaths 로 누적하면 deeper 도 후속 라우트로 역참조된다.
test "buildLazyChunkBytes: 중첩 import() 가 nested_seeds 로 노출(재귀 lazy)" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "deeper.ts", .data = "export const d = 'DEEPER';" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "heavy.ts", .data = "export async function load(){ const m = await import('./deeper'); return m.d; }" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "entry.ts", .data = "async function go(){ const m = await import('./heavy'); console.log(await m.load()); }\ngo();" });

    const entry_abs = try tmp.dir.realPathFileAlloc(testing.io, "entry.ts", testing.allocator);
    defer testing.allocator.free(entry_abs);
    const heavy_abs = try tmp.dir.realPathFileAlloc(testing.io, "heavy.ts", testing.allocator);
    defer testing.allocator.free(heavy_abs);
    const deeper_abs = try tmp.dir.realPathFileAlloc(testing.io, "deeper.ts", testing.allocator);
    defer testing.allocator.free(deeper_abs);

    var server = try DevServer.init(testing.allocator, testing.io, .{
        .root_dir = tmp_path,
        .entry_points = &.{entry_abs},
        .port = 0,
        .lazy_compilation = true,
    });
    defer server.deinit();
    server.shutdown();

    const built = try server.buildLazyChunkBytes(heavy_abs);
    defer server.deinitLazyChunkBuild(built);

    var has_deeper = false;
    for (built.nested_seeds) |s| if (std.mem.eql(u8, s, deeper_abs)) {
        has_deeper = true;
    };
    try testing.expect(has_deeper); // 중첩 seed 노출 → addSeedPaths 누적으로 재귀 lazy 성립

    // 누적 검증: addSeedPaths 후 lazy_state.seed_paths 에 deeper 포함.
    server.lazy_state.mutex.lock();
    try server.lazy_state.addSeedPaths(testing.allocator, built.nested_seeds);
    var accumulated = false;
    for (server.lazy_state.seed_paths) |s| if (std.mem.eql(u8, s, deeper_abs)) {
        accumulated = true;
    };
    server.lazy_state.mutex.unlock();
    try testing.expect(accumulated);

    // ── 풀체인 루프 클로저: heavy 청크가 부르는 __zntc_load_chunk("deeper-<hash>.js") URL 이
    // 누적된 seed_paths 로 reverse-lookup 되어 deeper_abs 로 되돌아와야 한다. 이게 성립해야
    // 브라우저가 deeper 청크를 올바른 라우트로 요청 → 재귀 lazy 가 런타임에 실제로 동작.
    // (nested seed 경로가 절대경로 + Wyhash 정합임도 함께 증명.)
    {
        const lc = std.mem.indexOf(u8, built.bytes, "__zntc_load_chunk(\"") orelse return error.TestUnexpectedResult;
        const start = lc + "__zntc_load_chunk(\"".len;
        const end = std.mem.indexOfScalarPos(u8, built.bytes, start, '"') orelse return error.TestUnexpectedResult;
        const deeper_chunk_name = built.bytes[start..end];

        server.lazy_state.mutex.lock();
        const resolved = DevServer.resolveLazySeedPath(server.lazy_state.seed_paths, deeper_chunk_name);
        server.lazy_state.mutex.unlock();
        try testing.expectEqualStrings(deeper_abs, resolved orelse return error.TestUnexpectedResult);
    }
}

// PR-4-iii: 그래프 변경(동적 import 타겟 교체) → entry 재계산 시 seed 집합이 재산출되고
// PR-4-ii 로 누적됐던 stale nested seed 도 폐기되어야 한다. dev 서버는 /bundle.js GET 마다
// serveBundleLazy 가 fresh 빌드 + setSeedPaths(replace) 하므로 graph 변경은 이 경로로 정합
// (watch graph_changed→full-reload→재GET). **범위**: 이 테스트는 그 핵심 불변(빌드→
// setSeedPaths 가 seed 집합을 재산출·stale 폐기)을 dev-server 레벨에서 고정한다 — watch→
// full-reload→브라우저 재GET 전체 파이프라인의 e2e 는 아님(브라우저 준수는 별도).
// entry 의 동적 import 를 heavy→other 로 바꿔 재빌드하면 seed_paths={other} (heavy/누적 stale 제거).
test "LazyCompilation PR-4-iii: 그래프 변경 시 entry 재빌드가 seed 집합 재산출 + stale 누적 폐기" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "heavy.ts", .data = "export const h = 'H';" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "other.ts", .data = "export const o = 'O';" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "entry.ts", .data = "async function go(){ const m = await import('./heavy'); console.log(m.h); }\ngo();" });

    const entry_abs = try tmp.dir.realPathFileAlloc(testing.io, "entry.ts", testing.allocator);
    defer testing.allocator.free(entry_abs);
    const heavy_abs = try tmp.dir.realPathFileAlloc(testing.io, "heavy.ts", testing.allocator);
    defer testing.allocator.free(heavy_abs);
    const other_abs = try tmp.dir.realPathFileAlloc(testing.io, "other.ts", testing.allocator);
    defer testing.allocator.free(other_abs);

    var server = try DevServer.init(testing.allocator, testing.io, .{
        .root_dir = tmp_path,
        .entry_points = &.{entry_abs},
        .port = 0,
        .lazy_compilation = true,
    });
    defer server.deinit();
    server.shutdown();

    // serveBundleLazy 와 동일 옵션으로 entry 를 lazy 빌드해 seed 를 얻는 헬퍼.
    const buildSeeds = struct {
        fn run(srv: *DevServer, e: []const u8, st: *DevServer.LazyState, alloc: std.mem.Allocator, io: std.Io) !void {
            var bnd = Bundler.init(alloc, .{
                .entry_points = &.{e},
                .platform = .browser,
                .dev_mode = true,
                .root_dir = srv.root_path,
                .code_splitting = true,
                .lazy_compilation = true,
                .format = .iife,
            });
            defer bnd.deinit();
            var result = try bnd.bundle(io);
            defer result.deinit(alloc);
            st.mutex.lock();
            defer st.mutex.unlock();
            try st.setSeedPaths(alloc, result.lazy_seed_paths orelse &.{});
        }
    }.run;

    // 1) 초기 빌드: entry→import(heavy). + 누적 stale nested seed(other 를 흉내) 주입.
    try buildSeeds(&server, entry_abs, &server.lazy_state, testing.allocator, testing.io);
    server.lazy_state.mutex.lock();
    try server.lazy_state.addSeedPaths(testing.allocator, &.{"/stale/nested.ts"}); // PR-4-ii 누적 흉내
    server.lazy_state.mutex.unlock();
    {
        var has_heavy = false;
        var has_stale = false;
        for (server.lazy_state.seed_paths) |s| {
            if (std.mem.eql(u8, s, heavy_abs)) has_heavy = true;
            if (std.mem.eql(u8, s, "/stale/nested.ts")) has_stale = true;
        }
        try testing.expect(has_heavy and has_stale);
    }

    // 2) 그래프 변경: entry 의 동적 import 를 heavy→other 로 교체 후 재빌드(= 다음 /bundle.js GET).
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "entry.ts", .data = "async function go(){ const m = await import('./other'); console.log(m.o); }\ngo();" });
    try buildSeeds(&server, entry_abs, &server.lazy_state, testing.allocator, testing.io);

    // 3) seed 집합 재산출: other 만, heavy/누적 stale 둘 다 제거(setSeedPaths replace).
    var has_other = false;
    var has_heavy2 = false;
    var has_stale2 = false;
    for (server.lazy_state.seed_paths) |s| {
        if (std.mem.eql(u8, s, other_abs)) has_other = true;
        if (std.mem.eql(u8, s, heavy_abs)) has_heavy2 = true;
        if (std.mem.eql(u8, s, "/stale/nested.ts")) has_stale2 = true;
    }
    try testing.expect(has_other); // 새 동적 타겟 반영
    try testing.expect(!has_heavy2); // 옛 타겟 제거
    try testing.expect(!has_stale2); // 누적 stale nested 폐기
    try testing.expectEqual(@as(usize, 1), server.lazy_state.seed_paths.len); // 정확히 {other}
}

test "collectCssFiles: .css만 수집하고 .js는 제외" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // tmpDir 생성
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // .css 파일 2개 + .js 파일 1개 생성
    tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.css", .data = "" }) catch return error.TestUnexpectedResult;
    tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.css", .data = "" }) catch return error.TestUnexpectedResult;
    tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c.js", .data = "" }) catch return error.TestUnexpectedResult;

    var out: std.ArrayList([]const u8) = .empty;
    defer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }

    DevServer.collectCssFiles(allocator, std.testing.io, tmp.dir, "/root", &out);

    // .css 2개만 수집되어야 한다
    try testing.expectEqual(@as(usize, 2), out.items.len);

    // 수집된 경로에 .css만 있는지 확인
    for (out.items) |p| {
        try testing.expect(std.mem.endsWith(u8, p, ".css"));
    }
}

test "collectCssFiles: node_modules 내 .css 제외" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // 일반 .css
    tmp.dir.writeFile(std.testing.io, .{ .sub_path = "style.css", .data = "" }) catch return error.TestUnexpectedResult;

    // node_modules/ 하위 .css — 제외되어야 함
    tmp.dir.createDirPath(std.testing.io, "node_modules/pkg") catch return error.TestUnexpectedResult;
    tmp.dir.writeFile(std.testing.io, .{ .sub_path = "node_modules/pkg/lib.css", .data = "" }) catch return error.TestUnexpectedResult;

    var out: std.ArrayList([]const u8) = .empty;
    defer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }

    DevServer.collectCssFiles(allocator, std.testing.io, tmp.dir, "/root", &out);

    // node_modules 내 .css는 제외 → 1개만
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expect(std.mem.endsWith(u8, out.items[0], "style.css"));
}

test "collectCssFiles: 숨김 폴더(.git) 내 .css 제외" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.css", .data = "" }) catch return error.TestUnexpectedResult;

    // .git/ 하위 .css — 숨김 폴더이므로 제외되어야 함
    tmp.dir.createDirPath(std.testing.io, ".git/hooks") catch return error.TestUnexpectedResult;
    tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/hooks/style.css", .data = "" }) catch return error.TestUnexpectedResult;

    var out: std.ArrayList([]const u8) = .empty;
    defer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }

    DevServer.collectCssFiles(allocator, std.testing.io, tmp.dir, "/root", &out);

    // .git 내 .css는 제외 → 1개만
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expect(std.mem.endsWith(u8, out.items[0], "main.css"));
}

test "buildHmrUpdateFromModules: 모듈 0개 → null 반환" {
    const result = DevServer.buildHmrUpdateFromModules(
        std.testing.allocator,
        &.{},
    );
    try std.testing.expect(result == null);
}

test "buildHmrUpdateFromModules: 모듈 1개 → update JSON" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const modules = [_]BundleResult.ModuleDevCode{
        .{ .id = "src/app.ts", .code = "console.log(1)" },
    };

    const json = DevServer.buildHmrUpdateFromModules(allocator, &modules) orelse {
        return error.TestUnexpectedResult;
    };
    defer allocator.free(json);

    // "type":"update" 포함
    try testing.expect(std.mem.indexOf(u8, json, "\"type\":\"update\"") != null);
    // "modules":[ 포함
    try testing.expect(std.mem.indexOf(u8, json, "\"modules\":[") != null);
    // 모듈 id 포함
    try testing.expect(std.mem.indexOf(u8, json, "src/app.ts") != null);
    // 모듈 code 포함
    try testing.expect(std.mem.indexOf(u8, json, "console.log(1)") != null);
}

test "buildHmrUpdateFromModules: 모듈 2개 → 콤마로 구분된 배열" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const modules = [_]BundleResult.ModuleDevCode{
        .{ .id = "a.ts", .code = "code_a" },
        .{ .id = "b.ts", .code = "code_b" },
    };

    const json = DevServer.buildHmrUpdateFromModules(allocator, &modules) orelse {
        return error.TestUnexpectedResult;
    };
    defer allocator.free(json);

    // 두 모듈 모두 포함
    try testing.expect(std.mem.indexOf(u8, json, "a.ts") != null);
    try testing.expect(std.mem.indexOf(u8, json, "b.ts") != null);

    // },{  패턴 → 콤마로 구분된 배열 항목
    try testing.expect(std.mem.indexOf(u8, json, "},{") != null);

    // 전체 JSON이 올바르게 닫히는지 확인
    try testing.expect(std.mem.endsWith(u8, json, "]}"));
}

test "substituteOverlayPlaceholders: raw sentinel 들이 protocol 값으로 치환됨" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const result = try DevServer.substituteOverlayPlaceholders(allocator);
    defer allocator.free(result);

    // 모든 sentinel 토큰이 사라져야 함.
    try testing.expect(std.mem.indexOf(u8, result, "__ZNTC_HMR_WS_PATH__") == null);
    try testing.expect(std.mem.indexOf(u8, result, "__ZNTC_HMR_MSG_ERROR__") == null);
    try testing.expect(std.mem.indexOf(u8, result, "__ZNTC_HMR_MSG_CLEAR_ERROR__") == null);
    try testing.expect(std.mem.indexOf(u8, result, "__ZNTC_HMR_MSG_UPDATE_START__") == null);
    try testing.expect(std.mem.indexOf(u8, result, "__ZNTC_HMR_MSG_UPDATE_DONE__") == null);
    try testing.expect(std.mem.indexOf(u8, result, "__ZNTC_HMR_MSG_UPDATE__") == null);
    try testing.expect(std.mem.indexOf(u8, result, "__ZNTC_HMR_MSG_FULL_RELOAD__") == null);
    try testing.expect(std.mem.indexOf(u8, result, "__ZNTC_HMR_MSG_CSS_UPDATE__") == null);

    // 치환된 protocol 값들이 본문 어딘가에 string literal 로 박혀야 함
    // (const 선언 라인 또는 사용처). @zntc/server/protocol 과 동기.
    try testing.expect(std.mem.indexOf(u8, result, "\"/__hmr\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"error\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"clear-error\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"update-start\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"update-done\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"update\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"full-reload\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"css-update\"") != null);

    // 핵심 분기 (update / css-update / __zntc_apply_update) 보존.
    try testing.expect(std.mem.indexOf(u8, result, "__zntc_apply_update") != null);
    try testing.expect(std.mem.indexOf(u8, result, "new WebSocket(") != null);
}

test "DevServer.init: cert 만 set + key 없음 → error.TlsKeyMissing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    const result = DevServer.init(std.testing.allocator, std.testing.io, .{
        .root_dir = dir_path,
        .cert_path = "/some/cert.pem",
        // key_path = null
    });
    try std.testing.expectError(error.TlsKeyMissing, result);
}

test "DevServer.init: key 만 set + cert 없음 → error.TlsKeyMissing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    const result = DevServer.init(std.testing.allocator, std.testing.io, .{
        .root_dir = dir_path,
        .key_path = "/some/key.pem",
        // cert_path = null
    });
    try std.testing.expectError(error.TlsKeyMissing, result);
}

test "DevServer.init: 둘 다 set + 존재하지 않는 파일 → CertLoadFailed (TlsContext init fail propagate)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    const result = DevServer.init(std.testing.allocator, std.testing.io, .{
        .root_dir = dir_path,
        .cert_path = "/nonexistent/cert.pem",
        .key_path = "/nonexistent/key.pem",
    });
    // tls.Error.CertLoadFailed 가 그대로 propagate
    try std.testing.expectError(error.CertLoadFailed, result);
}

test "DevServer.init: cert/key 둘 다 null → plain HTTP (tls_ctx null)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var dev_server = try DevServer.init(std.testing.allocator, std.testing.io, .{
        .root_dir = dir_path,
    });
    defer dev_server.deinit();
    try std.testing.expect(dev_server.tls_ctx == null);
}
