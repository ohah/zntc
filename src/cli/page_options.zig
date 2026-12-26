//! Options of a bundle that an HTML page decides itself. A flag for one is an error. One in the config
//! is left out with a warning, because one config serves several commands.
const std = @import("std");

const Decided = struct {
    name: []const u8,
    /// Says what happens instead.
    reason: []const u8,
    /// The value that asks for nothing else.
    same: union(enum) { nothing, yes, text: []const u8 } = .nothing,
};

const esm = "the scripts of a page are always ES modules";
const browser = "a page is always built for a browser";
const files = "a page has several files with names of their own, --outdir says where they go";
const joined = "the scripts of a page are always joined";

const decided = [_]Decided{
    .{ .name = "entryPoints", .reason = "the scripts that the page names are the entries" },
    .{ .name = "format", .reason = esm, .same = .{ .text = "esm" } },
    .{ .name = "outputExports", .reason = esm },
    .{ .name = "globalName", .reason = esm },
    .{ .name = "globals", .reason = esm },
    .{ .name = "platform", .reason = browser, .same = .{ .text = "browser" } },
    .{ .name = "rnVersion", .reason = browser },
    .{ .name = "outfile", .reason = files },
    .{ .name = "output", .reason = files },
    .{ .name = "preserveModules", .reason = joined },
    .{ .name = "preserveModulesRoot", .reason = joined },
    .{ .name = "scopeHoist", .reason = joined, .same = .yes },
    .{ .name = "write", .reason = "a page is always written", .same = .yes },
};

pub fn reasonFor(comptime name: []const u8) []const u8 {
    comptime for (decided) |option| {
        if (std.mem.eql(u8, option.name, name)) return option.reason;
    };
    @compileError("a page does not decide " ++ name);
}

/// Leaves out of `config` what the page decides itself.
pub fn drop(config: *std.json.ObjectMap, stderr: *std.Io.Writer) !void {
    for (decided) |option| {
        const entry = config.fetchOrderedRemove(option.name) orelse continue;
        const asks = switch (entry.value) {
            .null => false,
            .bool => |yes| yes != (option.same == .yes),
            .string => |text| option.same != .text or !std.mem.eql(u8, text, option.same.text),
            .array => |list| list.items.len > 0,
            .object => |object| object.count() > 0,
            else => true,
        };
        if (asks) try stderr.print("zntc: warning: '{s}' of the config has no effect on an HTML page: {s}\n", .{ option.name, option.reason });
    }
}

test "a config for several commands loses what a page decides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"entryPoints":["a.js"],"format":"cjs","platform":"browser","preserveModules":false,"scopeHoist":true,"target":"es2020"}
    , .{});
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try drop(&parsed.object, &out.writer);
    try std.testing.expectEqual(1, parsed.object.count());
    try std.testing.expectEqualStrings(
        "zntc: warning: 'entryPoints' of the config has no effect on an HTML page: the scripts that the page names are the entries\n" ++
            "zntc: warning: 'format' of the config has no effect on an HTML page: the scripts of a page are always ES modules\n",
        out.written(),
    );
}
