//! ZNTC tsconfig.json Reader
//!
//! tsconfig.json 파일을 파싱하여 ZNTC가 사용하는 컴파일러 옵션을 추출한다.
//! - JSONC (주석 포함 JSON) 지원: 파싱 전에 주석을 제거
//! - "extends" 필드를 통한 설정 상속 지원
//! - 누락된 필드는 기본값 사용
//!
//! 참고:
//! - TypeScript 공식 tsconfig 스펙: https://www.typescriptlang.org/tsconfig
//! - std.json.parseFromSlice: Zig 0.14 JSON 파싱 API

const std = @import("std");
const builtin = @import("builtin");
const SpinLock = @import("util/spin_lock.zig").SpinLock;
const module_specifier = @import("module_specifier.zig");
const package_json = @import("bundler/domain/dependency/package_json.zig");

/// tsconfig.json에서 파싱한 컴파일러 옵션을 담는 구조체.
///
/// 모든 필드는 옵셔널이거나 기본값이 있다.
/// CLI 옵션이 tsconfig 옵션보다 우선한다.
pub const TsConfig = struct {
    /// "target": 출력 JavaScript 버전 (예: "es5", "es2015", "esnext")
    target: ?[]const u8 = null,
    /// "module": 모듈 시스템 (예: "commonjs", "es2015", "esnext")
    module: ?[]const u8 = null,
    /// "jsx": JSX 처리 모드 (예: "react", "react-jsx", "preserve")
    jsx: ?[]const u8 = null,
    /// "jsxFactory": JSX 팩토리 함수 (기본: "React.createElement")
    jsx_factory: []const u8 = "React.createElement",
    /// "jsxFragmentFactory": JSX Fragment 팩토리 (기본: "React.Fragment")
    jsx_fragment_factory: []const u8 = "React.Fragment",
    /// "jsxImportSource": automatic 모드 import source (기본: "react")
    jsx_import_source: []const u8 = "react",
    /// "outDir": 출력 디렉토리 경로
    out_dir: ?[]const u8 = null,
    /// "rootDir": 소스 루트 디렉토리 경로
    root_dir: ?[]const u8 = null,
    /// "sourceMap": 소스맵 생성 여부
    source_map: bool = false,
    /// "declaration": .d.ts 선언 파일 생성 여부
    declaration: bool = false,
    /// "strict": strict 모드 활성화 여부
    strict: bool = false,
    /// "experimentalDecorators": 레거시 데코레이터 지원 여부
    experimental_decorators: bool = false,
    /// "emitDecoratorMetadata": 데코레이터 메타데이터 emit 여부
    emit_decorator_metadata: bool = false,
    /// "useDefineForClassFields": class field를 define(ES 표준) 또는 assign(legacy) semantics로 처리.
    /// null = 설정 안 됨 (기본값은 target에 따라 결정: ES2022+ → true, 이전 → false).
    /// ZNTC에서는 명시적으로 false로 설정한 경우에만 assign semantics 적용.
    use_define_for_class_fields: ?bool = null,
    /// "verbatimModuleSyntax" (TS 5.0+): true면 값 import를 elide하지 않는다.
    /// esbuild/vite/swc(isolatedModules) 의 표준 동작과 동일.
    verbatim_module_syntax: bool = false,
    /// "esModuleInterop". TypeScript 6 부터 기본값이 true 다. false 면 단일 파일의 CommonJS 출력이
    /// default import 를 `require()` 결과의 `default` 로만 읽는다.
    es_module_interop: bool = true,

    /// "baseUrl": paths 해석의 기준 경로 (tsconfig.json 위치 기준 상대, 물려받은 값은 절대 경로).
    /// null 이면 tsconfig 디렉토리 자체가 기본.
    base_url: ?[]const u8 = null,
    /// Folder of the base config that declared `paths`, null for the config itself.
    /// Inherited entries stay relative to their own file unless baseUrl is set.
    paths_base: ?[]const u8 = null,

    /// "paths": `{ "@/*": ["./src/*", "./vendor/*"], "@utils": ["./utils/index.ts"] }` 매핑.
    /// TS 공식 스펙:
    /// - key 는 한 개의 `*` 를 위치 자유롭게 가질 수 있다 (prefix/middle/suffix 모두).
    /// - value 배열의 각 후보는 key 와 동일한 `*` 유무를 가져야 함 (비대칭은 ts(5063) 에러).
    /// - 다중 후보는 선언 순서대로 시도하여 첫 resolvable 파일을 사용.
    paths: []const PathEntry = &.{},

    /// allocator로 할당된 문자열들을 해제하기 위한 참조.
    /// load()에서 내부적으로 사용하며, deinit() 시 해제된다.
    _allocator: ?std.mem.Allocator = null,
    /// Files consulted by the loader, including missing extends targets.
    input_paths: std.ArrayList([]const u8) = .empty,
    /// Settings that could not be applied. Strings belong to `_allocated_strings`.
    warnings: std.ArrayList(Warning) = .empty,
    /// 할당된 문자열 목록. deinit() 시 모두 free된다.
    _allocated_strings: ?std.ArrayList([]const u8) = null,

    pub const Warning = struct { file: []const u8, message: []const u8 };

    /// `paths` 1 항목. key 는 `*` 기준으로 prefix/suffix 로 분리, targets 는 후보 목록.
    /// `has_wildcard = false` 이면 exact-match (key_prefix = 전체 key, key_suffix 빈 문자열).
    pub const PathEntry = struct {
        key_prefix: []const u8,
        key_suffix: []const u8,
        has_wildcard: bool,
        targets: []const Target,

        /// value 배열의 한 항목. key 가 wildcard 면 target 도 대응하는 `*` 에서 분리됨.
        pub const Target = struct {
            prefix: []const u8,
            suffix: []const u8,
        };
    };

    /// paths 슬라이스 + 각 entry.targets 컨테이너를 해제한다. 내부 문자열(key/target)은
    /// `_allocated_strings` 가 소유하므로 여기서 만지지 않는다. deinit 과 paths overwrite(base 의
    /// paths 를 child paths 로 덮어쓸 때) 양쪽이 공유 — 컨테이너 leak 방지.
    fn freePathsContainers(allocator: std.mem.Allocator, paths: []const PathEntry) void {
        for (paths) |p| if (p.targets.len > 0) allocator.free(p.targets);
        if (paths.len > 0) allocator.free(paths);
    }

    /// TsConfig가 소유한 동적 메모리를 해제한다.
    /// load()로 생성한 TsConfig는 반드시 deinit()을 호출해야 한다.
    pub fn deinit(self: *TsConfig) void {
        if (self._allocator) |allocator| {
            if (self._allocated_strings) |*list| {
                for (list.items) |s| {
                    allocator.free(s);
                }
                list.deinit(allocator);
            }
            for (self.input_paths.items) |name| allocator.free(name);
            self.input_paths.deinit(allocator);
            self.input_paths = .empty;
            self.warnings.deinit(allocator);
            self.warnings = .empty;
            freePathsContainers(allocator, self.paths);
        }
        self.paths = &.{};
        self._allocated_strings = null;
        self._allocator = null;
    }

    /// 주어진 디렉토리에서 tsconfig.json을 찾아 파싱한다.
    ///
    /// 동작:
    /// 1. dir_path/tsconfig.json 파일을 읽는다.
    /// 2. JSONC 주석을 제거한다.
    /// 3. "extends" 필드가 있으면 base config를 먼저 적용하고 그 위에 덮어쓴다.
    /// 4. compilerOptions에서 ZNTC가 사용하는 필드를 추출한다.
    ///
    /// tsconfig.json이 없으면 기본값 TsConfig를 반환한다 (에러 아님).
    /// 파일 내용이 유효하지 않은 JSON이면 에러를 반환한다.
    pub fn load(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) !TsConfig {
        return loadRoot(allocator, io, dir_path, "tsconfig.json", false);
    }

    /// 파일 경로 또는 디렉토리 경로에서 tsconfig를 로드한다.
    /// 경로 끝이 `.json`이면 파일로 취급, 아니면 디렉토리로 취급해 그 안의 `tsconfig.json`을 읽는다.
    /// NAPI/빌드 API 에서 사용자가 "./tsconfig.json" 또는 "./project-dir" 어느 쪽을 줘도 동작.
    pub fn loadFromPath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !TsConfig {
        return loadPath(allocator, io, path, false);
    }

    /// An ambient config error falls back to defaults with a warning, but every
    /// file opened before the error remains an input for output collision checks.
    pub fn loadForBuild(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !TsConfig {
        return loadPath(allocator, io, path, true);
    }

    fn loadPath(allocator: std.mem.Allocator, io: std.Io, path: []const u8, tolerant: bool) !TsConfig {
        if (std.mem.endsWith(u8, path, ".json")) {
            const dir = std.fs.path.dirname(path) orelse ".";
            const file = std.fs.path.basename(path);
            return loadRoot(allocator, io, dir, file, tolerant);
        }
        return loadRoot(allocator, io, path, "tsconfig.json", tolerant);
    }

    fn loadRoot(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, file: []const u8, tolerant: bool) !TsConfig {
        var config = TsConfig{ ._allocator = allocator, ._allocated_strings = .empty };
        errdefer config.deinit();
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const root = if (std.fs.path.isAbsolute(dir))
            try std.fs.path.resolve(a, &.{dir})
        else
            try std.fs.path.resolve(a, &.{ try std.process.currentPathAlloc(io, a), dir });
        var loader = Loader{ .allocator = allocator, .scratch = a, .io = io, .config = &config, .root = root };
        const path = try std.fs.path.join(a, &.{ root, file });
        try loader.track(path);
        loader.apply(path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => {
                if (!tolerant or err == error.OutOfMemory) return err;
                try loader.warn(path, "Cannot read this config, so none of its settings apply ({s})", .{Loader.reason(err)});
            },
        };
        return config;
    }

    /// A single-file transform loads the same config per file. Suppress
    /// repeats while their hashes remain in the process-wide cache.
    pub fn printWarnings(self: *const TsConfig) void {
        const State = struct {
            var printed: PrintedWarnings = .{};
        };
        for (self.warnings.items) |w| {
            const hash = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, w.file), w.message);
            if (!State.printed.claim(hash)) continue;
            warnToStderr("zntc: warning: {s}: {s}\n", .{ w.file, w.message });
        }
    }

    /// `start_dir` 에서 시작해 상위 디렉토리로 올라가며 첫 `tsconfig.json` 을 찾는다.
    /// 찾으면 해당 디렉토리를 `allocator.dupe` 로 반환 (caller 가 free). 없으면 null.
    /// esbuild/vite 등 zero-config 번들러의 기본 탐색 동작. fs 루트(`/`) 까지 올라가고 종료.
    pub fn findTsconfigUpward(allocator: std.mem.Allocator, io: std.Io, start_dir: []const u8) !?[]const u8 {
        return findTsconfigTracking(allocator, io, start_dir, null);
    }

    /// A watch session also needs every nearer path tried before a match.
    /// Appended names belong to the caller, just like the returned directory.
    pub fn findTsconfigTracking(allocator: std.mem.Allocator, io: std.Io, start_dir: []const u8, missing: ?*std.ArrayList([]const u8)) !?[]const u8 {
        const cwd = std.Io.Dir.cwd();
        // The folders above the working directory are only reached from an absolute path.
        const current = if (std.fs.path.isAbsolute(start_dir))
            try std.fs.path.resolve(allocator, &.{start_dir})
        else blk: {
            const base_dir = try std.process.currentPathAlloc(io, allocator);
            defer allocator.free(base_dir);
            break :blk try std.fs.path.resolve(allocator, &.{ base_dir, start_dir });
        };
        defer allocator.free(current);
        var dir: []const u8 = current;

        while (true) {
            const candidate = try std.fs.path.join(allocator, &.{ dir, "tsconfig.json" });
            defer allocator.free(candidate);
            if (cwd.access(io, candidate, .{})) |_| {
                return try allocator.dupe(u8, dir);
            } else |_| {}
            if (missing) |list| {
                try list.ensureUnusedCapacity(allocator, 1);
                list.appendAssumeCapacity(try allocator.dupe(u8, candidate));
            }
            const parent = std.fs.path.dirname(dir) orelse return null;
            if (std.mem.eql(u8, parent, dir)) return null;
            dir = parent;
        }
    }

    /// `entry_path` (file or dir) 의 dirname 부터 위로 올라가며 첫 `tsconfig.json` 을 찾는다.
    /// `findTsconfigUpward` 의 entry-path 친화 wrapper — `dirname(entry_path) orelse "."`
    /// 정규화 + 실패 시 silent null. 디렉토리 부분이 없는 bare filename 이면 cwd 부터 탐색.
    /// 결과는 directory string (caller 가 `allocator.free`). NAPI / transpile 진입점 공유.
    pub fn autodiscoverFromEntry(allocator: std.mem.Allocator, io: std.Io, entry_path: []const u8) ?[]const u8 {
        const dir = std.fs.path.dirname(entry_path) orelse ".";
        return findTsconfigUpward(allocator, io, dir) catch null;
    }

    /// Reads a config and everything it extends into one `TsConfig`, the way
    /// TypeScript orders them: bases first, a later one over an earlier one,
    /// the file's own options last.
    const Loader = struct {
        allocator: std.mem.Allocator,
        /// Everything that is only needed while loading.
        scratch: std.mem.Allocator,
        io: std.Io,
        config: *TsConfig,
        /// Folder of the config that was asked for, the value of ${configDir}.
        root: []const u8,
        /// Files whose bases are being read, outermost first.
        open: std.ArrayList([]const u8) = .empty,

        const LoadError = std.mem.Allocator.Error || std.Io.Dir.ReadFileAllocError || error{TsConfigParseError};

        fn apply(self: *Loader, path: []const u8) LoadError!void {
            const source = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.scratch, .limited(10 * 1024 * 1024));
            const text = try stripJsonComments(self.scratch, source);
            const root = std.json.parseFromSliceLeaky(std.json.Value, self.scratch, text, .{}) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.TsConfigParseError;
            if (root != .object) return error.TsConfigParseError;

            if (root.object.get("extends")) |extends| {
                try self.open.append(self.scratch, path);
                defer _ = self.open.pop();
                switch (extends) {
                    .string => |name| try self.extend(path, name),
                    .array => |names| for (names.items) |name| {
                        if (name == .string) try self.extend(path, name.string);
                    },
                    else => {},
                }
            }
            try extractCompilerOptions(self.config, root.object, self.allocator, .{
                .root = self.root,
                .base = if (self.open.items.len == 0) null else std.fs.path.dirname(path),
            });
        }

        fn extend(self: *Loader, from: []const u8, name: []const u8) LoadError!void {
            const path = try self.locate(std.fs.path.dirname(from).?, name) orelse
                return self.warn(from, "Cannot find the config \"{s}\" to extend, so its settings do not apply", .{name});
            for (self.open.items) |parent| {
                if (std.mem.eql(u8, parent, path))
                    return self.warn(from, "Extending \"{s}\" forms a cycle, so its settings do not apply here", .{name});
            }
            self.apply(path) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try self.warn(from, "Cannot read the config \"{s}\" to extend, so its settings do not apply ({s})", .{ name, reason(err) });
            };
        }

        /// The file that `name` stands for in the config of folder `dir`.
        fn locate(self: *Loader, dir: []const u8, name: []const u8) !?[]const u8 {
            if (name.len == 0) return null;
            if (std.fs.path.isAbsolute(name) or module_specifier.isRelative(name)) {
                const path = try std.fs.path.resolve(self.scratch, &.{ dir, name });
                const is_folder = std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
                return self.find(if (is_folder) try std.fs.path.join(self.scratch, &.{ path, "tsconfig" }) else path);
            }
            var parent: ?[]const u8 = dir;
            while (parent) |folder| : (parent = std.fs.path.dirname(folder)) {
                if (std.mem.eql(u8, std.fs.path.basename(folder), "node_modules")) continue;
                const path = try self.locateInstalled(try std.fs.path.join(self.scratch, &.{ folder, "node_modules" }), name) orelse continue;
                // What a linked package extends in turn is installed next to its real folder.
                return std.Io.Dir.cwd().realPathFileAlloc(self.io, path, self.scratch) catch |err|
                    if (err == error.OutOfMemory) error.OutOfMemory else path;
            }
            return null;
        }

        fn locateInstalled(self: *Loader, modules: []const u8, name: []const u8) !?[]const u8 {
            const scope = if (name[0] == '@') (std.mem.indexOfScalar(u8, name, '/') orelse return null) + 1 else 0;
            const name_end = std.mem.indexOfScalarPos(u8, name, scope, '/') orelse name.len;
            const rest = std.mem.trimStart(u8, name[name_end..], "/");
            const package = try std.fs.path.resolve(self.scratch, &.{ modules, name[0..name_end] });
            const target = try std.fs.path.resolve(self.scratch, &.{ package, rest });

            const own_manifest = try self.manifest(package);
            if (own_manifest) |m| if (m.get("exports")) |exports| if (exports != .null) {
                const subpath = if (rest.len == 0) "." else try std.fmt.allocPrint(self.scratch, "./{s}", .{rest});
                const hit = package_json.resolveExports(self.scratch, exports, subpath, &.{ "require", "types", "node" }) orelse return null;
                if (hit.blocked) return null;
                return self.find(try std.fs.path.resolve(self.scratch, &.{ package, hit.path }));
            };
            if (try self.find(target)) |path| return path;
            if (if (rest.len == 0) own_manifest else try self.manifest(target)) |m| if (package_json.getStr(m, "tsconfig")) |own| {
                if (try self.find(try std.fs.path.resolve(self.scratch, &.{ target, own }))) |path| return path;
            };
            return self.find(try std.fs.path.join(self.scratch, &.{ target, "tsconfig" }));
        }

        /// `path` itself or with the extension it may leave out.
        fn find(self: *Loader, path: []const u8) !?[]const u8 {
            if (try self.isFile(path)) return path;
            if (std.mem.endsWith(u8, path, TSCONFIG_FILE_EXT)) return null;
            const full = try std.mem.concat(self.scratch, u8, &.{ path, TSCONFIG_FILE_EXT });
            return if (try self.isFile(full)) full else null;
        }

        fn manifest(self: *Loader, folder: []const u8) !?std.json.ObjectMap {
            const path = try std.fs.path.join(self.scratch, &.{ folder, "package.json" });
            if (!try self.isFile(path)) return null;
            const source = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.scratch, .limited(10 * 1024 * 1024)) catch return null;
            const root = std.json.parseFromSliceLeaky(std.json.Value, self.scratch, source, .{}) catch return null;
            return if (root == .object) root.object else null;
        }

        fn isFile(self: *Loader, path: []const u8) !bool {
            try self.track(path);
            const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return false;
            return stat.kind == .file;
        }

        /// A path that does not exist is an input too: creating it changes the settings.
        fn track(self: *Loader, path: []const u8) !void {
            const inputs = &self.config.input_paths;
            for (inputs.items) |known| if (std.mem.eql(u8, known, path)) return;
            try inputs.ensureUnusedCapacity(self.allocator, 1);
            inputs.appendAssumeCapacity(try self.allocator.dupe(u8, path));
        }

        fn reason(err: LoadError) []const u8 {
            return if (err == error.TsConfigParseError) "invalid JSON" else @errorName(err);
        }

        fn warn(self: *Loader, from: []const u8, comptime fmt: []const u8, args: anytype) !void {
            const strings = &self.config._allocated_strings.?;
            const message = try std.fmt.allocPrint(self.scratch, fmt, args);
            try self.config.warnings.append(self.allocator, .{
                .file = try dupeAndTrack(self.allocator, from, strings),
                .message = try dupeAndTrack(self.allocator, message, strings),
            });
        }
    };

    /// inline JSON 문자열에서 `TsConfig` 를 파싱한다.
    /// 파일에서 읽을 때와 달리 `extends` chain 은 무시 — raw 문자열은 inline 이라 의미가 없다 (esbuild 동등).
    /// 파싱 실패 / 비-object root → `error.TsConfigParseError`.
    pub fn parseFromString(allocator: std.mem.Allocator, source: []const u8) !TsConfig {
        const stripped = try stripJsonComments(allocator, source);
        defer allocator.free(stripped);

        const parsed = std.json.parseFromSlice(
            std.json.Value,
            allocator,
            stripped,
            .{ .allocate = .alloc_always },
        ) catch return error.TsConfigParseError;
        defer parsed.deinit();

        if (parsed.value != .object) return error.TsConfigParseError;

        var config = TsConfig{
            ._allocator = allocator,
            ._allocated_strings = .empty,
        };
        errdefer config.deinit();

        try extractCompilerOptions(&config, parsed.value.object, allocator, .{});
        return config;
    }

    /// What the paths of a config are relative to. Those of the config that was
    /// asked for stay as written: its folder is known to whoever reads them.
    const Folders = struct {
        root: ?[]const u8 = null,
        base: ?[]const u8 = null,

        fn path(self: Folders, allocator: std.mem.Allocator, value: []const u8, strings: *std.ArrayList([]const u8)) ![]const u8 {
            if (self.root) |root| if (std.ascii.startsWithIgnoreCase(value, "${configDir}"))
                return joinAndTrack(allocator, &.{ root, value["${configDir}".len..] }, strings);
            if (self.base) |base| if (!std.fs.path.isAbsolute(value))
                return joinAndTrack(allocator, &.{ base, value }, strings);
            return dupeAndTrack(allocator, value, strings);
        }
    };

    /// `Loader` 와 `parseFromString` 가 공유하는 compilerOptions 추출 로직.
    /// 키가 JSON 에 있을 때만 덮어씀 — extends 로 물려받은 값을 보존.
    fn extractCompilerOptions(
        config: *TsConfig,
        root_obj: std.json.ObjectMap,
        allocator: std.mem.Allocator,
        folders: Folders,
    ) !void {
        const co_val = root_obj.get("compilerOptions") orelse return;
        if (co_val != .object) return;
        const co = co_val.object;

        // 문자열 옵션 추출. JSON 에서 가져온 문자열은 parsed 가 소유하므로 allocator 로 복사(dupe).
        if (try dupeJsonString(co, "target", allocator, &config._allocated_strings.?)) |v| config.target = v;
        if (try dupeJsonString(co, "module", allocator, &config._allocated_strings.?)) |v| config.module = v;
        if (try dupeJsonString(co, "jsx", allocator, &config._allocated_strings.?)) |v| config.jsx = v;
        if (try dupeJsonString(co, "jsxFactory", allocator, &config._allocated_strings.?)) |v| config.jsx_factory = v;
        if (try dupeJsonString(co, "jsxFragmentFactory", allocator, &config._allocated_strings.?)) |v| config.jsx_fragment_factory = v;
        if (try dupeJsonString(co, "jsxImportSource", allocator, &config._allocated_strings.?)) |v| config.jsx_import_source = v;
        if (package_json.getStr(co, "outDir")) |v| config.out_dir = try folders.path(allocator, v, &config._allocated_strings.?);
        if (package_json.getStr(co, "rootDir")) |v| config.root_dir = try folders.path(allocator, v, &config._allocated_strings.?);
        if (package_json.getStr(co, "baseUrl")) |v| config.base_url = try folders.path(allocator, v, &config._allocated_strings.?);

        // paths: {"@/*": ["./src/*"], ...} → []PathEntry
        if (co.get("paths")) |v| {
            if (v == .object) {
                const base = if (folders.base) |b| try dupeAndTrack(allocator, b, &config._allocated_strings.?) else null;
                const entries = try parsePathsObject(v.object, allocator, &config._allocated_strings.?, folders);
                // base tsconfig 의 paths 를 먼저 승계했을 수 있다 — child paths 로 덮어쓰기 전
                // 이전 컨테이너 해제(내부 문자열은 _allocated_strings 소유라 안전). #4359
                freePathsContainers(allocator, config.paths);
                config.paths = entries;
                config.paths_base = base;
            }
        }

        // bool 옵션 추출
        applyJsonBool(co, "sourceMap", &config.source_map);
        applyJsonBool(co, "declaration", &config.declaration);
        applyJsonBool(co, "strict", &config.strict);
        applyJsonBool(co, "experimentalDecorators", &config.experimental_decorators);
        applyJsonBool(co, "emitDecoratorMetadata", &config.emit_decorator_metadata);
        applyJsonBool(co, "useDefineForClassFields", &config.use_define_for_class_fields);
        applyJsonBool(co, "verbatimModuleSyntax", &config.verbatim_module_syntax);
        applyJsonBool(co, "esModuleInterop", &config.es_module_interop);
    }
};

