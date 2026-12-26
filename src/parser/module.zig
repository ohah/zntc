//! Import/Export 파싱
//!
//! ESM import/export 선언, import 호출 표현식, import attributes,
//! 모듈 소스 경로 파싱 등 모듈 관련 함수들.
//! oxc의 js/module.rs에 대응.
//!
//! 참고:
//! - references/oxc/crates/oxc_parser/src/js/module.rs

const std = @import("std");
const ast_mod = @import("ast.zig");
const Node = ast_mod.Node;
const Tag = Node.Tag;
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const token_mod = @import("../lexer/token.zig");
const Kind = token_mod.Kind;
const Span = token_mod.Span;
const Parser = @import("parser.zig").Parser;
const ParseError2 = @import("parser.zig").ParseError2;
const binding_mod = @import("binding.zig");
const flow = @import("flow.zig");
const scan_results_mod = @import("scan_results.zig");
const ast_walk = @import("ast_walk.zig");
const import_scanner = @import("../bundler/domain/dependency/import_scanner.zig");
const import_specifier_unescape = @import("import_specifier.zig");
const profile = @import("../profile.zig");
const Scanner = @import("../lexer/scanner.zig").Scanner;

/// `import_declaration` extra slot 3에 저장되는 phase modifier.
/// Stage 3 proposals: `import defer` / `import source`.
pub const ImportPhase = enum(u4) {
    none = 0,
    defer_ = 1,
    source = 2,
};

/// `import_specifier` / `export_specifier` 의 `binary.flags` 비트.
/// inline `type` modifier (`import { type X }`, `export { type X }`) 마킹용.
/// 모든 read 사이트는 `(flags & SPEC_FLAG_TYPE_ONLY) != 0` 형태로 검사.
pub const SPEC_FLAG_TYPE_ONLY: u16 = 1;

/// Initial source declaration semantics survive a class lowering that replaces
/// the declaration operand with its exact binding reference.
pub const EXPORT_DEFAULT_NAMED_DECLARATION: u16 = 1;

/// Whether `export default` needs the analyzer's synthetic `_default` facade.
/// Named function/class declarations keep their declaration binding. Every
/// expression, including an identifier reference, evaluates a default value
/// snapshot and therefore needs a distinct export identity.
/// Keep this decision shared by parsing, semantic analysis, and bundler export
/// metadata so a real source binding named `_default` is never used as a proxy.
pub fn defaultExportNeedsFacade(ast: *const ast_mod.Ast, inner_idx: NodeIndex, export_flags: u16) bool {
    if (export_flags & EXPORT_DEFAULT_NAMED_DECLARATION != 0) return false;
    if (inner_idx.isNone() or @backingInt(inner_idx) >= ast.nodes.items.len) return true;

    const inner = ast.getNode(inner_idx);
    if (inner.tag == .function_declaration or inner.tag == .class_declaration) {
        const e = inner.data.extra;
        if (e < ast.extra_data.items.len) {
            const name_idx: NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[e]));
            if (!name_idx.isNone()) return false;
        }
    }
    return true;
}

/// `import_declaration` extra schema의 단일 source of truth.
/// codegen / transformer 등 read 사이트가 이 헬퍼를 통해서만 슬롯 의미를 알도록 강제.
/// `phase` 슬롯에 `is_type_only` 도 bit-packing (lower 4-bit = phase, bit 5 = type-only).
pub const ImportDeclExtras = struct {
    specs_start: u32,
    specs_len: u32,
    source: NodeIndex,
    phase: ImportPhase,
    /// `import type { ... }` / `import type X from ...` 같은 declaration-level type-only.
    /// inline `import { type X }` 는 specifier 의 SPEC_FLAG_TYPE_ONLY 로 별도 표현.
    /// 양쪽 모두 codegen 단계에서 emit 안 함 — specifier 의 모든 binding 이 type-only.
    is_type_only: bool,
    attrs_start: u32,
    attrs_len: u32,
};

const PHASE_MASK: u32 = 0xF; // lower 4 bits
const TYPE_ONLY_BIT: u32 = 1 << 4; // bit 5

pub fn readImportDeclExtras(ast: anytype, e: u32) ImportDeclExtras {
    const slots = ast.extra_data.items[e .. e + 6];
    const packed_phase = slots[3];
    return .{
        .specs_start = slots[0],
        .specs_len = slots[1],
        .source = @fromBackingInt(@intCast(slots[2])),
        .phase = @fromBackingInt(@intCast(@as(u4, @truncate(packed_phase & PHASE_MASK)))),
        .is_type_only = (packed_phase & TYPE_ONLY_BIT) != 0,
        .attrs_start = slots[4],
        .attrs_len = slots[5],
    };
}

/// `import type { ... }` / `import type X from ...` 같은 declaration-level type-only
/// 인지. true 면 runtime 출력 / import_record 등록 / styled-components 같은 detection
/// 모두 skip 해야 한다 (TS spec: type-only declaration 은 항상 elided).
pub inline fn isDeclarationTypeOnly(x: ImportDeclExtras) bool {
    return x.is_type_only;
}

/// `import { type A, type B } from './t'`: there are names, and all of them are types.
pub fn namesOnlyTypes(ast: anytype, x: ImportDeclExtras) bool {
    if (x.specs_len == 0 or x.specs_start + x.specs_len > ast.extra_data.items.len) return false;
    for (ast.extra_data.items[x.specs_start..][0..x.specs_len]) |raw| {
        const specifier: NodeIndex = @fromBackingInt(@intCast(raw));
        if (specifier.isNone()) return false;
        const node = ast.getNode(specifier);
        // A default or namespace import has other data in the place of the flags.
        if (node.tag != .import_specifier or (node.data.binary.flags & SPEC_FLAG_TYPE_ONLY) == 0) return false;
    }
    return true;
}

fn finalizeImportDeclaration(
    self: *Parser,
    first_scan_binding: usize,
    span: token_mod.Span,
    specs_start: u32,
    specs_len: u32,
    source_node: NodeIndex,
    phase: ImportPhase,
    attrs: NodeList,
    is_type_only: bool,
) ParseError2!NodeIndex {
    const packed_phase: u32 = @as(u32, @backingInt(phase)) |
        (if (is_type_only) TYPE_ONLY_BIT else 0);
    const extra_start = try self.ast.addExtras(&.{
        specs_start,
        specs_len,
        @backingInt(source_node),
        packed_phase,
        attrs.start,
        attrs.len,
    });
    const declaration = try self.ast.addNode(.{
        .tag = .import_declaration,
        .span = span,
        .data = .{ .extra = extra_start },
    });
    // This batch was created by this import constructor. Publish its exact
    // declaration owner before initial analysis or any AST cloning occurs.
    for (self.scan_import_bindings.items[first_scan_binding..]) |*binding|
        binding.local_declaration_node_index = @backingInt(declaration);
    return declaration;
}

/// `export_all_declaration` extra schema.
/// `export * from "x"` 는 exported_name = .none, `export * as ns from "x"` 는
/// namespace identifier. `from "x" with { ... }` 의 attrs 는 하단 두 슬롯.
pub const ExportAllExtras = struct {
    exported_name: NodeIndex,
    source: NodeIndex,
    attrs_start: u32,
    attrs_len: u32,
};

pub fn readExportAllExtras(ast: anytype, e: u32) ExportAllExtras {
    const slots = ast.extra_data.items[e .. e + 4];
    return .{
        .exported_name = @fromBackingInt(@intCast(slots[0])),
        .source = @fromBackingInt(@intCast(slots[1])),
        .attrs_start = slots[2],
        .attrs_len = slots[3],
    };
}

/// `export_named_declaration` extra schema. codegen/transformer 읽기 사이트가
/// 이 헬퍼를 통해서만 슬롯 의미를 알도록 강제한다 (`ImportDeclExtras` 와 동일 패턴).
pub const ExportNamedExtras = struct {
    decl: NodeIndex,
    specs_start: u32,
    specs_len: u32,
    source: NodeIndex,
    attrs_start: u32,
    attrs_len: u32,
};

pub fn readExportNamedExtras(ast: anytype, e: u32) ExportNamedExtras {
    const slots = ast.extra_data.items[e .. e + 6];
    return .{
        .decl = @fromBackingInt(@intCast(slots[0])),
        .specs_start = slots[1],
        .specs_len = slots[2],
        .source = @fromBackingInt(@intCast(slots[3])),
        .attrs_start = slots[4],
        .attrs_len = slots[5],
    };
}

/// dynamic `import(arg, options?)` 에서 `,` 소비 후 options 를 파싱.
/// `(` 와 `arg` 는 caller 책임. options 가 없으면 `.none` 반환.
fn parseImportCallOptions(self: *Parser) ParseError2!NodeIndex {
    if (!try self.eat(.comma)) return .none;
    if (self.current() == .r_paren) return .none;
    const options = try self.parseAssignmentExpression();
    _ = try self.eat(.comma); // trailing comma
    return options;
}

