//! Loader-specific parse helpers and source reads for ModuleGraph.

const std = @import("std");
const types = @import("../types.zig");
const BundlerDiagnostic = types.BundlerDiagnostic;
const Module = @import("module.zig").Module;
const module_mod = @import("module.zig");
const fs = @import("../../ports/filesystem.zig");
const css_scanner_mod = @import("../dependency/css_scanner.zig");
const profile = @import("../../../profile.zig");
const url_path = @import("../../../util/url_path.zig");
const Span = @import("../../../lexer/token.zig").Span;
const graph_assets = @import("assets.zig");
const contentHash = graph_assets.contentHash;
const applyAssetNamingPattern = graph_assets.applyAssetNamingPattern;
const emitAssetRegistryCall = graph_assets.emitAssetRegistryCall;
const ScaleCollection = graph_assets.ScaleCollection;
const collectScaleVariants = graph_assets.collectScaleVariants;
const computeAssetDir = graph_assets.computeAssetDir;
const assetSourceFromBytes = graph_assets.sourceFromBytes;
const dataUrlFromBytes = graph_assets.dataUrlFromBytes;
const parseScaleSuffix = graph_assets.parseScaleSuffix;
const graph_mod = @import("graph.zig");
const ModuleGraph = graph_mod.ModuleGraph;

/// The arena of a new source. The arena of a load hook already holds its contents.
pub fn sourceArena(self: *ModuleGraph, module: *Module) ?std.mem.Allocator {
    if (!module.source_from_plugin) module.parse_arena = module_mod.createParseArena(self.allocator) orelse {
        module.state = .ready;
        return null;
    };
    return module.parse_arena.?.allocator();
}

/// Publish only a complete record. Its slices already live in this arena.
fn loaderMetadata(graph: *ModuleGraph, module: *Module, arena: std.mem.Allocator, value: anytype) ?*const @TypeOf(value) {
    const record = arena.create(@TypeOf(value)) catch {
        graph.addDiag(.read_error, .@"error", module.path, Span.EMPTY, .parse, "Out of memory while storing loader metadata", null);
        module.state = .ready;
        return null;
    };
    record.* = value;
    return record;
}

