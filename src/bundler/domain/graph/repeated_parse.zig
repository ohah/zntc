//! Repeated files within a single scan worker. A match replaces parser.parse()
//! only. Each module runs its own analyzer, transform, and path resolution.
const std = @import("std");
const parser_mod = @import("../../../parser/parser.zig");
const Parser = parser_mod.Parser;
const scan = parser_mod.scan_results;
const Ast = @import("../../../parser/ast.zig").Ast;
const cache_key = @import("../cache/cache_key.zig");
const Allocator = std.mem.Allocator;
const Repeated = @This();

// Spend one word per bucket until a fingerprint recurs. Retain at most
// 256 KiB of parsed data per worker, independent of graph size.
const buckets = 64;
seen: [buckets]u64 = @splat(0),
storage: ?*Storage = null,

const Storage = struct {
    saved: [buckets]?*const Snapshot = @splat(null),
    bytes: [256 * 1024]u8 = undefined,
    fixed: std.heap.FixedBufferAllocator = undefined,
};

pub fn deinit(self: Repeated, allocator: Allocator) void {
    if (self.storage) |storage| allocator.destroy(storage);
}

const Snapshot = struct {
    flags: cache_key.ParseFlags,
    ast: Ast,
    offsets: []u32,
    imports: []scan.ScanImportRecord,
    bindings: []scan.ScanImportBinding,
    exports: []scan.ScanExportBinding,
    result: scan.ScanResult,
    is_module: bool,
    strict: bool,

    // The spellings in scan records can refer to the source, decoded
    // strings, or static names. Only source slices can be borrowed again.
    fn spelling(a: Allocator, old: []const u8, new: []const u8, text: []const u8) ![]const u8 {
        if (text.len == 0) return "";
        const offset = @intFromPtr(text.ptr) -% @intFromPtr(old.ptr);
        if (offset <= old.len and text.len <= old.len - offset) return new[offset..][0..text.len];
        return a.dupe(u8, text);
    }

    fn rows(comptime T: type, a: Allocator, old: []const u8, new: []const u8, data: []const T) ![]T {
        const copy = try a.dupe(T, data);
        for (copy) |*item| {
            inline for (@typeInfo(T).@"struct".field_names) |name| {
                const field = &@field(item.*, name);
                switch (@TypeOf(field.*)) {
                    []const u8 => field.* = try spelling(a, old, new, field.*),
                    ?[]const u8 => if (field.*) |text| {
                        field.* = try spelling(a, old, new, text);
                    },
                    else => {},
                }
            }
        }
        return copy;
    }

    // Copy both ways. No view of an earlier parser arena may survive its
    // reset, and no module can keep a slice of the worker's storage.
    fn clone(self: *const Snapshot, a: Allocator, source: []const u8) !Snapshot {
        const old = self.ast.source;
        var tree = try self.ast.cloneForOutput(a);
        tree.source = source;
        tree.trace = null;
        tree.type_only_binding_names = .empty;
        var names = self.ast.type_only_binding_names.keyIterator();
        while (names.next()) |name| try tree.type_only_binding_names.put(a, try spelling(a, old, source, name.*), {});
        return .{
            .flags = self.flags,
            .ast = tree,
            .offsets = try a.dupe(u32, self.offsets),
            .imports = try rows(scan.ScanImportRecord, a, old, source, self.imports),
            .bindings = try rows(scan.ScanImportBinding, a, old, source, self.bindings),
            .exports = try rows(scan.ScanExportBinding, a, old, source, self.exports),
            .result = self.result,
            .is_module = self.is_module,
            .strict = self.strict,
        };
    }

    fn install(self: *const Snapshot, parser: *Parser) !void {
        const copy = try self.clone(parser.allocator, parser.ast.source);
        const trace = parser.ast.trace;
        parser.ast = copy.ast;
        parser.ast.trace = trace;
        parser.scanner.line_offsets = .fromOwnedSlice(copy.offsets);
        parser.scan_import_records = .fromOwnedSlice(copy.imports);
        parser.scan_import_bindings = .fromOwnedSlice(copy.bindings);
        parser.scan_export_bindings = .fromOwnedSlice(copy.exports);
        parser.scan_result = copy.result;
        parser.is_module = copy.is_module;
        parser.is_strict_mode = copy.strict;
    }
};

fn save(self: *Repeated, allocator: Allocator, parser: *const Parser, mode: cache_key.ParseFlags, slot: usize) !void {
    if (parser.errors.items.len != 0 or parser.scanner.comments.items.len != 0 or
        parser.scan_result.has_import_meta_glob or parser.ast.jsx_pragma_factory != null or
        parser.ast.jsx_pragma_fragment != null or parser.ast.jsx_pragma_runtime != null or
        parser.ast.jsx_pragma_import_source != null) return;
    const storage = self.storage orelse blk: {
        const store = try allocator.create(Storage);
        @memset(&store.saved, null);
        store.fixed = .init(&store.bytes);
        self.storage = store;
        break :blk store;
    };
    const a = storage.fixed.allocator();
    const start = storage.fixed.end_index;
    errdefer storage.fixed.end_index = start;
    const entry = try a.create(Snapshot);
    const value: Snapshot = .{
        .flags = mode,
        .ast = parser.ast,
        .offsets = parser.scanner.line_offsets.items,
        .imports = parser.scan_import_records.items,
        .bindings = parser.scan_import_bindings.items,
        .exports = parser.scan_export_bindings.items,
        .result = parser.scan_result,
        .is_module = parser.is_module,
        .strict = parser.is_strict_mode,
    };
    entry.* = try value.clone(a, try a.dupe(u8, value.ast.source));
    storage.saved[slot] = entry;
}