/// import() / import.source() / import.defer() 호출의 인자를 파싱한다.
/// `(` 를 소비하고, 1~2개 인자를 파싱하고, `)` 를 기대한다.
/// import() 내부에서는 `in` 연산자를 허용 (+In context).
pub fn parseImportCallArgs(self: *Parser, start: u32) ParseError2!NodeIndex {
    try self.expect(.l_paren);
    const saved_ctx = self.enterAllowInContext(true);
    defer self.restoreContext(saved_ctx);
    const arg = try self.parseAssignmentExpression();
    // ES2024 dynamic import 두 번째 인자 (import attributes/options). AST 에 보존해
    // codegen 에서 그대로 출력한다 (ESM 출력이 Node 런타임에 그대로 흘러갈 때 필요).
    const options = try parseImportCallOptions(self);
    try self.expect(.r_paren);

    const call_node = try self.ast.addNode(.{
        .tag = .import_expression,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .binary = .{ .left = arg, .right = options, .flags = 0 } },
    });

    // Inline scan: dynamic import — 인자가 string_literal이면 레코드 추가
    if (self.enable_scan and !arg.isNone() and @backingInt(arg) < self.ast.nodes.items.len) {
        @import("expression/scan.zig").foldConstantPath(self, arg);
        const arg_node = self.ast.getNode(arg);
        if (arg_node.tag == .string_literal) {
            const spec = extractImportSpecifier(self, try self.ast.getTextStable(self.allocator, arg_node.span));
            const position = import_scanner.positionOfPath(arg_node.span, self.ast.getNode(call_node).span);
            const idx = appendImportRecord(self, spec, .dynamic_import, position);
            if (idx < self.scan_import_records.items.len) {
                self.scan_import_records.items[idx].call_node = call_node;
                self.scan_import_records.items[idx].has_attributes = import_scanner.hasOnlyAttributes(&self.ast, call_node);
                self.scan_import_records.items[idx].attribute_type = import_scanner.callAttributeType(&self.ast, call_node);
            }
        } else {
            // 비-literal specifier: record(빈 specifier + reason). graph resolve
            // 가 warning 후 resolved=.none 유지 → 원본 import() 네이티브 passthrough.
            const idx = appendImportRecord(self, "", .dynamic_import, arg_node.span);
            if (idx < self.scan_import_records.items.len) {
                self.scan_import_records.items[idx].call_node = call_node;
                self.scan_import_records.items[idx].dynamic_invalid_reason =
                    scan_results_mod.dynamic_import_non_literal_reason;
            }
        }
    }

    return call_node;
}