/// CSS 모듈을 파싱한다.
/// 파일을 읽어서 @import 규칙을 추출하고, import_records에 등록한다.
/// CSS 소스는 module.source에 보존하여 css_emitter에서 사용한다.
pub fn parseCssModule(self: *ModuleGraph, io: std.Io, module: *Module) void {
    if (std.mem.endsWith(u8, std.fs.path.basename(module.path), ".module.css")) {
        self.addDiag(.no_loader, .@"error", module.path, Span.EMPTY, .parse, "CSS Modules (.module.css) are not supported by the native CSS pipeline yet", "Use plain CSS, or transform CSS Modules through a plugin before ZNTC bundles the app");
        module.state = .ready;
        return;
    }

    const arena_alloc = sourceArena(self, module) orelse return;

    // 파일 읽기
    if (module.source.len == 0) {
        module.source = readModuleSourceWithMtime(self, io, module, arena_alloc, 100 * 1024 * 1024, .parse) orelse return;
    }

    // @import 규칙 + @charset / @layer prefix 선언 추출 (arena 에 할당, #3747)
    const scan_result = css_scanner_mod.extractCssImportsWithPrefixes(arena_alloc, module.source);
    const raw_imports = scan_result.imports;
    const import_count: u32 = @intCast(raw_imports.len);

    // strip_end = max(last @import end, last prefix decl end + `;`) — 캡처되어
    // emitter 가 별도 보존 emit 하는 모든 영역을 본문 source 에서 제외해 double
    // emit 회피. prefix decl 의 `text` 슬라이스가 source slice 이므로 pointer
    // 산술로 end offset 복원 (text + `;` 분 1 추가).
    var strip_end: u32 = if (import_count > 0) raw_imports[import_count - 1].span.end else 0;
    for (scan_result.prefix_decls) |pd| {
        const text_end_offset: usize = @intFromPtr(pd.text.ptr) - @intFromPtr(module.source.ptr) + pd.text.len;
        // `;` 다음까지 포함 (text 는 `;` 미포함 — emitter 가 따로 부착)
        const decl_end: u32 = @intCast(@min(text_end_offset + 1, module.source.len));
        if (decl_end > strip_end) strip_end = decl_end;
    }

    // 본문의 `url(...)` / `image-set(...)` 자산 참조 (#4466). strip_end 이후만 훑어
    // prelude 의 `@import url(...)` 과 겹치지 않게 한다.
    //
    // `.root_absolute`(`url(/logo.png)`) 는 **제외**한다 — public 디렉토리 규약이라
    // 파일로 resolve 할 대상이 아니다. ImportRecord 로 만들면 resolver 가 못 찾고
    // "Cannot resolve CSS url() asset" 경고를 헛되이 뿜는다.
    const all_urls = css_scanner_mod.extractCssUrls(arena_alloc, module.source, strip_end);
    var url_records: []css_scanner_mod.CssUrlRecord = &.{};
    if (all_urls.len > 0) {
        const buf = arena_alloc.alloc(css_scanner_mod.CssUrlRecord, all_urls.len) catch {
            module.state = .ready;
            return;
        };
        var n: usize = 0;
        for (all_urls) |u| {
            if (u.kind != .relative) continue;
            buf[n] = u;
            n += 1;
        }
        url_records = buf[0..n];
    }
    const url_count: u32 = @intCast(url_records.len);

    if (import_count + url_count > 0) {
        // import_records 생성 — @import 먼저, 그 뒤 css_url.
        const records = arena_alloc.alloc(types.ImportRecord, import_count + url_count) catch {
            module.state = .ready;
            return;
        };
        for (raw_imports, 0..) |imp, i| {
            records[i] = .{
                .specifier = imp.specifier,
                // CSS `@import` 전용 kind (#4611). JS 의 `import "normalize.css"` 와 같은
                // `.side_effect` 를 쓰면 해석 규칙을 구분할 수 없다 — `@import` 의 base 는
                // 스타일시트 자신의 URL 이라 `url()` 과 같은 URL 참조다.
                .kind = .css_import,
                .span = imp.span,
                // External URL (`http:`/`https:`/`//`/`data:`) — resolver 가 skip
                // 하고 emitter 가 출력 CSS 상단에 보존 (esbuild parity, #3321 P0-3).
                .is_external = imp.is_external,
                // media-query/layer/supports tail 보존 — external 재emit 시 사용.
                .css_condition_tail = imp.condition_tail,
            };
        }
        for (url_records, 0..) |u, i| {
            records[import_count + i] = .{
                .specifier = cssFileName(arena_alloc, u.specifier),
                .kind = .css_url,
                // span = 재작성 대상 구간 (url() 인자). emit 시 이 구간을 통째로
                // 새 URL 문자열로 치환한다.
                .span = u.span,
                .css_url_suffix = u.suffix,
            };
        }
        module.import_records = records;
    }

    module.css_data = loaderMetadata(self, module, arena_alloc, Module.CssData{
        .import_count = import_count,
        .url_count = url_count,
        .strip_end = strip_end,
        .prefix_decls = scan_result.prefix_decls,
    }) orelse return;
    module.exports_kind = .esm; // CSS는 ESM side-effect import로 처리
    module.side_effects = true; // CSS는 항상 side-effect
    module.state = .parsed;
}

