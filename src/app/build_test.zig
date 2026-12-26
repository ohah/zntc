//! app/build.zig 테스트 — HTML/asset rewrite, dev prepare, CSS path 보존/충돌.

const std = @import("std");
const build = @import("build.zig");

const one_script = blk: {
    var options = build.default_bundle;
    options.code_splitting = false;
    break :blk options;
};

/// A script or sheet of a build, found by its name without the hash.
const Built = struct {
    arena: std.heap.ArenaAllocator,
    /// As the page links it: `src/main-1a2b3c4d.css`.
    name: []const u8,
    text: []const u8,

    fn read(root: std.Io.Dir, wanted: []const u8) !Built {
        const io = std.testing.io;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const extension = std.fs.path.extension(wanted);
        const stem = std.fs.path.stem(wanted);
        const folder = std.fs.path.dirname(wanted) orelse "";
        var dir = try root.openDir(io, try std.fs.path.join(a, &.{ "dist", folder }), .{ .iterate = true });
        defer dir.close(io);
        var files = dir.iterate();
        while (try files.next(io)) |entry| {
            if (entry.name.len != stem.len + "-12345678".len + extension.len) continue;
            if (!std.mem.startsWith(u8, entry.name, stem) or !std.mem.endsWith(u8, entry.name, extension)) continue;
            const text = try dir.readFileAlloc(io, entry.name, a, .limited(1024 * 1024));
            const name = try std.mem.join(a, if (folder.len > 0) "/" else "", &.{ folder, entry.name });
            return .{ .arena = arena, .name = name, .text = text };
        }
        return error.FileNotFound;
    }

    fn deinit(self: *Built) void {
        self.arena.deinit();
    }

    fn expectLinked(self: *const Built, html: []const u8, comptime base: []const u8, comptime suffix: []const u8) !void {
        const link = try std.mem.concat(std.testing.allocator, u8, &.{ "href=\"" ++ base, self.name, suffix ++ "\"" });
        defer std.testing.allocator.free(link);
        try std.testing.expect(std.mem.indexOf(u8, html, link) != null);
    }
};

test "app build emits rewritten html and public files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "src");
    try tmp.dir.createDirPath(std.testing.io, "public");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "index.html", .data = "<title>%VITE_TITLE%</title><link rel=\"icon\" href=\"/favicon.svg\"><script type=\"module\" src=\"/src/main.ts\"></script>" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/main.ts", .data = "console.log(import.meta.env.VITE_TITLE, import.meta.env.BASE_URL);" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".env.production", .data = "VITE_TITLE=ZNTC App\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "public/favicon.svg", .data = "<svg></svg>" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    const output_count = try build.buildApp(std.testing.allocator, std.testing.io, .{ .root = root, .base = "/app/" });
    try std.testing.expect(output_count >= 3);

    const html_path = try std.fs.path.join(std.testing.allocator, &.{ root, "dist", "index.html" });
    defer std.testing.allocator.free(html_path);
    const html = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, html_path, std.testing.allocator, std.Io.Limit.limited(1024 * 1024));
    defer std.testing.allocator.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, "ZNTC App") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "/app/main-") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, ".js") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "/app/favicon.svg") != null);
}

test "app dev prepare emits html and returns script entry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "src");
    try tmp.dir.createDirPath(std.testing.io, "public");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "index.html", .data = "<title>%VITE_TITLE%</title><script type=\"module\" src=\"/src/main.ts\"></script>" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/main.ts", .data = "console.log(import.meta.env.VITE_TITLE);" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".env.development", .data = "VITE_TITLE=Dev App\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "public/favicon.svg", .data = "<svg></svg>" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var result = try build.prepareDev(std.testing.allocator, std.testing.io, .{ .root = root, .base = "/app/" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.endsWith(u8, result.entry_paths[0], "src/main.ts"));

    const html_path = try std.fs.path.join(std.testing.allocator, &.{ root, ".zntc-dev", "index.html" });
    defer std.testing.allocator.free(html_path);
    const html = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, html_path, std.testing.allocator, std.Io.Limit.limited(1024 * 1024));
    defer std.testing.allocator.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, "Dev App") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "/app/bundle.js") != null);
}

