//! 통합 진단 데이터 타입 (RichDiagnostic)
//!
//! 파서, 시맨틱 분석기, 번들러 등 여러 컴포넌트에서 발생하는
//! 진단 정보를 하나의 타입으로 통합한다.
//!
//! 기존 Diagnostic/BundlerDiagnostic은 그대로 유지하고,
//! 렌더링 시 fromDiagnostic()으로 변환한다. BundlerDiagnostic 의 ZNTC 코드는
//! bundlerErrorCode()로 매핑한다.
//!
//! 설계:
//!   - severity: error/warning/info
//!   - 멀티 스팬 라벨: 여러 위치에 밑줄 + 설명
//!   - help/note: 수정 제안, 추가 정보
//!   - 에러 코드: [ZNTC0001] 형식

const std = @import("std");
const Span = @import("lexer/token.zig").Span;
const diag_mod = @import("diagnostic.zig");
const Diagnostic = diag_mod.Diagnostic;
const BundlerDiagnostic = @import("bundler/domain/types.zig").BundlerDiagnostic;
const error_codes = @import("error_codes.zig");

pub const Label = diag_mod.Label;

/// 통합 진단 정보. 렌더러가 이 타입을 받아 포맷팅한다.
pub const RichDiagnostic = struct {
    /// 심각도
    severity: Severity,
    /// 에러 코드 (예: "ZNTC0001"). null이면 코드를 표시하지 않음.
    code: ?[]const u8 = null,
    /// 주 메시지 (예: "Top-level await is not available in the configured target environment")
    message: []const u8,
    /// (#3985) expect()/expectSemicolon()/jsx 처럼 "기대 토큰" 진단일 때 실제로 만난
    /// 토큰 심볼. non-null 이면 렌더러가 `Expected '<message>' but found '<found>'` 로
    /// 출력한다(이때 message 는 기대 토큰 심볼). null 이면 message 를 그대로 출력.
    found: ?[]const u8 = null,
    /// 주 에러 위치 (소스에서의 바이트 범위)
    span: Span,
    /// 에러가 발생한 파일 경로
    file_path: []const u8,
    /// 추가 라벨 (멀티 스팬). 주 span 외에 관련 위치를 표시할 때 사용.
    labels: []const Label = &.{},
    /// 수정 제안 (예: "Set target to 'es2022' or higher")
    help: ?[]const u8 = null,
    /// 추가 정보 (예: "Top-level await is an ES2022 feature")
    note: ?[]const u8 = null,
    /// 에러 문서 URL. 렌더러가 "url: ..." 줄로 표시.
    /// RichDiagnostic 생성 시 호출자가 소유 문자열을 주입 (정적 또는 bufPrint 버퍼).
    url: ?[]const u8 = null,

    pub const Severity = enum {
        @"error",
        warning,
        info,
    };
};

