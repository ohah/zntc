//! Owned diagnostic payload. Its backing strings outlive the graph.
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
};

pub fn diagnosticSpanBelongsToSource(span: @import("../../lexer/token.zig").Span, source_len: usize) bool {
    return span.end >= span.start and span.end <= source_len and (span.start != 0 or span.end != 0);
}