/// Keep the full warning hash on targets without 64-bit atomic exchange.
/// Only the slot check and update need the lock. Printing can block.
const PrintedWarnings = struct {
    mutex: SpinLock = .{},
    hashes: [64]?u64 = @splat(null),

    fn claim(self: *PrintedWarnings, hash: u64) bool {
        const index: usize = @intCast(hash % self.hashes.len);
        if (!builtin.single_threaded) self.mutex.lock();
        defer if (!builtin.single_threaded) self.mutex.unlock();
        if (self.hashes[index] == hash) return false;
        self.hashes[index] = hash;
        return true;
    }
};

test "TsConfig.printWarnings: identical low 32 bits do not hide distinct warnings" {
    var printed: PrintedWarnings = .{};
    try std.testing.expect(printed.claim(0));
    try std.testing.expect(!printed.claim(0));
    try std.testing.expect(printed.claim(0xffff_ffff_0000_0000));
    try std.testing.expect(!printed.claim(0xffff_ffff_0000_0000));
    try std.testing.expect(printed.claim(0xffff_ffff_ffff_ffff));
    try std.testing.expect(!printed.claim(0xffff_ffff_ffff_ffff));
}

test "TsConfig.printWarnings: concurrent callers claim each warning once" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const Worker = struct {
        fn run(printed: *PrintedWarnings, count: *usize) void {
            for (0..printed.hashes.len) |i| {
                if (printed.claim(0x1234_5678_0000_0000 + @as(u64, i))) count.* += 1;
            }
        }
    };
    var printed: PrintedWarnings = .{};
    var first: usize = 0;
    var second: usize = 0;
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &printed, &first });
    Worker.run(&printed, &second);
    thread.join();
    try std.testing.expectEqual(printed.hashes.len, first + second);
}

