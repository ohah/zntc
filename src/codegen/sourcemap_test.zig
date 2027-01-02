const std = @import("std");
const sourcemap = @import("sourcemap.zig");
const encodeVLQ = sourcemap.encodeVLQ;
const SourceMapBuilder = sourcemap.SourceMapBuilder;

test "source map names borrow only complete source slices until module publication" {
    const Check = struct {
        fn run(a: std.mem.Allocator) !void {
            var local = SourceMapBuilder.init(a);
            defer local.deinit();
            var published = SourceMapBuilder.init(a);
            defer published.deinit();
            var source = "first last!".*;
            local.borrowNamesFrom(source[0..10]);
            var generated = "other".*;
            try std.testing.expectEqual(0, try local.addName(source[0..5]));
            try std.testing.expectEqual(1, try local.addName(&generated));
            try std.testing.expectEqual(2, try local.addName(source[6..10]));
            try std.testing.expectEqual(3, try local.addName(source[6..]));
            try std.testing.expectEqual(0, try local.addName("first"));
            try std.testing.expect(local.names.items[0].ptr == source[0..5].ptr);
            try std.testing.expect(local.names.items[2].ptr == source[6..10].ptr);
            try std.testing.expect(local.names.items[3].ptr != source[6..].ptr);
            @memset(&generated, 'x');
            try std.testing.expectEqual(1, try local.addName("other"));
            for (local.names.items, 0..) |name, i| {
                try std.testing.expectEqual(i, try published.addName(name));
                try std.testing.expect(published.names.items[i].ptr != name.ptr);
            }
            try std.testing.expectEqualStrings("other", published.names.items[1]);
            try std.testing.expectEqualStrings("last!", published.names.items[3]);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "source map names retain order and stable keys across a failed promotion" {
    const t = std.testing;
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var builder = SourceMapBuilder.init(failing.allocator());
    defer builder.deinit();

    const source: []const u8 = "abcde";
    builder.borrowNamesFrom(source);
    for (0..source.len) |i| try t.expectEqual(i, try builder.addName(source[i..][0..1]));
    var generated = "six".*;
    try t.expectEqual(5, try builder.addName(&generated));
    @memset(&generated, 'x');
    try t.expectEqual(5, try builder.addName("six"));
    try t.expectEqual(0, builder.name_index_map.capacity());

    // Fail first when allocating the index, then when copying the new key.
    var next = "seven".*;
    for (0..2) |offset| {
        failing.fail_index = failing.alloc_index + offset;
        try t.expectError(error.OutOfMemory, builder.addName(&next));
        try t.expectEqual(6, builder.names.items.len);
        try t.expectEqual(0, builder.name_index_map.count());
        try t.expectEqual(0, try builder.addName("a"));
        try t.expectEqual(5, try builder.addName("six"));
    }
    failing.fail_index = std.math.maxInt(usize);
    try t.expectEqual(6, try builder.addName(&next));
    @memset(&next, 'x');

    // After promotion a failed copy must also roll back its hash entry.
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, builder.addName("eight"));
    try t.expectEqual(7, builder.name_index_map.count());
    failing.fail_index = std.math.maxInt(usize);
    try t.expectEqual(7, try builder.addName("eight"));
    try t.expect(builder.names.items[0].ptr == source.ptr);
    const expected = [_][]const u8{ "a", "b", "c", "d", "e", "six", "seven", "eight" };
    for (expected, builder.names.items, 0..) |name, stored, i| {
        try t.expectEqualStrings(name, stored);
        try t.expectEqual(i, try builder.addName(name));
        try t.expect(builder.name_index_map.getKey(name).?.ptr == stored.ptr);
    }
}

test "VLQ: consecutive short deltas and both ends of the lookup table" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    // Cross both boundaries and compare the accumulated output so a
    // one-digit write cannot leak its spare byte into the next field.
    var expected: [1027 * 3]u8 = undefined;
    var len: usize = 0;
    var value: i32 = -513;
    while (value <= 513) : (value += 1) {
        var bits = 2 * @abs(value) + @as(u32, @intFromBool(value < 0));
        while (bits >= 32) : (bits >>= 5) {
            expected[len] = std.base64.standard_alphabet_chars[(bits & 31) | 32];
            len += 1;
        }
        expected[len] = std.base64.standard_alphabet_chars[bits];
        len += 1;
        try encodeVLQ(a, &buf, value);
        try std.testing.expectEqual(len, buf.items.len);
    }
    try std.testing.expectEqualStrings(expected[0..len], buf.items);
}

test "VLQ: encode 0" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try encodeVLQ(std.testing.allocator, &buf, 0);
    try std.testing.expectEqualStrings("A", buf.items);
}

test "VLQ: encode 1" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try encodeVLQ(std.testing.allocator, &buf, 1);
    try std.testing.expectEqualStrings("C", buf.items);
}

test "VLQ: encode -1" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try encodeVLQ(std.testing.allocator, &buf, -1);
    try std.testing.expectEqualStrings("D", buf.items);
}