pub fn parseImportDeclaration(self: *Parser) ParseError2!NodeIndex {
    const first_scan_binding = self.scan_import_bindings.items.len;
    var scope = profile.begin(.parse_module_import);
    defer scope.end();

    const start = self.currentSpan().start;
    // Unambiguous 모드: has_module_syntax 설정은 ESM import 확정 후 (아래 참조)
    // TS import-equals (import x = require('y'))는 module syntax가 아님
    // ECMAScript 15.2: import 선언은 module의 top-level에서만 허용
    // namespace body 안에서도 import 허용 (in_namespace)
    if (!self.is_module and !self.in_namespace) {
        try self.addErrorCode(self.currentSpan(), "'import' declaration is only allowed in module code", .import_in_script);
    } else if (!self.ctx.is_top_level) {
        try self.addErrorCode(self.currentSpan(), "'import' declaration must be at the top level", .import_not_top_level);
    }
    try self.advance(); // skip 'import'

    // TS/Flow: import type — type-only import (완전 제거)
    // import type Foo from 'bar'
    // import type { Foo } from 'bar'
    // import type * as ns from 'bar'
    // Flow: import typeof — type-only import (완전 제거)
    // import typeof Foo from 'bar'
    // import typeof * as ns from 'bar'
    var is_type_only = false;

    // Flow: import typeof — typeof는 키워드(.kw_typeof)이므로 별도 감지
    if (self.is_flow and self.current() == .kw_typeof) {
        const next = try self.peekNextKind();
        if (next == .star or next == .identifier or next == .l_curly) {
            is_type_only = true;
            try self.advance(); // skip 'typeof'
        }
    }

    if (!is_type_only and self.current() == .identifier and self.isContextual("type")) {
        const next = try self.peekNextKind();
        // import type { ... } / import type * / import type Foo from
        // 주의: import type from 'bar'는 'type'이라는 이름의 default import
        //   → next가 kw_from이고 그 다음이 string_literal이면 type-only가 아님
        //   → next가 kw_from이고 그 다음이 string이 아니면 type-only
        //     (예: import type from from 'bar' — from이 default import 이름)
        // 키워드(예약어 포함)도 type-only import 의 local 로 유효 — 타입 전용
        // 바인딩은 erase 되어 reserved-word 런타임 충돌 없음 (babel 동일:
        // `import type switch from 'foo'` → importKind=type, local=`switch`).
        // `from`/`,` 는 아래 전용 분기/value-import 판정에 위임(여기서 제외).
        if (next == .l_curly or next == .star or next == .identifier or
            (next != .kw_from and next != .comma and next.isKeyword()) or
            (next == .kw_from and blk: {
                // 2-token lookahead: from 다음이 string이 아니면 type-only
                const saved = self.saveState();
                const err_count = self.errors.items.len;
                self.advance() catch break :blk false; // skip 'type'
                self.advance() catch break :blk false; // skip 'from'
                const after_from = self.current();
                self.restoreState(saved);
                self.rollbackErrors(err_count);
                break :blk after_from != .string_literal;
            }))
        {
            is_type_only = true;
            try self.advance(); // skip 'type'
        }
    }

    // import defer / import source — Stage 3 proposals
    // 주의: `import defer from "..."` 는 default import (defer가 로컬 이름)
    // `import defer "..."` 또는 `import defer * as ns from "..."` 가 phase modifier
    var phase: ImportPhase = .none;
    if (self.current() == .kw_defer or self.current() == .kw_source) {
        const next = try self.peekNextKind();
        // defer/source 뒤에 from 또는 , 가 오면 default import (defer가 binding name)
        // `import source = require("a")` 의 source 도 이름이다.
        if (next != .kw_from and next != .comma and next != .eq) {
            phase = if (self.current() == .kw_defer) .defer_ else .source;
            try self.advance(); // skip defer/source
        }
    }

    // import "module" — side-effect import
    // specs_len=0으로 저장하여 specifier가 있는 import와 같은 extra 형식 사용.
    // unary를 쓰면 extern union의 나머지 바이트가 초기화되지 않아
    // codegen에서 .unary.flags를 읽을 때 플랫폼별 UB 발생 (Linux에서 실패).
    if (self.current() == .string_literal) {
        if (phase != .none) {
            try self.addErrorCode(self.currentSpan(), "'import defer/source' requires a binding", .import_defer_requires_binding);
        }
        const source_node = try parseModuleSource(self);
        const attrs = try parseImportAttributes(self);
        _ = try self.eat(.semicolon);

        // Inline scan: side-effect import (no bindings)
        if (self.enable_scan and !self.ctx.in_ambient and !is_type_only and !source_node.isNone()) {
            const src_node = self.ast.getNode(source_node);
            const raw = self.ast.source[src_node.span.start..src_node.span.end];
            const spec = extractImportSpecifier(self, raw);
            _ = appendSourceImportRecord(self, spec, .side_effect, src_node.span, source_node, attrs);
            self.scan_result.has_esm_syntax = true;
        }

        return try finalizeImportDeclaration(
            self,
            first_scan_binding,
            .{ .start = start, .end = self.currentSpan().start },
            0, // specs_start
            0, // specs_len = 0 (side-effect)
            source_node,
            phase,
            attrs,
            is_type_only,
        );
    }

    // NOTE: dynamic import `import(...)` / `import.meta` 는 parseStatement(statement.zig)가
    // `import` 다음 `(`/`.` 를 보고 parseExpressionStatement 로 라우팅한다(parseImportCallArgs 가
    // appendImportRecord 까지 수행). 따라서 parseImportDeclaration 은 절대 `.l_paren` 상태로
    // 진입하지 않는다 — 과거 여기 있던 `l_paren` 블록은 dead code 였고, parseImportCallArgs 와 달리
    // appendImportRecord 가 없어 도달 시 dynamic import 가 그래프에서 누락될 잠재 divergence 였다.
    // 제거. (#4366)

    // 스펙ifier 파싱
    const scratch_top = self.saveScratch();

    // TS import-equals: import x = require('y') → const x = require('y')
    // import x = Namespace.Member → const x = Namespace.Member
    if (self.current().canBeBindingName()) {
        const next = try self.peekNextKind();
        if (next == .eq) {
            self.ast.has_ts_import_equals = true;
            // import-equals는 TS CJS 호환 구문 → module syntax로 취급하지 않음.
            //
            // ts_import_equals_declaration 은 strip target 이 *아님* —
            // `transformer.zig::visitImportEqualsDeclaration` (:2540) 이
            // `data.binary.left` (name) 와 `data.binary.right` (value) 를 읽어
            // `const F = require("x")` 런타임 코드로 변환한다. layout=`.binary`
            // (ast.zig getLayout) 와 일치.
            const name_span = self.currentSpan();
            try self.advance(); // skip name
            try self.advance(); // skip =
            // require('y') 또는 Namespace.Member
            const scanned_records = self.scan_import_records.items.len;
            const scan_result = self.scan_result;
            const value = try self.parseAssignmentExpression();
            _ = try self.eat(.semicolon);
            // `import type X = require("a")` 는 모듈을 읽지 않는다. 이름만 남긴다.
            if (is_type_only) {
                self.scan_import_records.shrinkRetainingCapacity(scanned_records);
                self.scan_result = scan_result;
                if (!self.in_namespace) try self.ast.type_only_binding_names.put(self.ast.allocator, self.ast.getText(name_span), {});
                return NodeIndex.none;
            }
            return try self.ast.addNode(.{
                .tag = .ts_import_equals_declaration,
                .span = .{ .start = start, .end = self.currentSpan().start },
                .data = .{ .binary = .{ .left = try self.ast.addNode(.{
                    .tag = .identifier_reference,
                    .span = name_span,
                    .data = .{ .string_ref = name_span },
                }), .right = value, .flags = 0 } },
            });
        }
    }

    // import-equals가 아니면 ESM import → module syntax 확정
    // type-only import (import type / import typeof)는 트랜스파일 시 제거되므로 제외
    if (self.is_unambiguous and !self.in_namespace and !is_type_only) {
        self.has_module_syntax = true;
    }

    // default import: import foo from "module"
    // contextual keyword (get/set/number/string/object/type 등)도 import 이름으로 유효.
    // type-only import 는 local 이 erase 되어 예약어(`switch` 등)도 유효 — babel
    // `import type switch from 'foo'` (importKind=type, local=`switch`).
    var has_default = false;
    if (self.current().canBeBindingName() or
        (is_type_only and self.current().isKeyword()))
    {
        const next = try self.peekNextKind();
        if (next == .comma or next == .kw_from) {
            const spec_span = self.currentSpan();
            if (!is_type_only) try checkImportedName(self, spec_span);
            try self.advance();
            const spec = try self.ast.addNode(.{
                .tag = .import_default_specifier,
                .span = spec_span,
                .data = .{ .string_ref = spec_span },
            });
            try self.scratch.append(self.allocator, spec);
            has_default = true;

            if (try self.eat(.comma)) {
                // import default, { ... } from "module"
                // import default, * as ns from "module"
            } else {
                // import default from "module"
                try self.expect(.kw_from);
                const source_node = try parseModuleSource(self);
                const attrs = try parseImportAttributes(self);
                _ = try self.eat(.semicolon);

                // Inline scan: default-only import (type-only 는 graph/linker 가
                // import_record 의 type-only marker 로 elide — scan 단계에선 record 등록).
                if (self.enable_scan and !self.ctx.in_ambient and !is_type_only and !source_node.isNone()) {
                    const src_node = self.ast.getNode(source_node);
                    const raw = self.ast.source[src_node.span.start..src_node.span.end];
                    const specifier = extractImportSpecifier(self, raw);
                    const rec_idx = appendSourceImportRecord(self, specifier, .static_import, src_node.span, source_node, attrs);
                    try collectImportBindings(self, scratch_top, rec_idx);
                    self.scan_result.has_esm_syntax = true;
                }

                const specifiers = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                self.restoreScratch(scratch_top);
                return try finalizeImportDeclaration(
                    self,
                    first_scan_binding,
                    .{ .start = start, .end = self.currentSpan().start },
                    specifiers.start,
                    specifiers.len,
                    source_node,
                    phase,
                    attrs,
                    is_type_only,
                );
            }
        }
    }

    // namespace import: import * as ns from "module"
    if (self.current() == .star) {
        try self.advance(); // skip *
        try self.expectContextual("as");
        const local_span = self.currentSpan();
        // TS contextual keywords (number, string, object 등)도 유효한 바인딩 이름이므로
        // expect(.identifier) 대신 parseSimpleIdentifier를 사용한다.
        // 예: import * as number from "effect/Number"
        const binding = try binding_mod.parseSimpleIdentifier(self);
        _ = binding;
        const spec = try self.ast.addNode(.{
            .tag = .import_namespace_specifier,
            .span = local_span,
            .data = .{ .string_ref = local_span },
        });
        try self.scratch.append(self.allocator, spec);
    }

    // named imports: import { a, b as c } from "module"
    if (self.current() == .l_curly) {
        try self.advance(); // skip {
        while (self.current() != .r_curly and self.current() != .eof) {
            const loop_guard_pos = self.scanner.token.span.start;
            const spec = try parseImportSpecifier(self, is_type_only);
            try self.scratch.append(self.allocator, spec);
            if (!try self.eat(.comma)) break;

            if (try self.ensureLoopProgress(loop_guard_pos)) break;
        }
        try self.expect(.r_curly);
    }

    try self.expect(.kw_from);
    const source_node = try parseModuleSource(self);
    const attrs = try parseImportAttributes(self);
    _ = try self.eat(.semicolon);

    // Inline scan: full import (namespace/named/mixed). type-only 는 graph/linker
    // 단계에서 import_record 의 type-only marker 로 elide — scan 단계에선 record 등록.
    if (self.enable_scan and !self.ctx.in_ambient and !is_type_only and !source_node.isNone()) {
        const src_node = self.ast.getNode(source_node);
        const raw = self.ast.source[src_node.span.start..src_node.span.end];
        const spec = extractImportSpecifier(self, raw);
        const rec_idx = appendSourceImportRecord(self, spec, if (self.scratch.items.len == scratch_top) .side_effect else .static_import, src_node.span, source_node, attrs);
        if (phase == .defer_ and rec_idx < self.scan_import_records.items.len) self.scan_import_records.items[rec_idx].is_deferred = true;
        try collectImportBindings(self, scratch_top, rec_idx);
        self.scan_result.has_esm_syntax = true;
    }

    const specifiers = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);

    return try finalizeImportDeclaration(
        self,
        first_scan_binding,
        .{ .start = start, .end = self.currentSpan().start },
        specifiers.start,
        specifiers.len,
        source_node,
        phase,
        attrs,
        is_type_only,
    );
}

/// 들여온 이름은 모듈의 최상위 변수다. 모듈은 언제나 strict 라서 `let` 이나 `static` 도 쓸 수 없다.
fn checkImportedName(self: *Parser, span: Span) ParseError2!void {
    const text = self.resolveIdentifierText(span);
    if (std.mem.eql(u8, text, "eval") or std.mem.eql(u8, text, "arguments")) {
        try self.addErrorCode(span, "Assignment to 'eval' or 'arguments' is not allowed in strict mode", .assignment_eval_arguments_strict);
        return;
    }
    const word = token_mod.keywords.get(text) orelse return;
    if (word.isReservedKeyword() or word.isLiteralKeyword() or word.isStrictModeReserved())
        try self.addErrorCode(span, "Reserved word cannot be used as identifier", .reserved_word_identifier);
}