test "CSS loader metadata follows the module arena and failure keeps the sheet unpublished" {
    const t = std.testing;
    const ResolveCache = @import("../dependency/resolve_cache.zig").ResolveCache;
    var cache = ResolveCache.init(t.allocator, .{ .inputs = @import("../../tests/test_helpers.zig").inputs });
    defer cache.deinit();
    var graph = ModuleGraph.init(t.allocator, &cache);
    defer graph.deinit();
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var module = Module.init(.fromUsize(0), "/style.css");
    defer module.deinit(t.allocator);
    // Only fail allocations inside the arena. Its header transfers to the store.
    const arena = try t.allocator.create(std.heap.ArenaAllocator);
    arena.* = .init(failing.allocator());
    module.parse_arena = arena;
    module.source_from_plugin = true;
    module.source = "p{color:red}";
    parseCssModule(&graph, t.io, &module);
    try t.expect(failing.has_induced_failure);
    try t.expect(module.css_data == null and module.state == .ready);
    try t.expectEqual(1, graph.diagnostics.items.len);
    try t.expectEqual(.read_error, graph.diagnostics.items[0].code);
    try t.expect(graph.preserved_graph_invalidated);

    failing.fail_index = std.math.maxInt(usize);
    module.source = "@import 'common.css';p{background:url(image.png)}";
    parseCssModule(&graph, t.io, &module);
    try t.expectEqual(.parsed, module.state);
    const css = module.css_data.?;
    try t.expectEqual(1, css.import_count);
    try t.expectEqual(1, css.url_count);
    try t.expectEqualStrings("common.css", module.import_records[0].specifier);
    try t.expectEqualStrings("image.png", module.import_records[1].specifier);

    var store = @import("module_store.zig").PersistentModuleStore.init(t.allocator);
    defer store.deinit();
    store.putModule(module.path, &module, 1);
    try t.expect(module.parse_arena == null);
    const cached = store.getIfFresh(module.path, 1) orelse return error.CacheMiss;
    try t.expect(cached.module.css_data == css);
    try t.expectEqual(1, cached.module.css_data.?.url_count);
    try t.expectEqualStrings("image.png", cached.module.import_records[1].specifier);
}

/// The file that a `url()` names. Module paths cannot hold `#` and `?`, which start a suffix there.
fn cssFileName(arena: std.mem.Allocator, address: []const u8) []const u8 {
    const name = url_path.fileName(arena, address) catch return address;
    return if (std.mem.indexOfAny(u8, name, "#?") == null) name else address;
}

/// `with { type: "css" }`: the default export is a stylesheet that nobody has applied yet.
/// Such a sheet cannot load anything relative to its file, and nothing here could rewrite it.
fn constructStylesheet(self: *ModuleGraph, module: *Module, arena: std.mem.Allocator, css: []const u8) void {
    const name = std.fs.path.basename(module.filePath());
    const imports = css_scanner_mod.extractCssImportsWithPrefixes(arena, css).imports;
    const has_files = for (css_scanner_mod.extractCssUrls(arena, css, 0)) |url| {
        if (url.kind == .relative) break true;
    } else false;
    const problem: ?[]const u8 = if (!std.mem.endsWith(u8, name, ".css") or std.mem.endsWith(u8, name, ".module.css"))
        "Only a plain .css file can be imported with type \"css\""
    else if (imports.len > 0)
        "A stylesheet imported with type \"css\" cannot use @import"
    else if (has_files)
        "A stylesheet imported with type \"css\" cannot use a relative url()"
    else
        null;
    if (problem) |message| {
        self.addDiag(.css_import_unsupported, .@"error", module.filePath(), Span.EMPTY, .parse, message, "Import it without the attribute to add it to the page");
        return;
    }
    module.source = std.fmt.allocPrint(
        arena,
        "(function(sheet) {{ sheet.replaceSync({s}); return sheet; }})(new CSSStyleSheet())",
        .{module.source},
    ) catch return;
}

/// 프리셋 기본값이면 설치된 React Native 에 있는 쪽을 고른다. 사용자가 정한 경로는 그대로 쓴다.
fn assetRegistryPath(self: *ModuleGraph, io: std.Io, module: *const Module, configured: []const u8) []const u8 {
    if (!std.mem.eql(u8, configured, graph_assets.default_asset_registry)) return configured;
    const source_dir = std.fs.path.dirname(module.path) orelse return configured;
    const found = self.resolve_cache.resolveThreadSafe(io, source_dir, graph_assets.current_asset_registry, .require) catch return configured;
    if (found) |resolved| if (resolved == .file) return graph_assets.current_asset_registry;
    return configured;
}