/// tsconfig 파일 경로 판별 접미사 (디렉토리 인지 파일인지 구분).
pub const TSCONFIG_FILE_EXT = ".json";

/// stderr 에 경고를 직접 출력한다. `std.log.warn` 은 NAPI 라이브러리 컨텍스트에서 drop 되는
/// 경우가 있어 (호스트가 log 콜백을 제공 안 하면 silent) 확실하게 도달하려면 fd 2 에 직접 쓴다.
fn warnToStderr(comptime fmt: []const u8, args: anytype) void {
    // Zig 0.16: threaded io 없이 도달 보장이 필요한 stderr 경고. std.debug.print 가
    // debug_io 기반으로 fd 2 에 직접 쓴다 (NAPI 컨텍스트에서도 std.log 와 달리 drop 안 됨).
    std.debug.print(fmt, args);
}

/// Resolver 에 주입할 수 있도록 target prefix 를 절대 경로로 만든 형태.
/// `tsconfig_dir` + `base_url` + target.prefix 를 `std.fs.path.resolve` 로 조인.
/// entry 구조는 `TsConfig.PathEntry` 와 동일 — 해석(matching) 코드는 양쪽에 재사용 가능.
pub const ResolvedPaths = struct {
    entries: []const TsConfig.PathEntry,
    owned_strings: [][]const u8,
    /// 상대 키(`"./legacy/*"`)라서 버려진 항목 수. `paths` 는 상대가 아닌 specifier 에만
    /// 적용되므로 이런 키는 매칭될 수 없다 — **조용히 버리면 사용자는 매핑이 살아 있다고 믿는다**.
    /// 호출자가 빌드당 **한 번** 경고한다(파싱 자체는 단일 파일 transpile 마다 돌아서
    /// 그 안에서 경고하면 rebuild 마다 같은 줄이 수백 번 찍힌다).
    dropped_relative_keys: usize = 0,

    pub fn deinit(self: *ResolvedPaths, allocator: std.mem.Allocator) void {
        for (self.entries) |e| if (e.targets.len > 0) allocator.free(e.targets);
        allocator.free(self.entries);
        for (self.owned_strings) |s| allocator.free(s);
        allocator.free(self.owned_strings);
    }
};

