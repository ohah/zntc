//! A build borrows its cache. Backends may be called concurrently by graph
//! workers. Decoded modules must live in the supplied per-module arena.
const std = @import("std");
const Ast = @import("../../parser/ast.zig").Ast;
const Semantic = @import("../domain/graph/module.zig").ModuleSemanticData;
const codec = @import("../domain/cache/module_codec.zig");
const Decoded = codec.DeserializedModule;
const Allocator = std.mem.Allocator;

const fs = @import("filesystem.zig");

/// Borrowed source views expire when the build closes its module packs.
/// Remember only raw source bytes that were actually stored by the backend.
pub const SourceIndex = struct {
    context: *const anyopaque,
    lookupFn: *const fn (*const anyopaque, std.Io, []const u8, *?Hint) ?fs.SourceSnapshot,
    rememberFn: *const fn (*const anyopaque, std.Io, []const u8, fs.SourceVersion, u64, []const u8) void,

    pub fn lookup(self: SourceIndex, io: std.Io, path: []const u8) ?fs.SourceSnapshot {
        var hint: ?Hint = null;
        return self.lookupWithHint(io, path, &hint);
    }

    /// A worker borrows this immutable row only until it finishes parsing
    /// the module. Never put the view in a persistent Module or a shared slot.
    pub const Hint = struct {
        key: u64,
        source_hash: u64,
        view: codec.View,

        /// A failed version check may have loaded different file contents.
        /// Compare the final bytes before using the index's verified digest.
        pub fn sourceHash(hint: *?Hint, source: []const u8) u64 {
            if (hint.*) |*row| {
                if (std.mem.eql(u8, row.view.ast.source, source)) return row.source_hash;
                hint.* = null;
            }
            return @import("../../util/wyhash.zig").hashU64(source);
        }
    };

    pub fn lookupWithHint(self: SourceIndex, io: std.Io, path: []const u8, hint: *?Hint) ?fs.SourceSnapshot {
        hint.* = null;
        return self.lookupFn(self.context, io, path, hint);
    }

    pub fn remember(self: SourceIndex, io: std.Io, path: []const u8, version: fs.SourceVersion, key: u64, source: []const u8) void {
        self.rememberFn(self.context, io, path, version, key, source);
    }
};

pub const ModuleCache = struct {
    sources: ?SourceIndex = null,
    context: *const anyopaque,
    loadFn: *const fn (*const anyopaque, std.Io, Allocator, Allocator, u64) anyerror!?Decoded,
    storeFn: *const fn (*const anyopaque, std.Io, Allocator, u64, *const Ast, *const Semantic) anyerror!void,

    pub fn init(backend: anytype) ModuleCache {
        const Backend = @typeInfo(@TypeOf(backend)).pointer.child;
        const Adapter = struct {
            fn read(ctx: *const anyopaque, io: std.Io, alloc: Allocator, arena: Allocator, key: u64) !?Decoded {
                const source: *const Backend = @ptrCast(@alignCast(ctx));
                return source.load(io, alloc, arena, key);
            }
            fn write(ctx: *const anyopaque, io: std.Io, alloc: Allocator, key: u64, ast: *const Ast, sem: *const Semantic) !void {
                const sink: *const Backend = @ptrCast(@alignCast(ctx));
                return sink.store(io, alloc, key, ast, sem);
            }
        };
        return .{ .sources = if (@hasDecl(Backend, "sourceIndex")) backend.sourceIndex() else null, .context = @ptrCast(backend), .loadFn = Adapter.read, .storeFn = Adapter.write };
    }

    pub fn load(self: ModuleCache, io: std.Io, alloc: Allocator, arena: Allocator, key: u64) !?Decoded {
        return self.loadFn(self.context, io, alloc, arena, key);
    }

    /// Use the same immutable pack entry only after the ordinary key
    /// (including parser flags, options and build ID) has been recomputed.
    pub fn loadIndexed(self: ModuleCache, io: std.Io, alloc: Allocator, arena: Allocator, key: u64, source: []const u8, hint: ?SourceIndex.Hint) !?Decoded {
        if (hint) |row| {
            if (row.key == key) {
                return codec.deserializeView(row.view, arena, source) catch |err| switch (err) {
                    error.OutOfMemory => err,
                    else => null,
                };
            }
        }
        return self.load(io, alloc, arena, key);
    }

    pub fn store(self: ModuleCache, io: std.Io, alloc: Allocator, key: u64, ast: *const Ast, sem: *const Semantic) !void {
        try self.storeFn(self.context, io, alloc, key, ast, sem);
    }
};