/// 렌더러에 전달할 소스 정보.
/// Scanner에서 변환하거나 직접 구성할 수 있다.
pub const SourceInfo = struct {
    /// 원본 소스 코드 전체
    source: []const u8,
    /// 각 줄의 시작 바이트 오프셋 (0번째 줄 = 0, 1번째 줄 = 첫 \n 다음 위치, ...)
    line_offsets: []const u32,

    /// 바이트 오프셋에서 행/열(0-based)을 계산한다.
    /// Scanner.getLineColumn()과 동일한 이진 탐색 로직.
    pub fn getLineColumn(self: SourceInfo, offset: u32) struct { line: u32, column: u32 } {
        const offsets = self.line_offsets;
        var lo: u32 = 0;
        var hi: u32 = @intCast(offsets.len);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (offsets[mid] <= offset) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        const line = if (lo > 0) lo - 1 else 0;
        const line_start = if (line < offsets.len) offsets[line] else 0;
        return .{
            .line = line,
            .column = if (offset >= line_start) offset - line_start else 0,
        };
    }

    /// 지정한 줄(0-based)의 텍스트를 반환한다.
    /// 줄 바꿈 문자(\n, \r)는 포함하지 않는다.
    pub fn getLineText(self: SourceInfo, line: u32) []const u8 {
        if (line >= self.line_offsets.len) return "";

        const start = self.line_offsets[line];
        // 다음 줄 시작이 있으면 거기까지, 없으면 소스 끝까지
        const end_limit: u32 = if (line + 1 < self.line_offsets.len)
            self.line_offsets[line + 1]
        else
            @intCast(self.source.len);

        // 줄 끝의 \r\n 또는 \n 제거
        var end = end_limit;
        if (end > start and end <= self.source.len) {
            if (self.source[end - 1] == '\n') end -= 1;
            if (end > start and self.source[end - 1] == '\r') end -= 1;
        }

        if (start >= self.source.len) return "";
        return self.source[start..@min(end, @as(u32, @intCast(self.source.len)))];
    }

    /// Scanner에서 SourceInfo를 생성한다.
    /// Scanner의 line_offsets.items 슬라이스를 빌린다 (Scanner가 유효한 동안만 사용 가능).
    pub fn fromScanner(scanner: anytype) SourceInfo {
        return .{
            .source = scanner.source,
            .line_offsets = scanner.line_offsets.items,
        };
    }
};

// ─── 변환 함수 ───

/// 파서/시맨틱 Diagnostic을 RichDiagnostic으로 변환한다.
/// Diagnostic에는 severity가 없으므로 항상 .error로 설정한다.
/// Diagnostic에 hint가 없으면 Code.help()에서 자동 수정 힌트를 주입.
/// code가 있으면 docsUrl도 자동 주입.
pub fn fromDiagnostic(d: Diagnostic, file_path: []const u8) RichDiagnostic {
    return .{
        .severity = .@"error",
        .code = if (d.code) |c| c.format() else null,
        .message = d.message,
        .found = d.found,
        .span = d.span,
        .file_path = file_path,
        .labels = d.labels,
        .help = d.hint orelse if (d.code) |c| c.help() else null,
        .url = if (d.code) |c| c.docsUrl() else null,
    };
}

/// `BundlerDiagnostic.ErrorCode` → 대응하는 `ZNTCxxxx` error_codes.Code.
/// (exhaustive switch — ErrorCode 추가 시 여기서 컴파일 에러로 누락을 잡는다.)
pub fn bundlerErrorCode(code: BundlerDiagnostic.ErrorCode) ?error_codes.Code {
    return switch (code) {
        .unresolved_import => .unresolved_import,
        .missing_export => .missing_export,
        .circular_dependency => .circular_dependency,
        .circular_reexport => .circular_reexport,
        .parse_error => .import_in_script,
        .read_error => .read_error,
        .resolve_error => .resolve_error,
        .json_parse_error => .json_parse_error,
        .no_loader => .no_loader,
        .assign_to_import => .assign_to_import,
        .ambiguous_export => .ambiguous_export,
        .output_exports_conflict => .output_exports_conflict,
        .require_async_module => .require_async_module,
        .eval_reads_renamed_binding => .eval_reads_renamed_binding,
        .require_context_invalid => .require_context_invalid,
        .require_context_no_handler => .require_context_no_handler,
        .plugin_error => .plugin_error,
        .import_defer_ignored, .css_import_unsupported, .output_format_conflict => null,
        .import_meta_glob_invalid => .import_meta_glob_invalid,
        .output_path_collision => .output_path_collision,
        .jsx_pragma_ignored => .jsx_pragma_ignored,
        .regex_modifier_unsupported => .regex_modifier_unsupported,
        .exponentiation_dynamic_scope => .exponentiation_dynamic_scope,
        .arrow_dynamic_scope => .arrow_dynamic_scope,
        .object_accessor_with_scope => .object_accessor_with_scope,
        .object_accessor_eval_scope => .object_accessor_eval_scope,
        .arrow_dynamic_eval => .arrow_dynamic_eval,
        .static_initializer_dynamic_scope => .static_initializer_dynamic_scope,
        .arrow_private_dynamic_scope => .arrow_private_dynamic_scope,
        .loop_dynamic_scope => .loop_dynamic_scope,
        .generator_native_lexical_resume => .generator_native_lexical_resume,
        .generator_native_lexical_nesting => .generator_native_lexical_nesting,
        .class_heritage_eval => .class_heritage_eval,
        .lowered_eval_arguments => .lowered_eval_arguments,
        .with_in_esm_output => .with_strict,
        .top_level_await_target => .top_level_await_target,
    };
}