/// tsconfig 의 paths 를 resolver 용 절대 경로 형태로 정규화한다.
/// - target.prefix 는 `<tsconfig_dir>/<baseUrl>/<prefix>` 를 `std.fs.path.resolve` 로 정리
/// - target.suffix 는 suffix 그대로 유지 (wildcard capture 뒤에 concat 되므로 절대화하지 않음)
/// - entry 의 key_prefix/suffix/has_wildcard 는 그대로 복사
pub fn resolveTsPaths(
    allocator: std.mem.Allocator,
    tsconfig_dir: []const u8,
    tsconfig: *const TsConfig,
) error{OutOfMemory}!ResolvedPaths {
    var out_entries: std.ArrayList(TsConfig.PathEntry) = .empty;
    errdefer out_entries.deinit(allocator);
    var dropped_relative: usize = 0;
    var owned: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (owned.items) |s| allocator.free(s);
        owned.deinit(allocator);
    }

    for (tsconfig.paths) |p| {
        // `paths` 는 **상대가 아닌** specifier 에만 적용되므로(tsc·esbuild 동일) 상대 키는
        // 매칭될 일이 없다. 파싱은 파일에 충실하게 두고 여기서 걸러 세어, 호출자가 빌드당
        // 한 번 경고한다 — 조용히 버리면 사용자는 매핑이 살아 있다고 믿는다.
        if (p.has_wildcard or p.key_suffix.len == 0) {
            if (module_specifier.isRelative(p.key_prefix)) {
                dropped_relative += 1;
                continue;
            }
        }
        var targets: std.ArrayList(TsConfig.PathEntry.Target) = .empty;
        errdefer targets.deinit(allocator);

        for (p.targets) |t| {
            // `path.resolve` 를 여기서 쓰면 target.prefix 끝의 `/` 가 날아가 capture 와
            // 붙을 때 경로 세그먼트 경계가 사라진다 (`"/foo/src/" + "greet"` → `"/foo/srcgreet"`).
            // → `path.join` 으로 절대화만 하고, 최종 candidate 는 resolver 가 합치며 normalize.
            var parts = [_][]const u8{ tsconfig_dir, tsconfig.base_url orelse tsconfig.paths_base orelse "", t.prefix };
            // An absolute part does not depend on the ones before it.
            var first: usize = parts.len - 1;
            while (first > 0 and !std.fs.path.isAbsolute(parts[first])) first -= 1;
            const abs_prefix = try std.fs.path.join(allocator, parts[first..]);
            try owned.append(allocator, abs_prefix);
            // t.suffix 도 dupe — TsConfig 원본 subspan 을 참조하면 TsConfig.deinit 후 dangle.
            const suffix_owned = try allocator.dupe(u8, t.suffix);
            try owned.append(allocator, suffix_owned);
            try targets.append(allocator, .{ .prefix = abs_prefix, .suffix = suffix_owned });
        }

        // key_prefix/suffix 도 TsConfig 의 문자열이므로 독립 수명으로 dupe.
        const kp_owned = try allocator.dupe(u8, p.key_prefix);
        try owned.append(allocator, kp_owned);
        const ks_owned = try allocator.dupe(u8, p.key_suffix);
        try owned.append(allocator, ks_owned);

        try out_entries.append(allocator, .{
            .key_prefix = kp_owned,
            .key_suffix = ks_owned,
            .has_wildcard = p.has_wildcard,
            .targets = try targets.toOwnedSlice(allocator),
        });
    }

    return .{
        .dropped_relative_keys = dropped_relative,
        .entries = try out_entries.toOwnedSlice(allocator),
        .owned_strings = try owned.toOwnedSlice(allocator),
    };
}