test "app build rewrites stylesheet url assets and relative html assets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "src");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "index.html", .data = "<link rel=\"stylesheet\" href=\"/src/style.css?v=1\"><img src=\"/src/logo.png?raw#x\"><script type=\"module\" src=\"/src/main.ts\"></script>" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/main.ts", .data = "console.log('x');" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/style.css", .data = ".hero{background:url('./bg.png?v=2#hash')}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/bg.png", .data = "bg" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/logo.png", .data = "logo" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    _ = try build.buildApp(std.testing.allocator, std.testing.io, .{ .root = root, .base = "/app/", .public_dir = null });

    // stylesheet 는 source root-기준 relative path 로 emit (dist/src/style-<hash>.css).
    var style = try Built.read(tmp.dir, "src/style.css");
    defer style.deinit();
    try std.testing.expect(std.mem.indexOf(u8, style.text, "url(\"/app/bg.png?v=2#hash\")") != null);

    const html_path = try std.fs.path.join(std.testing.allocator, &.{ root, "dist", "index.html" });
    defer std.testing.allocator.free(html_path);
    const html = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, html_path, std.testing.allocator, std.Io.Limit.limited(1024 * 1024));
    defer std.testing.allocator.free(html);
    try style.expectLinked(html, "/app/", "?v=1");
    try std.testing.expect(std.mem.indexOf(u8, html, "src=\"/app/logo.png?raw#x\"") != null);

    try tmp.dir.access(std.testing.io, "dist/bg.png", .{});
    try tmp.dir.access(std.testing.io, "dist/logo.png", .{});
}

test "app build leaves module scripts of other sites to the browser" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = std.testing;
    const external = "<script type=\"module\" src=\"https://cdn.example/x.js\"></script>";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "index.html", .data = external ++ "<script type=\"module\" src=\"/m.js\"></script><script type=\"module\" src=\"./m.js\"></script>" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "m.js", .data = "console.log(1);" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    _ = try build.buildApp(t.allocator, t.io, .{ .root = root });
    const html = try tmp.dir.readFileAlloc(t.io, "dist/index.html", t.allocator, .limited(4096));
    defer t.allocator.free(html);
    try t.expect(std.mem.indexOf(u8, html, external) != null);
    // One file has one output, however the page spells its address.
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, html, "src=\"/m-"));
}

test "app build lists stylesheets that the host has to prepare, and writes nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = std.testing;
    try tmp.dir.createDirPath(t.io, "app/src");
    for ([_][2][]const u8{
        .{ "app/index.html", "<link rel=\"stylesheet\" href=\"./src/own.css\"><script type=\"module\" src=\"/src/m.js\"></script>" },
        .{ "app/src/own.css", "@import '../../linked.css'; .own { color: red }" },
        .{ "app/src/m.js", "import '../../used.css'; import '../../look.scss'; import '../../card.module.css'; import './own.css';" },
        .{ "linked.css", "@import './nested.scss';" },
        .{ "nested.scss", "" },
        .{ "used.css", "" },
        .{ "look.scss", "" },
        .{ "card.module.css", "" },
    }) |file| try tmp.dir.writeFile(t.io, .{ .sub_path = file[0], .data = file[1] });
    const root = try tmp.dir.realPathFileAlloc(t.io, "app", t.allocator);
    defer t.allocator.free(root);

    for ([_]bool{ true, false }) |plain_css| {
        var styles: build.UnpreparedStyles = .{ .allocator = t.allocator, .plain_css = plain_css };
        defer styles.deinit();
        _ = try build.buildApp(t.allocator, t.io, .{ .root = root, .unprepared = &styles });
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "app/dist", .{}));
        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(t.allocator);
        for (styles.paths.items) |path| {
            try names.appendSlice(t.allocator, std.fs.path.basename(path));
            try names.append(t.allocator, ' ');
        }
        for ([_][]const u8{ "look.scss ", "card.module.css ", "nested.scss " }) |name|
            try t.expect(std.mem.indexOf(u8, names.items, name) != null);
        for ([_][]const u8{ "used.css ", "linked.css " }) |name|
            try t.expectEqual(plain_css, std.mem.indexOf(u8, names.items, name) != null);
        try t.expect(std.mem.indexOf(u8, names.items, "own.css") == null);
    }
}

