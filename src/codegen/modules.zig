//! Codegen module import/export emission helpers.

const std = @import("std");
const keep_names = @import("keep_names.zig");
const ast_mod = @import("../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const module_parser = @import("../parser/module.zig");
const rt = @import("../bundler/domain/emission/runtime/runtime_helpers.zig");
const linker_mod = @import("../bundler/domain/linking/linker.zig");

pub fn emitImport(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    const x = module_parser.readImportDeclExtras(self.ast, node.data.extra);

    // `import type { ... }` / `import type X from ...` 같은 declaration-level type-only
    // 는 codegen 단계에서 전체 strip. parser 가 AST 를 보존하는 이유는 semantic 단계의
    // export 검증 + Phase D 의 type-only elision 정보 통합 — runtime 출력엔 흔적 X.
    if (x.is_type_only) return;

    if (self.options.module_format == .cjs) {
        return emitImportCJS(self, x.source, x.specs_start, x.specs_len);
    }

    try self.write("import ");
    switch (x.phase) {
        .defer_ => try self.write("defer "),
        .source => try self.write("source "),
        .none => {},
    }
    if (x.specs_len > 0) {
        try emitImportSpecifiers(self, x.specs_start, x.specs_len);
        try self.write(" from ");
    }
    try self.emitNode(x.source);
    if (x.attrs_len > 0) {
        try self.write(" with ");
        try emitImportAttributes(self, x.attrs_start, x.attrs_len);
    }
    try self.writeByte(';');
}

pub fn emitImportAttributes(self: anytype, attrs_start: u32, attrs_len: u32) !void {
    try self.writeByte('{');
    const indices = self.ast.extra_data.items[attrs_start .. attrs_start + attrs_len];
    for (indices, 0..) |raw_idx, i| {
        if (i > 0) try self.write(", ");
        const attr_node = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
        // 키는 identifier 또는 string literal — string_literal emit의 quote-strip을 피해 raw span 사용.
        const key_node = self.ast.getNode(attr_node.data.binary.left);
        try self.writeNodeSpan(key_node);
        try self.write(": ");
        const value = attr_node.data.binary.right;
        if (!value.isNone()) try self.emitNode(value);
    }
    try self.writeByte('}');
}

/// import specifiers를 타입별로 출력한다.
/// default → 이름만, namespace → * as 이름, named → { a, b }
pub fn emitImportSpecifiers(self: anytype, specs_start: u32, specs_len: u32) !void {
    const spec_indices = self.ast.extra_data.items[specs_start .. specs_start + specs_len];
    var first = true;
    var has_named = false;

    // 1단계: default, namespace 출력
    for (spec_indices) |raw_idx| {
        const spec: NodeIndex = @fromBackingInt(@intCast(raw_idx));
        if (spec.isNone()) continue;
        const spec_node = self.ast.getNode(spec);
        switch (spec_node.tag) {
            .import_default_specifier => {
                if (!first) try self.write(",");
                try emitSpecifierWithRename(self, spec, spec_node);
                first = false;
            },
            .import_namespace_specifier => {
                if (!first) try self.write(",");
                try self.write("* as ");
                try emitSpecifierWithRename(self, spec, spec_node);
                first = false;
            },
            .import_specifier => {
                has_named = true;
            },
            else => {},
        }
    }

    // 2단계: named specifiers를 { } 감싸서 출력
    if (has_named) {
        if (!first) try self.write(", ");
        try self.writeByte('{');
        if (!self.options.minify_whitespace) try self.writeByte(' ');
        const sep: []const u8 = self.listSep();
        var named_first = true;
        for (spec_indices) |raw_idx| {
            const spec: NodeIndex = @fromBackingInt(@intCast(raw_idx));
            if (spec.isNone()) continue;
            const spec_node = self.ast.getNode(spec);
            if (spec_node.tag == .import_specifier) {
                if (!named_first) try self.write(sep);
                try emitImportSpecifierRename(self, spec_node, " as ");
                named_first = false;
            }
        }
        if (!self.options.minify_whitespace) try self.writeByte(' ');
        try self.writeByte('}');
    }
}

/// CJS: import { foo } from './bar' → const {foo}=require('./bar');
/// CJS: import bar from './bar' → const bar=require('./bar').default;
/// CJS: import * as bar from './bar' → const bar=require('./bar');
/// __esm 래핑 모듈: const → var (호이스팅 지원)
pub fn emitImportCJS(self: anytype, source: NodeIndex, specs_start: u32, specs_len: u32) !void {
    if (specs_len == 0) {
        _ = try self.emitRequireRewriteOrCall(source);
        try self.writeByte(';');
        return;
    }

    // specifier 유형 분석 (키워드 생략 판단에 필요)
    const spec_indices = self.ast.extra_data.items[specs_start .. specs_start + specs_len];
    var has_default = false;
    var has_namespace = false;
    var named_count: u32 = 0;

    for (spec_indices) |raw_idx| {
        const spec = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
        switch (spec.tag) {
            .import_default_specifier => has_default = true,
            .import_namespace_specifier => has_namespace = true,
            .import_specifier => named_count += 1,
            else => {},
        }
    }

    // named import만 있고 모든 named binding이 expression rename이면
    // import 선언을 skip한다. CJS named import는 `require_xxx().prop`
    // 직접 참조로 치환되므로 body의 destructuring assignment가 불필요하다.
    if (named_count > 0 and !has_default and !has_namespace and self.options.linking_metadata != null) {
        const meta = self.options.linking_metadata.?;
        var all_expr_renamed = true;
        for (spec_indices) |raw_idx| {
            const spec = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
            if (spec.tag != .import_specifier) continue;
            const local_idx = spec.data.binary.right;
            if (!local_idx.isNone()) {
                if (self.resolveSymbolId(local_idx, meta)) |sid| {
                    if (meta.renames.get(sid)) |rename| {
                        if (!linker_mod.isImportExpressionRename(rename)) {
                            all_expr_renamed = false;
                            break;
                        }
                    } else {
                        all_expr_renamed = false;
                        break;
                    }
                } else {
                    all_expr_renamed = false;
                    break;
                }
            }
        }
        if (all_expr_renamed) return;
    }

    // __esm 호이스팅: var 선언이 래퍼 밖에 있으므로 body에서는 할당만.
    // named import ({a, b})는 destructuring assignment — var 생략 시 ({a,b}=expr) 괄호 필요.
    const skip_keyword = self.options.esm_var_assign_only;
    if (!skip_keyword)
        try self.write(if (self.options.use_var_for_imports) "var " else "const ");

    // named destructuring assignment: ({a,b}=expr); — 괄호 없으면 block으로 파싱됨
    // default+named 동시 (import Foo, {Bar}) 도 named 경로로 들어가므로 괄호 필요
    const needs_paren = skip_keyword and named_count > 0 and !has_namespace;
    if (needs_paren) try self.writeByte('(');

    if (has_namespace) {
        // import * as bar from './bar' → [var] bar=require('./bar');
        for (spec_indices) |raw_idx| {
            const spec = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
            if (spec.tag == .import_namespace_specifier) {
                try emitSpecifierWithRename(self, @fromBackingInt(@intCast(raw_idx)), spec);
                break;
            }
        }
    } else if (has_default and named_count == 0) {
        // import bar from './bar' → [var] bar=require('./bar').default;
        for (spec_indices) |raw_idx| {
            const spec = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
            if (spec.tag == .import_default_specifier) {
                try emitSpecifierWithRename(self, @fromBackingInt(@intCast(raw_idx)), spec);
                break;
            }
        }
    } else if (named_count > 0) {
        // import { foo, bar as baz } from './bar' → const {foo,bar:baz}=require('./bar');
        // import Foo, { bar } from './bar' → const {"default":Foo,bar}=require('./bar');
        try self.writeByte('{');
        var first = true;
        if (has_default) {
            for (spec_indices) |raw_idx| {
                const spec = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
                if (spec.tag == .import_default_specifier) {
                    try self.write("\"default\":");
                    try emitSpecifierWithRename(self, @fromBackingInt(@intCast(raw_idx)), spec);
                    first = false;
                    break;
                }
            }
        }
        for (spec_indices) |raw_idx| {
            const spec = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
            if (spec.tag == .import_specifier) {
                if (!first) try self.writeByte(',');
                try emitImportSpecifierRename(self, spec, ":");
                first = false;
            }
        }
        try self.writeByte('}');
    }

    try self.writeByte('=');

    // __esm body에서 default/namespace import: __toESM(require_xxx()) 래핑 필요.
    // CJS module.exports = fn 패턴에서 .default 프로퍼티가 없으므로 __toESM이
    // 모듈 전체를 default로 설정해준다. default+named 혼합 시에도 적용 —
    // __toESM이 __esModule 체크 후 프로퍼티를 복사하므로 named 접근도 정상 동작.
    const wrap_toesm = self.options.esm_var_assign_only and (has_default or has_namespace);
    if (wrap_toesm) {
        // #1621: minify 시 __toESM → $tE 축약.
        const linked_name = if (self.options.linking_metadata) |lm| lm.to_esm_name else null;
        try self.write(linked_name orelse if (self.options.minify_whitespace) rt.NAMES.TOESM_MIN else "__toESM");
        try self.writeByte('(');
    }
    _ = try self.emitRequireRewriteOrCall(source);
    if (wrap_toesm) try self.writeByte(')');

    if (has_default and !has_namespace and named_count == 0) {
        try self.write(".default");
    }

    if (needs_paren) try self.writeByte(')');
    try self.writeByte(';');
}

/// import_default_specifier / import_namespace_specifier의 이름을 renames 적용하여 출력.
/// 이 노드들은 identifier_reference가 아니라 별도 태그이므로 emitNode에서 renames를 거치지 않음.
pub fn emitSpecifierWithRename(self: anytype, idx: NodeIndex, spec: Node) !void {
    try self.addSourceMapping(spec.span);
    if (self.sourceSymbolId(idx)) |sid| {
        if (self.finalSymbolName(sid)) |name| {
            const source_name = self.ast.getText(spec.span);
            if (!std.mem.eql(u8, name, source_name)) {
                try self.writeIdentifierText(name);
                return;
            }
        }
    }
    try self.writeSpan(spec.data.string_ref);
}

/// import specifier의 imported + rename separator + local 출력.
/// ESM은 " as ", CJS는 ":" 를 separator로 사용한다.
/// imported 쪽은 항상 원본 이름을 사용 (exports 객체의 프로퍼티 키).
/// local 쪽은 rename 적용 (로컬 변수명).
pub fn emitImportSpecifierRename(self: anytype, spec_node: Node, sep: []const u8) !void {
    const imported = spec_node.data.binary.left;
    const local = spec_node.data.binary.right;
    // imported: 항상 원본 이름 (exports 객체 키 = rename 전 이름)
    const imported_node = self.ast.getNode(imported);
    try self.addSourceMapping(imported_node.span);
    try self.writeSpan(imported_node.span);
    // local의 source spelling 또는 exact SymbolId final name이 imported와 다르면
    // separator + local을 출력해 remote property key와 로컬 binding을 구분한다.
    const needs_rename = blk: {
        if (local.isNone()) break :blk false;
        // 원본 텍스트가 다르면 항상 rename 필요 (import { foo as bar })
        const imp_text = self.ast.getText(self.ast.getNode(imported).span);
        const loc_text = self.ast.getText(self.ast.getNode(local).span);
        if (!std.mem.eql(u8, imp_text, loc_text)) break :blk true;
        // 원본 text가 같아도 semantic override/linker final name이 다르면
        // (e.g., import { Foo } → {Foo as Foo$1}) separator가 필요하다.
        if (self.sourceSymbolId(local)) |sid| {
            if (self.finalSymbolName(sid)) |name| {
                if (!std.mem.eql(u8, imp_text, name)) break :blk true;
            }
        }
        break :blk false;
    };
    if (needs_rename) {
        try self.write(sep);
        try self.emitNode(local);
    }
}

pub fn emitExportNamed(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    const x = module_parser.readExportNamedExtras(self.ast, node.data.extra);

    if (self.options.module_format == .cjs) {
        return emitExportNamedCJS(self, x.decl, x.specs_start, x.specs_len, x.source);
    }

    // 번들 모드: export 키워드 생략, declaration만 출력.
    // 단일 파일 transpile 은 rename map 전달용으로만 linking_metadata 를 쓰므로 분기 제외.
    if (self.options.linking_metadata) |lm| {
        if (lm.is_bundle_context and !x.decl.isNone()) {
            try self.emitNode(x.decl);
            return;
        }
    }

    const has_local_renames = if (self.options.semantic_symbol_name_overrides) |names| names.count() != 0 else false;
    const has_linked_renames = if (self.options.linking_metadata) |metadata| metadata.renames.count() != 0 else false;
    if (!x.decl.isNone() and (has_local_renames or has_linked_renames) and try emitRenamedExportDeclaration(self, x.decl)) return;

    // A later block of a merged namespace adds to the binding an earlier
    // declaration already exports.
    if (!x.decl.isNone() and namespaceIsDeclared(self, x.decl)) return self.emitNode(x.decl);

    try self.write("export ");
    if (!x.decl.isNone()) {
        try self.emitNode(x.decl);
    } else {
        try self.writeByte('{');
        if (self.options.minify_whitespace) {
            try self.emitNodeList(x.specs_start, x.specs_len, ",");
        } else {
            try self.writeByte(' ');
            try self.emitNodeList(x.specs_start, x.specs_len, ", ");
            try self.writeByte(' ');
        }
        try self.writeByte('}');
        if (!x.source.isNone()) {
            try self.write(" from ");
            try self.emitNode(x.source);
            if (x.attrs_len > 0) {
                try self.write(" with ");
                try emitImportAttributes(self, x.attrs_start, x.attrs_len);
            }
        }
        try self.writeByte(';');
    }
}

fn namespaceIsDeclared(self: anytype, declaration: NodeIndex) bool {
    const node = self.ast.getNode(declaration);
    if (node.tag != .ts_module_declaration) return false;
    const name = self.ast.getNode(node.data.binary.left);
    return name.tag == .assignment_target_identifier or self.declared_names.contains(self.ast.getText(name.span));
}

fn sourceExportBindingName(self: anytype, binding: NodeIndex) []const u8 {
    if (self.sourceSymbolId(binding)) |sid| {
        if (self.options.semantic_symbols.len != 0) {
            if (sid >= self.options.semantic_symbols.len)
                @panic("export binding has an invalid semantic SymbolId");
            const symbol = self.options.semantic_symbols[sid];
            if (symbol.synthetic_kind == null) return self.ast.getText(symbol.name);
        }
    }
    return self.ast.getText(self.ast.getNode(binding).data.string_ref);
}

/// A compiler-owned local alias must never rename the public ESM binding.
/// Use the existing binding-only walker so defaults and computed keys cannot
/// contribute unrelated bindings to the export list.
fn isSourceNamedExportBinding(self: anytype, binding: NodeIndex) bool {
    if (self.sourceSymbolId(binding)) |sid| {
        if (self.options.semantic_symbols.len != 0) {
            if (sid >= self.options.semantic_symbols.len)
                @panic("named export binding has an invalid semantic SymbolId");
            const symbol = self.options.semantic_symbols[sid];
            return symbol.synthetic_kind == null and symbol.decl_flags.is_exported;
        }
    }
    return true;
}

fn collectExportDeclarationBindings(self: anytype, declaration: NodeIndex, bindings: *std.ArrayList(NodeIndex)) !void {
    const node = self.ast.getNode(declaration);
    switch (node.tag) {
        .variable_declaration => {
            const start = self.ast.extra_data.items[node.data.extra + 1];
            const len = self.ast.extra_data.items[node.data.extra + 2];
            for (0..len) |offset| {
                const declarator = self.ast.getNode(self.ast.readExtraNode(start, @intCast(offset)));
                const target = self.ast.readExtraNode(declarator.data.extra, 0);
                var walker = try @import("../parser/ast_walk.zig").bindingIdentifiers(self.allocator, self.ast, target, .{});
                defer walker.deinit();
                while (try walker.next()) |binding| if (isSourceNamedExportBinding(self, binding)) try bindings.append(self.allocator, binding);
            }
        },
        .function_declaration, .class_declaration => {
            const binding = self.ast.readExtraNode(node.data.extra, 0);
            if (!binding.isNone()) if (isSourceNamedExportBinding(self, binding)) try bindings.append(self.allocator, binding);
        },
        else => return,
    }
}

fn emitRenamedExportDeclaration(self: anytype, declaration: NodeIndex) !bool {
    var bindings: std.ArrayList(NodeIndex) = .empty;
    defer bindings.deinit(self.allocator);
    try collectExportDeclarationBindings(self, declaration, &bindings);
    var renamed = false;
    for (bindings.items) |binding| {
        const source = sourceExportBindingName(self, binding);
        if (!std.mem.eql(u8, source, outputNameForSymbol(self, binding, source))) {
            renamed = true;
            break;
        }
    }
    if (!renamed) return false;
    try self.emitNode(declaration);
    try self.write("export {");
    for (bindings.items, 0..) |binding, index| {
        if (index != 0) try self.writeByte(',');
        const source = sourceExportBindingName(self, binding);
        const output = outputNameForSymbol(self, binding, source);
        try self.addSourceMapping(self.ast.getNode(binding).span);
        try self.writeIdentifierText(output);
        if (!std.mem.eql(u8, source, output)) {
            try self.write(" as ");
            try self.write(source);
        }
    }
    try self.write("};");
    return true;
}

/// ESM export specifier: `foo` 또는 `foo as bar`
/// writeNodeSpan 대신 사용 — 원본 span에 공백이 포함될 수 있으므로 구조적으로 출력.
pub fn emitExportSpecifier(self: anytype, node: Node) !void {
    const local_idx = node.data.binary.left;
    const exported_idx = node.data.binary.right;
    const local_node = self.ast.getNode(local_idx);
    const exported_node = self.ast.getNode(exported_idx);
    const local_text = self.ast.getText(local_node.span);
    const exported_text = self.ast.getText(exported_node.span);
    const output_local_text = if (self.sourceSymbolId(local_idx)) |sid|
        (self.finalSymbolName(sid) orelse local_text)
    else
        local_text;
    try self.addSourceMapping(local_node.span);
    if (std.mem.eql(u8, output_local_text, local_text)) {
        try self.write(local_text);
    } else {
        try self.writeIdentifierText(output_local_text);
    }
    if (!std.mem.eql(u8, output_local_text, exported_text)) {
        try self.write(" as ");
        try self.addSourceMapping(exported_node.span);
        try self.write(exported_text);
    }
}

/// CJS: export const x = 1 → const x=1;exports.x=x;
/// CJS: export { foo } → exports.foo=foo;
/// CJS: export { foo, default as Bar } from './bar' → exports.foo=require("./bar").foo;exports.Bar=require("./bar").default;
pub fn emitExportNamedCJS(self: anytype, decl: NodeIndex, specs_start: u32, specs_len: u32, source: NodeIndex) !void {
    if (self.options.skip_cjs_named_export_decls) return;

    if (!decl.isNone() and @backingInt(decl) < self.ast.nodes.items.len) {
        // export const x = 1 → const x=1; (+ exports.x=x; unless __esm)
        try self.emitNode(decl);
        if (!self.options.skip_cjs_exports)
            try emitCJSExportBinding(self, decl);
        return;
    } else if (self.options.skip_cjs_exports) {
        // __esm 모듈: export { } 구문은 __export()가 처리하므로 생략
        return;
    } else {
        const has_source = !source.isNone() and @backingInt(source) < self.ast.nodes.items.len;
        const spec_indices = self.ast.extra_data.items[specs_start .. specs_start + specs_len];
        for (spec_indices) |raw_idx| {
            const spec = self.ast.getNode(@fromBackingInt(@intCast(raw_idx)));
            if (spec.tag != .export_specifier) continue;

            // export_specifier: { left=local/imported, right=exported }
            // alias 없으면 exported == local (파서가 동일 인덱스 할당)
            const local_idx = spec.data.binary.left;
            const exported_idx = spec.data.binary.right;
            const exported_text = self.ast.getText(self.ast.getNode(exported_idx).span);
            const local_text = self.ast.getText(self.ast.getNode(local_idx).span);
            // Re-export local은 원격 property key이므로 원문을 보존하고,
            // 현재 모듈 export는 source binding의 exact 최종 이름을 쓴다.
            const output_local_text = if (has_source)
                local_text
            else
                outputNameForSymbol(self, local_idx, local_text);

            try self.write(self.options.cjs_exports_name);
            try self.writeByte('.');
            try self.write(exported_text);
            try self.writeByte('=');
            if (has_source) {
                try self.write("require(");
                try self.emitNode(source);
                try self.write(").");
            }
            if (std.mem.eql(u8, output_local_text, local_text)) {
                try self.write(local_text);
            } else {
                try self.writeIdentifierText(output_local_text);
            }
            try self.writeByte(';');
        }
    }
}

fn outputNameForSymbol(self: anytype, idx: NodeIndex, source_name: []const u8) []const u8 {
    const sid = self.sourceSymbolId(idx) orelse return source_name;
    return self.finalSymbolName(sid) orelse source_name;
}

/// 변수/함수/클래스 선언에서 이름을 추출하여 exports.name=name; 출력.
/// variable_declarator의 이름은 span 텍스트에서 직접 추출 (extra 경유 불필요).
pub fn emitCJSExportBinding(self: anytype, decl_idx: NodeIndex) !void {
    var bindings: std.ArrayList(NodeIndex) = .empty;
    defer bindings.deinit(self.allocator);
    try collectExportDeclarationBindings(self, decl_idx, &bindings);
    for (bindings.items) |binding| {
        const name = sourceExportBindingName(self, binding);
        const ref_name = outputNameForSymbol(self, binding, name);
        try self.write(self.options.cjs_exports_name);
        try self.writeByte('.');
        try self.write(name);
        try self.writeByte('=');
        try self.writeIdentifierText(ref_name);
        try self.writeByte(';');
    }
}

pub fn emitExportDefault(self: anytype, node_index: NodeIndex, node: Node) !void {
    try self.addSourceMapping(node.span);
    if (self.options.linking_metadata) |metadata| if (metadata.native_default_function) |native| {
        // The final default alias was removed for this exact declaration.
        // A stale projection must fail rather than silently lose the export.
        if (native.source != node_index) return error.InvalidDefaultNameProducer;
        if (native.source == node_index) {
            if (self.options.module_format != .esm or node.data.unary.operand != native.function or
                @backingInt(node_index) >= metadata.symbol_ids.len or metadata.symbol_ids[@backingInt(node_index)] != native.symbol or
                native.function.isNone() or @backingInt(native.function) >= self.ast.nodes.items.len) return error.InvalidDefaultNameProducer;
            const function = self.ast.getNode(native.function);
            if (function.tag != .function_declaration or !self.ast.readExtraNode(function.data.extra, ast_mod.FunctionExtra.name).isNone()) return error.InvalidDefaultNameProducer;
            try self.write("export default ");
            self.export_default_start = self.buf.items.len;
            try self.emitExpr(native.function, .comma, .{});
            return;
        }
    };
    if (self.options.module_format == .cjs) {
        if (self.options.skip_cjs_exports) {
            // __esm 모듈: export는 __export()가 처리.
            // named decl (export default function foo) → 선언만 출력
            // named ref (export default NativeModules) → 이미 선언됨, 무시
            // anonymous expr (export default {...}) → var _default = expr;
            const inner = node.data.unary.operand;
            if (!inner.isNone()) {
                const inner_node = self.ast.getNode(inner);
                const is_named_decl = (inner_node.tag == .function_declaration or inner_node.tag == .class_declaration) and
                    !(@as(NodeIndex, @fromBackingInt(@intCast(self.ast.extra_data.items[inner_node.data.extra])))).isNone();
                if (is_named_decl) {
                    // export default function foo() {} → 선언만 출력
                    try self.emitNode(inner);
                } else {
                    const def_name = if (self.options.linking_metadata) |md| md.default_export_name else "_default";
                    // 합성 placeholder 여부는 linker 가 설정한 flag 로 판별 — 이름 prefix 재추론 금지
                    // (mangler/linker 가 그 이름을 쓰면 오판). metadata 없으면(비-bundle) 합성 간주.
                    const is_synthetic_default = if (self.options.linking_metadata) |md| md.default_export_is_synthetic else true;
                    if (is_synthetic_default) {
                        if (self.options.pm_cjs_early_default_name and inner_node.tag == .function_declaration) {
                            // A synchronous module frame instantiates an anonymous
                            // default declaration before its dependency bodies.
                            try emitDefaultFunctionDeclaration(self, def_name, inner, inner_node);
                            return;
                        }
                        // Preserve namespace-import lowering while giving the snapshot
                        // its own facade binding (`_default = X_ns`).
                        if (!(try tryEmitNsVarAssignment(self, def_name, inner))) {
                            // 합성 변수 (_default, _default$1 등): var 선언 + 할당 필요.
                            if (!self.options.esm_var_assign_only) try self.write(if (self.options.pm_cjs_native_default) "const " else "var ");
                            try self.write(def_name);
                            try self.writeByte('=');
                            // sequence(comma) inner 는 괄호 wrap 필요 — `=a,b` 가 `(=a),b` 로 깨짐 (#4289).
                            try keep_names.emitNamedValue(self, inner, keep_names.defaultExportHint(self, inner), .comma, .{});
                            try self.writeByte(';');
                        }
                    } else if (!self.isExportDefaultSelfRef(inner, def_name)) {
                        // namespace import이면 ns var name을 직접 사용 (rename과 다름).
                        if (!(try tryEmitNsVarAssignment(self, def_name, inner))) {
                            // mangling으로 이름이 바뀐 경우 (View → View$44) 할당 필요.
                            try self.write(def_name);
                            try self.writeByte('=');
                            try self.emitExpr(inner, .comma, .{});
                            try self.writeByte(';');
                        }
                    }
                }
            }
            return;
        }
        const source_value = node.data.unary.operand;
        const value_node = self.ast.getNode(source_value);
        if (value_node.tag == .function_declaration or value_node.tag == .class_declaration) {
            const binding = self.ast.readExtraNode(value_node.data.extra, 0);
            if (!binding.isNone()) if (self.sourceSymbolId(binding)) |sid| {
                if (self.options.source_binding_aliases) |aliases| if (aliases.contains(sid)) {
                    // The original named default declaration owns a module
                    // binding. Its hoisted name-restoration call reads it.
                    try self.emitNode(source_value);
                    try self.write(self.options.cjs_module_name);
                    try self.write(".exports=");
                    try self.emitNode(binding);
                    try self.writeByte(';');
                    return;
                };
            };
        }
        try self.write(self.options.cjs_module_name);
        try self.write(".exports=");
        try self.emitExpr(node.data.unary.operand, .comma, .{});
        try self.writeByte(';');
        return;
    }
    // 번들 모드: export default 키워드 생략, 내부 선언만 출력.
    if (self.options.linking_metadata) |lm| {
        if (lm.is_bundle_context) {
            const inner = node.data.unary.operand;
            if (!inner.isNone()) {
                const inner_node = self.ast.getNode(inner);
                // 이름이 있는 function/class → 그대로 출력
                const is_named_decl = (inner_node.tag == .function_declaration or inner_node.tag == .class_declaration) and
                    !(@as(NodeIndex, @fromBackingInt(@intCast(self.ast.extra_data.items[inner_node.data.extra])))).isNone();
                if (is_named_decl) {
                    try self.emitNode(inner);
                } else if (inner_node.tag == .function_declaration and !self.options.esm_var_assign_only) {
                    // `export default function () {}` is a hoisted declaration: a
                    // module in an import cycle may call it before this module
                    // runs (#5670). `var _default = function () {}` only
                    // initialized it in place.
                    try emitDefaultFunctionDeclaration(self, lm.default_export_name, inner, inner_node);
                } else {
                    const def_name = lm.default_export_name;
                    if (!self.isExportDefaultSelfRef(inner, def_name)) {
                        // namespace import는 실제 값이 `X_ns` 변수에 저장되므로
                        // `def_name = X_ns;` 로 할당. 일반 케이스는 inner 표현식 직접 대입.
                        if (!(try tryEmitNsVarAssignment(self, def_name, inner))) {
                            try emitDefaultVarAssignment(self, def_name, inner);
                        }
                    }
                }
            }
            return;
        }
    }
    const inner_idx = node.data.unary.operand;
    if (node.data.unary.flags & module_parser.EXPORT_DEFAULT_NAMED_DECLARATION != 0 and
        !inner_idx.isNone() and self.ast.getNode(inner_idx).tag == .identifier_reference)
    {
        // The lowering supplied the declaration's exact binding reference.
        // `export default ref` would snapshot it and lose later binding writes.
        try self.write("export{");
        try self.emitNode(inner_idx);
        try self.write(" as default};");
        return;
    }
    try self.write("export default ");
    // export-default-start 마킹: `export default (function(){})` / `export default
    // (class{})` 처럼 식 형태의 function/class 가 선언문(`export default function(){}`)
    // 으로 오파싱되지 않도록 expression emitter 가 괄호를 친다 (esbuild exportDefaultStart).
    // 선언 노드(function_declaration/class_declaration)는 exprNeedsParens 가 제외하므로
    // 마크가 걸려도 영향 없음.
    self.export_default_start = self.buf.items.len;
    // value level = .comma (esbuild SExportDefault SExpr = LComma): 최상위 sequence
    // (`export default (a,b)`)가 괄호로 감싸진다. function/class 선언은 wrap 안 됨(exprNeedsParens 제외).
    // contextual name: 익명 function/arrow/class → "default"
    if (self.fn_map_builder != null and self.isFunctionLike(inner_idx)) {
        const saved = self.pending_fn_name;
        self.pending_fn_name = try self.allocator.dupe(u8, "default");
        defer {
            if (self.pending_fn_name) |s| self.allocator.free(s);
            self.pending_fn_name = saved;
        }
        try self.emitExpr(inner_idx, .comma, .{});
    } else {
        try self.emitExpr(inner_idx, .comma, .{});
    }
    // class/function 선언 뒤에는 세미콜론 불필요
    if (!inner_idx.isNone()) {
        const inner_tag = self.ast.getNode(inner_idx).tag;
        if (inner_tag != .class_declaration and inner_tag != .function_declaration) {
            try self.writeByte(';');
        }
    }
}

/// inner가 namespace import (`import * as X`) 를 참조하면 `<def_name> = <X_ns>;` 할당을 emit.
/// 성공 시 true, namespace import가 아니면 false (caller가 기본 emit 수행).
/// `var Animated$6;` 선언과 `Animated_ns = {...}` 객체 사이 연결을 복원해 default getter가
/// 올바른 namespace 객체를 반환하도록 한다 (#1208).
pub fn tryEmitNsVarAssignment(self: anytype, def_name: []const u8, inner: NodeIndex) !bool {
    const md = self.options.linking_metadata orelse return false;
    const inner_node = self.ast.getNode(inner);
    if (inner_node.tag != .identifier_reference) return false;
    const sid = self.resolveSymbolId(inner, md) orelse return false;
    const entry = md.ns_inline_objects.get(sid) orelse return false;
    const inline_name = md.renames.get(sid) orelse return error.MissingNamespaceInlineObjectRename;
    if (!std.mem.eql(u8, inline_name, entry.var_name)) return error.InvalidNamespaceInlineObjectRename;

    if (!self.options.esm_var_assign_only) try self.write(if (self.options.pm_cjs_native_default) "const " else "var ");
    try self.write(def_name);
    if (self.options.minify_whitespace) {
        try self.writeByte('=');
    } else {
        try self.write(" = ");
    }
    try self.write(inline_name);
    try self.writeByte(';');
    return true;
}

/// `var <name> = <inner>;` 출력 (export default 변환용).
/// `function <name>() {}` for an anonymous default-exported function
/// declaration, named "default" when names are kept.
fn emitDefaultFunctionDeclaration(self: anytype, name: []const u8, inner: NodeIndex, inner_node: Node) !void {
    const saved = self.default_function_name;
    self.default_function_name = name;
    defer self.default_function_name = saved;
    try self.emitNode(inner);
    _ = inner_node;
    if (!self.options.pm_cjs_early_default_name) if (keep_names.defaultExportHint(self, inner)) |hint| {
        try self.writeNewline();
        try self.write(keep_names.helperName(self));
        try self.writeByte('(');
        try self.write(name);
        try self.writeByte(',');
        try self.writeSpace();
        try keep_names.writeQuoted(self, hint);
        try self.write(");");
        self.keep_names_used = true;
    };
}

pub fn emitDefaultVarAssignment(self: anytype, name: []const u8, inner: NodeIndex) !void {
    if (self.options.minify_whitespace) {
        try self.write(if (self.options.pm_cjs_native_default) "const " else "var ");
        try self.write(name);
        try self.writeByte('=');
    } else {
        try self.write(if (self.options.pm_cjs_native_default) "const " else "var ");
        try self.write(name);
        try self.write(" = ");
    }
    // sequence(comma) inner 는 괄호 wrap — `var x = a,b` 가 두 선언으로 깨짐 (#4289).
    try keep_names.emitNamedValue(self, inner, keep_names.defaultExportHint(self, inner), .comma, .{});
    try self.writeByte(';');
}

pub fn emitExportAll(self: anytype, node: Node) !void {
    try self.addSourceMapping(node.span);
    const x = module_parser.readExportAllExtras(self.ast, node.data.extra);
    if (self.options.module_format == .cjs) {
        // export * from './bar' → Object.assign(exports,require('./bar'));
        try self.write("Object.assign(");
        try self.write(self.options.cjs_exports_name);
        try self.write(",require(");
        try self.emitNode(x.source);
        try self.write("));");
        return;
    }
    // export * as ns from './foo' / export * from './foo'
    if (!x.exported_name.isNone()) {
        try self.write("export * as ");
        try self.emitNode(x.exported_name);
        try self.write(" from ");
    } else {
        try self.write("export * from ");
    }
    try self.emitNode(x.source);
    if (x.attrs_len > 0) {
        try self.write(" with ");
        try emitImportAttributes(self, x.attrs_start, x.attrs_len);
    }
    try self.writeByte(';');
}

/// The implicit default facade is a real source semantic identity even though
/// anonymous declarations have no binding_identifier node. Never select it by
/// its synthetic spelling.
fn nativeDefaultFacade(self: anytype, index: NodeIndex) ![]const u8 {
    const context = self.options.native_module_using orelse return error.InvalidNativeModuleDefault;
    if (context.domain != self.ast or index.isNone() or @backingInt(index) >= self.ast.nodes.items.len)
        return error.InvalidNativeModuleDefault;
    const node = self.ast.getNode(index);
    if (node.tag != .export_default_declaration) return error.InvalidNativeModuleDefault;
    const sid = self.sourceSymbolId(index) orelse return error.InvalidNativeModuleDefault;
    const view = context.analysis;
    if (@backingInt(index) >= view.symbol_ids.len or view.symbol_ids[@backingInt(index)] != sid or sid >= view.symbols.len)
        return error.InvalidNativeModuleDefault;
    const symbol = view.symbols[sid];
    const scope = view.scope_owner_map.get(@backingInt(context.root)) orelse return error.InvalidNativeModuleDefault;
    var anchors: usize = 0;
    for (view.references) |reference| {
        if (@backingInt(reference.symbol_id) == sid and @backingInt(reference.scope_id) == scope and
            reference.flags.declare and reference.node_index.isNone() and reference.declaration_node_index.isNone()) anchors += 1;
    }
    if (anchors != 1 or symbol.kind != .variable_const or !symbol.decl_flags.is_const or
        !symbol.decl_flags.is_default_export or !symbol.decl_flags.is_exported or
        @backingInt(symbol.scope_id) != scope or symbol.origin_scope != symbol.scope_id or
        !std.meta.eql(symbol.declaration_span, node.span)) return error.InvalidNativeModuleDefault;
    return self.finalSymbolName(sid) orelse return error.InvalidNativeModuleDefault;
}

fn nativeAnonymousDefaultFunction(self: anytype, index: NodeIndex) bool {
    const node = self.ast.getNode(index);
    if (node.tag != .export_default_declaration) return false;
    const inner = node.data.unary.operand;
    if (inner.isNone()) return false;
    const value = self.ast.getNode(inner);
    return value.tag == .function_declaration and self.ast.readExtraNode(value.data.extra, ast_mod.FunctionExtra.name).isNone();
}

fn emitNativeDefaultValue(self: anytype, inner: NodeIndex) !void {
    // Computed property NamedEvaluation gives anonymous definitions their native
    // default name without introducing a function-local name binding or reading
    // a mutable global Object helper. Parenthesized expressions remain in place.
    if (self.ast.isAnonymousFunctionDefinition(inner)) {
        try self.write("({[\"default\"]:");
        try self.emitExpr(inner, .comma, .{});
        try self.write("})[\"default\"]");
    } else try self.emitExpr(inner, .comma, .{});
}

pub fn emitNativeModuleInstantiationPrologue(self: anytype, root: NodeIndex, indices: []const u32) !void {
    const context = self.options.native_module_using orelse return error.InvalidNativeModuleDefault;
    if (!self.options.module_await_as_yield or self.options.native_module_instantiation_prologue_emitted or
        context.domain != self.ast or context.root != root or root.isNone() or self.ast.getNode(root).tag != .program)
        return error.InvalidNativeModuleDefault;
    const program = self.ast.getNode(root);
    const actual = self.ast.extra_data.items[program.data.list.start..][0..program.data.list.len];
    if (!std.mem.eql(u32, actual, indices)) return error.InvalidNativeModuleDefault;
    for (indices) |raw| {
        const index: NodeIndex = @fromBackingInt(raw);
        if (!nativeAnonymousDefaultFunction(self, index)) continue;
        const name = try nativeDefaultFacade(self, index);
        try self.write("const ");
        try self.write(name);
        try self.writeByte('=');
        try emitNativeDefaultValue(self, self.ast.getNode(index).data.unary.operand);
        try self.write(";\n");
    }
    _ = try @import("statements.zig").emitHoistedFunctionNames(self, indices, false);
    self.options.native_module_instantiation_prologue_emitted = true;
}

/// Called only for the actual root statement list after its prologue. Nested
/// source function statement lists retain their ordinary declaration handling.
pub fn emitNativeModuleDefault(self: anytype, index: NodeIndex) !void {
    const node = self.ast.getNode(index);
    if (nativeAnonymousDefaultFunction(self, index)) {
        _ = try nativeDefaultFacade(self, index);
        return;
    }
    const inner = node.data.unary.operand;
    if (inner.isNone()) return error.InvalidNativeModuleDefault;
    const value = self.ast.getNode(inner);
    if (node.data.unary.flags & module_parser.EXPORT_DEFAULT_NAMED_DECLARATION != 0 and value.tag == .identifier_reference) return;
    if ((value.tag == .function_declaration or value.tag == .class_declaration) and
        !self.ast.readExtraNode(value.data.extra, 0).isNone())
    {
        try self.emitNode(inner);
        return;
    }
    const name = try nativeDefaultFacade(self, index);
    try self.write("const ");
    try self.write(name);
    try self.writeByte('=');
    try emitNativeDefaultValue(self, inner);
    try self.writeByte(';');
}