/// 경로가 `.json` 파일이면 상위 디렉토리를, 아니면 경로 자체를 반환한다.
/// CLI/NAPI 가 `-p`/`tsconfigPath` 로 파일과 디렉토리 둘 다 받을 때 공용으로 사용.
pub fn tsconfigDirFromPath(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, TSCONFIG_FILE_EXT))
        return std.fs.path.dirname(path) orelse ".";
    return path;
}

/// `compilerOptions.paths` JSON 객체 → `[]TsConfig.PathEntry`.
/// TS 스펙:
/// - key 는 `*` 한 개를 아무 위치에나 가질 수 있다. 둘 이상의 `*` 는 skip (ts(5073)).
/// - value 는 배열. 각 후보는 key 와 동일한 wildcard 유무를 가져야 함. 비대칭 후보는 skip.
/// - 후보 배열의 선언 순서가 resolver 의 시도 순서.
fn parsePathsObject(
    obj: std.json.ObjectMap,
    allocator: std.mem.Allocator,
    allocated_strings: *std.ArrayList([]const u8),
    folders: TsConfig.Folders,
) ![]const TsConfig.PathEntry {
    var list: std.ArrayList(TsConfig.PathEntry) = .empty;
    errdefer list.deinit(allocator);

    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (val != .array or val.array.items.len == 0) continue;

        const parsed_key = splitWildcard(key) orelse {
            // ts(5073): Pattern '...' can have at most one '*' character.
            warnToStderr("zntc: tsconfig paths key '{s}' has more than one '*' — skipped (ts 5073)\n", .{key});
            continue;
        };
        const key_prefix_d = try dupeAndTrack(allocator, parsed_key.prefix, allocated_strings);
        const key_suffix_d = try dupeAndTrack(allocator, parsed_key.suffix, allocated_strings);

        var targets: std.ArrayList(TsConfig.PathEntry.Target) = .empty;
        errdefer targets.deinit(allocator);
        for (val.array.items) |v| {
            if (v != .string) continue;
            const parsed_t = splitWildcard(v.string) orelse {
                warnToStderr("zntc: tsconfig paths target '{s}' has more than one '*' — skipped (ts 5073)\n", .{v.string});
                continue;
            };
            // ts(5063): key/target 의 wildcard 유무가 대칭이어야 함. 비대칭이면 해당 후보만 skip.
            if (parsed_t.has_wildcard != parsed_key.has_wildcard) {
                warnToStderr(
                    "zntc: tsconfig paths '{s}' → '{s}' has mismatched '*' — target skipped (ts 5063)\n",
                    .{ key, v.string },
                );
                continue;
            }
            // Only ${configDir} is replaced here: baseUrl may still come from another config.
            const tp = try (TsConfig.Folders{ .root = folders.root }).path(allocator, parsed_t.prefix, allocated_strings);
            const ts = try dupeAndTrack(allocator, parsed_t.suffix, allocated_strings);
            try targets.append(allocator, .{ .prefix = tp, .suffix = ts });
        }
        if (targets.items.len == 0) {
            targets.deinit(allocator);
            continue;
        }

        try list.append(allocator, .{
            .key_prefix = key_prefix_d,
            .key_suffix = key_suffix_d,
            .has_wildcard = parsed_key.has_wildcard,
            .targets = try targets.toOwnedSlice(allocator),
        });
    }

    return list.toOwnedSlice(allocator);
}

