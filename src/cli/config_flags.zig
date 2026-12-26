//! Options of `zntc.config.json` as the arguments that say the same on the command line, so that
//! both go through one parser.
const std = @import("std");
const lib = @import("zntc_lib");

pub const Form = union(enum) {
    /// The arguments for `true` and for `false`.
    toggle: struct { ?[]const u8, ?[]const u8 },
    /// The text before a value. A list gives one argument for each value.
    each: []const u8,
    /// The text before all values of a list, with commas between them.
    joined: []const u8,
    /// The text before `key=value`, for each pair of an object.
    pairs: []const u8,
    /// A flag with its value as an argument of its own.
    apart: []const u8,
};

pub const flags = std.StaticStringMap(Form).initComptime(.{
    .{ "alias", Form{ .pairs = "--alias:" } },
    .{ "allowOverwrite", Form{ .toggle = .{ "--allow-overwrite", null } } },
    .{ "analyze", Form{ .toggle = .{ "--analyze", null } } },
    .{ "blockList", Form{ .each = "--block-list=" } },
    .{ "browserslist", Form{ .joined = "--browserslist=" } },
    .{ "cacheDir", Form{ .each = "--cache-dir=" } },
    .{ "define", Form{ .pairs = "--define:" } },
    .{ "disableHierarchicalLookup", Form{ .toggle = .{ "--disable-hierarchical-lookup", null } } },
    .{ "diskCache", Form{ .toggle = .{ "--disk-cache", null } } },
    .{ "drop", Form{ .each = "--drop=" } },
    .{ "dropLabels", Form{ .joined = "--drop-labels=" } },
    .{ "externalAlias", Form{ .pairs = "--external-alias:" } },
    .{ "fallback", Form{ .pairs = "--fallback:" } },
    .{ "globalIdentifiers", Form{ .each = "--global-identifier=" } },
    .{ "globalName", Form{ .each = "--global-name=" } },
    .{ "globals", Form{ .pairs = "--globals=" } },
    .{ "ignoreAnnotations", Form{ .toggle = .{ "--ignore-annotations", null } } },
    .{ "inject", Form{ .each = "--inject:" } },
    .{ "jobs", Form{ .each = "--jobs=" } },
    .{ "jsx", Form{ .each = "--jsx=" } },
    .{ "jsxDev", Form{ .toggle = .{ "--jsx-dev", null } } },
    .{ "jsxSideEffects", Form{ .toggle = .{ "--jsx-side-effects", null } } },
    .{ "legalComments", Form{ .each = "--legal-comments=" } },
    .{ "lineLimit", Form{ .each = "--line-limit=" } },
    .{ "loader", Form{ .pairs = "--loader:" } },
    .{ "logLevel", Form{ .each = "--log-level=" } },
    .{ "logLimit", Form{ .each = "--log-limit=" } },
    .{ "metafile", Form{ .each = "--metafile=" } },
    .{ "nodePaths", Form{ .joined = "--node-paths=" } },
    .{ "outExtension", Form{ .each = "--out-extension:.js=" } },
    .{ "outbase", Form{ .each = "--outbase=" } },
    .{ "outdir", Form{ .apart = "--outdir" } },
    .{ "outfile", Form{ .apart = "-o" } },
    .{ "outputExports", Form{ .each = "--output-exports=" } },
    .{ "packagesExternal", Form{ .toggle = .{ "--packages=external", null } } },
    .{ "platform", Form{ .each = "--platform=" } },
    .{ "polyfills", Form{ .each = "--polyfill=" } },
    .{ "preserveSymlinks", Form{ .toggle = .{ "--preserve-symlinks", null } } },
    .{ "profile", Form{ .joined = "--profile=" } },
    .{ "profileFormat", Form{ .each = "--profile-format=" } },
    .{ "profileLevel", Form{ .each = "--profile-level=" } },
    .{ "publicPath", Form{ .each = "--public-path=" } },
    .{ "pure", Form{ .each = "--pure:" } },
    .{ "resolveSymlinkSiblings", Form{ .toggle = .{ "--resolve-symlink-siblings", null } } },
    .{ "rnVersion", Form{ .each = "--rn-version=" } },
    .{ "runBeforeMain", Form{ .each = "--run-before-main=" } },
    .{ "shimMissingExports", Form{ .toggle = .{ "--shim-missing-exports", null } } },
    .{ "splitting", Form{ .toggle = .{ "--splitting", "--no-splitting" } } },
    .{ "target", Form{ .each = "--target=" } },
    .{ "tsconfigRaw", Form{ .each = "--tsconfig-raw=" } },
    .{ "watchDelay", Form{ .each = "--watch-delay=" } },
    .{ "watchExclude", Form{ .each = "--watch-exclude=" } },
    .{ "watchFolders", Form{ .each = "--watch-folder=" } },
    .{ "watchInclude", Form{ .each = "--watch-include=" } },
});

pub const server_flags = std.StaticStringMap(Form).initComptime(.{
    .{ "allowedHosts", Form{ .joined = "--allowed-hosts=" } },
    .{ "host", Form{ .apart = "--host" } },
    .{ "open", Form{ .toggle = .{ "--open", null } } },
    .{ "port", Form{ .apart = "--port" } },
});