test "VLQ: encode 16" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try encodeVLQ(std.testing.allocator, &buf, 16);
    try std.testing.expectEqualStrings("gB", buf.items);
}

test "VLQ: encode -16" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try encodeVLQ(std.testing.allocator, &buf, -16);
    try std.testing.expectEqualStrings("hB", buf.items);
}

test "#4351 VLQ: encode i32 minInt — overflow panic 없이 인코딩" {
    // -2147483648 의 magnitude(2147483648)<<1 = 2^32 라 u32 를 넘는다. 기존 @intCast(-value)/u32
    // 는 panic. u64 + @abs 로 33비트 VLQ 인코딩.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try encodeVLQ(std.testing.allocator, &buf, -2147483648);
    try std.testing.expectEqualStrings("hgggggE", buf.items);
}

test "#4351 VLQ: encode i32 maxInt 회귀" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try encodeVLQ(std.testing.allocator, &buf, 2147483647);
    // magnitude 2147483647 → <<1 = 4294967294 (33-bit). non-empty + 결정적.
    try std.testing.expect(buf.items.len > 0);
}

test "compact mappings distinguish index zero from an unnamed segment across lines" {
    try std.testing.expectEqual(6 * @sizeOf(u32), @sizeOf(sourcemap.Mapping));
    var builder = SourceMapBuilder.init(std.testing.allocator);
    defer builder.deinit();
    _ = try builder.addSource("input.ts");
    const first = try builder.addName("first");
    const second = try builder.addName("second");
    var point: sourcemap.Mapping = .{ .generated_line = 0, .generated_column = 0, .original_line = 0, .original_column = 0 };
    try std.testing.expectEqual(null, point.nameIndex());
    try builder.addMapping(point);
    point.generated_column = 1;
    point.name_index = second;
    try builder.addMapping(point);
    point.name_index = first;
    try builder.addMapping(point); // The first name at a location wins.
    point.generated_line = 1;
    point.generated_column = 0;
    point.name_index = sourcemap.Mapping.no_name;
    try builder.addMapping(point);
    point.generated_column = 1;
    point.name_index = first;
    try builder.addMapping(point);
    try std.testing.expectEqual(@as(?u32, 0), point.nameIndex());
    const json = try builder.generateJSON("output.js");
    try std.testing.expect(std.mem.indexOf(u8, json, "\"mappings\":\"AAAA,CAAAC;AAAA,CAAAD\"") != null);
}