/// Why a build or a transform ended early: the code and an explanation, or only the name of
/// an error that has no code.
pub fn describeFailure(err: anyerror) [:0]const u8 {
    const texts = @import("transformer/options.zig").TransformOptions;
    return switch (err) {
        error.StaticInitializerDynamicScope => coded(.static_initializer_dynamic_scope, texts.static_initializer_dynamic_scope_msg),
        error.ArrowPrivateDynamicScope => coded(.arrow_private_dynamic_scope, texts.arrow_private_dynamic_scope_msg),
        error.LoopDynamicScope => coded(.loop_dynamic_scope, texts.loop_dynamic_scope_msg),
        error.GeneratorNativeLexicalResume => coded(.generator_native_lexical_resume, texts.generator_native_lexical_resume_msg),
        error.GeneratorNativeLexicalNesting => coded(.generator_native_lexical_nesting, texts.generator_native_lexical_nesting_msg),
        error.ClassHeritageEval => coded(.class_heritage_eval, texts.class_heritage_eval_msg),
        error.OutputExportsConflict => coded(.output_exports_conflict, "outputExports \"default\" needs a file with a default export and nothing else (use \"auto\" or \"named\" instead)"),
        else => @errorName(err),
    };
}

fn coded(comptime code: error_codes.Code, comptime text: []const u8) [:0]const u8 {
    return comptime std.fmt.comptimePrint("{s}: {s}", .{ code.format(), text });
}

// ─── 테스트 ───

test "SourceInfo.getLineColumn: single line" {
    const source = "hello world";
    const offsets = [_]u32{0};
    const info = SourceInfo{ .source = source, .line_offsets = &offsets };

    const lc = info.getLineColumn(6);
    try std.testing.expectEqual(@as(u32, 0), lc.line);
    try std.testing.expectEqual(@as(u32, 6), lc.column); // 'w'
}

test "SourceInfo.getLineColumn: multi line" {
    const source = "line1\nline2\nline3";
    const offsets = [_]u32{ 0, 6, 12 };
    const info = SourceInfo{ .source = source, .line_offsets = &offsets };

    // 'l' of "line2"
    const lc1 = info.getLineColumn(6);
    try std.testing.expectEqual(@as(u32, 1), lc1.line);
    try std.testing.expectEqual(@as(u32, 0), lc1.column);

    // '3' of "line3"
    const lc2 = info.getLineColumn(16);
    try std.testing.expectEqual(@as(u32, 2), lc2.line);
    try std.testing.expectEqual(@as(u32, 4), lc2.column);
}

test "SourceInfo.getLineText: basic" {
    const source = "aaa\nbbb\nccc";
    const offsets = [_]u32{ 0, 4, 8 };
    const info = SourceInfo{ .source = source, .line_offsets = &offsets };

    try std.testing.expectEqualStrings("aaa", info.getLineText(0));
    try std.testing.expectEqualStrings("bbb", info.getLineText(1));
    try std.testing.expectEqualStrings("ccc", info.getLineText(2));
}