fn fingerprint(parser: *const Parser, mode: cache_key.ParseFlags) u64 {
    return std.hash.Wyhash.hash(mode.bits(), parser.ast.source);
}

/// A fingerprint only selects a slot. Compare the actual bytes and
/// pre-parse flags before reusing anything, including ambient TS mode.
pub fn parse(self: *Repeated, allocator: Allocator, parser: *Parser) !bool {
    const mode = cache_key.parseFlagsFromParser(parser);
    const hash = fingerprint(parser, mode);
    const slot: usize = @intCast(hash % buckets);
    const saved = if (self.storage) |s| s.saved[slot] else null;
    if (saved) |entry| {
        if (mode.bits() == entry.flags.bits() and std.mem.eql(u8, parser.ast.source, entry.ast.source)) {
            if (entry.install(parser)) |_| return true else |_| {}
        }
    }
    const repeated = self.seen[slot] == hash;
    self.seen[slot] = hash;
    _ = try parser.parse();
    if (saved == null and repeated) self.save(allocator, parser, mode, slot) catch {};
    return false;
}

const Scanner = @import("../../../lexer/scanner.zig").Scanner;
const sample = "export default interface Shape { x: number }\nimport type { Item } from './types';\nimport { x as y } from './local';\nexport function view(input: Item) { return <div>{y(input)}</div>; }";

fn initTestParser(a: Allocator, scanner: *Scanner, source: []const u8) !Parser {
    scanner.* = try Scanner.init(a, source);
    var parser = Parser.init(a, scanner);
    parser.configureForBundlerKind(true, true);
    parser.enable_scan = true;
    return parser;
}

test "repeated parse owns its syntax and scan records across arena resets" {
    const t = std.testing;
    var worker: Repeated = .{};
    defer worker.deinit(t.allocator);
    var count: usize = 0;
    for (0..4) |i| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var scanner: Scanner = undefined;
        const src = try a.dupe(u8, sample);
        var parser = try initTestParser(a, &scanner, src);
        try t.expectEqual(i >= 2, try worker.parse(t.allocator, &parser));
        if (i == 3) {
            worker.deinit(t.allocator);
            worker = .{};
        }
        try t.expectEqual(0, parser.errors.items.len);
        try t.expect(parser.ast.source.ptr == src.ptr and parser.ast.has_jsx);
        try t.expect(parser.ast.type_only_binding_names.contains("Shape"));
        try t.expect(parser.scan_result.has_esm_syntax);
        try t.expectEqualStrings("./local", parser.scan_import_records.items[parser.scan_import_records.items.len - 1].specifier);
        try t.expectEqualStrings("view", parser.scan_export_bindings.items[0].exported_name);
        try t.expectEqualStrings("y", parser.scan_import_bindings.items[parser.scan_import_bindings.items.len - 1].local_name);
        try t.expect(scanner.line_offsets.items.len >= 2);
        if (i == 0) count = parser.ast.nodes.items.len;
        try t.expectEqual(count, parser.ast.nodes.items.len);
        const name = parser.scan_export_bindings.items[0].exported_name;
        try t.expect(name.ptr == src[std.mem.indexOf(u8, src, "view").?..].ptr);
        @memset(src, 0);
        @memset(parser.ast.nodes.items, undefined);
        parser.ast.type_only_binding_names.clearRetainingCapacity();
        parser.scan_export_bindings.items[0].exported_name = "other";
    }
}

test "repeated parse rejects collisions, changed flags, diagnostics and storage failure" {
    const t = std.testing;
    var worker: Repeated = .{};
    defer worker.deinit(t.allocator);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner: Scanner = undefined;
    var first = try initTestParser(a, &scanner, sample);
    try t.expect(!try worker.parse(t.allocator, &first));
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var second = try initTestParser(a, &scanner, sample);
    try t.expect(!try worker.parse(failing.allocator(), &second));
    try t.expect(worker.storage == null and second.ast.has_jsx);
    var third = try initTestParser(a, &scanner, sample);
    const slot: usize = @intCast(fingerprint(&third, cache_key.parseFlagsFromParser(&third)) % buckets);
    try t.expect(!try worker.parse(t.allocator, &third));
    const saved = worker.storage.?.saved[slot].?;
    for ([_][]const u8{ sample, "export const other = 1;" }, 0..) |source, i| {
        var parser = try initTestParser(a, &scanner, source);
        if (i == 0) parser.ctx.in_ambient = true;
        const other_slot: usize = @intCast(fingerprint(&parser, cache_key.parseFlagsFromParser(&parser)) % buckets);
        worker.storage.?.saved[other_slot] = saved;
        try t.expect(!try worker.parse(t.allocator, &parser));
        if (i == 1) try t.expectEqualStrings("other", parser.scan_export_bindings.items[0].exported_name);
    }
    var invalid: Repeated = .{};
    defer invalid.deinit(t.allocator);
    for (0..3) |_| {
        var parser = try initTestParser(a, &scanner, "export const x = ;");
        try t.expect(!try invalid.parse(t.allocator, &parser));
        try t.expect(parser.errors.items.len != 0);
    }
    try t.expect(invalid.storage == null);
}
