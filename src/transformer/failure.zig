//! The lowering checks its assumptions about the program where it uses them. A program that breaks
//! one is reported with its position; the process and the other files go on.
const std = @import("std");
const Span = @import("../lexer/token.zig").Span;

pub const Error = error{ OutOfMemory, LoweringFailed };

pub const Failure = struct {
    /// Owned by the transformer.
    reason: []const u8,
    /// The innermost part of the source that was being lowered.
    span: ?Span = null,

    /// For the user, who cannot do more than write the code in another way.
    pub fn message(failure: Failure, allocator: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
        return std.fmt.allocPrint(allocator, "This code cannot be lowered for the target: {s}. This is a fault of zntc, please report it.", .{failure.reason});
    }
};

/// Unit tests end here, so that they show the place of a broken assumption.
pub threadlocal var stops_tests = @import("builtin").is_test;

pub fn giveUp(transformer: anytype, comptime format: []const u8, arguments: anytype) Error {
    @branchHint(.cold);
    if (@import("builtin").is_test and stops_tests) std.debug.panic(format, arguments);
    const self = @constCast(transformer);
    if (@hasField(@TypeOf(self.*), "failure")) {
        if (self.failure == null) self.failure = .{ .reason = try std.fmt.allocPrint(self.allocator, format, arguments) };
    }
    return error.LoweringFailed;
}

/// For a function that cannot return an error: `value` goes on, and the transform ends with the
/// error when it is done.
pub fn lost(transformer: anytype, value: anytype, comptime format: []const u8, arguments: anytype) @TypeOf(value) {
    _ = giveUp(transformer, format, arguments) catch {};
    return value;
}

/// Called for each node on the way out; the first one with a place in the source counts.
pub fn locate(transformer: anytype, node: @import("../parser/ast.zig").NodeIndex) void {
    const failure = if (transformer.failure) |*known| known else return;
    if (failure.span != null or node.isNone()) return;
    const span = transformer.ast.getNode(node).span;
    if (span.start < span.end and span.end <= transformer.ast.source.len) failure.span = span;
}

test "a broken assumption ends the transform with its reason and place" {
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    const Parser = @import("../parser/parser.zig").Parser;
    const Transformer = @import("transformer.zig").Transformer;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "let a = 1;\nlet b = 2;");
    var parser = Parser.init(allocator, &scanner);
    _ = try parser.parse();
    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    stops_tests = false;
    defer stops_tests = true;
    lost(&transformer, {}, "no {s}", .{"scope"});
    try std.testing.expectEqual(error.LoweringFailed, giveUp(&transformer, "second", .{}));
    // The first reason stays, and the innermost node gives the place.
    const nodes = parser.ast.nodes.items;
    const last = for (nodes, 0..) |node, index| {
        if (std.mem.eql(u8, parser.ast.getText(node.span), "b")) break index;
    } else unreachable;
    locate(&transformer, @fromBackingInt(@intCast(last)));
    locate(&transformer, @fromBackingInt(@intCast(nodes.len - 1)));
    try std.testing.expectError(error.LoweringFailed, transformer.transform());
    const failure = transformer.failure.?;
    try std.testing.expectEqualStrings("no scope", failure.reason);
    try std.testing.expectEqual(@as(u32, 15), failure.span.?.start);
    try std.testing.expect(std.mem.startsWith(u8, try failure.message(allocator), "This code cannot be lowered for the target: no scope."));
}