/// Asset 로더 모듈을 파싱한다.
/// 파일을 읽어서 로더 타입에 따라 fake JS 소스를 생성하고,
/// module_type을 .js로 바꿔서 기존 JS 파이프라인을 그대로 탄다.
///
/// asset_registry 모드의 .file/.copy는 loader를 .javascript로 바꿔 fall-through
/// 신호를 보내고, 호출자가 일반 JS 파이프라인을 이어 실행한다.
pub fn parseAssetModule(self: *ModuleGraph, io: std.Io, module: *Module) void {
    const arena_alloc = sourceArena(self, module) orelse return;

    // 라벨: inline-limit 이 걸린 .file 은 파일 방출 코드를 건너뛰고 공통 꼬리
    // (CJS wrap 설정) 로 바로 빠진다.
    asset_switch: switch (module.loader) {
        .text, .base64, .binary => {
            // text/base64/binary: 모두 raw bytes → JS 표현식 변환. assetSourceFromBytes
            // 헬퍼가 plugin onLoad 경로와 공유 (#2157).
            const raw = readModuleSourceWithMtime(self, io, module, arena_alloc, 100 * 1024 * 1024, .parse) orelse return;
            module.source = assetSourceFromBytes(arena_alloc, module.loader, raw, module.filePath()) orelse {
                module.state = .ready;
                return;
            };
            if (types.PathAttribute.fromPath(module.path) == .css) constructStylesheet(self, module, arena_alloc, raw);
        },
        .dataurl => {
            // data URL 은 한 번만 만든다 — CSS `url()` 은 따옴표 없는 원문이,
            // JS 는 따옴표로 감싼 문자열이 필요할 뿐이라 base64 를 두 번 돌릴 이유가 없다.
            const raw = readModuleSourceWithMtime(self, io, module, arena_alloc, 100 * 1024 * 1024, .parse) orelse return;
            const url = dataUrlFromBytes(arena_alloc, raw, module.filePath()) orelse {
                module.state = .ready;
                return;
            };
            module.asset_dataurl = url;
            module.source = std.fmt.allocPrint(arena_alloc, "\"{s}\"", .{url}) catch {
                module.state = .ready;
                return;
            };
        },
        .file, .copy => {
            // 파일 읽기 → content hash → 출력 경로 생성 → URL 문자열
            const raw = readModuleSourceWithMtime(self, io, module, arena_alloc, 100 * 1024 * 1024, .parse) orelse return;

            // inline-limit: 확장자 기본 테이블로 .file 이 된 작은 자산은 별도 파일을
            // 만들지 않고 data URL 로 인라인한다 (Vite `assetsInlineLimit` 상당, #4466).
            //
            // 세 가지를 존중한다:
            //   - `--loader:.png=file` 처럼 **명시** 지정된 로더는 건드리지 않는다.
            //     명시 요청이 암묵 기본값을 항상 이긴다.
            //   - `.copy` 는 "원본을 그대로 복사" 라는 명시적 의도라 인라인 대상 아님.
            //   - RN asset_registry 모드는 **절대** 인라인하지 않는다. Metro
            //     AssetRegistry 는 파일 경로 + @2x/@3x scale variant 를 전제로
            //     동작하므로 data URL 로 바꾸면 네이티브가 자산을 못 찾는다.
            //   - `asset_no_inline` — CSS 가 `#fragment`/`?query` 를 달아 참조하는
            //     자산. data URL 뒤엔 suffix 를 붙일 자리가 없다 (Module 주석 참고).
            if (module.loader == .file and !module.loader_explicit and
                !module.asset_no_inline and
                self.asset_registry == null and
                self.asset_inline_limit > 0 and raw.len <= self.asset_inline_limit)
            {
                if (dataUrlFromBytes(arena_alloc, raw, module.filePath())) |url| {
                    module.asset_dataurl = url;
                    module.source = std.fmt.allocPrint(arena_alloc, "\"{s}\"", .{url}) catch {
                        module.state = .ready;
                        return;
                    };
                    // asset_data 를 설정하지 *않는다* → 별도 출력 파일 없음.
                    break :asset_switch;
                }
                // data URL 생성 실패(OOM) 는 치명적이지 않다 — 아래 파일 방출로 폴백.
            }

            const hash = contentHash(raw);
            const ext = std.fs.path.extension(module.filePath());
            const basename = std.fs.path.basename(module.filePath());
            const name_without_ext = if (ext.len > 0 and basename.len > ext.len)
                basename[0 .. basename.len - ext.len]
            else
                basename;
            const scale_info = parseScaleSuffix(name_without_ext);
            const logical_name_without_ext = if (scale_info) |info| info.logical_name else name_without_ext;
            const primary_scale = if (scale_info) |info| info.scale else 1;

            // [dir]: entry_dir 기준 상대 디렉토리 경로
            const dir = computeAssetDir(module.filePath(), self.nameRoot());

            const output_name = applyAssetNamingPattern(arena_alloc, self.asset_names, name_without_ext, &hash, ext, dir) catch {
                module.state = .ready;
                return;
            };

            // RN scale variants (@2x, @3x): asset_registry 활성화 시에만 스캔.
            // 기본 URL 출력 모드에서는 variant가 의미 없음 (런타임이 해석 안 함).
            const scales_result = if (self.asset_registry != null)
                collectScaleVariants(self.filesystem, arena_alloc, io, module.filePath(), logical_name_without_ext, ext, self.asset_names, dir, primary_scale) catch {
                    self.addDiag(.read_error, .@"error", module.path, Span.EMPTY, .parse, "Cannot track asset scale inputs", null);
                    module.state = .ready;
                    return;
                }
            else
                ScaleCollection{ .scales = &.{1}, .variants = &.{} };

            module.asset_data = loaderMetadata(self, module, arena_alloc, Module.AssetData{
                .raw_content = raw,
                .content_hash = hash,
                .output_name = output_name,
                .scales = scales_result.scales,
                .scale_variants = scales_result.variants,
                .scale_inputs = scales_result.candidates,
                // 이 시점 module.loader 는 아직 원본(.file/.copy) — 아래 asset_registry 분기가
                // .javascript 로 전환하기 전이다. reparse 가 복원할 원본 loader 를 보존.
                .original_loader = module.loader,
            }) orelse return;

            // On Node the value is also used as a path, and React Native looks the name up.
            const is_url = self.resolve_cache.platform != .node and self.asset_registry == null;
            const address = if (is_url) url_path.encode(arena_alloc, output_name, .script) catch output_name else output_name;
            const url = if (self.public_path.len > 0)
                std.fmt.allocPrint(arena_alloc, "{s}{s}", .{ self.public_path, address }) catch {
                    module.state = .ready;
                    return;
                }
            else
                std.fmt.allocPrint(arena_alloc, "./{s}", .{address}) catch {
                    module.state = .ready;
                    return;
                };

            if (self.asset_registry) |configured_registry| {
                const registry_path = assetRegistryPath(self, io, module, configured_registry);
                // loader=.javascript는 호출자의 fall-through 신호.
                // import_scanner가 source의 require()를 ImportRecord로 추출하고
                // wrap_kind/exports_kind를 .cjs로 자동 결정한다.
                // 두 allocator 모두 arena_alloc(parse_arena): metadata 를 module 소유로 만들어
                // finalize 재수집 + 위상 보존(reparse/store)에 자동 정합시킨다(PR-1).
                const emitted = emitAssetRegistryCall(arena_alloc, arena_alloc, .{
                    .registry_path = registry_path,
                    .abs_path = module.path,
                    .bytes = raw,
                    .ext = ext,
                    .name_without_ext = logical_name_without_ext,
                    .url = url,
                    .scales = scales_result.scales,
                    .primary_scale = primary_scale,
                    .project_root = self.project_root,
                }) catch {
                    module.state = .ready;
                    return;
                };
                // metadata(parse_arena 소유)를 module 에 저장 — finalize 의 collectRnAssetMetadata
                // 가 graph list 로 재수집한다. graph 공유 list 직접 append 가 사라져 mutex 불요.
                module.rn_asset_metadata = loaderMetadata(self, module, arena_alloc, emitted.metadata) orelse return;
                module.source = emitted.source;
                module.module_type = .js;
                module.loader = .javascript;
                return;
            }

            module.source = std.fmt.allocPrint(arena_alloc, "\"{s}\"", .{url}) catch {
                module.state = .ready;
                return;
            };
        },
        .empty => {
            module.source = "undefined";
        },
        else => {
            module.state = .ready;
            return;
        },
    }

    // JSON 모듈과 동일한 CJS wrap 패턴: linker가 import 바인딩을 자동으로 연결.
    // source에는 값 표현식만 저장되고, emitter가 var/module.exports 형태로 출력.
    module.module_type = .js;
    module.exports_kind = .commonjs;
    module.wrap_kind = .cjs;
    module.side_effects = false;
    module.state = .ready;
}

