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

    /// The sink can forward large source maps directly to the filesystem.
    pub fn writeTo(files: Files, writer: *std.Io.Writer) !void {
        var encoder = Encoder{ .out = writer };
        try encoder.group(files.chunks);
        try encoder.group(files.assets);
    }
};

/// Views own their one verified payload and the slice tables. No file
/// bytes or names are copied. Individual OutputFiles must stay with the view.
pub const View = struct {
    payload: []const u8,
    chunks: []File,
    assets: ?[]File,

    pub fn deinit(view: View, a: Allocator) void {
        freeFiles(a, view.chunks);
        if (view.assets) |assets| freeFiles(a, assets);
        a.free(view.payload);
    }

    /// Transfer ownership of the buffer only on success.
    pub fn decode(bytes: []const u8, a: Allocator) !View {
        if (bytes.len > limit) return error.InvalidData;
        var reader: Decoder = .{ .bytes = bytes, .a = a };
        const chunks = try reader.files() orelse return error.InvalidData;
        errdefer freeFiles(a, chunks);
        const assets = try reader.files();
        errdefer if (assets) |values| freeFiles(a, values);
        if (reader.bytes.len != 0 or chunks.len == 0) return error.InvalidData;
        return .{ .payload = bytes, .chunks = chunks, .assets = assets };
    }
};

fn freeTables(a: Allocator, file: File) void {
    inline for (lists) |field| a.free(@field(file, field));
}

fn freeFiles(a: Allocator, files: []File) void {
    for (files) |item| freeTables(a, item);
    a.free(files);
}

const absent = std.math.maxInt(u32);
const Encoder = struct {
    out: *std.Io.Writer,
    pos: usize = 0,

    fn int(e: *Encoder, value: usize) !void {
        if (value > absent or e.pos > limit - 4) return error.TooLarge;
        try e.out.writeInt(u32, @intCast(value), .little);
        e.pos += 4;
    }

    fn string(e: *Encoder, data: ?[]const u8) !void {
        const s = data orelse return e.int(absent);
        try e.int(s.len);
        if (s.len > limit - e.pos) return error.TooLarge;
        try e.out.writeAll(s);
        e.pos += s.len;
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
        return data;
    }

    fn required(d: *Decoder) ![]const u8 {
        return try d.optional() orelse error.InvalidData;
    }

    fn names(d: *Decoder) ![]const []const u8 {
        const n = try d.int();
        if (n > d.bytes.len / 4 or n > limit / @sizeOf([]const u8)) return error.InvalidData;
        const values = try d.a.alloc([]const u8, n);
        errdefer d.a.free(values);
        for (values) |*v| v.* = try d.required();
        return values;
    }

    fn file(d: *Decoder) !File {
        var f: File = .{ .path = "", .contents = "", .kind = switch (try d.int()) {
            @backingInt(File.Kind.chunk) => .chunk,
            @backingInt(File.Kind.asset) => .asset,
            else => return error.InvalidData,
        } };
        errdefer freeTables(d.a, f);
        f.path = try d.required();
        if (f.path.len == 0 or std.fs.path.isAbsolute(f.path) or std.mem.indexOfScalar(u8, f.path, 0) != null)
            return error.InvalidData;
        var components = std.mem.tokenizeAny(u8, f.path, "/\\");
        while (components.next()) |part| if (std.mem.eql(u8, part, "..")) return error.InvalidData;
        f.contents = try d.required();
        f.sourcemap = try d.optional();
        f.legal_text = try d.optional();
        if (try d.optional()) |path| {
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
            for (values[0..filled]) |f| freeTables(d.a, f);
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