test "large maps grow past both size estimates and release allocations on failure" {
    const Check = struct {
        fn run(a: std.mem.Allocator) !void {
            const repeat = @import("../repeat.zig").bytes;
            const source = comptime repeat("\x00\n", 2048);
            var sm = SourceMapBuilder.init(a);
            defer sm.deinit();
            _ = try sm.addSource("in.js");
            try sm.addBorrowedSourceContent(&source);
            const name = try sm.addName("x");
            try sm.mappings.ensureTotalCapacityPrecise(a, 1024);
            for (0..1024) |i| try sm.addMapping(.{
                .generated_line = @intCast(i),
                .generated_column = 512,
                .original_line = @intCast(i),
                .original_column = 0,
                .name_index = name,
            });
            // Every row has a three-digit column. Every input byte needs escaping.
            const expected = "{\"version\":3,\"file\":\"out.js\",\"sourceRoot\":\"\",\"sources\":[\"in.js\"]," ++
                "\"names\":[\"x\"],\"mappings\":\"ggBAAAA" ++ repeat(";ggBACAA", 1023) ++
                "\",\"sourcesContent\":[\"" ++ repeat("\\u0000\\n", 2048) ++ "\"]}";
            const lazy = try sm.generateJSONOwned("out.js");
            defer a.free(lazy);
            try std.testing.expectEqualStrings(expected, lazy);
            const eager = try sm.finishJSON("out.js", null);
            defer a.free(eager);
            try std.testing.expectEqualStrings(expected, eager);
            try std.testing.expectEqual(0, sm.mappings.capacity);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "SourceMapBuilder: simple mapping" {
    var builder = SourceMapBuilder.init(std.testing.allocator);
    defer builder.deinit();

    _ = try builder.addSource("input.ts");
    try builder.addMapping(.{
        .generated_line = 0,
        .generated_column = 0,
        .source_index = 0,
        .original_line = 0,
        .original_column = 0,
    });

    const json = try builder.generateJSON("output.js");
    // mappings는 "AAAA" (모든 값이 0)
    try std.testing.expect(std.mem.indexOf(u8, json, "\"mappings\":\"AAAA\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"sources\":[\"input.ts\"]") != null);
}

test "#4326 dedup 은 name_index 를 고려 — 같은 좌표 named 매핑 보존" {
    var builder = SourceMapBuilder.init(std.testing.allocator);
    defer builder.deinit();
    _ = try builder.addSource("input.ts");
    const nm = try builder.addName("originalName");

    // 같은 좌표(0,0,0,0,0)에 unnamed → named 순서로 추가.
    try builder.addMapping(.{ .generated_line = 0, .generated_column = 0, .original_line = 0, .original_column = 0 });
    try builder.addMapping(.{ .generated_line = 0, .generated_column = 0, .original_line = 0, .original_column = 0, .name_index = nm });

    // 이름 있는 매핑이 보존돼야 한다(dedup 이 버리면 안 됨). 위치당 1 segment 유지.
    try std.testing.expectEqual(@as(usize, 1), builder.mappings.items.len);
    try std.testing.expectEqual(@as(?u32, nm), builder.mappings.items[0].nameIndex());

    // 완전 동일(이름 포함) 중복은 여전히 생략.
    try builder.addMapping(.{ .generated_line = 0, .generated_column = 0, .original_line = 0, .original_column = 0, .name_index = nm });
    try std.testing.expectEqual(@as(usize, 1), builder.mappings.items.len);
}

test "SourceMapBuilder: multi-line mapping" {
    var builder = SourceMapBuilder.init(std.testing.allocator);
    defer builder.deinit();

    _ = try builder.addSource("input.ts");
    try builder.addMapping(.{ .generated_line = 0, .generated_column = 0, .original_line = 0, .original_column = 0 });
    try builder.addMapping(.{ .generated_line = 1, .generated_column = 0, .original_line = 1, .original_column = 0 });

    const json = try builder.generateJSON("output.js");
    // 줄1 "AAAA" (0,0,0,0), 줄2 "AACA" (col=0, src=0, line=+1, col=0)
    try std.testing.expect(std.mem.indexOf(u8, json, "\"mappings\":\"AAAA;AACA\"") != null);
}

// ============================================================
// appendSourceMappingURLComment (#2660)
// ============================================================

test "appendSourceMappingURLComment: linked → //# sourceMappingURL=<url>.map\\n" {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    var slot: ?[]const u8 = null;
    try sourcemap.appendSourceMappingURLComment(&output, std.testing.allocator, .{
        .mode = .linked,
        .output_filename = "bundle.js",
    }, &slot);
    try std.testing.expectEqualStrings("//# sourceMappingURL=bundle.js.map\n", output.items);
}

test "appendSourceMappingURLComment: linked + prefix_slash → //# sourceMappingURL=/<url>.map\\n" {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    var slot: ?[]const u8 = null;
    try sourcemap.appendSourceMappingURLComment(&output, std.testing.allocator, .{
        .mode = .linked,
        .output_filename = "bundle.js",
        .prefix_slash = true,
    }, &slot);
    try std.testing.expectEqualStrings("//# sourceMappingURL=/bundle.js.map\n", output.items);
}

test "appendSourceMappingURLComment: external → 주석 없음" {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    var slot: ?[]const u8 = null;
    try sourcemap.appendSourceMappingURLComment(&output, std.testing.allocator, .{
        .mode = .external,
        .output_filename = "bundle.js",
    }, &slot);
    try std.testing.expectEqual(@as(usize, 0), output.items.len);
}

test "appendSourceMappingURLComment: inline_ → base64 embed + json consumed (slot null)" {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    const json_owned = try std.testing.allocator.dupe(u8, "{\"version\":3}");
    var slot: ?[]const u8 = json_owned;
    try sourcemap.appendSourceMappingURLComment(&output, std.testing.allocator, .{
        .mode = .inline_,
        .inline_json = json_owned,
    }, &slot);
    // base64({"version":3}) = "eyJ2ZXJzaW9uIjozfQ=="
    try std.testing.expectEqualStrings(
        "//# sourceMappingURL=data:application/json;base64,eyJ2ZXJzaW9uIjozfQ==\n",
        output.items,
    );
    // helper 가 json 을 consume + slot 갱신 — caller 의 free 책임 해제.
    try std.testing.expect(slot == null);
}

test "appendSourceMappingURLComment: inline_ + null json → silent skip (lazy 시나리오)" {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    var slot: ?[]const u8 = null;
    try sourcemap.appendSourceMappingURLComment(&output, std.testing.allocator, .{
        .mode = .inline_,
    }, &slot);
    // lazy 등으로 json 이 null 이면 noop — output 변동 없음.
    try std.testing.expectEqual(@as(usize, 0), output.items.len);
    try std.testing.expect(slot == null);
}

test "appendSourceMappingURLComment: inline_ + prefix_slash 는 무시됨 (linked-only 옵션)" {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    const json_owned = try std.testing.allocator.dupe(u8, "{}");
    var slot: ?[]const u8 = json_owned;
    try sourcemap.appendSourceMappingURLComment(&output, std.testing.allocator, .{
        .mode = .inline_,
        .prefix_slash = true, // ignored
        .inline_json = json_owned,
    }, &slot);
    try std.testing.expectEqualStrings(
        "//# sourceMappingURL=data:application/json;base64,e30=\n",
        output.items,
    );
    try std.testing.expect(slot == null);
}