/// mtime 이 필요 없을 때 dir-fd cache 로 source 만 읽는다. File.Reader 는
/// 버퍼 크기를 정하기 위해 자체적으로 파일 크기를 조회할 수 있다.
fn readModuleSource(
    self: *ModuleGraph,
    io: std.Io,
    module: *Module,
    alloc: std.mem.Allocator,
    max_bytes: usize,
    step: BundlerDiagnostic.Step,
) ?[]const u8 {
    const loaded = blk: {
        var scope = profile.begin(.graph_discover_pm_setup_read_file);
        defer scope.end();
        break :blk (if (self.source_read_cache) |cache| cache.readFile(io, self.allocator, alloc, module.diskPath(), max_bytes, &self.runtime.trace) else self.filesystem.readFile(io, alloc, module.diskPath(), max_bytes +| 1)) catch {
            self.addDiag(.read_error, .@"error", module.path, Span.EMPTY, step, "Cannot read file", null);
            module.state = .ready;
            return null;
        };
    };
    return loaded.contents;
}

/// Raw JS inputs only. Preserve the existing same-handle mtime read for
/// incremental builds, and never associate transformed code with a file.
pub fn readScriptSource(
    self: *ModuleGraph,
    io: std.Io,
    module: *Module,
    alloc: std.mem.Allocator,
    observed: *?fs.SourceVersion,
    hint: *?@import("../../ports/module_cache.zig").SourceIndex.Hint,
) ?[]const u8 {
    const limit = 100 * 1024 * 1024;
    // The style builder creates a new temporary file on every build.
    // Cache its AST as usual, but never index the disposable pathname.
    if (module.prepared_path == null and self.disk_load_enabled and
        !self.incremental_mode and !self.has_transform_plugins and !module.source_from_plugin)
    {
        const index = if (self.disk_cache) |dc| dc.sources else null;
        if (index) |sources| {
            if (self.source_read_cache) |cache| {
                if (cache.readVersionedFn) |read| {
                    var scope = profile.begin(.graph_discover_pm_setup_read_file);
                    defer scope.end();
                    const path = module.diskPath();
                    const result = read(cache.context, io, self.allocator, alloc, path, limit, &self.runtime.trace, sources.lookupWithHint(io, path, hint), observed) catch {
                        self.addDiag(.read_error, .@"error", module.path, Span.EMPTY, .resolve, "Cannot read file", null);
                        module.state = .ready;
                        return null;
                    };
                    return result.contents;
                }
            }
        }
    }
    return readModuleSourceWithMtime(self, io, module, alloc, limit, .resolve);
}

