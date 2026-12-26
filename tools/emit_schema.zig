//! JSON Schema 생성기 — `TranspileOptionsDto`의 comptime `@typeInfo`를 반사해
//! JSON Schema Draft-07을 emit한다. build.zig의 `schema` step에서 실행.
//!
//! 단일 진실의 소스 = Zig struct. enum 허용값은 `@typeInfo(T).@"enum".field_names`
//! 로 자동 수집하므로 수동 매핑 없음. 필드를 바꾸면 schema가 자동 갱신.

const std = @import("std");
const TranspileOptionsDto = @import("zntc_lib").transpile.TranspileOptionsDto;
const config_flags = @import("config_flags");

/// 필드별 사용자용 설명. Zig comptime에 남길 수 없는 자연어 텍스트라 별도 정의.
/// 키는 DTO 필드명과 정확히 일치. CI에서 누락 검증 권장.
const field_docs = std.StaticStringMap([]const u8).initComptime(.{
    .{ "target", "ES downlevel target. Unset = esnext (no feature lowering)." },
    .{ "unsupported", "Direct unsupported feature bitmask (browserslist override). Takes precedence over `target`." },
    .{ "flow", "Enable Flow type stripping." },
    .{ "jsxInJs", "Allow JSX in `.js`/`.jsx` files (not just `.tsx`)." },
    .{ "jsx", "JSX runtime. `classic` = React.createElement, `automatic` = jsx-runtime import." },
    .{ "jsxFactory", "Classic-mode JSX factory (default: React.createElement)." },
    .{ "jsxFragment", "Classic-mode Fragment factory (default: React.Fragment)." },
    .{ "jsxImportSource", "Automatic-mode import source (default: react)." },
    .{ "dropConsole", "Remove `console.*` calls." },
    .{ "dropDebugger", "Remove `debugger` statements." },
    .{ "asciiOnly", "Escape non-ASCII characters as hex escape sequences." },
    .{ "charsetUtf8", "Preserve non-ASCII characters verbatim." },
    .{ "experimentalDecorators", "Legacy TC39 stage-1 decorators." },
    .{ "emitDecoratorMetadata", "Emit decorator metadata (requires experimentalDecorators)." },
    .{ "useDefineForClassFields", "Use `[[Define]]` semantics for class fields (default: true)." },
    .{ "format", "Module format for the output." },
    .{ "quotes", "Preferred string quote style." },
    .{ "platform", "Target platform — affects built-in externals and Node polyfills." },
    .{ "minifyWhitespace", "Remove whitespace." },
    .{ "minifyIdentifiers", "Mangle local identifiers." },
    .{ "keepNames", "Preserve function/class reflection names (default: false)." },
    .{ "minifySyntax", "Apply syntax-level minification." },
    .{ "sourcemap", "Generate sourcemap JSON." },
    .{ "sourcemapDebugIds", "Embed Sentry-compatible Debug IDs." },
    .{ "sourcesContent", "Include original source in sourcemap (default: true)." },
    .{ "sourceRoot", "SourceMap `sourceRoot` field." },
    .{ "define", "Replaces the names with the values, which are raw JSON (strings must include quotes)." },
    .{ "assetInlineLimit", "Inline assets at or below this size (bytes) as data URLs instead of emitting files. 0 disables inlining (default: 4096)." },
});

/// DTO의 모든 필드를 순회하며 `"properties": {...}` 내부를 생성.
/// 각 필드는 optional이므로 `null`을 허용하는 타입 unwrap 후 실제 타입으로 schema emit.
/// What the command line reads as a flag has the values that the flag takes.
fn writeProperties(writer: anytype) !void {
    const info = @typeInfo(TranspileOptionsDto).@"struct";
    try writer.writeAll("\n    \"$schema\": {\"type\": \"string\"}");
    inline for (info.field_names, info.field_types) |name, field_type| {
        try writer.print(",\n    \"{s}\": ", .{name});
        const inner_type = @typeInfo(field_type).optional.child;
        const form = config_flags.flags.get(name);
        if (@typeInfo(inner_type) != .@"enum" and form != null) {
            try writeFormSchema(writer, form.?, name);
        } else {
            try writeTypeSchema(writer, inner_type, name);
        }
    }
    try writer.writeAll(",\n    \"entryPoints\": {\"type\": \"array\", \"items\": {\"type\": \"string\"}},\n    \"server\": {\"type\": \"object\", \"properties\": {");
    for (config_flags.server_flags.keys(), config_flags.server_flags.values(), 0..) |name, form, i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.print("\"{s}\": ", .{name});
        try writeFormSchema(writer, form, name);
    }
    try writer.writeAll("}}");
    for (config_flags.flags.keys(), config_flags.flags.values()) |name, form| {
        const is_field = inline for (info.field_names) |field| {
            if (std.mem.eql(u8, field, name)) break true;
        } else false;
        if (is_field) continue;
        try writer.print(",\n    \"{s}\": ", .{name});
        try writeFormSchema(writer, form, name);
    }
}