/// `in_type_import`: `import type { … }` 안이면 이름이 지워지므로 예약어도 된다.
fn parseImportSpecifier(self: *Parser, in_type_import: bool) ParseError2!NodeIndex {
    const start = self.currentSpan().start;

    // inline type import: import { type Config } from './config'
    // 주의: import { type } from ... → 'type'이라는 값을 import (modifier 아님)
    // 주의: import { type as alias } from ... → 'type'을 alias로 import (modifier 아님)
    // \u0074ype 같은 unicode escape도 type modifier로 인식 (esbuild 호환)
    var is_type_only: u16 = 0;

    // Flow: import { typeof X as Y } — typeof는 키워드(.kw_typeof)이므로 별도 감지
    if (self.is_flow and self.current() == .kw_typeof) {
        const next = try self.peekNextKind();
        if (next == .identifier or next == .string_literal or (next.isKeyword() and next != .r_curly and next != .comma)) {
            is_type_only = SPEC_FLAG_TYPE_ONLY;
            try self.advance(); // skip 'typeof'
        }
    }

    if (is_type_only == 0 and (self.isContextual("type") or
        (self.current() == .identifier and self.scanner.token.has_escape and self.isEscapedKeyword("type"))))
    {
        const next = try self.peekNextKind();
        // 다음이 바인딩 이름으로 사용 가능한 토큰이면 type modifier
        // (identifier 또는 keyword — TS도 모든 keyword 뒤에서 type modifier로 판단)
        // string_literal도 허용: import { type 'y' as z } (ModuleExportName)
        // 단, '}', ',', 'as'는 제외: import { type }, import { type, x }, import { type as y }
        // 'as'는 contextual keyword이므로 identifier로 토큰화됨 — save/restore로 텍스트 확인
        if (next != .r_curly and next != .comma and
            (next == .identifier or next == .string_literal or next.isKeyword()))
        {
            const saved = self.saveState();
            try self.advance(); // tentatively skip 'type'
            if (self.isContextual("as")) {
                // "import { type as }" → type modifier, 'as'가 imported name
                // "import { type as as foo }" → type modifier, 'as' imported, 'foo' local
                // "import { type as alias }" → 'type'은 값 이름, 'alias'는 로컬 바인딩
                const after_as = try self.peekNextKind();
                if (after_as == .r_curly or after_as == .comma) {
                    // "import { type as }" — 'as'가 imported name, type modifier 확정
                    is_type_only = SPEC_FLAG_TYPE_ONLY;
                } else if (after_as == .identifier or after_as.isKeyword()) {
                    // 다음 토큰 텍스트를 확인: "type as as foo" vs "type as alias"
                    const saved2 = self.saveState();
                    try self.advance(); // skip 'as'
                    if (try resolveTypeAsAs(self, saved, saved2)) {
                        is_type_only = SPEC_FLAG_TYPE_ONLY;
                    }
                } else {
                    self.restoreState(saved);
                }
            } else {
                is_type_only = SPEC_FLAG_TYPE_ONLY;
                // 'type' modifier 확정 — 이미 advance됨
            }
        }
    }

    // imported name — ModuleExportName (identifier or string literal)
    const imported = try self.parseModuleExportName();

    // string literal import 시 반드시 `as` 바인딩 필요:
    // import { "☿" as Ami } from ... (OK)
    // import { "☿" } from ... (Error — string cannot be used as binding)
    var local = imported;
    if (try self.eatContextual("as")) {
        // `as` 뒤는 반드시 BindingIdentifier (string literal 불가)
        local = try self.parseIdentifierName();
    } else if (!imported.isNone() and @backingInt(imported) < self.ast.nodes.items.len and
        self.ast.getNode(imported).tag == .string_literal)
    {
        // string literal without `as` — binding 이름이 없으므로 에러
        try self.addErrorCode(self.ast.getNode(imported).span, "String literal in import specifier requires 'as' binding", .import_string_requires_as);
    }
    if (is_type_only == 0 and !in_type_import and !local.isNone()) {
        const local_node = self.ast.getNode(local);
        if (local_node.tag != .string_literal) try checkImportedName(self, local_node.span);
    }

    return try self.ast.addNode(.{
        .tag = .import_specifier,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .binary = .{ .left = imported, .right = local, .flags = is_type_only } },
    });
}

pub fn parseExportDeclaration(self: *Parser) ParseError2!NodeIndex {
    return parseExportDeclarationWithDecorators(self, .{ .start = 0, .len = 0 });
}