test "app build reads what the host has prepared, under the names of the sources" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = std.testing;
    for ([_][2][]const u8{
        .{ "app/index.html", "<link rel=\"stylesheet\" href=\"/src/page.scss\"><script type=\"module\" src=\"/src/m.js\"></script>" },
        .{ "app/src/page.scss", "RAW" },
        .{ "app/src/m.js", "import s from './card.module.css'; import './plain.css'; console.log(s); import('../../shared/look.scss');" },
        .{ "app/src/card.module.css", "RAW" },
        .{ "app/src/plain.css", "RAW" },
        .{ "app/src/icon.svg", "<svg/>" },
        .{ "shared/look.scss", "RAW" },
        .{ "base/app/src/page.css", "@import './part.css'; .page { background: url(./icon.svg) }" },
        .{ "base/app/src/page.css.js", "import './page.css';" },
        .{ "base/app/src/part.css", ".part { color: red }" },
        .{ "base/app/src/card.module.css.js", "import './card.module.zntc.css'; export default 'CARD';" },
        .{ "base/app/src/card.module.zntc.css", ".card { color: red }" },
        .{ "base/app/src/plain.css", ".plain { background: url(./icon.svg) }" },
        .{ "base/shared/look.css.js", "import './look.css';" },
        .{ "base/shared/look.css", ".look { color: red }" },
    }) |file| {
        try tmp.dir.createDirPath(t.io, std.fs.path.dirname(file[0]).?);
        try tmp.dir.writeFile(t.io, .{ .sub_path = file[0], .data = file[1] });
    }
    const top = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(top);
    const root = try std.fs.path.join(t.allocator, &.{ top, "app" });
    defer t.allocator.free(root);
    const base = try std.fs.path.join(t.allocator, &.{ top, "base" });
    defer t.allocator.free(base);
    const with_sep = try std.mem.concat(t.allocator, u8, &.{ top, std.fs.path.sep_str });
    defer t.allocator.free(with_sep);

    var bundle = build.default_bundle;
    bundle.prepared_styles = .{ .base = base, .top = with_sep, .root = root, .plain_css = true };
    var unprepared: build.UnpreparedStyles = .{ .allocator = t.allocator, .plain_css = true };
    defer unprepared.deinit();
    _ = try build.buildApp(t.allocator, t.io, .{ .root = root, .bundle = bundle, .unprepared = &unprepared });
    try t.expectEqual(0, unprepared.paths.items.len);

    var dist = try tmp.dir.openDir(t.io, "app/dist", .{ .iterate = true });
    defer dist.close(t.io);
    var walker = try dist.walk(t.allocator);
    defer walker.deinit();
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(t.allocator);
    while (try walker.next(t.io)) |entry| {
        if (entry.kind != .file) continue;
        const text = try dist.readFileAlloc(t.io, entry.path, t.allocator, .limited(1 << 20));
        defer t.allocator.free(text);
        try all.appendSlice(t.allocator, entry.path);
        try all.appendSlice(t.allocator, text);
    }
    for ([_][]const u8{ ".page {", ".part {", ".card {", ".plain {", ".look {", "CARD", "data:image/svg", "//#region card.module.css.js" }) |text| {
        errdefer std.debug.print("{s} is not in\n{s}\n", .{ text, all.items });
        try t.expect(std.mem.indexOf(u8, all.items, text) != null);
    }
    for ([_][]const u8{ "RAW", base }) |text| try t.expect(std.mem.indexOf(u8, all.items, text) == null);
}

