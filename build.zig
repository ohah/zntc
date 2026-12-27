const std = @import("std");
const boringssl_build = @import("build/boringssl.zig");
const TranslateC = @import("translate_c").Translator;

/// 이 빌드의 commit 식별자(#4438 디스크 캐시 무효화 키 — src/build_id.zig 참조).
/// `git rev-parse HEAD`(clone depth 무관 — `describe` 와 달리 shallow clone 에서도 같은 commit =
/// 같은 값) + working tree dirty 여부. git 이 없거나 실패하면 "unknown"(tarball 빌드 등).
fn gitBuildId(b: *std.Build) []const u8 {
    // Git metadata and tracked working-tree status are configure-time inputs that
    // Zig cannot model as stable file dependencies across normal repos/worktrees.
    // Re-run build.zig so build_options.git_sha cannot remain stale in the config cache.
    b.graph.poisonCache();
    const sha = gitRun(b, &.{ "git", "rev-parse", "HEAD" }) orelse return "unknown";
    // dirty 면 "-dirty" 부착(변경 내용 자체는 구분 못 함 — build_id.zig 의 dirty 주의 참조).
    const dirty = gitRun(b, &.{ "git", "status", "--porcelain", "--untracked-files=no" });
    return if (dirty != null) b.fmt("{s}-dirty", .{sha}) else sha;
}

/// argv 를 실행해 trim 된 stdout 반환. 실패/비-제로 exit/빈 출력은 null.
fn gitRun(b: *std.Build, argv: []const []const u8) ?[]const u8 {
    return switch (b.runFallible(argv, .{ .stderr_behavior = .ignore })) {
        .success => |out| blk: {
            const trimmed = std.mem.trim(u8, out, " \t\r\n");
            break :blk if (trimmed.len > 0) trimmed else null;
        },
        .spawn_failed, .bad_exit_code, .crashed => null,
    };
}