/// `@dec export [default] class`: decorators를 class_declaration으로 전파한다.
/// parseDecoratedStatement가 이 경로로 위임하며, 일반 `parseExportDeclaration`은 빈 list로 호출.
pub fn parseExportDeclarationWithDecorators(self: *Parser, decorators: ast_mod.NodeList) ParseError2!NodeIndex {
    var scope = profile.begin(.parse_module_export);
    defer scope.end();

    const start = self.currentSpan().start;
    // @__NO_SIDE_EFFECTS__ 주석이 export 키워드 앞에 있으면 캡처.
    // export function f() {} 형태에서 주석은 export 토큰에 붙지만,
    // function 파서에서 확인해야 하므로 여기서 미리 저장한다.
    const had_no_side_effects = self.scanner.token.has_no_side_effects_comment;
    // Unambiguous 모드: has_module_syntax 설정은 type-only 감지 후로 지연
    // export = (TS CJS), export type (type-only)는 제외해야 하므로
    const is_export_equals = if (self.is_unambiguous and !self.in_namespace)
        (try self.peekNextKind()) == .eq
    else
        true; // not unambiguous → skip setting has_module_syntax
    // ECMAScript 15.2: export 선언은 module의 top-level에서만 허용
    // namespace body 안에서도 export 허용 (in_namespace)
    if (!self.is_module and !self.in_namespace) {
        try self.addErrorCode(self.currentSpan(), "'export' declaration is only allowed in module code", .export_in_script);
    } else if (!self.ctx.is_top_level) {
        try self.addErrorCode(self.currentSpan(), "'export' declaration must be at the top level", .export_not_top_level);
    }
    try self.advance(); // skip 'export'
    // export 토큰의 @__NO_SIDE_EFFECTS__를 다음 토큰(function)에 전파
    if (had_no_side_effects) {
        self.scanner.token.has_no_side_effects_comment = true;
    }

    // export default
    if (try self.eat(.kw_default)) {
        // export default는 항상 runtime export → module syntax 확정
        if (!is_export_equals) self.has_module_syntax = true;
        // export default function: default 소비 후 다시 function 토큰에 전파
        if (had_no_side_effects) {
            self.scanner.token.has_no_side_effects_comment = true;
        }
        const decl = switch (self.current()) {
            // export default function / export default function* — 이름 선택적
            .kw_function => try self.parseFunctionDeclarationDefaultExport(),
            .kw_class => try self.parseDefaultExportClass(decorators),
            // `export default @dec class Named {}` is a class declaration too (the
            // decorators proposal allows decorators after `export default`), so
            // `Named` binds the module scope (#4811).
            .at => blk: {
                const scratch_top = self.saveScratch();
                for (self.ast.extra_data.items[decorators.start .. decorators.start + decorators.len]) |dec|
                    try self.scratch.append(self.allocator, @fromBackingInt(@intCast(dec)));
                while (self.current() == .at) {
                    const dec = try self.parseDecorator();
                    try self.scratch.append(self.allocator, dec);
                }
                const all_decorators = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
                self.restoreScratch(scratch_top);
                if (self.current() == .identifier and self.isContextual("abstract")) try self.advance();
                break :blk try self.parseDefaultExportClass(all_decorators);
            },
            else => blk: {
                if (self.is_flow) if (try flow.parseDefaultExportedDeclaration(self)) |declaration| break :blk declaration;
                // export default interface Foo {} — TS 전용, 런타임에 제거
                if (self.current() == .kw_interface) {
                    const iface_idx = try self.parseTsInterfaceDeclaration();
                    if (!iface_idx.isNone() and @backingInt(iface_idx) < self.ast.nodes.items.len) {
                        const iface = self.ast.getNode(iface_idx);
                        if (iface.data.extra < self.ast.extra_data.items.len) {
                            const name_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[iface.data.extra]));
                            if (!name_idx.isNone() and @backingInt(name_idx) < self.ast.nodes.items.len) {
                                const name = self.ast.getText(self.ast.getNode(name_idx).span);
                                if (name.len > 0) {
                                    try self.ast.type_only_binding_names.put(self.allocator, name, {});
                                }
                            }
                        }
                    }
                    break :blk NodeIndex.none;
                }
                // export default abstract class Foo {}
                // export default abstract (abstract를 식별자 표현식으로)
                if (self.current() == .identifier and self.isContextual("abstract")) {
                    const peek = try self.peekNext();
                    if (peek.kind == .kw_class and !peek.has_newline_before) {
                        try self.advance(); // skip 'abstract'
                        break :blk try self.parseDefaultExportClass(decorators);
                    }
                    // abstract 단독 → 식별자 expression (fallthrough)
                }
                // export default async function / export default async function* — 이름 선택적
                if (self.current() == .kw_async) {
                    const peek = try self.peekNext();
                    if (peek.kind == .kw_function and !peek.has_newline_before) {
                        break :blk try self.parseAsyncFunctionDeclarationDefaultExport();
                    }
                }
                const annotated = self.scanner.token.has_no_side_effects_comment;
                const expr = try self.parseAssignmentExpression();
                if (annotated) @import("declaration.zig").markNoSideEffects(self, expr);
                try self.expectSemicolon();
                break :blk expr;
            },
        };
        // TS type-only default export (interface) → 전체 제거
        if (decl.isNone()) return NodeIndex.none;

        if (self.ast.isTypeOnlySignature(self.ast.getNode(decl))) return decl;

        const export_flags: u16 = if (defaultExportNeedsFacade(&self.ast, decl, 0)) 0 else EXPORT_DEFAULT_NAMED_DECLARATION;
        const export_node = try self.ast.addNode(.{
            .tag = .export_default_declaration,
            .span = .{ .start = start, .end = self.currentSpan().start },
            .data = .{ .unary = .{ .operand = decl, .flags = export_flags } },
        });

        // Inline scan: export default
        if (self.enable_scan and !self.ctx.in_ambient) {
            self.scan_result.has_esm_syntax = true;
            const has_default_export_facade = defaultExportNeedsFacade(&self.ast, decl, export_flags);
            var local_name: []const u8 = "_default";
            var local_symbol_node_index: ?u32 = null;
            if (!decl.isNone()) {
                const inner = self.ast.getNode(decl);
                if (inner.tag == .function_declaration or inner.tag == .class_declaration) {
                    const e = inner.data.extra;
                    if (e < self.ast.extra_data.items.len) {
                        const name_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
                        if (!name_idx.isNone() and @backingInt(name_idx) < self.ast.nodes.items.len) {
                            const name_node = self.ast.getNode(name_idx);
                            const n = try stableModuleExportName(self, name_node);
                            if (n.len > 0) {
                                local_name = n;
                                local_symbol_node_index = @backingInt(name_idx);
                            }
                        }
                    }
                } else if (inner.tag == .identifier_reference) {
                    const n = try stableModuleExportName(self, inner);
                    if (n.len > 0) {
                        local_name = n;
                        local_symbol_node_index = @backingInt(decl);
                    }
                }
            }
            // barrel re-export check
            // `export default importedName` evaluates the imported value now;
            // it is not a live `export { importedName as default }` re-export.
            var re_kind: scan_results_mod.ExportBindingKind = .local;
            var re_import_record_index: ?u32 = null;
            var re_local_name = local_name;
            if (!has_default_export_facade) {
                const re = checkBarrelReExport(self, local_name);
                re_kind = re.kind;
                re_import_record_index = re.import_record_index;
                re_local_name = re.local_name;
            }
            self.scan_export_bindings.append(self.allocator, .{
                .exported_name = "default",
                .local_name = re_local_name,
                .local_span = .{ .start = start, .end = self.currentSpan().start },
                .local_symbol_node_index = if (re_kind == .local) local_symbol_node_index else null,
                .kind = re_kind,
                .import_record_index = re_import_record_index,
                .default_export_node_index = @backingInt(export_node),
                .source_export_node_index = @backingInt(export_node),
                .has_default_export_facade = has_default_export_facade,
            }) catch {};
        }

        return export_node;
    }

    // TS: export type — type-only export (완전 제거)
    // export type { Foo } from 'bar'
    // export type * from 'bar'
    // export type * as ns from 'bar'
    var is_type_only_export = false;
    if (self.current() == .identifier and self.isContextual("type")) {
        const next = try self.peekNextKind();
        if (next == .l_curly or next == .star) {
            is_type_only_export = true;
            try self.advance(); // skip 'type'
        }
    }

    // export * from "module" / export * as ns from "module"
    if (self.current() == .star) {
        try self.advance(); // skip *
        var exported_name = NodeIndex.none;
        if (try self.eatContextual("as")) {
            exported_name = try self.parseModuleExportName();
        }
        try self.expect(.kw_from);
        const source_node = try parseModuleSource(self);
        const attrs = try parseImportAttributes(self);
        try self.expectSemicolon();

        if (is_type_only_export) return NodeIndex.none;

        const first_star_binding = self.scan_export_bindings.items.len;
        // Inline scan: export * from "module" / export * as ns from "module"
        if (self.enable_scan and !self.ctx.in_ambient and !source_node.isNone()) {
            self.scan_result.has_esm_syntax = true;
            const src_node = self.ast.getNode(source_node);
            const raw = self.ast.source[src_node.span.start..src_node.span.end];
            const spec = extractImportSpecifier(self, raw);
            const rec_idx = appendSourceImportRecord(self, spec, .re_export, src_node.span, source_node, attrs);

            if (!exported_name.isNone() and @backingInt(exported_name) < self.ast.nodes.items.len) {
                // export * as ns from "module"
                const name_node = self.ast.getNode(exported_name);
                const name_text = try stableModuleExportName(self, name_node);
                self.scan_export_bindings.append(self.allocator, .{
                    .exported_name = name_text,
                    .local_name = name_text,
                    .local_span = .{ .start = start, .end = self.currentSpan().start },
                    .kind = .re_export_namespace,
                    .import_record_index = rec_idx,
                }) catch {};
            } else {
                // export * from "module"
                self.scan_export_bindings.append(self.allocator, .{
                    .exported_name = "*",
                    .local_name = "*",
                    .local_span = .{ .start = start, .end = self.currentSpan().start },
                    .kind = .re_export_star,
                    .import_record_index = rec_idx,
                }) catch {};
            }
        }

        if (!is_export_equals) self.has_module_syntax = true;
        const extra_start = try self.ast.addExtras(&.{
            @backingInt(exported_name),
            @backingInt(source_node),
            attrs.start,
            attrs.len,
        });
        const export_node = try self.ast.addNode(.{
            .tag = .export_all_declaration,
            .span = .{ .start = start, .end = self.currentSpan().start },
            .data = .{ .extra = extra_start },
        });
        for (self.scan_export_bindings.items[first_star_binding..]) |*binding| binding.source_export_node_index = @backingInt(export_node);
        return export_node;
    }

    // export { a, b } / export { a } from "module"
    if (self.current() == .l_curly) {
        try self.advance(); // skip {

        const scratch_top = self.saveScratch();
        while (self.current() != .r_curly and self.current() != .eof) {
            const loop_guard_pos = self.scanner.token.span.start;
            const spec = try parseExportSpecifier(self);
            try self.scratch.append(self.allocator, spec);
            if (!try self.eat(.comma)) break;

            if (try self.ensureLoopProgress(loop_guard_pos)) break;
        }
        try self.expect(.r_curly);

        // re-export: export { a } from "module"
        var source_node = NodeIndex.none;
        var attrs: NodeList = .{ .start = 0, .len = 0 };
        if (try self.eat(.kw_from)) {
            source_node = try parseModuleSource(self);
            attrs = try parseImportAttributes(self);
        }
        try self.expectSemicolon();

        // export NamedExports ; (without `from`) →
        // local 이름에 string literal 사용 불가
        // (ECMAScript: ReferencedBindings에 StringLiteral이 있으면 SyntaxError)
        if (source_node.isNone()) {
            for (self.scratch.items[scratch_top..]) |spec_idx| {
                if (spec_idx.isNone()) continue;
                if (@backingInt(spec_idx) >= self.ast.nodes.items.len) continue;
                const spec_node = self.ast.getNode(spec_idx);
                if (spec_node.tag == .export_specifier) {
                    const local_idx = spec_node.data.binary.left;
                    if (!local_idx.isNone() and @backingInt(local_idx) < self.ast.nodes.items.len) {
                        const local_node = self.ast.getNode(local_idx);
                        if (local_node.tag == .string_literal) {
                            try self.addErrorCode(local_node.span, "String literal cannot be used as local binding in export", .export_string_local_binding);
                        }
                    }
                }
            }
        }

        // Inline scan: export { a, b } / export { a } from "module"
        const first_export_binding = self.scan_export_bindings.items.len;
        if (self.enable_scan and !self.ctx.in_ambient and !is_type_only_export) {
            self.scan_result.has_esm_syntax = true;
            const has_source = !source_node.isNone();
            var rec_idx: ?u32 = null;
            if (has_source) {
                const src_node = self.ast.getNode(source_node);
                const raw = self.ast.source[src_node.span.start..src_node.span.end];
                const spec = extractImportSpecifier(self, raw);
                rec_idx = appendSourceImportRecord(self, spec, if (self.scratch.items.len == scratch_top) .side_effect else .re_export, src_node.span, source_node, attrs);
            }

            for (self.scratch.items[scratch_top..]) |spec_idx| {
                if (spec_idx.isNone()) continue;
                if (@backingInt(spec_idx) >= self.ast.nodes.items.len) continue;
                const spec_node = self.ast.getNode(spec_idx);
                if (spec_node.tag != .export_specifier) continue;
                // skip type-only specifiers
                if ((spec_node.data.binary.flags & SPEC_FLAG_TYPE_ONLY) != 0) continue;

                const local_idx = spec_node.data.binary.left;
                const exported_idx = spec_node.data.binary.right;
                if (local_idx.isNone()) continue;

                const local_node = self.ast.getNode(local_idx);
                const local_name = try stableModuleExportName(self, local_node);

                const exported_node = if (!exported_idx.isNone() and @backingInt(exported_idx) != @backingInt(local_idx))
                    self.ast.getNode(exported_idx)
                else
                    local_node;
                const exported_name = try stableModuleExportName(self, exported_node);

                if (has_source) {
                    // export { a } from "module" → re-export
                    self.scan_export_bindings.append(self.allocator, .{
                        .exported_name = exported_name,
                        .local_name = local_name,
                        .local_span = local_node.span,
                        .source_specifier_node_index = @backingInt(spec_idx),
                        .kind = .re_export,
                        .import_record_index = rec_idx,
                    }) catch {};
                } else {
                    // export { a } — local or barrel re-export
                    const re = checkBarrelReExport(self, local_name);
                    self.scan_export_bindings.append(self.allocator, .{
                        .exported_name = exported_name,
                        .local_name = re.local_name,
                        .local_span = local_node.span,
                        .local_symbol_node_index = @backingInt(local_idx),
                        .source_specifier_node_index = @backingInt(spec_idx),
                        .has_public_key_literal = exported_node.tag == .string_literal,
                        .public_key_specifier_node_index = if (re.kind == .local and exported_node.tag == .string_literal) @backingInt(spec_idx) else null,
                        .public_key_literal_node_index = if (re.kind == .local and exported_node.tag == .string_literal) @backingInt(exported_idx) else null,
                        .kind = re.kind,
                        .import_record_index = re.import_record_index,
                    }) catch {};
                }
            }
        }

        const specifiers = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
        self.restoreScratch(scratch_top);

        if (is_type_only_export) return NodeIndex.none;

        // extra_data layout: [declaration, specifiers_start, specifiers_len, source, attrs_start, attrs_len]
        const extra_start = try self.ast.addExtras(&.{
            @backingInt(NodeIndex.none), // declaration 없음
            specifiers.start,
            specifiers.len,
            @backingInt(source_node),
            attrs.start,
            attrs.len,
        });

        if (!is_export_equals) self.has_module_syntax = true;
        const export_node = try self.ast.addNode(.{
            .tag = .export_named_declaration,
            .span = .{ .start = start, .end = self.currentSpan().start },
            .data = .{ .extra = extra_start },
        });
        for (self.scan_export_bindings.items[first_export_binding..]) |*binding| binding.source_export_node_index = @backingInt(export_node);
        return export_node;
    }

    // TS: export as namespace ns — 타입 전용 (완전 제거)
    // peek로 'as' 소비 전에 'namespace'가 따르는지 확인 (잘못된 구문에서 복구 불능 방지)
    if (self.current() == .identifier and self.isContextual("as")) {
        const peek = try self.peekNextKind();
        if (peek == .identifier) {
            try self.advance(); // skip 'as'
            try self.advance(); // skip 'namespace'
            if (self.current() == .identifier or self.current().isKeyword())
                try self.advance(); // skip name
            _ = try self.eat(.semicolon);
            return NodeIndex.none;
        }
    }

    // TS: export = expr — CJS interop. transformer 가 `module.exports = expr;` 로
    // lower (rolldown/oxc/esbuild/swc 동일). data.unary.operand = rhs expression.
    if (try self.eat(.eq)) {
        self.ast.has_ts_export_equals = true;
        self.scan_result.has_module_exports = true;
        const expr = try self.parseAssignmentExpression();
        _ = try self.eat(.semicolon);
        return try self.ast.addNode(.{
            .tag = .ts_export_assignment,
            .span = .{ .start = start, .end = self.currentSpan().start },
            .data = .{ .unary = .{ .operand = expr, .flags = 0 } },
        });
    }

    // export var/let/const/function/class
    // `@dec export class Foo {}` — decorators는 parseStatement를 거치면 drop되므로 여기서 직접 전달.
    const decl = if (decorators.len > 0 and self.current() == .kw_class)
        try self.parseClassWithDecorators(.class_declaration, decorators)
    else if (self.in_namespace and !self.is_flow and self.isContextual("declare"))
        try @import("ts.zig").parseTsExportedAmbientMember(self)
    else
        try self.parseStatement();
    // type-only 선언이면 export_named_declaration wrapper 만 생략하고 decl 자체는
    // program 자식으로 직접 추가. import_scanner 는 export_named_declaration 노드를
    // 보고 has_esm_syntax 결정 — type-only 는 wrapper 가 없으므로 영향 없음.
    //
    // wrapper 자체를 NodeIndex.none 반환하던 이전 동작은 `export type Foo = ...` 형태가
    // program 에서 도달 불가능 (orphan) 하게 만들어 codegen 의 type_index 가 NativeProps
    // 등을 못 찾는 원인이었음 (#2348 Phase 2, react-native-svg 의 Fe* spec 7개 영향).
    if (decl.isNone()) return NodeIndex.none;
    const decl_node = self.ast.getNode(decl);
    if (decl_node.tag.isTypeOnlyDeclaration() or self.ast.isTypeOnlySignature(decl_node)) return decl;

    // Inline scan: export var/let/const/function/class
    const first_export_binding = self.scan_export_bindings.items.len;
    if (self.enable_scan and !self.ctx.in_ambient) {
        self.scan_result.has_esm_syntax = true;
        try collectDeclExportBindings(self, decl);
    }

    if (!is_export_equals) self.has_module_syntax = true;

    // extra_data layout: [declaration, specifiers_start, specifiers_len, source, attrs_start, attrs_len]
    const extra_start = try self.ast.addExtras(&.{
        @backingInt(decl),
        0, // specifiers_start (사용 안 함)
        0, // specifiers_len = 0
        @backingInt(NodeIndex.none), // source 없음
        0, // attrs_start
        0, // attrs_len
    });
    const export_node = try self.ast.addNode(.{
        .tag = .export_named_declaration,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .extra = extra_start },
    });
    for (self.scan_export_bindings.items[first_export_binding..]) |*binding| binding.source_export_node_index = @backingInt(export_node);
    return export_node;
}