test "app build does not collide when bundler emits CSS that HTML also references" {
    // entry main.ts 가 import './main.css' 하고 HTML 도 같은 파일을 link 로 참조하는 시나리오.
    // bundler 는 entry basename 기반으로 main.css 를 asset_output 으로 emit (splitting=false 이면
    // entry_names = "[name]") → reserved 에 main.css 등록. HTML stylesheet 의 source 는
    // root-기준 relative path "src/main.css" 로 별도 emit 되므로 충돌하지 않는다 (서로 다른 path).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "src");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "index.html",
        .data = "<link rel=\"stylesheet\" href=\"/src/main.css\"><script type=\"module\" src=\"/src/main.ts\"></script>",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/main.ts", .data = "import './main.css';\nconsole.log('x');" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/main.css", .data = ".hero{color:red}" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    _ = try build.buildApp(std.testing.allocator, std.testing.io, .{
        .root = root,
        .base = "/",
        .public_dir = null,
        .bundle = one_script,
    });

    const html_path = try std.fs.path.join(std.testing.allocator, &.{ root, "dist", "index.html" });
    defer std.testing.allocator.free(html_path);
    const html = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, html_path, std.testing.allocator, std.Io.Limit.limited(1024 * 1024));
    defer std.testing.allocator.free(html);
    var linked = try Built.read(tmp.dir, "src/main.css");
    defer linked.deinit();
    try linked.expectLinked(html, "/", "");
    var bundled = try Built.read(tmp.dir, "main.css");
    defer bundled.deinit();
    try bundled.expectLinked(html, "/", "");
}

test "app build preserves nested CSS source path (no basename collision)" {
    // 서브디렉토리에 같은 basename 의 CSS 파일을 두 개 두면, root-기준 relative path 가
    // 보존되어 outdir/src/a/style-<hash>.css 와 outdir/src/b/style-<hash>.css 로 분리 emit 된다.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "src/a");
    try tmp.dir.createDirPath(std.testing.io, "src/b");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "index.html",
        .data = "<link rel=\"stylesheet\" href=\"/src/a/style.css\"><link rel=\"stylesheet\" href=\"/src/b/style.css\"><script type=\"module\" src=\"/src/main.ts\"></script>",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/main.ts", .data = "console.log('x');" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/a/style.css", .data = ".a{color:red}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/b/style.css", .data = ".b{color:blue}" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    _ = try build.buildApp(std.testing.allocator, std.testing.io, .{ .root = root, .base = "/", .public_dir = null });

    var a_css = try Built.read(tmp.dir, "src/a/style.css");
    defer a_css.deinit();
    var b_css = try Built.read(tmp.dir, "src/b/style.css");
    defer b_css.deinit();

    const html_path = try std.fs.path.join(std.testing.allocator, &.{ root, "dist", "index.html" });
    defer std.testing.allocator.free(html_path);
    const html = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, html_path, std.testing.allocator, std.Io.Limit.limited(1024 * 1024));
    defer std.testing.allocator.free(html);
    try a_css.expectLinked(html, "/", "");
    try b_css.expectLinked(html, "/", "");
    try std.testing.expect(std.mem.indexOf(u8, a_css.text, ".a") != null);
}

test "app build takes paths and JSX from the tsconfig closest to the entry" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "src");
    const files = [_][2][]const u8{
        .{ "index.html", "<script type=\"module\" src=\"/src/main.tsx\"></script>" },
        .{ "tsconfig.json", "{\"compilerOptions\":{\"jsx\":\"preserve\",\"jsxFactory\":\"h\",\"paths\":{\"@/*\":[\"./src/*\"]}}}" },
        .{ "src/main.tsx", "import { label } from '@/label'; console.log(<b>{label}</b>);" },
        .{ "src/label.ts", "export const label = 'FROM_PATHS';" },
    };
    for (files) |file| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file[0], .data = file[1] });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);

    // First the app's own tsconfig, then a closer one, then an option of the build.
    var options: build.AppBuildOptions = .{ .root = root, .public_dir = null, .bundle = one_script, .clean = true };
    for ([_][]const u8{ "h(\"b\"", "near(\"b\"", "own(\"b\"" }, 0..) |expected, round| {
        if (round == 1) try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/tsconfig.json", .data = "{\"extends\":\"../tsconfig.json\",\"compilerOptions\":{\"jsxFactory\":\"near\"}}" });
        if (round == 2) options.explicit.jsx_factory = "own";
        _ = try build.buildApp(allocator, std.testing.io, options);
        var js = try Built.read(tmp.dir, "main.js");
        defer js.deinit();
        try std.testing.expect(std.mem.indexOf(u8, js.text, "FROM_PATHS") != null);
        try std.testing.expect(std.mem.indexOf(u8, js.text, expected) != null);
    }
}