fn writeFormSchema(writer: anytype, form: config_flags.Form, name: []const u8) !void {
    try writer.writeAll(switch (form) {
        .toggle => "{\"type\": \"boolean\"",
        .each, .joined => "{\"type\": [\"string\", \"integer\", \"array\"], \"items\": {\"type\": \"string\"}",
        .pairs => "{\"type\": \"object\", \"additionalProperties\": {\"type\": [\"string\", \"boolean\"]}",
        .apart => "{\"type\": [\"string\", \"integer\", \"boolean\"]",
    });
    if (field_docs.get(name)) |doc| try writer.print(", \"description\": \"{s}\"", .{doc});
    try writer.writeAll("}");
}

/// 주어진 Zig 타입에 해당하는 JSON schema 객체를 emit.
/// 재귀적으로 호출되며 bool/int/string/enum/slice를 모두 처리.
fn writeTypeSchema(writer: anytype, comptime T: type, comptime field_name: []const u8) !void {
    try writer.writeAll("{");

    switch (@typeInfo(T)) {
        .bool => try writer.writeAll("\"type\": \"boolean\""),
        .int => |info| {
            try writer.print("\"type\": \"integer\", \"minimum\": {d}, \"maximum\": {d}", .{
                std.math.minInt(T),
                std.math.maxInt(T),
            });
            _ = info;
        },
        .@"enum" => |info| {
            // A flag takes more than the names, as `--target=chrome80` does.
            const is_open = config_flags.flags.has(field_name);
            try writer.writeAll(if (is_open) "\"anyOf\": [{\"enum\": [" else "\"type\": \"string\", \"enum\": [");
            inline for (info.field_names, 0..) |name, i| {
                if (i > 0) try writer.writeAll(", ");
                try writer.writeByte('"');
                for (name) |c| try writer.writeByte(if (c == '_') '-' else c);
                try writer.writeByte('"');
            }
            try writer.writeAll(if (is_open) "]}, {\"type\": \"string\"}]" else "]");
        },
        .pointer => |info| {
            // `[]const u8` = string
            if (info.size == .slice and info.child == u8) {
                try writer.writeAll("\"type\": \"string\"");
            } else if (info.size == .slice) {
                // Slice values (e.g. `[]const DefineEntry`, `[]const []const u8`) → array.
                try writer.writeAll("\"type\": \"array\", \"items\": ");
                try writeTypeSchema(writer, info.child, "");
            } else {
                try writer.writeAll("\"type\": \"null\"");
            }
        },
        .@"struct" => try writeStructSchema(writer, T),
        else => try writer.writeAll("\"type\": \"null\""),
    }

    // 필드 설명 주입 (top-level 필드에만).
    if (field_docs.get(field_name)) |doc| {
        try writer.print(", \"description\": \"{s}\"", .{doc});
    }

    try writer.writeAll("}");
}

/// Between the braces of the schema of a value.
fn writeStructSchema(writer: anytype, comptime T: type) !void {
    // A map from names to values, as std.json reads an object.
    if (@hasField(T, "map")) {
        try writer.writeAll("\"type\": \"object\", \"additionalProperties\": ");
        return writeTypeSchema(writer, @FieldType(@FieldType(T, "map").KV, "value"), "");
    }
    try writer.writeAll("\"type\": \"object\", \"properties\": {");
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, 0..) |name, field_type, i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.print("\"{s}\": ", .{name});
        const inner = if (@typeInfo(field_type) == .optional) @typeInfo(field_type).optional.child else field_type;
        try writeTypeSchema(writer, inner, "");
    }
    try writer.writeAll("}, \"additionalProperties\": false");
}

pub fn main(init: std.process.Init) !void {
    // 0.16: juicy main — io / args 를 Init 에서. GPA→DebugAllocator, argsAlloc 제거.
    const io = init.io;
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    var arg_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer arg_it.deinit();
    var args_buf: std.ArrayList([]const u8) = .empty;
    defer args_buf.deinit(alloc);
    while (arg_it.next()) |a| try args_buf.append(alloc, a);
    const args = args_buf.items;
    if (args.len < 2) {
        std.debug.print("usage: emit_schema <output-path>\n", .{});
        std.process.exit(1);
    }
    const out_path = args[1];

    // 0.16: ArrayList.writer 제거 → Io.Writer.Allocating (writeProperties 가 *Io.Writer 받음).
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const writer = &aw.writer;

    try writer.writeAll(
        \\{
        \\  "$schema": "http://json-schema.org/draft-07/schema#",
        \\  "$id": "https://ohah.github.io/zntc/schemas/transpile-options.schema.json",
        \\  "title": "ZNTC Transpile Options",
        \\  "description": "Options of zntc.config.json that the native command line reads. The npm package reads more. Generated from src/transpile/options.zig and src/cli/config_flags.zig by `zig build schema`.",
        \\  "type": "object",
        \\  "properties": {
    );
    try writeProperties(writer);
    try writer.writeAll("\n  }\n}\n");

    const schema_bytes = aw.writer.buffered();
    // Editors ignore a schema that is no JSON, and nobody would notice.
    (try std.json.parseFromSlice(std.json.Value, alloc, schema_bytes, .{})).deinit();
    // 출력 경로의 부모 디렉토리 생성 (schemas/가 아직 없을 수 있음).
    // 0.16: std.fs.cwd 제거 → Io.Dir.cwd + io; makePath→createDirPath.
    if (std.fs.path.dirname(out_path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = schema_bytes });
    std.debug.print("wrote {s} ({d} bytes)\n", .{ out_path, schema_bytes.len });
}
