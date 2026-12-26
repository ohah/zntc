//! Owned diagnostic payload. Its backing strings outlive the graph.
const std = @import("std");
const BundlerDiagnostic = @import("../domain/types.zig").BundlerDiagnostic;
/// 문자열 필드를 소유하는 diagnostic (graph 해제 후에도 유효).
pub const OwnedDiagnostic = struct {
    blocks_output: bool = false,
    /// Optional byte span; EMPTY producer spans keep the legacy file-only shape.
    span: ?@import("../../lexer/token.zig").Span = null,
    /// Human-readable one-based line and zero-based byte column.
    line: ?u32 = null,
    column: ?u32 = null,
    code: BundlerDiagnostic.ErrorCode,
    severity: BundlerDiagnostic.Severity,
    message: []const u8,
    file_path: []const u8,
    step: BundlerDiagnostic.Step,
    suggestion: ?[]const u8,
    /// Where a plugin hook threw, as the JavaScript engine writes it.
    stack: ?[]const u8 = null,

    pub fn deinit(self: *const OwnedDiagnostic, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
        allocator.free(self.file_path);
        if (self.suggestion) |text| allocator.free(text);
        if (self.stack) |text| allocator.free(text);
    }

    /// Printed with `{f}` as `file:line:column`, or only `file` when the line is unknown.
    pub const Place = struct {
        file: []const u8,
        line: ?u32,
        column: ?u32,

        pub fn format(self: Place, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll(self.file);
            // Editors count columns from one.
            if (self.line) |line| try w.print(":{d}:{d}", .{ line, (self.column orelse 0) + 1 });
        }
    };

    pub fn place(self: *const OwnedDiagnostic) Place {
        return .{ .file = self.file_path, .line = self.line, .column = self.column };
    }

    /// The part of the place after the file name.
    pub fn position(self: *const OwnedDiagnostic) Place {
        return .{ .file = "", .line = self.line, .column = self.column };
    }
};

pub fn diagnosticSpanBelongsToSource(span: @import("../../lexer/token.zig").Span, source_len: usize) bool {
    return span.end >= span.start and span.end <= source_len and (span.start != 0 or span.end != 0);
}