test "app build hands the options of a bundle on, apart from what the page decides" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const files = [_][2][]const u8{
        .{ "index.html", "<link rel=\"stylesheet\" href=\"/css/page.css\"><script type=\"module\" src=\"/main.js\"></script>" },
        .{ "css/page.css", ".page{color:red}" },
        .{ "main.js", "import { dep } from 'dep'; debugger; console.log(window.a?.b, dep);" },
    };
    try tmp.dir.createDirPath(t.io, "css");
    for (files) |file| try tmp.dir.writeFile(t.io, .{ .sub_path = file[0], .data = file[1] });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);

    var options = build.default_bundle;
    options.format = .cjs;
    options.platform = .node;
    options.unsupported = @import("../transformer/compat.zig").fromESTarget(.es2015);
    options.external = &.{"dep"};
    options.drop_debugger = true;
    options.entry_names = "E-[name]";
    options.css_names = "S/[name]";
    _ = try build.buildApp(t.allocator, t.io, .{ .root = root, .public_dir = null, .bundle = options });

    const js = try tmp.dir.readFileAlloc(t.io, "dist/E-main.js", t.allocator, .limited(1024 * 1024));
    defer t.allocator.free(js);
    try t.expect(std.mem.indexOf(u8, js, "?.") == null);
    try t.expect(std.mem.indexOf(u8, js, "debugger") == null);
    try t.expect(std.mem.indexOf(u8, js, "from\"dep\"") != null or std.mem.indexOf(u8, js, "from \"dep\"") != null);
    try t.expect(std.mem.indexOf(u8, js, "require(") == null);
    const html = try tmp.dir.readFileAlloc(t.io, "dist/index.html", t.allocator, .limited(4096));
    defer t.allocator.free(html);
    try t.expect(std.mem.indexOf(u8, html, "src=\"/E-main.js\"") != null);
    try t.expect(std.mem.indexOf(u8, html, "href=\"/S/css/page.css\"") != null);
}

test "app environment uses one declared-key shell snapshot for HTML and JavaScript" {
    const t = std.testing;
    const env = @import("env.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "config");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "index.html", .data = "<title>%CUSTOM_TITLE%:%CUSTOM_EMPTY%:%VITE_HIDDEN%:%CUSTOM_UNDECLARED%</title><script type=\"module\" src=\"/main.js\"></script>" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "main.js", .data = "console.log(import.meta.env.CUSTOM_TITLE, import.meta.env.CUSTOM_EMPTY, import.meta.env);" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".env", .data = "CUSTOM_TITLE=wrong-dir\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config/.env.staging.local", .data = "CUSTOM_TITLE=from-file\nCUSTOM_EMPTY=from-file\nVITE_HIDDEN=file-secret\n" });
    const a = t.allocator;
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    const dir = try tmp.dir.realPathFileAlloc(t.io, "config", a);
    defer a.free(dir);
    var shell = std.process.Environ.Map.init(a);
    defer shell.deinit();
    try shell.put("CUSTOM_TITLE", "from-shell");
    try shell.put("CUSTOM_EMPTY", "");
    try shell.put("VITE_HIDDEN", "shell-secret");
    try shell.put("CUSTOM_UNDECLARED", "undeclared-secret");
    _ = try build.buildApp(a, t.io, .{
        .root = root,
        .mode = "staging",
        .env_dir = dir,
        .env_prefixes = &.{"CUSTOM_"},
        .shell = env.shellFromMap(&shell),
        .bundle = one_script,
    });
    const html = try tmp.dir.readFileAlloc(t.io, "dist/index.html", a, .limited(4096));
    defer a.free(html);
    var script = try Built.read(tmp.dir, "main.js");
    defer script.deinit();
    const js = script.text;
    try t.expect(std.mem.indexOf(u8, html, "<title>from-shell::%VITE_HIDDEN%:%CUSTOM_UNDECLARED%</title>") != null);
    try t.expect(std.mem.indexOf(u8, js, "from-shell") != null);
    for ([_][]const u8{ "from-file", "wrong-dir", "file-secret", "shell-secret", "undeclared-secret" }) |leak| {
        try t.expect(std.mem.indexOf(u8, js, leak) == null);
        try t.expect(std.mem.indexOf(u8, html, leak) == null);
    }
}