pub fn readModuleSourceWithMtime(
    self: *ModuleGraph,
    io: std.Io,
    module: *Module,
    alloc: std.mem.Allocator,
    max_bytes: usize,
    step: BundlerDiagnostic.Step,
) ?[]const u8 {
    if (module.source_from_plugin) return module.source;
    if (module.mtime != 0) return readModuleSource(self, io, module, alloc, max_bytes, step);

    // Fresh build (CLI / 첫 빌드): module_store / compiled_cache / changed_files 모두
    // null 이므로 mtime 을 read 하는 caller 가 없다.
    // incremental rebuild 에서는 cache invalidation 이 mtime 에
    // 의존하므로 stat 유지.
    if (!self.incremental_mode) {
        return readModuleSource(self, io, module, alloc, max_bytes, step);
    }

    const loaded = (if (self.source_read_cache) |cache| cache.readFileWithStat(io, self.allocator, alloc, module.diskPath(), max_bytes, &self.runtime.trace) else self.filesystem.readFileWithStat(io, alloc, module.diskPath(), max_bytes)) catch {
        self.addDiag(.read_error, .@"error", module.path, Span.EMPTY, step, "Cannot read file", null);
        module.state = .ready;
        return null;
    };
    module.mtime = loaded.stat.mtime;
    return loaded.loaded.contents;
}

