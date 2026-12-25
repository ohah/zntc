//! Environment policy shared by native builds and the JS API. No host access.
const std = @import("std");

pub const DefineEntry = @import("../../parser/scan_results.zig").DefineEntry;
pub const default_prefixes: []const []const u8 = &.{ "VITE_", "ZNTC_" };
// First insertion order is observable through Object.keys(import.meta.env).
pub const EnvMap = std.StringArrayHashMapUnmanaged([]const u8);

/// Translate a raw CLI or app option into the prefix used by URLs and BASE_URL.
/// The empty output for "." and "./" is already resolved and must never be parsed again.
pub fn normalizeBase(allocator: std.mem.Allocator, option: []const u8) ![]const u8 {
    if (option.len == 0) return allocator.dupe(u8, "/");
    var raw = option;
    while (std.mem.startsWith(u8, raw, "./")) raw = raw[2..];
    if (raw.len == 0 or std.mem.eql(u8, raw, ".")) return allocator.dupe(u8, "");
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    if (raw[0] != '/') try out.append(allocator, '/');
    try out.appendSlice(allocator, raw);
    if (out.items.len > 0 and out.items[out.items.len - 1] != '/') try out.append(allocator, '/');
    return try out.toOwnedSlice(allocator);
}

const Builtins = struct {
    MODE: []const u8,
    PROD: bool,
    DEV: bool,
    SSR: bool = false,
    BASE_URL: []const u8,

    fn init(mode: []const u8, base: []const u8) Builtins {
        const prod = std.mem.eql(u8, mode, "production");
        return .{ .MODE = mode, .PROD = prod, .DEV = !prod, .BASE_URL = base };
    }
};

pub fn htmlValue(map: *const EnvMap, mode: []const u8, base: []const u8, key: []const u8) ?[]const u8 {
    if (map.get(key)) |value| return value;
    const defaults = Builtins.init(mode, base);
    inline for (@typeInfo(Builtins).@"struct".field_names) |field| {
        if (std.mem.eql(u8, key, field)) {
            const value = @field(defaults, field);
            return if (@TypeOf(value) == bool) (if (value) "true" else "false") else value;
        }
    }
    return null;
}

pub fn fileNames(mode: []const u8, allocator: std.mem.Allocator) ![4][]const u8 {
    const specific = try std.fmt.allocPrint(allocator, ".env.{s}", .{mode});
    errdefer allocator.free(specific);
    const local = try std.fmt.allocPrint(allocator, ".env.{s}.local", .{mode});
    return .{ ".env", ".env.local", specific, local };
}

pub fn freeFileNames(names: [4][]const u8, allocator: std.mem.Allocator) void {
    allocator.free(names[2]);
    allocator.free(names[3]);
}

pub fn deinitMap(map: *EnvMap, allocator: std.mem.Allocator) void {
    for (map.keys(), map.values()) |key, value| {
        allocator.free(key);
        allocator.free(value);
    }
    map.deinit(allocator);
}