test "app environment borrows resolved values, including empty maps, without a second shell lookup" {
    const t = std.testing;
    const env = @import("env.zig");
    const Probe = struct {
        fn fail(_: *const anyopaque, _: std.mem.Allocator, _: []const u8) !?[]const u8 {
            return error.UnexpectedShellLookup;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "index.html", .data = "<title>%VITE_TITLE%:%MODE%</title><script type=\"module\" src=\"/main.js\"></script>" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "main.js", .data = "console.log(import.meta.env.VITE_TITLE);" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".env", .data = "VITE_TITLE=from-file\n" });
    const a = t.allocator;
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    var map: env.EnvMap = .empty;
    defer map.deinit(a);
    const shell: env.Shell = .{ .context = &map, .lookup = Probe.fail };
    var empty = try build.prepareDev(a, t.io, .{ .root = root, .shell = shell, .env_values = &map });
    defer empty.deinit(a);
    const initial = try tmp.dir.readFileAlloc(t.io, ".zntc-dev/index.html", a, .limited(4096));
    defer a.free(initial);
    try t.expect(std.mem.indexOf(u8, initial, "%VITE_TITLE%:development") != null);
    try map.put(a, "VITE_TITLE", "from-workspace");
    try map.put(a, "MODE", "custom-mode");
    _ = try build.buildApp(a, t.io, .{ .root = root, .shell = shell, .env_values = &map, .bundle = one_script });
    var ready = try build.prepareDev(a, t.io, .{ .root = root, .shell = shell, .env_values = &map });
    defer ready.deinit(a);
    map.clearRetainingCapacity();
    for ([_][]const u8{ "dist/index.html", ".zntc-dev/index.html" }) |path| {
        const html = try tmp.dir.readFileAlloc(t.io, path, a, .limited(4096));
        defer a.free(html);
        try t.expect(std.mem.indexOf(u8, html, "<title>from-workspace:custom-mode</title>") != null);
    }
    var script = try Built.read(tmp.dir, "main.js");
    defer script.deinit();
    const js = script.text;
    try t.expect(std.mem.indexOf(u8, js, "from-workspace") != null);
    for (ready.defines) |entry| {
        if (std.mem.eql(u8, entry.key, "import.meta.env.VITE_TITLE")) {
            try t.expectEqualStrings("\"from-workspace\"", entry.value);
            break;
        }
    } else return error.MissingDefinition;
}

test "app environment protects absent mode-local candidates before dev writes or cleaning" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "public");
    try tmp.dir.createDirPath(t.io, "out");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "index.html", .data = "<script type=\"module\" src=\"/main.js\"></script>" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "main.js", .data = "console.log(1);" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "public/.env.special.local", .data = "VITE_TITLE=unsafe" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "out/untouched", .data = "keep" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const dir = try tmp.dir.realPathFileAlloc(t.io, "out", t.allocator);
    defer t.allocator.free(dir);
    var options: build.AppDevPrepareOptions = .{ .root = root, .outdir = "out", .env_dir = dir, .mode = "special" };
    try t.expectError(error.WouldOverwriteInput, build.prepareDev(t.allocator, t.io, options));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out/.env.special.local", .{}));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "out/index.html", .{}));
    options.public_dir = null;
    options.clean = true;
    try t.expectError(error.UnsafeCleanDirectory, build.prepareDev(t.allocator, t.io, options));
    try tmp.dir.access(t.io, "out/untouched", .{});
}