/// `?worker` / `?sharedworker` 가상 모듈 (#4467).
///
/// `import W from "./x.worker.js?worker"` → `new W()` 로 Worker 를 만드는 함수를
/// default export 하는 JS 소스를 **합성**한다:
///
/// ```js
/// export default function WorkerWrapper(options) {
///   return new Worker(new URL("./x.worker.js", import.meta.url), options);
/// }
/// ```
///
/// 새 인프라를 만들지 않고 **기존 worker 기계를 그대로 재사용**한다 — 합성 소스가
/// `new Worker(new URL(...))` 표준 패턴이라, import_scanner 가 이걸 worker record 로
/// 잡고 bundler 가 별도 청크로 빌드한 뒤 URL 을 최종 파일명으로 재작성한다.
/// import_scanner 는 `SharedWorker` 도 같은 패턴으로 인식한다.
///
/// **`type: "module"` 을 넣지 않는다.** zntc 는 worker entry 를 항상 classic script
/// 로 방출한다 (bundler.workerFormat() 이 node+cjs 를 빼면 언제나 `.iife`). 그런데
/// `{type:"module"}` 로 로드하면 브라우저가 module worker semantics(strict mode,
/// `importScripts` 부재)를 적용해 classic 번들이 시작부터 터질 수 있다. Vite 도
/// worker 출력이 `es` 일 때만 `type:"module"` 을 붙인다.
///
/// `./<basename>` 로 참조하는 이유: 이 모듈의 sourceDir 은 `dirname(path)` 이고,
/// `?worker` 는 basename 안에 있으므로 디렉토리는 실제 워커 파일이 있는 곳이다.
/// 절대경로를 쓰면 Windows 백슬래시를 JS 문자열로 escape 해야 해서 더 번거롭다.
///
/// `new W()` 가 Worker 를 돌려주는 건 JS 규칙 그대로다 — 생성자가 객체를 반환하면
/// 그 객체가 `this` 를 대체한다. `W()` (new 없이) 도 동작한다.
pub fn parseWorkerWrapperModule(self: *ModuleGraph, module: *Module, query: types.ViteQuery) void {
    module.parse_arena = module.parse_arena orelse module_mod.createParseArena(self.allocator) orelse {
        module.state = .ready;
        return;
    };
    const arena_alloc = module.parse_arena.?.allocator();

    const ctor = query.workerConstructor() orelse {
        module.state = .ready;
        return;
    };

    const disk = module.filePath();
    const raw_basename = std.fs.path.basename(disk);
    // basename 이 그대로 JS 문자열 리터럴에 들어간다 — `my"odd.worker.js` 처럼 따옴표/
    // 백슬래시가 든 파일명(실제 생성 가능)이면 합성 소스가 깨져 parse error 가 난다.
    // asset 로더가 쓰는 것과 같은 escape 를 태운다.
    const basename = graph_assets.escapeJsString(arena_alloc, raw_basename) catch {
        module.state = .ready;
        return;
    };

    module.source = std.fmt.allocPrint(arena_alloc,
        \\export default function WorkerWrapper(options) {{
        \\  return new {s}(new URL("./{s}", import.meta.url), options);
        \\}}
        \\
    , .{ ctor, basename }) catch {
        module.state = .ready;
        return;
    };
    module.module_type = .js;
    module.loader = .javascript;
}