/// Takes what has a flag out of `config`. What nobody reads is named in a warning.
pub fn take(arena: std.mem.Allocator, config: *std.json.ObjectMap, stderr: *std.Io.Writer) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    // Only says how, not whether.
    if (config.get("sourcemapMode")) |mode| if (mode == .string and config.get("sourcemap") != null and isTrue(config.get("sourcemap").?))
        try args.append(arena, try std.mem.concat(arena, u8, &.{ "--sourcemap=", mode.string }));
    for (try arena.dupe([]const u8, config.keys())) |key| {
        const value = config.get(key).?;
        if (std.mem.eql(u8, key, "server")) {
            if (value == .object) for (value.object.keys(), value.object.values()) |name, setting| {
                const form = server_flags.get(name) orelse {
                    try stderr.print("zntc: warning: zntc.config.json: 'server.{s}' is not read by the native command line\n", .{name});
                    continue;
                };
                if (!try append(arena, &args, form, setting)) try complain(stderr, name);
            };
        } else if (flags.get(key)) |form| {
            // The lists of `{ from, to }` that the host of a bundler sends keep their own way.
            if (form == .pairs and value == .array) continue;
            if (!try append(arena, &args, form, value)) try complain(stderr, key);
        } else {
            const is_field = inline for (@typeInfo(lib.transpile.ConfigOptionsDto).@"struct".field_names) |name| {
                if (std.mem.eql(u8, name, key)) break true;
            } else false;
            if (is_field) continue;
            if (!std.mem.eql(u8, key, "$schema") and !std.mem.eql(u8, key, "entryPoints"))
                try stderr.print("zntc: warning: zntc.config.json: '{s}' is not read by the native command line\n", .{key});
        }
        _ = config.orderedRemove(key);
    }
    return args.items;
}

fn complain(stderr: *std.Io.Writer, key: []const u8) !void {
    try stderr.print("zntc: warning: zntc.config.json: '{s}' has a value of the wrong type\n", .{key});
}

fn isTrue(value: std.json.Value) bool {
    return value == .bool and value.bool;
}

/// False if the value does not fit.
fn append(arena: std.mem.Allocator, args: *std.ArrayList([]const u8), form: Form, value: std.json.Value) !bool {
    if (value == .null) return true;
    switch (form) {
        .toggle => |ways| {
            if (value != .bool) return false;
            if (if (value.bool) ways[0] else ways[1]) |arg| try args.append(arena, arg);
        },
        .each => |prefix| for (if (value == .array) value.array.items else &.{value}) |item| {
            try args.append(arena, try std.mem.concat(arena, u8, &.{ prefix, try text(arena, item) orelse return false }));
        },
        .joined => |prefix| {
            const items = if (value == .array) value.array.items else &.{value};
            const texts = try arena.alloc([]const u8, items.len);
            for (items, texts) |item, *out| out.* = try text(arena, item) orelse return false;
            if (items.len > 0) try args.append(arena, try std.mem.concat(arena, u8, &.{ prefix, try std.mem.join(arena, ",", texts) }));
        },
        .pairs => |prefix| {
            if (value != .object) return false;
            for (value.object.keys(), value.object.values()) |key, item|
                try args.append(arena, try std.mem.concat(arena, u8, &.{ prefix, key, "=", try text(arena, item) orelse return false }));
        },
        .apart => |flag| {
            // `"host": true` means every interface, which is the flag alone.
            try args.append(arena, flag);
            if (!isTrue(value)) try args.append(arena, try text(arena, value) orelse return false);
        },
    }
    return true;
}

fn text(arena: std.mem.Allocator, value: std.json.Value) !?[]const u8 {
    return switch (value) {
        .string => |string| string,
        .number_string => |number| number,
        .integer => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
        .bool => |yes| if (yes) "true" else "false",
        else => null,
    };
}

test "options of the config become arguments, and the rest is named" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"target":"chrome80","define":{"A":"1"},"external":["dep"],"inject":["./a.js","./b.js"],"splitting":false,"analyze":false,
        \\ "browserslist":["chrome 60","firefox 60"],"fallback":{"fs":false},"outdir":"out","lineLimit":80,
        \\ "treeShaking":false,"server":{"port":3000,"host":true},"sourcemap":true,"sourcemapMode":"inline"}
    , .{});
    var out: std.Io.Writer.Allocating = .init(arena);
    const args = try take(arena, &config.object, &out.writer);
    const expected = [_][]const u8{
        "--sourcemap=inline",  "--target=chrome80", "--define:A=1", "--inject:./a.js", "--inject:./b.js", "--no-splitting", "--browserslist=chrome 60,firefox 60",
        "--fallback:fs=false", "--outdir",          "out",          "--line-limit=80", "--port",          "3000",           "--host",
    };
    try t.expectEqual(expected.len, args.len);
    for (expected, args) |want, got| try t.expectEqualStrings(want, got);
    try t.expectEqualStrings("zntc: warning: zntc.config.json: 'treeShaking' is not read by the native command line\n", out.written());
    // What the typed reader knows stays for it.
    try t.expect(config.object.contains("external") and !config.object.contains("define"));
}