fn parseExportSpecifier(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;

    // TS inline type modifier: export { type Foo } from 'mod'
    // 주의: export { type } from ... → 'type'이라는 값을 export (modifier 아님)
    // 주의: export { type as alias } from ... → 'type'을 alias로 export (modifier 아님)
    // \u0074ype 같은 unicode escape도 type modifier로 인식 (esbuild 호환)
    var is_type_only: u16 = 0;
    if (self.isContextual("type") or
        (self.current() == .identifier and self.scanner.token.has_escape and self.isEscapedKeyword("type")))
    {
        const next = try self.peekNextKind();
        // 다음이 이름으로 사용 가능한 토큰이면 type modifier
        // string_literal도 허용: export { type "x" as y } from 'mod'
        // 단, '}', ',', 'as'는 제외
        if (next != .r_curly and next != .comma and
            (next == .identifier or next == .string_literal or next.isKeyword()))
        {
            const saved = self.saveState();
            try self.advance(); // tentatively skip 'type'
            if (self.isContextual("as")) {
                const after_as = try self.peekNextKind();
                if (after_as == .r_curly or after_as == .comma) {
                    // "export { type as }" — 'as'가 local name, type modifier 확정
                    is_type_only = SPEC_FLAG_TYPE_ONLY;
                } else if (after_as == .identifier or after_as == .string_literal or after_as.isKeyword()) {
                    const saved2 = self.saveState();
                    try self.advance(); // skip 'as'
                    if (try resolveTypeAsAs(self, saved, saved2)) {
                        is_type_only = SPEC_FLAG_TYPE_ONLY;
                    }
                } else {
                    self.restoreState(saved);
                }
            } else {
                is_type_only = SPEC_FLAG_TYPE_ONLY;
                // 'type' modifier 확정 — 이미 advance됨
            }
        }
    }

    const local = try self.parseModuleExportName();

    var exported = local;
    if (try self.eatContextual("as")) {
        exported = try self.parseModuleExportName();
    }

    return try self.ast.addNode(.{
        .tag = .export_specifier,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .binary = .{ .left = local, .right = exported, .flags = is_type_only } },
    });
}

/// "type as as ..." 패턴을 판별한다.
/// import/export 양쪽에서 동일한 로직: 4번째 토큰이 } 또는 ,이면
/// 'type'은 값 이름 (modifier 아님), 그 외면 type modifier 확정.
/// 반환: true = type modifier 확정 (saved2로 복원), false = modifier 아님 (saved로 복원)
fn resolveTypeAsAs(self: *Parser, saved: Parser.ScannerState, saved2: Parser.ScannerState) ParseError2!bool {
    if (self.isContextual("as")) {
        const after_second_as = try self.peekNextKind();
        if (after_second_as == .r_curly or after_second_as == .comma) {
            // "type as as }" — 'type'은 값 이름 (modifier 아님)
            self.restoreState(saved);
            return false;
        } else {
            // "type as as foo" — type modifier 확정
            self.restoreState(saved2);
            return true;
        }
    } else {
        // "type as alias" — 'type'은 값 이름, modifier 아님
        self.restoreState(saved);
        return false;
    }
}

fn parseModuleSource(self: *Parser) ParseError2!NodeIndex {
    const span = self.currentSpan();
    if (self.current() == .string_literal) {
        try self.advance();
        return try self.ast.addNode(.{
            .tag = .string_literal,
            .span = span,
            .data = .{ .string_ref = span },
        });
    }
    try self.addErrorCode(span, "Module source string expected", .module_source_expected);
    return NodeIndex.none;
}