test "SourceInfo.getLineText: CRLF" {
    const source = "aaa\r\nbbb\r\n";
    const offsets = [_]u32{ 0, 5 };
    const info = SourceInfo{ .source = source, .line_offsets = &offsets };

    try std.testing.expectEqualStrings("aaa", info.getLineText(0));
    try std.testing.expectEqualStrings("bbb", info.getLineText(1));
}

test "SourceInfo.getLineText: out of range" {
    const source = "hello";
    const offsets = [_]u32{0};
    const info = SourceInfo{ .source = source, .line_offsets = &offsets };

    try std.testing.expectEqualStrings("", info.getLineText(99));
}

test "fromDiagnostic: converts parse error" {
    const d = Diagnostic{
        .span = .{ .start = 10, .end = 15 },
        .message = "Expected ';'",
        .kind = .parse,
        .hint = "Insert a semicolon here",
    };
    const rich = fromDiagnostic(d, "test.ts");

    try std.testing.expectEqual(RichDiagnostic.Severity.@"error", rich.severity);
    try std.testing.expectEqualStrings("Expected ';'", rich.message);
    try std.testing.expectEqualStrings("test.ts", rich.file_path);
    try std.testing.expectEqualStrings("Insert a semicolon here", rich.help.?);
    // code 미지정 시 null
    try std.testing.expect(rich.code == null);
}

test "fromDiagnostic: uses explicit error code" {
    const d = Diagnostic{
        .span = .{ .start = 0, .end = 6 },
        .message = "'import' declaration is only allowed in module code",
        .kind = .parse,
        .code = .import_in_script,
    };
    const rich = fromDiagnostic(d, "test.ts");
    try std.testing.expect(rich.code != null);
    try std.testing.expectEqualStrings("ZNTC0300", rich.code.?);
}

test "fromDiagnostic: forwards labels" {
    const labels = [_]Label{
        .{ .span = .{ .start = 5, .end = 6 }, .message = "opening '{' is here" },
    };
    const d = Diagnostic{
        .span = .{ .start = 20, .end = 25 },
        .message = "Unexpected '}'",
        .labels = &labels,
        .kind = .parse,
    };
    const rich = fromDiagnostic(d, "test.ts");

    try std.testing.expectEqual(@as(usize, 1), rich.labels.len);
    try std.testing.expectEqualStrings("opening '{' is here", rich.labels[0].message.?);
}

test "bundlerErrorCode maps new bundler diagnostics to ZNTC numbers (#4432)" {
    // 번호 할당 박제 — 누군가 재번호하면 fail. (mapping 자체는 exhaustive switch 로 보장.)
    try std.testing.expectEqualStrings("ZNTC0105", bundlerErrorCode(.ambiguous_export).?.format());
    try std.testing.expectEqualStrings("ZNTC0106", bundlerErrorCode(.output_exports_conflict).?.format());
    try std.testing.expectEqualStrings("ZNTC0203", bundlerErrorCode(.require_context_invalid).?.format());
    try std.testing.expectEqualStrings("ZNTC0204", bundlerErrorCode(.require_context_no_handler).?.format());
    try std.testing.expectEqualStrings("ZNTC0205", bundlerErrorCode(.plugin_error).?.format());
    try std.testing.expectEqualStrings("ZNTC0206", bundlerErrorCode(.import_meta_glob_invalid).?.format());
    try std.testing.expectEqualStrings("ZNTC0207", bundlerErrorCode(.output_path_collision).?.format());
    try std.testing.expectEqualStrings("ZNTC1500", bundlerErrorCode(.jsx_pragma_ignored).?.format());
    try std.testing.expectEqualStrings("ZNTC1501", bundlerErrorCode(.regex_modifier_unsupported).?.format());
    try std.testing.expectEqualStrings("ZNTC1502", bundlerErrorCode(.exponentiation_dynamic_scope).?.format());
    // 기존 매핑 회귀 가드(대표).
    try std.testing.expectEqualStrings("ZNTC0100", bundlerErrorCode(.unresolved_import).?.format());
}
