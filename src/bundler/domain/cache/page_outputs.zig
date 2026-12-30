//! Persistent representation of the files consumed by a production page.
//! Program pointers, live module handles and source map builders never escape
//! the build that owns them. Other bundle clients still receive those objects.
const std = @import("std");
const File = @import("../emission/output_file.zig").OutputFile;
const Allocator = std.mem.Allocator;
const limit = 128 * 1024 * 1024;
const lists = .{ "module_ids", "imports", "stylesheets", "exports" };

pub const Files = struct {
    chunks: []File,
    assets: ?[]File,

    pub fn deinit(files: Files, a: Allocator) void {
        freeFiles(a, files.chunks);
        if (files.assets) |assets| freeFiles(a, assets);
    }

    /// Size first. Growing a buffer once per large source map would temporarily
    /// retain both old and new copies of the bundle.
    pub fn encode(files: Files, a: Allocator) ![]u8 {
        var size: Encoder = .{};
        try size.write(files);
        const bytes = try a.alloc(u8, size.pos);
        errdefer a.free(bytes);
        var out: Encoder = .{ .bytes = bytes };
        try out.write(files);
        return bytes;
    }

    pub fn decode(bytes: []const u8, a: Allocator) !Files {
        if (bytes.len > limit) return error.InvalidData;
        var reader: Decoder = .{ .bytes = bytes, .a = a };
        const chunks = try reader.files() orelse return error.InvalidData;
        errdefer freeFiles(a, chunks);
        const assets = try reader.files();
        errdefer if (assets) |values| freeFiles(a, values);
        if (reader.bytes.len != 0 or chunks.len == 0) return error.InvalidData;
        return .{ .chunks = chunks, .assets = assets };
    }
};

fn freeFiles(a: Allocator, files: []File) void {
    for (files) |item| item.deinit(a);
    a.free(files);
}

const absent = std.math.maxInt(u32);
const Encoder = struct {
    bytes: ?[]u8 = null,
    pos: usize = 0,

    fn int(e: *Encoder, value: usize) !void {
        if (value > absent or e.pos > limit - 4) return error.TooLarge;
        if (e.bytes) |b| std.mem.writeInt(u32, b[e.pos..][0..4], @intCast(value), .little);
        e.pos += 4;
    }

    fn string(e: *Encoder, data: ?[]const u8) !void {
        const s = data orelse return e.int(absent);
        try e.int(s.len);
        if (s.len > limit - e.pos) return error.TooLarge;
        if (e.bytes) |b| @memcpy(b[e.pos..][0..s.len], s);
        e.pos += s.len;
    }

    fn write(e: *Encoder, files: Files) !void {
        try e.group(files.chunks);
        try e.group(files.assets);
    }

    fn group(e: *Encoder, items: ?[]const File) !void {
        const values = items orelse return e.int(absent);
        try e.int(values.len);
        for (values) |*f| {
            if (f.module_dev_codes != null or f.sourcemap_builder != null or f.metafile_index != null)
                return error.UnsupportedOutput;
            try e.int(@backingInt(f.kind));
            try e.string(f.path);
            try e.string(f.contents);
            try e.string(f.sourcemap);
            try e.string(f.legal_text);
            if (f.public_entry_facade) |facade| {
                try e.string(facade.source_path);
                try e.int(@backingInt(facade.module_index));
                try e.int(@backingInt(facade.implementation_chunk));
            } else try e.int(absent);
            inline for (lists) |field| {
                const names = @field(f, field);
                try e.int(names.len);
                for (names) |name| try e.string(name);
            }
        }
    }
};

const Decoder = struct {
    bytes: []const u8,
    a: Allocator,

    fn int(d: *Decoder) !u32 {
        if (d.bytes.len < 4) return error.InvalidData;
        const n = std.mem.readInt(u32, d.bytes[0..4], .little);
        d.bytes = d.bytes[4..];
        return n;
    }

    fn optional(d: *Decoder) !?[]const u8 {
        const n = try d.int();
        if (n == absent) return null;
        if (n > d.bytes.len) return error.InvalidData;
        const data = d.bytes[0..n];
        d.bytes = d.bytes[n..];
        return try d.a.dupe(u8, data);
    }

    fn required(d: *Decoder) ![]const u8 {
        return try d.optional() orelse error.InvalidData;
    }

    fn names(d: *Decoder) ![]const []const u8 {
        const n = try d.int();
        if (n > d.bytes.len / 4 or n > limit / @sizeOf([]const u8)) return error.InvalidData;
        const values = try d.a.alloc([]const u8, n);
        var filled: usize = 0;
        errdefer {
            for (values[0..filled]) |s| d.a.free(s);
            d.a.free(values);
        }
        for (values) |*v| {
            v.* = try d.required();
            filled += 1;
        }
        return values;
    }

    fn file(d: *Decoder) !File {
        var f: File = .{ .path = "", .contents = "", .kind = switch (try d.int()) {
            @backingInt(File.Kind.chunk) => .chunk,
            @backingInt(File.Kind.asset) => .asset,
            else => return error.InvalidData,
        } };
        errdefer f.deinit(d.a);
        f.path = try d.required();
        if (f.path.len == 0 or std.fs.path.isAbsolute(f.path) or std.mem.indexOfScalar(u8, f.path, 0) != null)
            return error.InvalidData;
        var components = std.mem.tokenizeAny(u8, f.path, "/\\");
        while (components.next()) |part| if (std.mem.eql(u8, part, "..")) return error.InvalidData;
        f.contents = try d.required();
        f.sourcemap = try d.optional();
        f.legal_text = try d.optional();
        if (try d.optional()) |path| {
            errdefer d.a.free(path);
            // Read both words before transferring ownership. A fallible
            // field initializer can partially write through the result pointer.
            const module = try d.int();
            const chunk = try d.int();
            f.public_entry_facade = .{
                .source_path = path,
                .module_index = @fromBackingInt(module),
                .implementation_chunk = @fromBackingInt(chunk),
            };
        }
        inline for (lists) |field| @field(f, field) = try d.names();
        return f;
    }

    fn files(d: *Decoder) !?[]File {
        const n = try d.int();
        if (n == absent) return null;
        if (n > d.bytes.len / 40 or n > limit / @sizeOf(File)) return error.InvalidData;
        const values = try d.a.alloc(File, n);
        var filled: usize = 0;
        errdefer {
            for (values[0..filled]) |f| f.deinit(d.a);
            d.a.free(values);
        }
        for (values) |*value| {
            value.* = try d.file();
            filled += 1;
        }
        return values;
    }
};

test {
    _ = @import("page_outputs_test.zig");
}