test "app dev relative base updates linked CSS without replacing HTML or cleaning twice" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "a/b");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "index.html", .data = "<title>[%BASE_URL%]</title><link rel=\"stylesheet\" href=\"/a/b/page.css?v\"><script type=\"module\" src=\"/entry.js\"></script>" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "entry.js", .data = "console.log(import.meta.env.BASE_URL)" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a/b/page.css", .data = ".x{background:url(../bg.png?one#x)}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a/bg.png", .data = "background" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    var options = build.AppDevPrepareOptions{ .root = root, .clean = true, .base = ".", .emit_defines = false };
    var prepared = try build.prepareDev(t.allocator, t.io, options);
    defer prepared.deinit(t.allocator);
    try t.expectEqual(0, prepared.defines.len);
    try t.expectEqual(1, prepared.stylesheets.len);
    try t.expectEqualStrings("a/b/page.css", prepared.stylesheets[0].output);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".zntc-dev/index.html", .data = "active HMR client" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a/b/page.css", .data = ".x{background:url(../bg.png?two#x)}" });
    options.styles_only = true;
    var updated = try build.prepareDev(t.allocator, t.io, options);
    defer updated.deinit(t.allocator);
    const html = try tmp.dir.readFileAlloc(t.io, ".zntc-dev/index.html", t.allocator, .limited(4096));
    defer t.allocator.free(html);
    try t.expectEqualStrings("active HMR client", html);
    const style = try tmp.dir.readFileAlloc(t.io, ".zntc-dev/a/b/page.css", t.allocator, .limited(4096));
    defer t.allocator.free(style);
    try t.expectEqualStrings(".x{background:url(\"../../bg.png?two#x\")}", style);
}

test "app dev can republish the page without copying public files again" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "public");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "index.html", .data = "<title>one</title><script type=\"module\" src=\"/entry.js\"></script>" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "entry.js", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "public/robots.txt", .data = "one" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    var options = build.AppDevPrepareOptions{ .root = root, .emit_defines = false };
    var first = try build.prepareDev(t.allocator, t.io, options);
    defer first.deinit(t.allocator);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "index.html", .data = "<title>two</title><script type=\"module\" src=\"/entry.js\"></script>" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "public/robots.txt", .data = "two" });
    options.copy_public = false;
    var second = try build.prepareDev(t.allocator, t.io, options);
    defer second.deinit(t.allocator);
    const html = try tmp.dir.readFileAlloc(t.io, ".zntc-dev/index.html", t.allocator, .limited(4096));
    defer t.allocator.free(html);
    try t.expect(std.mem.indexOf(u8, html, "<title>two</title>") != null);
    const robots = try tmp.dir.readFileAlloc(t.io, ".zntc-dev/robots.txt", t.allocator, .limited(64));
    defer t.allocator.free(robots);
    try t.expectEqualStrings("one", robots);
}

test "app publishes classic scripts as files and leaves unknown addresses alone" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "public");
    try tmp.dir.createDirPath(t.io, "a");
    try tmp.dir.createDirPath(t.io, "b");
    const tags = [_][2][]const u8{
        .{ "/a/lib.js?v=1", "/demo/lib.js?v=1" },
        .{ "./b/lib.js", "/demo/lib-" },
        .{ "/env.js", "/demo/env.js" },
        .{ "env.js", "env.js" },
        .{ "/backend.js", "/backend.js" },
        .{ "./later.js", "./later.js" },
        .{ "https://cdn.test/x.js", "https://cdn.test/x.js" },
        .{ "%VITE_CDN%/sdk.js", "/cdn/sdk.js" },
    };
    var page: std.ArrayList(u8) = .empty;
    defer page.deinit(t.allocator);
    for (tags) |tag| {
        try page.appendSlice(t.allocator, "<script src=\"");
        try page.appendSlice(t.allocator, tag[0]);
        try page.appendSlice(t.allocator, "\"></script>");
    }
    try page.appendSlice(t.allocator, "<script type=\"module\" src=\"/entry.js\"></script>");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "index.html", .data = page.items });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".env", .data = "VITE_CDN=/cdn\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "entry.js", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a/lib.js", .data = "first" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b/lib.js", .data = "second" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "public/env.js", .data = "public" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);

    _ = try build.buildApp(t.allocator, t.io, .{ .root = root, .base = "/demo/" });
    var prepared = try build.prepareDev(t.allocator, t.io, .{ .root = root, .base = "/demo/" });
    defer prepared.deinit(t.allocator);
    for ([_][]const u8{ "dist", ".zntc-dev" }) |outdir| {
        var out = try tmp.dir.openDir(t.io, outdir, .{});
        defer out.close(t.io);
        const html = try out.readFileAlloc(t.io, "index.html", t.allocator, .limited(4096));
        defer t.allocator.free(html);
        var rest: []const u8 = html;
        for (tags) |tag| {
            const start = (std.mem.indexOf(u8, rest, "src=\"") orelse return error.MissingScript) + 5;
            rest = rest[start..];
            try t.expect(std.mem.startsWith(u8, rest, tag[1]));
        }
        const script = try out.readFileAlloc(t.io, "lib.js", t.allocator, .limited(64));
        defer t.allocator.free(script);
        try t.expectEqualStrings("first", script);
    }

    // A server watches the sources, including the ones it still waits for.
    for ([_][]const u8{ "a/lib.js", "b/lib.js", "backend.js", "later.js" }) |name| {
        const path = try std.fs.path.resolve(t.allocator, &.{ root, name });
        defer t.allocator.free(path);
        for (prepared.assets) |source| {
            if (std.mem.eql(u8, source, path)) break;
        } else return error.MissingAsset;
    }
    try t.expectEqual(1, prepared.public_files.len);
    try t.expectEqualStrings("env.js", prepared.public_files[0]);
}