fn validKey(key: []const u8) bool {
    if (key.len == 0 or !(std.ascii.isAlphabetic(key[0]) or key[0] == '_')) return false;
    for (key[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

// Match JS String.trim, including a UTF-8 BOM on the first line of a file.
fn whiteSpace(b: []const u8) usize {
    if (std.ascii.isWhitespace(b[0])) return 1;
    if (b[0] < 0x80) return 0;
    const n = std.unicode.utf8ByteSequenceLength(b[0]) catch return 0;
    if (n > b.len) return 0;
    const cp = std.unicode.utf8Decode(b[0..n]) catch return 0;
    return switch (cp) {
        0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => n,
        else => 0,
    };
}

fn trim(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const n = whiteSpace(s[start..]);
        if (n == 0) break;
        start += n;
    }
    var end = s.len;
    while (end > start) {
        var i = end - 1;
        while (i > start and s[i] & 0xc0 == 0x80) i -= 1;
        if (whiteSpace(s[i..end]) != end - i) break;
        end = i;
    }
    return s[start..end];
}

fn parseValue(raw: []const u8) []const u8 {
    const value = trim(raw);
    if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[0] == value[value.len - 1])
        return value[1 .. value.len - 1];
    for (value, 0..) |c, i| {
        if (c != '#' or i == 0) continue;
        const prefix = trim(value[0..i]);
        if (prefix.len < i) return prefix;
    }
    return value;
}

fn put(alloc: std.mem.Allocator, map: *EnvMap, key: []const u8, value: []const u8) !void {
    const owned_value = try alloc.dupe(u8, value);
    errdefer alloc.free(owned_value);
    if (map.getPtr(key)) |existing| {
        alloc.free(existing.*);
        existing.* = owned_value;
    } else {
        const owned_key = try alloc.dupe(u8, key);
        errdefer alloc.free(owned_key);
        try map.put(alloc, owned_key, owned_value);
    }
}

// HTML template tokens have their own fixed prefix and never see shell values.
// Both views come from one read, including when a custom JS prefix excludes ZNTC_.
pub fn merge(alloc: std.mem.Allocator, map: *EnvMap, content: []const u8, prefixes: []const []const u8, html: ?*EnvMap) !void {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = trim(line[0..eq]);
        if (!validKey(key) or std.mem.eql(u8, key, "__proto__")) continue;
        const value = parseValue(line[eq + 1 ..]);
        if (html) |tokens| {
            if (std.mem.startsWith(u8, key, "ZNTC_")) try put(alloc, tokens, key, value);
        }
        for (prefixes) |prefix| {
            if (std.mem.startsWith(u8, key, prefix)) {
                try put(alloc, map, key, value);
                break;
            }
        }
    }
}

pub fn freeDefines(allocator: std.mem.Allocator, defines: []DefineEntry) void {
    for (defines) |entry| {
        allocator.free(entry.key);
        allocator.free(entry.value);
    }
    allocator.free(defines);
}

fn appendField(alloc: std.mem.Allocator, list: *std.ArrayList(DefineEntry), object: *std.ArrayList(u8), key: []const u8, value: anytype) !void {
    const name = try std.fmt.allocPrint(alloc, "import.meta.env.{s}", .{key});
    errdefer alloc.free(name);
    const encoded = try std.json.Stringify.valueAlloc(alloc, value, .{});
    errdefer alloc.free(encoded);
    const quoted = try std.json.Stringify.valueAlloc(alloc, key, .{});
    defer alloc.free(quoted);
    if (object.items.len > 1) try object.append(alloc, ',');
    try object.appendSlice(alloc, quoted);
    try object.append(alloc, ':');
    try object.appendSlice(alloc, encoded);
    try list.append(alloc, .{ .key = name, .value = encoded });
}

/// Use the same encoded value in individual replacements and the full object.
/// Explicit env keys override built-ins once, including booleans supplied as strings.
pub fn envToDefine(alloc: std.mem.Allocator, env_map: *const EnvMap, mode: []const u8, base_url: []const u8) ![]DefineEntry {
    var list: std.ArrayList(DefineEntry) = .empty;
    errdefer {
        for (list.items) |entry| {
            alloc.free(entry.key);
            alloc.free(entry.value);
        }
        list.deinit(alloc);
    }
    var object: std.ArrayList(u8) = .empty;
    defer object.deinit(alloc);
    try object.append(alloc, '{');
    const defaults = Builtins.init(mode, base_url);
    inline for (@typeInfo(Builtins).@"struct".field_names) |field| {
        if (env_map.get(field)) |value| {
            try appendField(alloc, &list, &object, field, value);
        } else {
            try appendField(alloc, &list, &object, field, @field(defaults, field));
        }
    }
    for (env_map.keys(), env_map.values()) |key, value| {
        inline for (@typeInfo(Builtins).@"struct".field_names) |field| {
            if (std.mem.eql(u8, key, field)) break;
        } else {
            if (!std.mem.eql(u8, key, "__proto__")) try appendField(alloc, &list, &object, key, value);
        }
    }
    try object.append(alloc, '}');
    try list.ensureUnusedCapacity(alloc, 1);
    {
        const name = try alloc.dupe(u8, "import.meta.env");
        errdefer alloc.free(name);
        list.appendAssumeCapacity(.{ .key = name, .value = try object.toOwnedSlice(alloc) });
    }
    return list.toOwnedSlice(alloc);
}
