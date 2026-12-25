//! app/env.zig 테스트 — Vite .env 파일 우선순위/prefix + import.meta.env define.

const std = @import("std");
const env = @import("env.zig");

test "app env loader honors Vite file priority and prefixes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".env", .data = "VITE_KEY=base\nSECRET=hidden\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".env.local", .data = "VITE_KEY=local\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".env.production", .data = "VITE_KEY=prod\nZNTC_FLAG=yes\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".env.production.local", .data = "VITE_KEY=prod-local\n" });

    var env_map = try env.loadEnv(std.testing.allocator, std.testing.io, .{ .mode = "production", .env_dir = dir });
    defer env.deinitMap(&env_map, std.testing.allocator);
    try std.testing.expectEqualStrings("prod-local", env_map.get("VITE_KEY").?);
    try std.testing.expectEqualStrings("yes", env_map.get("ZNTC_FLAG").?);
    try std.testing.expect(env_map.get("SECRET") == null);
}

test "app env define includes base and import.meta.env object" {
    var env_map: env.EnvMap = .empty;
    defer env.deinitMap(&env_map, std.testing.allocator);
    try env_map.put(std.testing.allocator, try std.testing.allocator.dupe(u8, "VITE_API"), try std.testing.allocator.dupe(u8, "ok"));

    const defines = try env.envToDefine(std.testing.allocator, &env_map, "development", "/app/");
    defer env.freeDefines(std.testing.allocator, defines);

    var found_base = false;
    var found_object = false;
    for (defines) |entry| {
        if (std.mem.eql(u8, entry.key, "import.meta.env.BASE_URL")) {
            found_base = true;
            try std.testing.expectEqualStrings("\"/app/\"", entry.value);
        }
        if (std.mem.eql(u8, entry.key, "import.meta.env")) {
            found_object = true;
            try std.testing.expect(std.mem.indexOf(u8, entry.value, "\"VITE_API\":\"ok\"") != null);
        }
    }
    try std.testing.expect(found_base);
    try std.testing.expect(found_object);
}

const MemoryReader = struct {
    seen: usize = 0,

    pub fn read(self: *MemoryReader, alloc: std.mem.Allocator, name: []const u8) !?[]const u8 {
        const names = [_][]const u8{ ".env", ".env.local", ".env.dev", ".env.dev.local" };
        try std.testing.expectEqualStrings(names[self.seen], name);
        self.seen += 1;
        return switch (self.seen) {
            1 => try alloc.dupe(u8, "\xef\xbb\xbfUSER_A=old\nZNTC_TITLE=original\nUSER_B=two\nPRIVATE_KEY=hidden"),
            3 => try alloc.dupe(u8, "USER_A=last\t# comment\nZNTC_TITLE=title\nUSER_EMPTY=\nUSER_FIXED=override-me"),
            else => null,
        };
    }
};

fn loadAndDefine(alloc: std.mem.Allocator) !void {
    var reader: MemoryReader = .{};
    var shell = std.process.Environ.Map.init(alloc);
    defer shell.deinit();
    try shell.put("USER_FIXED", "");
    try shell.put("USER_SHELL_ONLY", "hidden");
    try shell.put("ZNTC_TITLE", "not-for-html");
    var html: env.EnvMap = .empty;
    defer env.deinitMap(&html, alloc);
    var map = try env.loadFrom(alloc, .{
        .mode = "dev",
        .prefixes = &.{"USER_"},
        .shell = env.shellFromMap(&shell),
        .html = &html,
    }, &reader);
    defer env.deinitMap(&map, alloc);
    try std.testing.expectEqual(@as(usize, 4), reader.seen);
    try std.testing.expectEqual(@as(usize, 4), map.count());
    try std.testing.expectEqualStrings("last", map.get("USER_A").?);
    try std.testing.expectEqualStrings("", map.get("USER_EMPTY").?);
    try std.testing.expectEqualStrings("", map.get("USER_FIXED").?);
    try std.testing.expectEqual(@as(usize, 1), html.count());
    try std.testing.expectEqualStrings("title", html.get("ZNTC_TITLE").?);
    const defines = try env.envToDefine(alloc, &map, "dev", "/");
    defer env.freeDefines(alloc, defines);
    try std.testing.expectEqualStrings("import.meta.env.USER_A", defines[5].key);
    try std.testing.expectEqualStrings("import.meta.env.USER_B", defines[6].key);
}

test "app env builds separate JS and HTML views in one pass and cleans up on allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, loadAndDefine, .{});
}

test "app env URL prefix and HTML use the same builtins as the JS object" {
    const t = std.testing;
    for (
        [_][]const u8{ "", ".", "./", "././", "/", "app", "/app", "app/", "/app/", "./app", "./app/" },
        [_][]const u8{ "/", "", "", "", "/", "/app/", "/app/", "/app/", "/app/", "/app/", "/app/" },
    ) |raw, expected| {
        const base = try env.normalizeBase(t.allocator, raw);
        defer t.allocator.free(base);
        try t.expectEqualStrings(expected, base);
        var map: env.EnvMap = .empty;
        defer map.deinit(t.allocator);
        for ([_][]const u8{ "production", "development", "staging" }) |mode| {
            const prod = std.mem.eql(u8, mode, "production");
            try t.expectEqualStrings(mode, env.htmlValue(&map, mode, base, "MODE").?);
            try t.expectEqualStrings(if (prod) "true" else "false", env.htmlValue(&map, mode, base, "PROD").?);
            try t.expectEqualStrings(if (prod) "false" else "true", env.htmlValue(&map, mode, base, "DEV").?);
            try t.expectEqualStrings("false", env.htmlValue(&map, mode, base, "SSR").?);
            try t.expectEqualStrings(expected, env.htmlValue(&map, mode, base, "BASE_URL").?);
            try t.expect(env.htmlValue(&map, mode, base, "MISSING") == null);
        }
        try map.put(t.allocator, "PROD", "file");
        try map.put(t.allocator, "BASE_URL", "");
        try t.expectEqualStrings("", env.htmlValue(&map, "production", base, "BASE_URL").?);
        try t.expectEqualStrings("file", env.htmlValue(&map, "production", base, "PROD").?);
        const defs = try env.envToDefine(t.allocator, &map, "production", base);
        defer env.freeDefines(t.allocator, defs);
        try t.expectEqualStrings("\"file\"", defs[1].value);
        try t.expectEqualStrings("\"\"", defs[4].value);
        try t.expectEqualStrings("{\"MODE\":\"production\",\"PROD\":\"file\",\"DEV\":false,\"SSR\":false,\"BASE_URL\":\"\"}", defs[5].value);
    }
}