test "app HTML borrows only tag URLs and cleans up partial scans on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkHtmlRefs, .{});
}

fn checkHtmlRefs(allocator: std.mem.Allocator) !void {
    const t = std.testing;
    const markup = @import("html.zig");
    const source =
        \\<!-- <img src="/ignored"> --><img-other src="/other">
        \\<script>const html = '<img src="/ignored">';</script>
        \\<title><img src="/ignored"></title><textarea><img src="/ignored"></textarea>
        \\<IMG alt='> src="/wrong"' data-src="/lazy" SRC="/right">
        \\<link href="/app.css" rel="stylesheet"><script src=/main.js type=module></script>
        \\<link rel="preload" href="/right"><img srcset="/right 1x,/right?q 2x, /right, data:x,/right 3x">
        \\<a href="/right/more" title="see /right">/right</a>
        \\<script src='/classic.js' defer></script><script type=text/javascript src=typed.js></script>
    ;
    var entry = try markup.parse(allocator, source);
    defer entry.deinit(allocator);
    try t.expectEqual(1, entry.asset_refs.items.len);
    try t.expectEqualStrings("/right", entry.asset_refs.items[0]);
    try t.expectEqualStrings("/app.css", entry.stylesheets.items[0]);
    try t.expectEqual(1, entry.module_scripts.items.len);
    try t.expectEqualStrings("/main.js", entry.module_scripts.items[0]);
    try t.expectEqual(2, entry.classic_scripts.items.len);
    try t.expectEqualStrings("/classic.js", entry.classic_scripts.items[0]);
    try t.expectEqualStrings("typed.js", entry.classic_scripts.items[1]);
    var edits = markup.Edits{ .allocator = allocator, .source = source };
    defer edits.deinit();
    try edits.replaceUrl(entry.module_scripts.items[0], "/demo/", "bundle.js", "");
    try edits.replaceUrl(entry.asset_refs.items[0], "/demo/", "right", "");
    try edits.repeat(entry.values.items);
    const html = try edits.render(&.empty, "development", "/demo/");
    defer allocator.free(html);
    try t.expect(std.mem.indexOf(u8, html, "SRC=\"/demo/right\"") != null);
    try t.expect(std.mem.indexOf(u8, html, "src=/demo/bundle.js") != null);
    try t.expect(std.mem.indexOf(u8, html, "src=\"/wrong\"") != null);
    // Exact attribute values and srcset candidates follow the resolved URL.
    try t.expect(std.mem.indexOf(u8, html, "rel=\"preload\" href=\"/demo/right\"") != null);
    try t.expect(std.mem.indexOf(u8, html, "srcset=\"/demo/right 1x,/right?q 2x, /demo/right, data:x,/right 3x\"") != null);
    try t.expect(std.mem.indexOf(u8, html, "<a href=\"/right/more\" title=\"see /right\">/right</a>") != null);
}
