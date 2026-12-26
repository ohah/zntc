//! The host can surface all errors while still publishing an externalized
//! unresolved import. A missing worker script always blocks publication.
const std = @import("std");
const Diagnostic = @import("types.zig").BundlerDiagnostic;

pub fn firstError(diagnostics: anytype, policy: enum { all, blocking }) ?usize {
    for (diagnostics, 0..) |d, index| {
        if (d.severity != .@"error") continue;
        if (policy == .blocking and !d.blocks_output and d.code == .unresolved_import) continue;
        return index;
    }
    return null;
}

/// The first file that is no valid program. Linking expects valid ones, and would fail in a way
/// that says nothing about the mistake.
pub fn firstSourceError(diagnostics: []const Diagnostic) ?usize {
    for (diagnostics, 0..) |d, index| {
        if (d.severity == .@"error" and d.step == .parse) return index;
    }
    return null;
}

pub fn buildError(fatal: []const Diagnostic, graph: []const Diagnostic) ?*const Diagnostic {
    if (fatal.len > 0) return &fatal[0];
    return &graph[firstError(graph, .all) orelse return null];
}

/// These transforms intentionally retain their source on failure. Their graph
/// diagnostics must become API errors before linking/emitting any partial AST.
pub fn rejectUnsupportedTransforms(diagnostics: []const Diagnostic) !void {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity != .@"error") continue;
        switch (diagnostic.code) {
            .loop_dynamic_scope => return error.LoopDynamicScope,
            .class_heritage_eval => return error.ClassHeritageEval,
            .generator_native_lexical_resume => return error.GeneratorNativeLexicalResume,
            .generator_native_lexical_nesting => return error.GeneratorNativeLexicalNesting,
            else => {},
        }
    }
}

test "fatal link errors have priority and only explicitly required externals block output" {
    const d = Diagnostic{ .code = .unresolved_import, .severity = .@"error", .file_path = "entry", .message = "missing", .span = .{ .start = 0, .end = 0 }, .step = .resolve };
    var input = [_]Diagnostic{ d, d, d };
    input[0].severity = .warning;
    input[0].blocks_output = true;
    input[2].blocks_output = true;
    try std.testing.expect(buildError(&.{}, &input) == &input[1]);
    try std.testing.expect(buildError(input[2..], &input) == &input[2]);
    try std.testing.expectEqual(@as(?usize, 2), firstError(&input, .blocking));
    try std.testing.expectEqual(@as(?usize, null), firstError(input[0..2], .blocking));
    input[1].code = .loop_dynamic_scope;
    try std.testing.expectError(error.LoopDynamicScope, rejectUnsupportedTransforms(&input));
}