/// 패턴을 첫 `*` 기준으로 prefix/suffix 로 나눈다. `*` 이 없으면 prefix = 전체, suffix = "".
/// `*` 이 둘 이상이면 null (ts(5073): "Pattern '...' can have at most one '*' character.").
fn splitWildcard(pattern: []const u8) ?struct {
    prefix: []const u8,
    suffix: []const u8,
    has_wildcard: bool,
} {
    const first_star = std.mem.indexOfScalar(u8, pattern, '*') orelse
        return .{ .prefix = pattern, .suffix = "", .has_wildcard = false };
    if (std.mem.indexOfScalarPos(u8, pattern, first_star + 1, '*') != null) return null;
    return .{
        .prefix = pattern[0..first_star],
        .suffix = pattern[first_star + 1 ..],
        .has_wildcard = true,
    };
}

/// 문자열을 dupe 하고 `allocated_strings` 에 등록해 나중에 일괄 해제되게 한다.
fn dupeAndTrack(
    allocator: std.mem.Allocator,
    s: []const u8,
    allocated_strings: *std.ArrayList([]const u8),
) ![]const u8 {
    const duped = try allocator.dupe(u8, s);
    errdefer allocator.free(duped);
    try allocated_strings.append(allocator, duped);
    return duped;
}

fn joinAndTrack(
    allocator: std.mem.Allocator,
    parts: []const []const u8,
    allocated_strings: *std.ArrayList([]const u8),
) ![]const u8 {
    const joined = try std.fs.path.join(allocator, parts);
    errdefer allocator.free(joined);
    try allocated_strings.append(allocator, joined);
    return joined;
}