// Although this function looks imperative, note that its job is to
// declaratively construct a build graph that will be executed by an external
// runner.
pub fn build(b: *std.Build) void {
    // Standard target options allows the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});

    // Standard optimization options allow the person running `zig build` to select
    // between debug, safe, fast, and small. Here we do not set a preferred mode.
    const optimize = b.standardOptimizeOption(.{});

    // `-Dkeep-debug=true` 로 fast/safe/small 빌드에서도 debug info 유지.
    // samply / Instruments / dtrace 같은 sampling profiler 가 함수명을 해석하려면
    // DWARF 가 필요하다. 기본은 false (최적화 빌드에서는 기본 strip).
    // docs/PERF_PROFILING.md 참고.
    const keep_debug = b.option(
        bool,
        "keep-debug",
        "Keep debug info in optimized builds (for samply/Instruments profiling). Default: false",
    ) orelse false;
    const strip_setting: ?bool = if (keep_debug) false else null;

    // `-Dwasm-optimize` 로 WASM 빌드의 최적화 모드를 덮어쓴다 (기본 small — 배포 사이즈
    // 우선). wasm 전용 버그 디버깅 시 debug/safe 로 빌드하기 위한 것으로, NAPI 의
    // `-Dnapi-optimize` 와 동일한 패리티. CLI/네이티브 빌드의 `-Doptimize` 와는 독립이다.
    const wasm_optimize = b.option(
        std.builtin.Optimize,
        "wasm-optimize",
        "WASM 모듈 최적화 모드 (기본: small, 디버깅 시 debug/safe)",
    ) orelse .small;

    // `-Denable-lto=true` 로 WASM 배포 아티팩트에 LTO(full)를 켠다 (기본 off). 컴파일 시간이
    // 늘지만 코드 사이즈가 줄 수 있어 배포 빌드에서 opt-in 한다. 일반 빌드엔 영향이 없다.
    const enable_lto = b.option(
        bool,
        "enable-lto",
        "WASM 배포 빌드에 LTO(full) 적용 (기본: false, 사이즈↓·빌드시간↑)",
    ) orelse false;
    const wasm_lto: ?std.zig.LtoMode = if (enable_lto) .full else null;

    // This creates a "module", which represents a collection of source files alongside
    // some compilation options, such as optimization mode and linked system libraries.
    // Every executable or library we compile will be based on one or more modules.
    const lib_mod = b.createModule(.{
        // `root_source_file` is the Zig "entry point" of the module. If a module
        // only contains e.g. external object files, you can make this `null`.
        // In this case the main source file is merely a path, however, in more
        // complicated build scripts, this could be a generated file.
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_setting,
    });

    // #4438 디스크 캐시 무효화 키: 이 빌드의 git 식별자를 build_options 로 노출(src/build_id.zig
    // 가 읽음). build_id 가 bundler(non-test 경로)에서 쓰이므로 root.zig 를 root 로 하는 모든
    // 모듈에 추가한다 — lib_mod(여기) + wasm_lib_mod / wasm_bundler_lib_mod / napi_lib_mod(아래).
    const build_opts = b.addOptions();
    build_opts.addOption([]const u8, "git_sha", gitBuildId(b));
    lib_mod.addOptions("build_options", build_opts);

    // We will also create a module for our other entry point, 'main.zig'.
    const exe_mod = b.createModule(.{
        // `root_source_file` is the Zig "entry point" of the module. If a module
        // only contains e.g. external object files, you can make this `null`.
        // In this case the main source file is merely a path, however, in more
        // complicated build scripts, this could be a generated file.
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_setting,
    });

    // Modules can depend on one another using the `std.Build.Module.addImport` function.
    // This is what allows Zig source code to use `@import("foo")` where 'foo' is not a
    // file path. In this case, we set up `exe_mod` to import `lib_mod`.
    exe_mod.addImport("zntc_lib", lib_mod);

    // 단독 실행 파일도 npm 패키지와 같은 버전을 표시한다.
    const core_package = std.json.parseFromSliceLeaky(
        struct { version: []const u8 },
        b.allocator,
        @embedFile("packages/core/package.json"),
        .{ .ignore_unknown_fields = true },
    ) catch @panic("cannot read version from packages/core/package.json");
    const cli_opts = b.addOptions();
    cli_opts.addOption([]const u8, "version", core_package.version);
    exe_mod.addOptions("cli_build_options", cli_opts);

    // Now, we will create a static library based on the module we created above.
    // This creates a `std.Build.Step.Compile`, which is the build step responsible
    // for actually invoking the compiler.
    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "zntc",
        .root_module = lib_mod,
    });

    // This declares intent for the library to be installed into the standard
    // location when the user invokes the "install" step (the default step when
    // running `zig build`).
    b.installArtifact(lib);

    // This creates another `std.Build.Step.Compile`, but this one builds an executable
    // rather than a static library.
    const exe = b.addExecutable(.{
        .name = "zntc",
        .root_module = exe_mod,
    });
    // C inputs, include paths, and system library settings belong to the root module.
    exe_mod.link_libc = true;

    // mimalloc: 고성능 메모리 할당자 (vendor/mimalloc, static.c 단일 컴파일).
    // CI #3795 — MSVC ARM64 target 에서 mimalloc atomic.h 가 C 로 컴파일되면 `__ldar64` /
    // `__stlr64` 같은 ARM64 MSVC intrinsic 호출 → Zig libc 헤더에 미선언 → 빌드 fail.
    // mimalloc 권장대로 (`atomic.h:161`) MSVC target 은 C++ 컴파일 — `__cplusplus` 분기가
    // std::atomic 사용해 intrinsic 회피. shim 파일이 `extern "C" { #include static.c }` 로
    // mimalloc unity build 를 C++ 컴파일러로 처리.
    exe_mod.addCSourceFile(.{
        .file = b.path("vendor/mimalloc-shim.cpp"),
        .flags = &.{
            "-DMI_SKIP_COLLECT_ON_EXIT=1",
            "-DMI_OVERRIDE=0",
            "-DNDEBUG",
            "-Wno-date-time", // __DATE__/__TIME__ 경고 억제
        },
    });
    exe_mod.addIncludePath(b.path("vendor/mimalloc/include"));
    exe_mod.addIncludePath(b.path("vendor")); // shim 의 "mimalloc/src/static.c" include path

    // macOS 를 -Dtarget 으로 cross 빌드하면 zig 가 SDK 의 usr/include 를 자동 포함하지
    // 않아 mimalloc(prim.c)의 <CommonCrypto/CommonCryptoError.h> 를 못 찾는다.
    // SDKROOT(CI: xcrun --show-sdk-path) 의 usr/include 를 보강. native 빌드(SDKROOT 미설정)
    // 는 zig 가 SDK 를 자동 탐지하므로 이 분기를 타지 않는다.
    if (target.result.os.tag == .macos) {
        if (b.graph.environ_map.get("SDKROOT")) |sdk| {
            exe_mod.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sdk}) });
        }
    }

    // BoringSSL: 정적 lib (vendor/boringssl, asm 제외 OPENSSL_NO_ASM=1).
    // dev server TLS 의 토대 — handshake/cert/SSL_CTX 등은 후속 PR (#2538 4-2).
    // lib 1개 build + caller 별 linkLibrary — exe / lib_unit_tests / exe_unit_tests 가
    // 같은 .a 를 공유 (중복 컴파일 회피).
    const boringssl_lib = boringssl_build.build(b, target, optimize) catch |err| {
        std.debug.panic(
            "boringssl.build failed ({}): vendor/boringssl/gen/sources.json 형식 변경 또는 OOM 의심",
            .{err},
        );
    };
    boringssl_build.attach(exe, boringssl_lib, b);

    // This declares intent for the executable to be installed into the
    // standard location when the user invokes the "install" step (the default
    // step when running `zig build`).
    b.installArtifact(exe);

    // This *creates* a Run step in the build graph, to be executed when another
    // step is evaluated that depends on it. The next line below will establish
    // such a dependency.
    const run_cmd = b.addRunArtifact(exe);

    // By making the run step depend on the install step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    // This is not necessary, however, if the application depends on other installed
    // files, this ensures they will be present and in the expected location.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    run_cmd.addPassthruArgs();

    // This creates a build step. It will be visible in the `zig build --help` menu,
    // and can be selected like this: `zig build run`
    // This will evaluate the `run` step rather than the default, which is "install".
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    // 테스트 필터: `zig build test -Dtest-filter="Arena"` 처럼 특정 테스트만 실행 가능
    const test_filter_opt = b.option([]const u8, "test-filter", "Filter tests by name substring");
    const test_filters: []const []const u8 = if (test_filter_opt) |f| &.{f} else &.{};

    const lib_unit_tests = b.addTest(.{
        .root_module = lib_mod,
        .filters = test_filters,
    });
    boringssl_build.attach(lib_unit_tests, boringssl_lib, b);

    const run_lib_unit_tests = b.addRunArtifact(lib_unit_tests);

    const exe_unit_tests = b.addTest(.{
        .root_module = exe_mod,
        .filters = test_filters,
    });
    boringssl_build.attach(exe_unit_tests, boringssl_lib, b);

    const run_exe_unit_tests = b.addRunArtifact(exe_unit_tests);

    // lib/exe 테스트 바이너리를 직렬 실행. 둘을 병렬로 돌리면 CI runner 자원 경합 +
    // `.zig-cache/tmp` 임시파일 race 로 무관 테스트가 seed-랜덤하게 spurious fail 한다
    // (예: profile.snapshotToJson, parser.ast_walk_test). exe 가 lib 완료 후 돌게 해
    // 한 번에 한 테스트 프로세스만 실행되도록 강제한다.
    run_exe_unit_tests.step.dependOn(&run_lib_unit_tests.step);

    // Similar to creating the run step earlier, this exposes a `test` step to
    // the `zig build --help` menu, providing a way for the user to request
    // running the unit tests.
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_unit_tests.step);
    test_step.dependOn(&run_exe_unit_tests.step);

    // 직접 실행용 test binary install. `zig build test`(addRunArtifact)는 zig 0.16 의 `--listen=-`
    // IPC 모드라, async test runner 가 한 test 의 pass-path stderr(bench 의 std.debug.print /
    // prod 경로의 std.log.warn 등)를 인접 test 의 실패 출력으로 오보고한다 — 직접 binary 실행은
    // sequential 사람모드라 IPC 가 없어 오보고가 없다(`./test` 는 항상 전체 pass). CI 는
    // `zig build test-bin` 으로 빌드 후 zig-out/bin 의 binary 를 직접 실행해 이 오보고를 원천 차단한다.
    const install_lib_test = b.addInstallArtifact(lib_unit_tests, .{ .dest_sub_path = "lib-unit-test" });
    const install_exe_test = b.addInstallArtifact(exe_unit_tests, .{ .dest_sub_path = "exe-unit-test" });
    const test_bin_step = b.step("test-bin", "Build test binaries for direct (non-IPC) execution");
    test_bin_step.dependOn(&install_lib_test.step);
    test_bin_step.dependOn(&install_exe_test.step);

    // ─── WASM 빌드 ───
    // `zig build wasm` — wasm32-wasi 타겟으로 트랜스파일 전용 WASM 모듈을 빌드한다.
    // packages/wasm/src/wasm_entry.zig가 진입점이며, transpile 함수만 export한다.
    {
        const wasm_target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = .wasi,
        });

        const wasm_lib_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = wasm_target,
            .optimize = wasm_optimize,
        });
        wasm_lib_mod.addOptions("build_options", build_opts); // #4438 build_id (bundler non-test 경로)

        const wasm_mod = b.createModule(.{
            .root_source_file = b.path("packages/wasm/src/wasm_entry.zig"),
            .target = wasm_target,
            .optimize = wasm_optimize,
        });
        wasm_mod.addImport("zntc_lib", wasm_lib_mod);

        const wasm_exe = b.addExecutable(.{
            .name = "zntc",
            .root_module = wasm_mod,
        });
        // export fn 심볼을 동적 심볼 테이블에 노출
        wasm_exe.rdynamic = true;
        // 라이브러리 모드: 엔트리포인트 없이 export 함수만 노출
        wasm_exe.entry = .disabled;
        wasm_exe.lto = wasm_lto; // -Denable-lto (기본 null = off)

        const wasm_install = b.addInstallArtifact(wasm_exe, .{});
        const wasm_step = b.step("wasm", "Build WASM module (wasm32-wasi)");
        wasm_step.dependOn(&wasm_install.step);
    }

    // ─── WASM bundler 빌드 (#1885 Phase 2) ───
    // `zig build wasm-bundler` — wasm32-wasi 타겟. 별도 binary 로 transpile
    // (wasm_entry.zig) 와 분리.
    //
    // 0.16: **single-threaded** 로 전환. Zig 0.16 std 는 멀티스레드 wasm
    // (wasm32-wasi-threads) 에서 `WasmAllocator`=`@compileError("unimplemented")`
    // (single_threaded 만 지원) + `std.Io.Threaded` 의 wasm i64/u64 버그로
    // allocator·io 모두 불가. 따라서 +threads/shared-memory 를 제거하고
    // single-threaded(BrkAllocator + inline io)로 빌드. 번들러 내부 병렬(Io.Group)은
    // async_limit=.nothing 으로 inline 실행(직렬, determinism 유지). std 가
    // wasm-threads 를 지원하면 재도입 가능.
    {
        const wasm_bundler_target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = .wasi,
            .abi = .musl,
            .cpu_features_add = std.Target.wasm.featureSet(&.{ .bulk_memory, .mutable_globals }),
        });

        const wasm_bundler_lib_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = wasm_bundler_target,
            .optimize = wasm_optimize,
            .single_threaded = true,
        });
        wasm_bundler_lib_mod.addOptions("build_options", build_opts); // #4438 build_id

        const wasm_bundler_mod = b.createModule(.{
            .root_source_file = b.path("packages/wasm/src/wasm_bundler_entry.zig"),
            .target = wasm_bundler_target,
            .optimize = wasm_optimize,
            .single_threaded = true,
        });
        wasm_bundler_mod.addImport("zntc_lib", wasm_bundler_lib_mod);

        const wasm_bundler_exe = b.addExecutable(.{
            .name = "zntc-bundler",
            .root_module = wasm_bundler_mod,
        });
        wasm_bundler_exe.rdynamic = true;
        wasm_bundler_exe.entry = .disabled;
        wasm_bundler_exe.lto = wasm_lto; // -Denable-lto (기본 null = off)
        // 0.16: single-threaded → std.heap.wasm_allocator(BrkAllocator) 사용 가능
        // (멀티스레드 c_allocator 우회 불필요). shared_memory 제거.
        wasm_bundler_mod.link_libc = true;
        wasm_bundler_exe.import_memory = true;
        wasm_bundler_exe.max_memory = 4 * 1024 * 1024 * 1024; // 4 GiB

        const wasm_bundler_install = b.addInstallArtifact(wasm_bundler_exe, .{});
        const wasm_bundler_step = b.step("wasm-bundler", "Build WASM bundler module (wasm32-wasi, single-threaded)");
        wasm_bundler_step.dependOn(&wasm_bundler_install.step);
    }

    // ─── NAPI 네이티브 모듈 빌드 ───
    // `zig build napi` — .node 파일(공유 라이브러리)을 빌드한다.
    // Node.js/Bun/Deno에서 require()로 로드하여 in-process 트랜스파일을 수행한다.
    //
    // 기본 최적화: fast (프로덕션 배포). 디버깅 시 `-Dnapi-optimize=debug`
    // 또는 `-Dnapi-optimize=safe` 로 덮어써 stack trace + safety 활성.
    {
        const napi_optimize = b.option(
            std.builtin.Optimize,
            "napi-optimize",
            "NAPI .node 최적화 모드 (기본: fast, 디버깅 시 debug/safe)",
        ) orelse .fast;

        const translate_c = b.dependency("translate_c", .{});
        const napi_header = b.addWriteFiles().add("napi_wrapper.h",
            \\#define NAPI_VERSION 8
            \\#include <node_api.h>
            \\
        );
        const napi_c = TranslateC.init(translate_c, .{
            .name = "napi",
            .c_source_file = napi_header,
            .target = target,
            .optimize = napi_optimize,
        });
        napi_c.addIncludePath(b.path("vendor/node-api-headers"));

        const napi_lib_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = napi_optimize,
        });
        napi_lib_mod.addOptions("build_options", build_opts); // #4438 build_id

        const napi_mod = b.createModule(.{
            .root_source_file = b.path("packages/core/src/napi_entry.zig"),
            .target = target,
            .optimize = napi_optimize,
        });
        napi_mod.addImport("zntc_lib", napi_lib_mod);
        napi_mod.addImport("napi_c", napi_c.mod);

        const napi_lib = b.addLibrary(.{
            .linkage = .dynamic,
            .name = "zntc-napi",
            .root_module = napi_mod,
        });
        napi_mod.link_libc = true;
        // Node.js NAPI 심볼은 런타임에 제공되므로 undefined 허용
        // (ELF/Mach-O는 이것만으로 충분하지만, Windows PE/COFF는 빌드 타임에
        //  import library가 필요해서 아래에서 별도 처리한다.)
        napi_lib.linker_allow_shlib_undefined = true;

        // BoringSSL static link — `src/root.zig` 가 `server/mod.zig` 를 export 하고
        // 그 안에서 `boringssl`/`tls` 를 re-export 하므로 napi target 도 BoringSSL
        // symbol 을 reference 한다. attach 안 하면 `linker_allow_shlib_undefined=true`
        // 가 link 단계는 통과시키지만 dlopen 시 `SSL_CTX_free` 등 undefined symbol 로
        // require('./zig-out/lib/zntc.node') 가 fail (regression: server/boringssl.zig
        // 추가 후 napi target attach 누락).
        boringssl_build.attach(napi_lib, boringssl_lib, b);

        // ─── Windows: NAPI import library 생성 ───
        // Windows 링커(lld-link)는 undefined 심볼을 허용하지 않으므로,
        // node-api-headers가 제공하는 .def 파일로부터 `zig dlltool`을 이용해
        // import library를 만든 뒤 napi_lib에 링크한다.
        // (.def 파일이 `NAME NODE.EXE`를 포함하므로 실제 심볼은 런타임에 Node/Bun이 제공.)
        if (target.result.os.tag == .windows) {
            const machine = switch (target.result.cpu.arch) {
                .x86_64 => "i386:x86-64",
                .x86 => "i386",
                .aarch64 => "arm64",
                .arm => "arm",
                else => @panic("unsupported Windows arch for NAPI import lib"),
            };

            for ([_][]const u8{ "js_native_api", "node_api" }) |stem| {
                const def_path = b.fmt("vendor/node-api-headers/def/{s}.def", .{stem});
                const lib_name = b.fmt("{s}.lib", .{stem});
                const dlltool = b.addSystemCommand(&.{ "zig", "dlltool", "-m", machine, "-d" });
                dlltool.addFileArg(b.path(def_path));
                dlltool.addArg("-l");
                napi_mod.addObjectFile(dlltool.addOutputFileArg(lib_name));
            }
        }

        const napi_install = b.addInstallArtifact(napi_lib, .{
            .dest_sub_path = "zntc.node",
            // windows 가 dll 을 `bin/` 에 두는 zig default 를 override — 모든 OS
            // 에서 `zig-out/lib/zntc.node` 로 통일. 컨슈머 (CI cp / findAddon())
            // 가 단일 경로만 보면 됨.
            .dest_dir = .{ .override = .lib },
        });
        const napi_step = b.step("napi", "Build NAPI native module (.node)");
        napi_step.dependOn(&napi_install.step);
    }

    // ─── NAPI callback bench (#1891 PoC) ───
    // `zig build bench-callback` — 격리 마이크로 벤치 .node 빌드.
    // ZNTC 본체와 무관, throw-away. 결과 측정 종료 후 step/디렉토리 제거 가능.
    {
        const bench_mod_napi = b.createModule(.{
            .root_source_file = b.path("tools/napi-callback-bench/src/bench.zig"),
            .target = target,
            .optimize = .fast,
        });
        const translate_c = b.dependency("translate_c", .{});
        const bench_header = b.addWriteFiles().add("napi_bench_wrapper.h",
            \\#include <node_api.h>
            \\
        );
        const bench_c = TranslateC.init(translate_c, .{
            .name = "napi_bench",
            .c_source_file = bench_header,
            .target = target,
            .optimize = .fast,
        });
        bench_c.addIncludePath(b.path("vendor/node-api-headers"));
        bench_mod_napi.addImport("napi_c", bench_c.mod);

        const bench_lib = b.addLibrary(.{
            .linkage = .dynamic,
            .name = "bench-callback",
            .root_module = bench_mod_napi,
        });
        bench_mod_napi.link_libc = true;
        bench_lib.linker_allow_shlib_undefined = true;

        const bench_install = b.addInstallArtifact(bench_lib, .{
            .dest_sub_path = "bench-callback.node",
        });
        const bench_step = b.step("bench-callback", "Build NAPI callback hot-path bench (#1891)");
        bench_step.dependOn(&bench_install.step);
    }

    // Test262 러너 테스트 (유닛 테스트)
    // lib_mod에 이미 test262가 포함되어 있으므로 같은 모듈로 테스트.
    const test262_step = b.step("test262", "Run Test262 runner unit tests");
    test262_step.dependOn(&run_lib_unit_tests.step);

    // Test262 실제 실행 (파서 통과율 측정)
    // `zig build test262-run` — 전체 카테고리
    // `zig build test262-run -- expressions` — 특정 카테고리만
    const test262_run_mod = b.createModule(.{
        .root_source_file = b.path("src/test262/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    // runner.zig가 lexer/parser를 상대 경로로 import하므로 lib_mod를 추가
    test262_run_mod.addImport("zntc_lib", lib_mod);
    const test262_exe = b.addExecutable(.{
        .name = "test262-runner",
        .root_module = test262_run_mod,
    });
    const test262_run_cmd = b.addRunArtifact(test262_exe);
    test262_run_cmd.addPassthruArgs();
    const test262_run_step = b.step("test262-run", "Run Test262 parser tests (pass rate)");
    test262_run_step.dependOn(&test262_run_cmd.step);

    // JSON Schema 생성기 — tools/emit_schema.zig가 TranspileOptionsDto를 comptime
    // reflection으로 읽어 schemas/transpile-options.schema.json 을 생성.
    // 실행: `zig build schema`. src/transpile/options.zig DTO 나 src/cli/config_flags.zig 수정 후 반드시 재실행할 것.
    const schema_mod = b.createModule(.{
        .root_source_file = b.path("tools/emit_schema.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    });
    schema_mod.addImport("zntc_lib", lib_mod);
    const config_flags_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/config_flags.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    });
    config_flags_mod.addImport("zntc_lib", lib_mod);
    schema_mod.addImport("config_flags", config_flags_mod);
    const schema_exe = b.addExecutable(.{
        .name = "emit_schema",
        .root_module = schema_mod,
    });
    const schema_run = b.addRunArtifact(schema_exe);
    schema_run.addArg("documents/public/schemas/transpile-options.schema.json");
    const schema_step = b.step("schema", "Generate JSON schema for TranspileOptions");
    schema_step.dependOn(&schema_run.step);
}