/// import attributes (with/assert { ... })를 파싱하여 NodeList로 반환.
/// 각 entry는 `import_attribute` Tag, data.binary = { left=key, right=value }.
/// 키는 identifier 또는 string literal, value는 string literal.
/// 중복 키는 ECMAScript WithClauseToAttributes 규칙대로 에러.
fn parseImportAttributes(self: *Parser) ParseError2!NodeList {
    // with { ... }: 줄바꿈 허용 (ECMAScript: AttributesKeyword = with)
    // assert { ... }: 줄바꿈 불허 (ECMAScript: [no LineTerminator here] assert)
    const is_with = self.current() == .kw_with;
    const is_assert = self.isContextual("assert") and !self.scanner.token.has_newline_before;
    if (!is_with and !is_assert) return NodeList{ .start = 0, .len = 0 };

    try self.advance(); // skip with/assert

    const scratch_top = self.scratch.items.len;
    defer self.restoreScratch(scratch_top);

    if (self.current() != .l_curly) return NodeList{ .start = 0, .len = 0 };
    try self.advance(); // skip {

    // 중복 키 검사용 (최대 16개, 초과 시 검사 생략)
    var keys: [16][]const u8 = undefined;
    // 각 키의 디코드 결과 백킹 스토리지. keys 와 동일 수명(루프 전체)을 갖도록 루프
    // 밖에 둔다. 루프-지역 버퍼에 디코드하면 그 슬라이스가 keys 에 저장된 뒤 다음
    // 반복에서 같은 스택 슬롯이 덮어써져, 디코드 길이가 같은 escape 키 2개가 서로
    // 다른데도 false-positive 중복으로 오거부되는 use-after-scope 가 된다 (#4108).
    var decoded_bufs: [16][256]u8 = undefined;
    var key_count: usize = 0;

    while (self.current() != .r_curly and self.current() != .eof) {
        const loop_guard_pos = self.scanner.token.span.start;
        const key_span = self.currentSpan();
        const key_text = self.ast.source[key_span.start..key_span.end];
        const key_node = try self.ast.addNode(.{
            .tag = .string_literal,
            .span = key_span,
            .data = .{ .string_ref = key_span },
        });
        try self.advance(); // key

        // 중복 키 검사
        if (key_count < 16) {
            const effective_key = if (key_text.len >= 2 and (key_text[0] == '\'' or key_text[0] == '"'))
                decodeStringKey(key_text[1 .. key_text.len - 1], &decoded_bufs[key_count])
            else
                key_text;

            for (0..key_count) |i| {
                if (std.mem.eql(u8, keys[i], effective_key)) {
                    try self.addErrorCode(key_span, "Duplicate import attribute key", .duplicate_import_attribute);
                    break;
                }
            }
            keys[key_count] = effective_key;
            key_count += 1;
        }

        _ = try self.eat(.colon);
        var value_node: NodeIndex = NodeIndex.none;
        const value_span = self.currentSpan();
        // ECMAScript WithClause: attribute value 는 StringLiteral 이어야 한다. (`!= .r_curly`/`.eof`
        // 는 `== .string_literal` 이면 이미 참이라 dead — 제거.)
        if (self.current() == .string_literal) {
            value_node = try self.ast.addNode(.{
                .tag = .string_literal,
                .span = value_span,
                .data = .{ .string_ref = value_span },
            });
            try self.advance();
        } else {
            // 비-string value(예: `type: json`)는 과거 silent 수용됐다 — 진단 + 잘못된 토큰 1개
            // 소비해 recovery 진행.
            try self.addError(value_span, "string literal as import attribute value");
            if (self.current() != .r_curly and self.current() != .eof and self.current() != .comma)
                try self.advance();
        }

        const attr_node = try self.ast.addNode(.{
            .tag = .import_attribute,
            .span = .{ .start = key_span.start, .end = self.currentSpan().start },
            .data = .{ .binary = .{ .left = key_node, .right = value_node, .flags = 0 } },
        });
        try self.scratch.append(self.allocator, attr_node);

        _ = try self.eat(.comma);
        if (try self.ensureLoopProgress(loop_guard_pos)) break;
    }
    _ = try self.eat(.r_curly);

    return try self.ast.addNodeList(self.scratch.items[scratch_top..]);
}

/// import attribute 키의 unicode escape를 해석한다.
/// 예: "typ\u0065" → "type"
/// buf에 결과를 쓰고, escape가 없으면 원본 슬라이스를 반환.
fn decodeStringKey(input: []const u8, buf: *[256]u8) []const u8 {
    // escape가 없으면 원본 그대로 반환 (빠른 경로)
    if (std.mem.indexOf(u8, input, "\\") == null) return input;

    var out: usize = 0;
    var i: usize = 0;
    while (i < input.len and out < 256) {
        if (input[i] == '\\' and i + 1 < input.len) {
            if (input[i + 1] == 'u') {
                // \uHHHH
                if (i + 5 < input.len) {
                    const esc_start = i; // '\' 위치 — 인코딩 불가 시 원문 \uHHHH 보존용
                    i += 2; // skip \u
                    var codepoint: u21 = 0;
                    var valid = true;
                    for (0..4) |_| {
                        if (i >= input.len) {
                            valid = false;
                            break;
                        }
                        const c = input[i];
                        const digit: u21 = if (c >= '0' and c <= '9')
                            c - '0'
                        else if (c >= 'a' and c <= 'f')
                            c - 'a' + 10
                        else if (c >= 'A' and c <= 'F')
                            c - 'A' + 10
                        else {
                            valid = false;
                            break;
                        };
                        codepoint = codepoint * 16 + digit;
                        i += 1;
                    }
                    if (valid) {
                        // codepoint 를 UTF-8 로 정확히 인코딩(비-ASCII 도 보존). 인코딩 불가
                        // (lone surrogate 등)면 원문 \uHHHH 를 보존 → 정보 손실/거짓 중복 방지.
                        // surrogate pair(예: 😀)는 각 half 가 인코딩 불가라 원문 escape
                        // 로 남는다 — dedup 키의 escape-형태 구분성 유지(같은 escape 만 중복).
                        var utf8: [4]u8 = undefined;
                        const bytes: []const u8 = if (std.unicode.utf8Encode(codepoint, &utf8)) |n|
                            utf8[0..n]
                        else |_|
                            input[esc_start..i];
                        const k = @min(bytes.len, 256 - out); // while 가드로 out<256 보장
                        @memcpy(buf[out .. out + k], bytes[0..k]);
                        out += k;
                    }
                    continue;
                }
            }
            // 기타 escape: 그대로 복사
            if (out < 256) {
                buf[out] = input[i + 1];
                out += 1;
            }
            i += 2;
        } else {
            if (out < 256) {
                buf[out] = input[i];
                out += 1;
            }
            i += 1;
        }
    }
    return buf[0..out];
}

// ============================================================
// Inline scan helpers — enable_scan=true일 때 파서가 호출
// ============================================================

/// 문자열 리터럴 텍스트에서 따옴표를 제거한다.
/// import_scanner.stripQuotes에 위임한다.
fn stripImportQuotes(text: []const u8) []const u8 {
    return import_scanner.stripQuotes(text) orelse text;
}

/// 따옴표 제거 + escape unescape 를 한 번에 처리. ImportRecord.specifier 가 JS string
/// literal 의 unescape 된 byte 시퀀스를 보유하도록 보장 — esbuild / rolldown 동작과
/// 동등. 구현은 `parser/import_specifier.zig` 에 공통화. (#3025)
fn extractImportSpecifier(self: *Parser, raw: []const u8) []const u8 {
    return import_specifier_unescape.extract(self.allocator, raw);
}

/// Parser scan metadata is consumed before the AST binding scanner runs, so
/// these names must use the same identifier StringValue as semantic symbols.
/// ModuleExportName string literals take `moduleExportName`'s spelling.
fn stableModuleExportName(self: *Parser, node: Node) ParseError2![]const u8 {
    const raw = self.ast.getText(node.span);
    return switch (node.tag) {
        .binding_identifier, .identifier_reference, .assignment_target_identifier, .jsx_identifier => try Scanner.decodeIdentifierEscapesAlloc(self.allocator, raw),
        .string_literal => try moduleExportName(self.allocator, raw),
        else => raw,
    };
}

/// One spelling per ModuleExportName string literal (#5664). A string that
/// is a plain identifier is the identifier (`'v'` is `v`); any other is a
/// double-quoted literal (`'a-b'` is `"a-b"`), which emitters write back
/// verbatim into export clauses and property keys (#4510). Spelling both
/// forms the same lets `import { 'v' as w }` find `export const v`. Escapes
/// and embedded quotes keep the source spelling.
pub fn moduleExportName(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (raw.len < 2 or (raw[0] != '"' and raw[0] != '\'')) return raw;
    const inner = raw[1 .. raw.len - 1];
    if (std.mem.indexOfAny(u8, inner, "\\\"'") != null) return raw;
    if (isPlainIdentifierName(inner)) return inner;
    if (raw[0] == '"') return raw;
    return std.fmt.allocPrint(allocator, "\"{s}\"", .{inner});
}

fn isPlainIdentifierName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |c, i| {
        const ok = std.ascii.isAlphabetic(c) or c == '_' or c == '$' or (i > 0 and std.ascii.isDigit(c));
        if (!ok) return false;
    }
    return true;
}