/// JSON 객체에서 문자열 값을 복사(dupe)하여 반환한다.
/// 키가 없거나 값이 문자열이 아니면 null을 반환한다.
/// 복사된 문자열은 allocated_strings에 등록되어 deinit() 시 해제된다.
fn dupeJsonString(
    co: std.json.ObjectMap,
    key: []const u8,
    allocator: std.mem.Allocator,
    allocated_strings: *std.ArrayList([]const u8),
) !?[]const u8 {
    const v = co.get(key) orelse return null;
    if (v != .string) return null;
    return try dupeAndTrack(allocator, v.string, allocated_strings);
}

/// JSON 객체의 boolean 을 `target` 에 적용한다 (in-place).
/// 키가 없거나 boolean 이 아니면 no-op — extends 머지 값을 보존.
/// `target` 은 `*bool` 또는 `*?bool` (nullable 은 자동 wrap).
fn applyJsonBool(co: std.json.ObjectMap, key: []const u8, target: anytype) void {
    const v = co.get(key) orelse return;
    if (v == .bool) target.* = v.bool;
}

/// JSONC (JSON with Comments)에서 주석을 제거한다.
///
/// tsconfig.json은 공식적으로 주석을 허용하는 JSONC 형식이다.
/// 지원하는 주석:
/// - 한 줄 주석: // ...
/// - 여러 줄 주석: /* ... */
///
/// 주석 영역을 공백으로 대체하여 원본과 동일한 길이를 유지한다.
/// (에러 위치 계산에 유용)
///
/// 반환된 슬라이스는 allocator로 할당되었으므로 호출자가 free해야 한다.
pub fn stripJsonComments(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    // 입력을 복사한 후 주석 부분만 공백으로 대체한다.
    const output = try allocator.dupe(u8, input);
    errdefer allocator.free(output);

    var i: usize = 0;
    while (i < output.len) {
        // 문자열 안의 내용은 건너뛴다
        if (output[i] == '"') {
            i += 1; // opening quote
            while (i < output.len) {
                if (output[i] == '\\') {
                    i += 2; // escape sequence 건너뜀
                    continue;
                }
                if (output[i] == '"') {
                    i += 1; // closing quote
                    break;
                }
                i += 1;
            }
            continue;
        }

        // 한 줄 주석: // ... \n
        if (i + 1 < output.len and output[i] == '/' and output[i + 1] == '/') {
            while (i < output.len and output[i] != '\n') {
                output[i] = ' ';
                i += 1;
            }
            continue;
        }

        // 여러 줄 주석: /* ... */
        if (i + 1 < output.len and output[i] == '/' and output[i + 1] == '*') {
            output[i] = ' ';
            i += 1;
            output[i] = ' ';
            i += 1;
            while (i < output.len) {
                if (i + 1 < output.len and output[i] == '*' and output[i + 1] == '/') {
                    output[i] = ' ';
                    i += 1;
                    output[i] = ' ';
                    i += 1;
                    break;
                }
                // 개행 문자는 보존 (줄 번호 유지)
                if (output[i] != '\n' and output[i] != '\r') {
                    output[i] = ' ';
                }
                i += 1;
            }
            continue;
        }

        // trailing comma 제거: JSON은 trailing comma를 허용하지 않지만 tsconfig는 허용함
        // 간단한 처리: ,] 또는 ,} 패턴을 찾아 콤마를 공백으로 대체
        if (output[i] == ',') {
            // 콤마 뒤에 공백/개행을 건너뛴 후 ] 또는 }가 오면 trailing comma
            var j = i + 1;
            while (j < output.len and (output[j] == ' ' or output[j] == '\t' or output[j] == '\n' or output[j] == '\r')) {
                j += 1;
            }
            if (j < output.len and (output[j] == ']' or output[j] == '}')) {
                output[i] = ' '; // trailing comma를 공백으로
            }
        }

        i += 1;
    }

    return output;
}
