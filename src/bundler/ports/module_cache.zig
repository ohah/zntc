//! A build borrows its cache. Backends may be called concurrently by graph
//! workers. Decoded modules must live in the supplied per-module arena.
const std = @import("std");
const Ast = @import("../../parser/ast.zig").Ast;
const Semantic = @import("../domain/graph/module.zig").ModuleSemanticData;
const Decoded = @import("../domain/cache/module_codec.zig").DeserializedModule;
const Allocator = std.mem.Allocator;

pub const ModuleCache = struct {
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
        return .{ .context = @ptrCast(backend), .loadFn = Adapter.read, .storeFn = Adapter.write };
    }

    pub fn load(self: ModuleCache, io: std.Io, alloc: Allocator, arena: Allocator, key: u64) !?Decoded {
        return self.loadFn(self.context, io, alloc, arena, key);
    }

    pub fn store(self: ModuleCache, io: std.Io, alloc: Allocator, key: u64, ast: *const Ast, sem: *const Semantic) !void {
        try self.storeFn(self.context, io, alloc, key, ast, sem);
    }
};