/// Default and namespace import specifier nodes store the binding span
/// directly, without a child identifier node.
fn stableModuleImportBindingName(self: *Parser, span: Span) ParseError2![]const u8 {
    return Scanner.decodeIdentifierEscapesAlloc(self.allocator, self.ast.source[span.start..span.end]);
}

/// import 선언에서 수집한 specifier들의 바인딩을 scan_import_bindings에 추가한다.
/// scratch_top..scratch.items.len 범위의 specifier 노드를 순회한다.
fn collectImportBindings(self: *Parser, scratch_top: usize, rec_idx: u32) ParseError2!void {
    for (self.scratch.items[scratch_top..]) |spec_idx| {
        if (spec_idx.isNone()) continue;
        if (@backingInt(spec_idx) >= self.ast.nodes.items.len) continue;
        const spec_node = self.ast.getNode(spec_idx);
        switch (spec_node.tag) {
            .import_default_specifier => {
                self.scan_import_bindings.append(self.allocator, .{
                    .kind = .default,
                    .local_name = try stableModuleImportBindingName(self, spec_node.span),
                    .imported_name = "default",
                    .local_span = spec_node.span,
                    .local_symbol_node_index = @backingInt(spec_idx),
                    .import_record_index = rec_idx,
                }) catch {};
            },
            .import_namespace_specifier => {
                self.scan_import_bindings.append(self.allocator, .{
                    .kind = .namespace,
                    .local_name = try stableModuleImportBindingName(self, spec_node.span),
                    .imported_name = "*",
                    .local_span = spec_node.span,
                    .local_symbol_node_index = @backingInt(spec_idx),
                    .import_record_index = rec_idx,
                }) catch {};
            },
            .import_specifier => {
                // binary: left=imported, right=local, flags (SPEC_FLAG_TYPE_ONLY = type-only)
                if ((spec_node.data.binary.flags & SPEC_FLAG_TYPE_ONLY) != 0) continue;
                const imported_idx = spec_node.data.binary.left;
                const local_idx = spec_node.data.binary.right;
                if (imported_idx.isNone()) continue;

                const imported_node = self.ast.getNode(imported_idx);
                const imported_name = try stableModuleExportName(self, imported_node);

                const local_node_idx = if (!local_idx.isNone() and @backingInt(local_idx) != @backingInt(imported_idx))
                    local_idx
                else
                    imported_idx;
                const local_node = self.ast.getNode(local_node_idx);
                const local_name = try stableModuleExportName(self, local_node);

                self.scan_import_bindings.append(self.allocator, .{
                    .kind = .named,
                    .local_name = local_name,
                    .imported_name = imported_name,
                    .local_span = local_node.span,
                    .local_symbol_node_index = @backingInt(local_node_idx),
                    .import_record_index = rec_idx,
                }) catch {};
            },
            else => {},
        }
    }
}

/// import 레코드를 추가하고 인덱스를 반환한다.
fn appendImportRecord(self: *Parser, specifier: []const u8, kind: scan_results_mod.ImportKind, span: Span) u32 {
    return appendSourceImportRecord(self, specifier, kind, span, .none, .{ .start = 0, .len = 0 });
}

fn appendSourceImportRecord(self: *Parser, specifier: []const u8, kind: scan_results_mod.ImportKind, span: Span, source_node: NodeIndex, attrs: NodeList) u32 {
    const rec_idx: u32 = @intCast(self.scan_import_records.items.len);
    self.scan_import_records.append(self.allocator, .{
        .source_node = source_node,
        .specifier = specifier,
        .kind = kind,
        .span = span,
        .attribute_type = import_scanner.attributeType(&self.ast, attrs.start, attrs.len),
    }) catch {};
    return rec_idx;
}

/// export 선언 내부의 declaration 노드에서 export binding을 추출한다.
/// variable_declaration, function_declaration, class_declaration을 처리한다.
fn collectDeclExportBindings(self: *Parser, decl_idx: NodeIndex) ParseError2!void {
    if (decl_idx.isNone()) return;
    if (@backingInt(decl_idx) >= self.ast.nodes.items.len) return;
    const decl_node = self.ast.getNode(decl_idx);
    const first_binding = self.scan_export_bindings.items.len;
    defer {
        for (self.scan_export_bindings.items[first_binding..]) |*binding| {
            binding.source_declaration_node_index = @backingInt(decl_idx);
        }
    }

    switch (decl_node.tag) {
        .variable_declaration => {
            // extra [kind_flags, list.start, list.len]
            const e = decl_node.data.extra;
            if (e + 2 >= self.ast.extra_data.items.len) return;
            const list_start = self.ast.extra_data.items[e + 1];
            const list_len = self.ast.extra_data.items[e + 2];
            if (list_len == 0) return;

            var i: u32 = 0;
            while (i < list_len) : (i += 1) {
                const idx = list_start + i;
                if (idx >= self.ast.extra_data.items.len) break;
                const d_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[idx]));
                if (d_idx.isNone()) continue;
                if (@backingInt(d_idx) >= self.ast.nodes.items.len) continue;
                const d_node = self.ast.getNode(d_idx);
                if (d_node.tag != .variable_declarator) continue;
                // variable_declarator: extra [name, type_ann, init_expr]
                const de = d_node.data.extra;
                if (de >= self.ast.extra_data.items.len) continue;
                const name_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[de]));
                if (name_idx.isNone()) continue;
                if (@backingInt(name_idx) >= self.ast.nodes.items.len) continue;
                const name_node = self.ast.getNode(name_idx);

                // (#4587) declarator shape 를 scan 시 기록: pattern 여부·init 이 fn/class 표현식인지.
                const via_pattern = name_node.tag == .object_pattern or name_node.tag == .array_pattern;
                var init_fn_class = false;
                if (!via_pattern and de + 2 < self.ast.extra_data.items.len) {
                    const init_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[de + 2]));
                    if (!init_idx.isNone() and @backingInt(init_idx) < self.ast.nodes.items.len) {
                        init_fn_class = switch (self.ast.getNode(init_idx).tag) {
                            .function_expression, .function, .arrow_function_expression, .class_expression => true,
                            else => false,
                        };
                    }
                }
                try collectPatternExportBindings(self, name_idx, via_pattern, init_fn_class);
            }
        },
        .function_declaration, .class_declaration => {
            const e = decl_node.data.extra;
            if (e >= self.ast.extra_data.items.len) return;
            const name_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
            if (name_idx.isNone()) return;
            const name_node = self.ast.getNode(name_idx);
            const name = try stableModuleExportName(self, name_node);
            self.scan_export_bindings.append(self.allocator, .{
                .exported_name = name,
                .local_name = name,
                .local_span = name_node.span,
                .local_symbol_node_index = @backingInt(name_idx),
                .kind = .local,
            }) catch {};
        },
        else => {},
    }
}

/// declaration binding pattern의 BoundNames를 export binding으로 수집한다.
fn collectPatternExportBindings(self: *Parser, pattern_idx: NodeIndex, via_pattern: bool, init_fn_class: bool) ParseError2!void {
    var w = ast_walk.bindingIdentifiers(self.allocator, &self.ast, pattern_idx, .{}) catch return;
    defer w.deinit();
    while (w.next() catch null) |name_idx| {
        const name_node = self.ast.getNode(name_idx);
        const name = try stableModuleExportName(self, name_node);
        self.scan_export_bindings.append(self.allocator, .{
            .exported_name = name,
            .local_name = name,
            .local_span = name_node.span,
            .local_symbol_node_index = @backingInt(name_idx),
            .kind = .local,
            .declared_via_pattern = via_pattern,
            .init_is_fn_or_class = init_fn_class,
        }) catch {};
    }
}

/// local_name이 import binding에 존재하면 barrel re-export로 분류한다.
/// 반환: { kind, import_record_index, local_name } — re-export이면 imported_name으로 교체.
fn checkBarrelReExport(self: *Parser, local_name: []const u8) struct {
    kind: scan_results_mod.ExportBindingKind,
    import_record_index: ?u32,
    local_name: []const u8,
} {
    // lazy 구축: 첫 호출 시 local_name → 인덱스 맵 생성 (O(n) → O(1) 조회)
    if (self.scan_import_binding_map.count() == 0 and self.scan_import_bindings.items.len > 0) {
        for (self.scan_import_bindings.items, 0..) |ib, i| {
            if (ib.kind != .namespace) {
                self.scan_import_binding_map.put(self.allocator, ib.local_name, @intCast(i)) catch {};
            }
        }
    }

    if (self.scan_import_binding_map.get(local_name)) |idx| {
        const ib = self.scan_import_bindings.items[idx];
        return .{
            .kind = .re_export,
            .import_record_index = ib.import_record_index,
            .local_name = ib.imported_name,
        };
    }
    return .{
        .kind = .local,
        .import_record_index = null,
        .local_name = local_name,
    };
}
