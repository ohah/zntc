//! styled-components 1st-party transform — `compiler.styledComponents`.
//!
//! ## 변환 의도
//!
//! Reference: `references/styled-components-babel/src/visitors/displayNameAndId.js` (MIT) /
//! `references/swc-plugins/packages/styled-components/transform/src/visitors/display_name_and_id.rs`
//! (Apache 2.0). 두 구현 모두 다음과 같이 변환:
//!
//! ```js
//! // 입력
//! import styled from "styled-components";
//! const Button = styled.div`color: red;`;
//!
//! // 출력 (이번 PR — babel/swc 표준 형태)
//! import styled from "styled-components";
//! const Button = styled.div.withConfig({ displayName: "Button" })`color: red;`;
//! ```
//!
//! ## 진화
//!
//! - PR 2228 (이전): post-decl `Button.displayName = "Button";` — DevTools 만 충족
//! - **본 PR**: in-place `.withConfig({ displayName })` 래핑 — babel/swc 호환 출력
//! - 후속 PR: componentId hash + SSR 안정화 + chained `.attrs(...)` / `.withConfig(...)`
//!
//! ## hook point
//!
//! - `visitImportDeclaration`: source 가 styled-components 면 default specifier 의 로컬
//!   이름을 `state.default_binding` 에 저장.
//! - `visitVariableDeclarator`: init 변환 후 결과가 `<binding>.X\`...\`` /
//!   `<binding>(arg)\`...\`` 이면 tag 를 `.withConfig({...})` 로 wrap 한 새 노드로 교체.
//!
//! ## 미지원 케이스 (후속 PR)
//!
//! - 클래스 정적 필드: `class { static Child = styled.div\`\` }` (이름 = "Child")
//! - 사용자 명시 `.withConfig({...})` 인식 시 merge / skip
//! - 논리 (`cond && styled.div\`\``)
//! - IIFE (`(() => styled.div\`\`)()`)
//! - chained `var X = Y = styled.div\`\`` 의 outermost name 우선
//! - TS cast: `(styled.div\`\` as any)` / `... satisfies T`

const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_mod = @import("../../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const token_mod = @import("../../lexer/token.zig");
const Span = token_mod.Span;
const module_parser = @import("../../parser/module.zig");
const import_scanner = @import("../../bundler/domain/dependency/import_scanner.zig");
const stmt_info = @import("../../bundler/domain/analysis/stmt_info.zig");
const wyhash = @import("../../util/wyhash.zig");
const string_list = @import("../../util/string_list.zig");
const SymbolKind = @import("../../semantic/symbol.zig").SymbolKind;
const SymbolId = @import("../../semantic/symbol.zig").SymbolId;
const es_helpers = @import("../es_helpers.zig");
const transformer_mod = @import("../transformer.zig");
const Transformer = transformer_mod.Transformer;
const Error = Transformer.Error;

/// v6+ 는 "/native" subpath 도 인정. 추가될 가능성 있음 (vendored fork 등).
pub const STYLED_SOURCES: []const []const u8 = &.{
    "styled-components",
    "styled-components/native",
};

pub fn isStyledImportSource(source: []const u8) bool {
    return string_list.contains(STYLED_SOURCES, source);
}

/// 사용자 옵션 (`styled_components_top_level_import_paths`) 매칭 포함 — vendored fork
/// 인식. babel-plugin-styled-components 의 `topLevelImportPaths` 와 동등 — 단일 `*`
/// glob 지원 (e.g. `@my-org/*`). picomatch 풀 스펙은 미지원.
pub fn isStyledImportSourceWithExtras(source: []const u8, top_level_import_paths: []const []const u8) bool {
    if (isStyledImportSource(source)) return true;
    return string_list.anyGlobMatch(top_level_import_paths, source);
}

/// styled-components 의 named helper imports — minify 등 transform 에 사용.
const NamedHelperSpec = struct {
    imported: []const u8,
    field: []const u8,
    symbol_id_field: []const u8,
};

// `injectGlobal` 은 typically expression-statement (`injectGlobal\`...\`;`) 로 사용되는데
// `maybeMinifyHelperTemplate` 의 hook 이 `visitVariableDeclarator` post-only 라 minify
// 적용 안 됨 → 일관성 위해 named import 추적도 제외 (helpers list 에서 빼서 false
// advertising 방지). expression_statement hook 추가 시 함께 부활.
const NAMED_HELPER_SPECS = [_]NamedHelperSpec{
    .{ .imported = "css", .field = "css_binding", .symbol_id_field = "css_binding_symbol_id" },
    .{ .imported = "keyframes", .field = "keyframes_binding", .symbol_id_field = "keyframes_binding_symbol_id" },
    .{ .imported = "createGlobalStyle", .field = "create_global_style_binding", .symbol_id_field = "create_global_style_binding_symbol_id" },
};

/// `visitImportDeclaration` hook — source 가 styled-components 면:
///   - default specifier 의 local 이름을 `default_binding` 에 저장 (`styled.X\`\``).
///   - named specifier (`{ css, keyframes, createGlobalStyle, injectGlobal }`) 은
///     각각 helper binding 필드에 저장 — minify 등 helper-level transform 에 사용.
/// 옵션 비활성 시 즉시 return (hot path).
pub fn detectStyledImport(self: *Transformer, node: Node) Error!void {
    if (!self.options.styled_components) return;

    const x = module_parser.readImportDeclExtras(self.ast, node.data.extra);
    if (x.is_type_only) return; // type-only import 는 runtime binding 생성 안 함
    if (x.source.isNone()) return;
    const source_node = self.ast.getNode(x.source);
    if (source_node.tag != .string_literal) return;
    const source_text = import_scanner.stripQuotes(self.ast.getText(source_node.span)) orelse return;
    if (!isStyledImportSourceWithExtras(source_text, self.options.styled_components_top_level_import_paths)) return;

    var i: u32 = 0;
    while (i < x.specs_len) : (i += 1) {
        const spec_idx_raw = self.ast.extra_data.items[x.specs_start + i];
        const spec_idx: NodeIndex = @fromBackingInt(@intCast(spec_idx_raw));
        if (spec_idx.isNone()) continue;
        const spec_node = self.ast.getNode(spec_idx);
        switch (spec_node.tag) {
            .import_default_specifier => {
                if (self.plugins.styled_components.default_binding != null) continue;
                const local_name = self.ast.getText(spec_node.data.string_ref);
                if (local_name.len == 0) continue;
                self.plugins.styled_components.default_binding = local_name;
                self.plugins.styled_components.default_binding_node = spec_idx;
                self.plugins.styled_components.default_binding_symbol_id = if (self.getSymbolIdAt(spec_idx)) |symbol_id|
                    @fromBackingInt(@intCast(symbol_id))
                else
                    null;
            },
            .import_specifier => {
                // binary { left=imported, right=local }
                const imported_idx = spec_node.data.binary.left;
                const local_idx = spec_node.data.binary.right;
                if (imported_idx.isNone() or local_idx.isNone()) continue;
                const imported_node = self.ast.getNode(imported_idx);
                if (imported_node.tag != .identifier_reference) continue;
                const imported_name = self.ast.getText(imported_node.data.string_ref);
                const local_node = self.ast.getNode(local_idx);
                if (local_node.tag != .identifier_reference and local_node.tag != .binding_identifier) continue;
                const local_name = self.ast.getText(local_node.data.string_ref);
                if (local_name.len == 0) continue;
                inline for (NAMED_HELPER_SPECS) |spec| {
                    if (std.mem.eql(u8, imported_name, spec.imported) and
                        @field(self.plugins.styled_components, spec.field) == null)
                    {
                        @field(self.plugins.styled_components, spec.field) = local_name;
                        @field(self.plugins.styled_components, spec.symbol_id_field) = if (self.getSymbolIdAt(local_idx)) |symbol_id|
                            @fromBackingInt(@intCast(symbol_id))
                        else
                            null;
                        break;
                    }
                }
            },
            else => {},
        }
    }
}

/// Import elision runs before JSX lowering creates the module-level styled
/// call. Discover its actual source import first, including separate css-helper
/// imports, then keep only that specifier when a supported callsite exists.
pub fn prepareCssPropImport(self: *Transformer, root: NodeIndex) Error!void {
    if (!self.options.styled_components or !self.options.styled_components_css_prop or !self.options.shouldLowerJsx()) return;
    const nodes = try @import("../../parser/ast_walk.zig").collectReachableNodeIndicesFrom(self.allocator, self.ast, root);
    defer self.allocator.free(nodes);
    for (nodes) |raw| {
        const node = self.ast.nodes.items[raw];
        if (node.tag == .import_declaration) try detectStyledImport(self, node);
    }
    if (self.plugins.styled_components.default_binding_node == null) return;
    for (nodes) |raw| {
        if (cssPropWillExtract(self, self.ast.nodes.items[raw])) {
            self.plugins.styled_components.css_prop_import_required = true;
            return;
        }
    }
}

fn cssPropWillExtract(self: *Transformer, node: Node) bool {
    if (node.tag != .jsx_element or !self.ast.hasExtra(node.data.extra, 4)) return false;
    const tag = self.readNodeIdx(node.data.extra, 0);
    if (tag.isNone()) return false;
    const tag_node = self.ast.getNode(tag);
    const text = self.ast.getText(tag_node.span);
    const intrinsic = tag_node.tag == .jsx_identifier and text.len != 0 and text[0] >= 'a' and text[0] <= 'z';
    if (!intrinsic and !isCustomComponentTag(self, tag)) return false;
    const start = self.readU32(node.data.extra, 1);
    const len = self.readU32(node.data.extra, 2);
    for (self.ast.extra_data.items[start..][0..len]) |raw| {
        const attr = self.ast.getNode(@fromBackingInt(raw));
        if (attr.tag != .jsx_attribute or attr.data.binary.left.isNone()) continue;
        const key = self.ast.getNode(attr.data.binary.left);
        if (key.tag != .jsx_identifier or !std.mem.eql(u8, self.ast.getText(key.span), "css")) continue;
        const value = attr.data.binary.right;
        if (value.isNone()) return false;
        return self.ast.getNode(value).tag == .object_expression or extractCssTemplateIdx(self, value) != null;
    }
    return false;
}

/// helper binding 필드 이름 (`maybeMinifyHelperTemplate` 의 tag 매칭에 사용).
const HELPER_BINDING_FIELDS = [_]struct { name: []const u8, symbol_id: []const u8 }{
    .{ .name = "css_binding", .symbol_id = "css_binding_symbol_id" },
    .{ .name = "keyframes_binding", .symbol_id = "keyframes_binding_symbol_id" },
    .{ .name = "create_global_style_binding", .symbol_id = "create_global_style_binding_symbol_id" },
};

/// `visitVariableDeclarator` post-hook — tag 가 styled-components named helper 면
/// minify 옵션 적용. helper 는 컴포넌트 아닌 CSS 조각이라 displayName/componentId
/// injection 은 안 함 (그건 `wrapStyledTag` 의 `styled.X` 만).
pub fn maybeMinifyHelperTemplate(self: *Transformer, init_idx: NodeIndex) Error!NodeIndex {
    if (!self.options.styled_components) return init_idx;
    if (!self.options.styled_components_minify) return init_idx;
    if (init_idx.isNone()) return init_idx;

    const init_node = self.ast.getNode(init_idx);
    if (init_node.tag != .tagged_template_expression) return init_idx;

    const e = init_node.data.extra;
    if (!self.ast.hasExtra(e, 2)) return init_idx;
    const tag_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
    const template_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 1]));
    const flags = self.ast.extra_data.items[e + 2];

    if (!tagMatchesStyledHelper(self, tag_idx)) return init_idx;

    const new_template = try minifyCssTemplate(self, template_idx);
    const final_flags = applyPureFlag(self, flags);
    if (new_template == template_idx and final_flags == flags) return init_idx;

    const new_extra = try self.ast.addExtras(&.{
        @backingInt(tag_idx),
        @backingInt(new_template),
        final_flags,
    });
    return self.ast.addNode(.{
        .tag = .tagged_template_expression,
        .span = init_node.span,
        .data = .{ .extra = new_extra },
    });
}

/// tag 가 styled-components helper binding 의 단순 identifier 인지 확인.
/// `css.x\`\`` 같은 chain 은 미인식 — helper 는 chain 없이 직접 tagged template.
fn tagMatchesStyledHelper(self: *Transformer, tag_idx: NodeIndex) bool {
    if (tag_idx.isNone()) return false;
    const tag_node = self.ast.getNode(tag_idx);
    if (tag_node.tag != .identifier_reference) return false;
    const text = self.ast.getText(tag_node.data.string_ref);
    const state = &self.plugins.styled_components;
    inline for (HELPER_BINDING_FIELDS) |fields| {
        if (@field(state, fields.name)) |b| {
            if (matchesImportedBinding(self, tag_idx, text, b, @field(state, fields.symbol_id))) return true;
        }
    }
    return false;
}

/// chain 분석 결과 — `wrapStyledTag` 가 wrap / merge 결정에 사용.
const ChainAnalysis = struct {
    /// chain root identifier 가 styled binding 과 일치
    matches_binding: bool,
    /// 사용자 명시 `.withConfig(<obj>)` call_expression 의 idx — 가장 outer (= 런타임
    /// later-wins 결과). 없으면 .none. chain 중간에 있어도 capture.
    user_with_config_call: NodeIndex = .none,
};

/// tag chain 분석. root binding 매칭 + 사용자 .withConfig 위치까지 한 번 walk 로 수집.
fn analyzeTagChain(self: *Transformer, tag_idx: NodeIndex) ChainAnalysis {
    const result_no_match: ChainAnalysis = .{ .matches_binding = false };
    const binding = self.plugins.styled_components.default_binding orelse return result_no_match;
    var user_with_config: NodeIndex = .none;
    var current = tag_idx;
    while (true) {
        if (current.isNone()) return result_no_match;
        const node = self.ast.getNode(current);
        switch (node.tag) {
            .identifier_reference => {
                const matches = matchesImportedBinding(
                    self,
                    current,
                    self.ast.getText(node.data.string_ref),
                    binding,
                    self.plugins.styled_components.default_binding_symbol_id,
                );
                return .{ .matches_binding = matches, .user_with_config_call = user_with_config };
            },
            .static_member_expression => {
                if (!self.ast.hasExtra(node.data.extra, 1)) return result_no_match;
                current = @fromBackingInt(@intCast(self.ast.extra_data.items[node.data.extra]));
            },
            .call_expression => {
                if (!self.ast.hasExtra(node.data.extra, 0)) return result_no_match;
                // Check if this call is `<X>.withConfig(...)` — capture outermost (= first encountered).
                const callee_raw = self.ast.extra_data.items[node.data.extra];
                const callee_idx: NodeIndex = @fromBackingInt(@intCast(callee_raw));
                if (user_with_config.isNone() and !callee_idx.isNone()) {
                    const callee_node = self.ast.getNode(callee_idx);
                    if (callee_node.tag == .static_member_expression and self.ast.hasExtra(callee_node.data.extra, 1)) {
                        const prop_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[callee_node.data.extra + 1]));
                        if (!prop_idx.isNone()) {
                            const prop_node = self.ast.getNode(prop_idx);
                            if (prop_node.tag == .identifier_reference and
                                std.mem.eql(u8, self.ast.getText(prop_node.data.string_ref), "withConfig"))
                            {
                                user_with_config = current;
                            }
                        }
                    }
                }
                current = callee_idx;
            },
            else => return result_no_match,
        }
    }
}

/// Imported plugin bindings use exact semantic identity whenever it is available.
/// Name-only matching is reserved for graphless transforms that carry no SymbolIds.
fn matchesImportedBinding(
    self: *Transformer,
    reference_idx: NodeIndex,
    reference_name: []const u8,
    binding_name: []const u8,
    binding_symbol_id: ?SymbolId,
) bool {
    if (binding_symbol_id) |symbol_id| return self.getSymbolIdAt(reference_idx) == @backingInt(symbol_id);
    if (self.semantic_edit_enabled or self.getSymbolIdAt(reference_idx) != null) return false;
    return std.mem.eql(u8, reference_name, binding_name);
}

/// object_property 의 key 노드에서 displayName 으로 사용할 이름을 추출.
/// `stmt_info.plainObjectKeyName` 재사용 — escape 포함 문자열 (`{ "A\"B": ... }`) 은
/// 보수적으로 reject 하여 raw vs decoded 시맨틱 차이로 인한 잘못된 매칭 방지.
pub fn objectPropertyKeyName(self: *Transformer, key_idx: NodeIndex) ?[]const u8 {
    const name = stmt_info.plainObjectKeyName(self.ast, key_idx) orelse return null;
    if (name.len == 0) return null;
    return name;
}

/// `Component = styled.div\`...\`` 형태 처리. visitBinaryNode 의 결과 (assignment_expression)
/// 를 받아 right 가 styled tagged template 이면 LHS identifier 이름으로 wrap.
/// LHS 가 member / computed / destructuring 이면 skip — 정적 이름 추출 불가.
pub fn maybeWrapAssignment(self: *Transformer, assignment_idx: NodeIndex) Error!NodeIndex {
    if (assignment_idx.isNone()) return assignment_idx;
    const node = self.ast.getNode(assignment_idx);
    if (node.tag != .assignment_expression) return assignment_idx;
    const left = node.data.binary.left;
    const right = node.data.binary.right;
    if (left.isNone() or right.isNone()) return assignment_idx;
    if (!isWrappableExpr(self.ast.getNode(right).tag)) return assignment_idx;
    const left_node = self.ast.getNode(left);
    // 일반 assignment: LHS 가 assignment_target_identifier (parser 가 destructuring 컨텍스트
    // 외에서도 단순 식별자 LHS 를 이 태그로 변환).
    // identifier_reference 경로는 일부 변환 후 노드 (block-scope rename 등) 대응.
    if (left_node.tag != .assignment_target_identifier and left_node.tag != .identifier_reference) return assignment_idx;
    const var_name = self.ast.getText(left_node.data.string_ref);
    if (var_name.len == 0) return assignment_idx;

    const new_right = try wrapStyledTagInExpr(self, right, var_name);
    if (new_right == right) return assignment_idx;
    return self.ast.addNode(.{
        .tag = .assignment_expression,
        .span = node.span,
        .data = .{ .binary = .{ .left = left, .right = new_right, .flags = node.data.binary.flags } },
    });
}

/// `parenthesized_expression` + 모든 type assertion 류 — 공통적으로 unary { operand, flags }
/// 데이터 변형. wrapStyledTagInExpr 와 isWrappableExpr 가 이 set 을 공유.
/// 단일 source: `ast.Node.Tag.isTransparentWrapper` (#3129).
fn isUnaryWrapperTag(tag: ast_mod.Node.Tag) bool {
    return ast_mod.Node.Tag.isTransparentWrapper(tag);
}

/// 표현식이 styled tagged template 을 (직접 / wrapper 안에) 포함하면 wrap.
/// caller 가 init.tag 를 사전 검사 (`isWrappableExpr`) 한 뒤 호출.
///
/// 인식 expression wrapper:
///   - `styled.div\`...\`` (직접)
///   - `cond ? styled.div\`\` : styled.div\`\`` (양쪽 branch — babel 동작)
///   - `(styled.div\`\`)` (괄호)
///   - `cond && styled.div\`\`` / `default || styled.div\`\`` / `?? styled.div\`\`` (논리 — 우변만)
///   - `styled.div\`\` as T` / `... satisfies T` / `...!` / legacy `<T>...` / Foo<T> 인스턴스화 (TS)
///   - `styled.div\`\` as Foo` (Flow)
///   - `(() => styled.div\`\`)()` IIFE — expression body + block body `{ return X }` 둘 다
///   - 위 조합
///
/// 미인식 (의도된 한계):
///   - `styled.div\`\` || fallback` 처럼 좌변이 styled 인 논리 — wrap 시 단락평가 시맨틱이
///     변할 수 있어 보수적 skip
pub fn wrapStyledTagInExpr(self: *Transformer, expr_idx: NodeIndex, var_name: []const u8) Error!NodeIndex {
    if (expr_idx.isNone()) return expr_idx;
    const node = self.ast.getNode(expr_idx);
    if (node.tag == .tagged_template_expression) return wrapStyledTag(self, expr_idx, var_name);

    if (node.tag == .conditional_expression) {
        // ternary: a=test, b=consequent, c=alternate. test 는 전파 안 함 (boolean expr).
        const old_b = node.data.ternary.b;
        const old_c = node.data.ternary.c;
        const new_b = try wrapStyledTagInExpr(self, old_b, var_name);
        const new_c = try wrapStyledTagInExpr(self, old_c, var_name);
        if (new_b == old_b and new_c == old_c) return expr_idx;
        return self.ast.addNode(.{
            .tag = .conditional_expression,
            .span = node.span,
            .data = .{ .ternary = .{ .a = node.data.ternary.a, .b = new_b, .c = new_c } },
        });
    }

    if (node.tag == .logical_expression) {
        // && 의 right 가 결과값. || / ?? 도 fallback 위치가 right. left 는 condition/default
        // 라 보통 styled 가 아닐뿐더러, 좌변이 styled 인 `styled.div\`\` || fallback` 케이스는
        // wrap 시 단락평가 시맨틱이 영향 받을 수 있어 보수적 skip.
        const old_right = node.data.binary.right;
        const new_right = try wrapStyledTagInExpr(self, old_right, var_name);
        if (new_right == old_right) return expr_idx;
        return self.ast.addNode(.{
            .tag = .logical_expression,
            .span = node.span,
            .data = .{ .binary = .{
                .left = node.data.binary.left,
                .right = new_right,
                .flags = node.data.binary.flags,
            } },
        });
    }

    if (isUnaryWrapperTag(node.tag)) {
        const old_inner = node.data.unary.operand;
        const new_inner = try wrapStyledTagInExpr(self, old_inner, var_name);
        if (new_inner == old_inner) return expr_idx;
        return self.ast.addNode(.{
            .tag = node.tag,
            .span = node.span,
            .data = .{ .unary = .{ .operand = new_inner, .flags = node.data.unary.flags } },
        });
    }

    if (node.tag == .call_expression) {
        return wrapStyledInIife(self, expr_idx, var_name);
    }

    return expr_idx;
}

/// IIFE `(() => <body>)()` / `(() => <body>)(...args)` — body 에 styled tagged template 이
/// 있으면 body 를 wrap 한 새 call_expression 빌드.
/// expression body + block body (`{ ...; return X }`) 둘 다 인식.
/// callee 가 arrow function 이 아니면 (일반 함수 호출) early-return — hot path 보호.
fn wrapStyledInIife(self: *Transformer, call_idx: NodeIndex, var_name: []const u8) Error!NodeIndex {
    const call_node = self.ast.getNode(call_idx);
    // call extra = [callee, args_start, args_len, flags]
    if (!self.ast.hasExtra(call_node.data.extra, 2)) return call_idx;
    const callee_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[call_node.data.extra]));
    if (callee_idx.isNone()) return call_idx;

    // 다중 paren `((() => X))()` 도 처리 — while 로 unwrap.
    var arrow_idx = callee_idx;
    var arrow_node = self.ast.getNode(arrow_idx);
    while (arrow_node.tag == .parenthesized_expression) {
        arrow_idx = arrow_node.data.unary.operand;
        if (arrow_idx.isNone()) return call_idx;
        arrow_node = self.ast.getNode(arrow_idx);
    }
    if (arrow_node.tag != .arrow_function_expression) return call_idx;

    // arrow extra = [params(0), body(1), flags(2)]
    if (!self.ast.hasExtra(arrow_node.data.extra, 1)) return call_idx;
    const body_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[arrow_node.data.extra + 1]));
    if (body_idx.isNone()) return call_idx;

    // expression body 또는 block body 분기.
    const body_node = self.ast.getNode(body_idx);
    const new_body = if (body_node.tag == .block_statement)
        try wrapStyledInBlockReturns(self, body_idx, var_name)
    else
        try wrapStyledTagInExpr(self, body_idx, var_name);
    if (new_body == body_idx) return call_idx;

    // Rebuild arrow with new body (params / flags 그대로).
    const params_idx_raw = self.ast.extra_data.items[arrow_node.data.extra];
    const arrow_flags = if (self.ast.hasExtra(arrow_node.data.extra, 2))
        self.ast.extra_data.items[arrow_node.data.extra + 2]
    else
        0;
    const new_arrow = try self.addExtraNode(.arrow_function_expression, arrow_node.span, &.{
        params_idx_raw,
        @backingInt(new_body),
        arrow_flags,
    });

    // Re-wrap parens — 원본의 paren chain 깊이만큼 다시 감쌈 (callee 부터 다시 walk).
    var new_callee = new_arrow;
    var paren_walk_idx = callee_idx;
    var paren_walk_node = self.ast.getNode(paren_walk_idx);
    while (paren_walk_node.tag == .parenthesized_expression) {
        new_callee = try self.ast.addNode(.{
            .tag = .parenthesized_expression,
            .span = paren_walk_node.span,
            .data = .{ .unary = .{ .operand = new_callee, .flags = paren_walk_node.data.unary.flags } },
        });
        paren_walk_idx = paren_walk_node.data.unary.operand;
        if (paren_walk_idx.isNone()) break;
        paren_walk_node = self.ast.getNode(paren_walk_idx);
    }

    // Rebuild call (args / flags 그대로).
    const args_start = self.ast.extra_data.items[call_node.data.extra + 1];
    const args_len = self.ast.extra_data.items[call_node.data.extra + 2];
    const call_flags = if (self.ast.hasExtra(call_node.data.extra, 3))
        self.ast.extra_data.items[call_node.data.extra + 3]
    else
        0;
    return try self.addExtraNode(.call_expression, call_node.span, &.{
        @backingInt(new_callee),
        args_start,
        args_len,
        call_flags,
    });
}

/// arrow body 내 return 들을 재귀 walk — return 의 operand 가 styled tagged template 이면 wrap.
/// `es2015_block_scoping.transformStmtFlow` 와 동일한 dispatch 패턴 — control flow 노드의
/// statement child 들을 재귀로 traverse, identity 보존. (Path-A visitor #1672 D2 도입 시
/// 정렬 가능.)
///
/// 인식 case:
///   - `return X;` (직접)
///   - `{ ...; return X; }` (block_statement)
///   - `if (cond) return X;` / `if-else` (if_statement, ternary b/c)
///   - `try { return X } catch (e) { return Y } finally { return Z }` (try_statement)
///   - `switch (x) { case 1: return X; default: return Y; }` (switch_statement)
fn wrapStyledInStmt(self: *Transformer, stmt_idx: NodeIndex, var_name: []const u8) Error!NodeIndex {
    if (stmt_idx.isNone()) return stmt_idx;
    const node = self.ast.getNode(stmt_idx);
    switch (node.tag) {
        .return_statement => {
            const old_operand = node.data.unary.operand;
            if (old_operand.isNone() or !shouldAttemptWrap(self, old_operand)) return stmt_idx;
            const new_operand = try wrapStyledTagInExpr(self, old_operand, var_name);
            if (new_operand == old_operand) return stmt_idx;
            return self.ast.addNode(.{
                .tag = .return_statement,
                .span = node.span,
                .data = .{ .unary = .{ .operand = new_operand, .flags = node.data.unary.flags } },
            });
        },
        .block_statement => return wrapStyledInBlockReturns(self, stmt_idx, var_name),
        .if_statement => {
            // ternary: a=test, b=consequent, c=alternate
            const old_b = node.data.ternary.b;
            const old_c = node.data.ternary.c;
            const new_b = try wrapStyledInStmt(self, old_b, var_name);
            const new_c = try wrapStyledInStmt(self, old_c, var_name);
            if (new_b == old_b and new_c == old_c) return stmt_idx;
            return self.ast.addNode(.{
                .tag = .if_statement,
                .span = node.span,
                .data = .{ .ternary = .{ .a = node.data.ternary.a, .b = new_b, .c = new_c } },
            });
        },
        .try_statement => {
            // ternary: a=try block, b=catch_clause (or .none), c=finally block (or .none)
            const old_a = node.data.ternary.a;
            const old_b = node.data.ternary.b;
            const old_c = node.data.ternary.c;
            const new_a = try wrapStyledInStmt(self, old_a, var_name);
            const new_b = try wrapStyledInCatchClause(self, old_b, var_name);
            const new_c = try wrapStyledInStmt(self, old_c, var_name);
            if (new_a == old_a and new_b == old_b and new_c == old_c) return stmt_idx;
            return self.ast.addNode(.{
                .tag = .try_statement,
                .span = node.span,
                .data = .{ .ternary = .{ .a = new_a, .b = new_b, .c = new_c } },
            });
        },
        .switch_statement => return wrapStyledInSwitch(self, stmt_idx, var_name),
        // switch_case 는 wrapStyledInSwitch 의 walkStmtList 로 dispatch — 자식 stmts 만 walk.
        .switch_case => return wrapStyledInSwitchCase(self, stmt_idx, var_name),
        .while_statement, .do_while_statement, .labeled_statement => {
            // binary: left=test/label, right=body. (do_while_statement 도 같은 layout —
            // parser 는 test 를 left 에, body 를 right 에 저장.)
            const old_body = node.data.binary.right;
            const new_body = try wrapStyledInStmt(self, old_body, var_name);
            if (new_body == old_body) return stmt_idx;
            return self.ast.addNode(.{
                .tag = node.tag,
                .span = node.span,
                .data = .{ .binary = .{
                    .left = node.data.binary.left,
                    .right = new_body,
                    .flags = node.data.binary.flags,
                } },
            });
        },
        .for_statement => {
            // extra = [init, test, update, body]. body 만 walk.
            if (!self.ast.hasExtra(node.data.extra, 3)) return stmt_idx;
            const old_body: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[node.data.extra + 3]));
            const new_body = try wrapStyledInStmt(self, old_body, var_name);
            if (new_body == old_body) return stmt_idx;
            return try self.addExtraNode(.for_statement, node.span, &.{
                self.ast.extra_data.items[node.data.extra],
                self.ast.extra_data.items[node.data.extra + 1],
                self.ast.extra_data.items[node.data.extra + 2],
                @backingInt(new_body),
            });
        },
        .for_in_statement, .for_of_statement, .for_await_of_statement => {
            // ternary: a=left binding, b=right iterable, c=body. body 만 walk.
            const old_c = node.data.ternary.c;
            const new_c = try wrapStyledInStmt(self, old_c, var_name);
            if (new_c == old_c) return stmt_idx;
            return self.ast.addNode(.{
                .tag = node.tag,
                .span = node.span,
                .data = .{ .ternary = .{ .a = node.data.ternary.a, .b = node.data.ternary.b, .c = new_c } },
            });
        },
        else => return stmt_idx,
    }
}

/// catch_clause: binary { left=param (or .none), right=block_statement }. body block 만 walk.
fn wrapStyledInCatchClause(self: *Transformer, idx: NodeIndex, var_name: []const u8) Error!NodeIndex {
    if (idx.isNone()) return idx;
    const node = self.ast.getNode(idx);
    if (node.tag != .catch_clause) return idx;
    const old_body = node.data.binary.right;
    const new_body = try wrapStyledInStmt(self, old_body, var_name);
    if (new_body == old_body) return idx;
    return self.ast.addNode(.{
        .tag = .catch_clause,
        .span = node.span,
        .data = .{ .binary = .{
            .left = node.data.binary.left,
            .right = new_body,
            .flags = node.data.binary.flags,
        } },
    });
}

/// stmt list 를 wrapStyledInStmt 로 walk — 변경 없으면 null 반환 (caller identity 보존),
/// 변경 있으면 새 NodeList 반환. block_statement / switch_statement / switch_case 의
/// 공통 list-walking 패턴 통합.
fn walkStmtList(self: *Transformer, list_start: u32, list_len: u32, var_name: []const u8) Error!?ast_mod.NodeList {
    const top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(top);

    var changed = false;
    var i: u32 = 0;
    while (i < list_len) : (i += 1) {
        const item_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[list_start + i]));
        const new_item = try wrapStyledInStmt(self, item_idx, var_name);
        if (new_item != item_idx) changed = true;
        try self.scratch.append(self.allocator, new_item);
    }

    if (!changed) return null;
    return try self.ast.addNodeList(self.scratch.items[top..]);
}

/// switch_statement: extra = [discriminant, cases_start, cases_len]. 각 case 를 walk.
fn wrapStyledInSwitch(self: *Transformer, switch_idx: NodeIndex, var_name: []const u8) Error!NodeIndex {
    const node = self.ast.getNode(switch_idx);
    if (!self.ast.hasExtra(node.data.extra, 2)) return switch_idx;
    const cases_start = self.ast.extra_data.items[node.data.extra + 1];
    const cases_len = self.ast.extra_data.items[node.data.extra + 2];

    // switch_case 도 dispatch 통과 — wrapStyledInStmt 가 .switch_case arm 으로 분기.
    const new_list = (try walkStmtList(self, cases_start, cases_len, var_name)) orelse return switch_idx;
    return try self.addExtraNode(.switch_statement, node.span, &.{
        self.ast.extra_data.items[node.data.extra],
        new_list.start,
        new_list.len,
    });
}

/// switch_case: extra = [test (or .none for default), stmts_start, stmts_len]. stmts walk.
fn wrapStyledInSwitchCase(self: *Transformer, case_idx: NodeIndex, var_name: []const u8) Error!NodeIndex {
    const node = self.ast.getNode(case_idx);
    if (node.tag != .switch_case) return case_idx;
    if (!self.ast.hasExtra(node.data.extra, 2)) return case_idx;
    const stmts_start = self.ast.extra_data.items[node.data.extra + 1];
    const stmts_len = self.ast.extra_data.items[node.data.extra + 2];

    const new_list = (try walkStmtList(self, stmts_start, stmts_len, var_name)) orelse return case_idx;
    return try self.addExtraNode(.switch_case, node.span, &.{
        self.ast.extra_data.items[node.data.extra],
        new_list.start,
        new_list.len,
    });
}

/// block_statement 의 statements 순회 — 각 stmt 를 wrapStyledInStmt 로 재귀 walk.
fn wrapStyledInBlockReturns(self: *Transformer, block_idx: NodeIndex, var_name: []const u8) Error!NodeIndex {
    const block_node = self.ast.getNode(block_idx);
    const list = block_node.data.list;
    const new_list = (try walkStmtList(self, list.start, list.len, var_name)) orelse return block_idx;
    return self.ast.addNode(.{
        .tag = .block_statement,
        .span = block_node.span,
        .data = .{ .list = new_list },
    });
}

fn isWrappableExpr(tag: ast_mod.Node.Tag) bool {
    return tag == .tagged_template_expression or
        tag == .conditional_expression or
        tag == .logical_expression or
        tag == .call_expression or // IIFE — wrapStyledInIife 가 non-IIFE 는 fast early-return
        isUnaryWrapperTag(tag);
}

/// caller 의 fast-path 사전 필터 — visitVariableDeclarator / visitObjectProperty 가 매
/// declarator 마다 호출. 옵션 OFF / binding 미감지 / wrappable 하지 않은 init 면 var_name
/// 추출 + 함수 호출 비용을 회피.
pub fn shouldAttemptWrap(self: *Transformer, expr_idx: NodeIndex) bool {
    if (!self.options.styled_components) return false;
    if (self.plugins.styled_components.default_binding == null) return false;
    if (expr_idx.isNone()) return false;
    return isWrappableExpr(self.ast.getNode(expr_idx).tag);
}

/// 주어진 `.withConfig(<obj>)` call_expression 노드의 args object 가 object_expression 이면
/// 반환. 아니면 null (computed args / 인자 없음 / array literal 등 — MERGE 불가).
fn withConfigCallArgsObj(self: *Transformer, call_idx: NodeIndex) ?NodeIndex {
    const node = self.ast.getNode(call_idx);
    if (node.tag != .call_expression) return null;
    if (!self.ast.hasExtra(node.data.extra, 2)) return null;
    const args_start = self.ast.extra_data.items[node.data.extra + 1];
    const args_len = self.ast.extra_data.items[node.data.extra + 2];
    if (args_len < 1) return null;
    const arg0_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[args_start]));
    if (arg0_idx.isNone()) return null;
    if (self.ast.getNode(arg0_idx).tag != .object_expression) return null;
    return arg0_idx;
}

/// chain 의 `target_call_idx` 를 `new_call_idx` 로 swap 한 새 chain 을 빌드.
/// `current_idx` 부터 descend 하며 target 을 찾고, 만나면 new_call 로 교체. 위로 돌아오면서
/// member/call 노드를 새 child 로 rebuild. 변경 없으면 current_idx 그대로 반환 (identity).
fn rewriteChainAt(
    self: *Transformer,
    current_idx: NodeIndex,
    target_call_idx: NodeIndex,
    new_call_idx: NodeIndex,
) Error!NodeIndex {
    if (current_idx == target_call_idx) return new_call_idx;
    if (current_idx.isNone()) return current_idx;
    const node = self.ast.getNode(current_idx);
    switch (node.tag) {
        .static_member_expression => {
            if (!self.ast.hasExtra(node.data.extra, 1)) return current_idx;
            const obj_raw = self.ast.extra_data.items[node.data.extra];
            const obj_idx: NodeIndex = @fromBackingInt(@intCast(obj_raw));
            const new_obj = try rewriteChainAt(self, obj_idx, target_call_idx, new_call_idx);
            if (new_obj == obj_idx) return current_idx;
            const prop_raw = self.ast.extra_data.items[node.data.extra + 1];
            const flags = if (self.ast.hasExtra(node.data.extra, 2))
                self.ast.extra_data.items[node.data.extra + 2]
            else
                0;
            return try self.addExtraNode(.static_member_expression, node.span, &.{ @backingInt(new_obj), prop_raw, flags });
        },
        .call_expression => {
            if (!self.ast.hasExtra(node.data.extra, 2)) return current_idx;
            const callee_raw = self.ast.extra_data.items[node.data.extra];
            const callee_idx: NodeIndex = @fromBackingInt(@intCast(callee_raw));
            const new_callee = try rewriteChainAt(self, callee_idx, target_call_idx, new_call_idx);
            if (new_callee == callee_idx) return current_idx;
            const args_start = self.ast.extra_data.items[node.data.extra + 1];
            const args_len = self.ast.extra_data.items[node.data.extra + 2];
            const flags = if (self.ast.hasExtra(node.data.extra, 3))
                self.ast.extra_data.items[node.data.extra + 3]
            else
                0;
            return try self.addExtraNode(.call_expression, node.span, &.{ @backingInt(new_callee), args_start, args_len, flags });
        },
        else => return current_idx,
    }
}

/// object_expression 의 정적 key 들을 한 번만 스캔하여 displayName / componentId 존재
/// 여부 + spread_element 동반 여부를 동시 반환. spread (`{ ...config }`) 가 있으면 런타임에
/// override 될 수 있어 MERGE 자체를 하면 안 됨 (later-wins 시맨틱) — caller 가 SKIP fallback.
const ObjectKeyScan = struct {
    has_display: bool,
    has_component_id: bool,
    has_spread: bool,
};

fn scanObjectKeys(self: *Transformer, obj_idx: NodeIndex) ObjectKeyScan {
    var result: ObjectKeyScan = .{ .has_display = false, .has_component_id = false, .has_spread = false };
    const obj_node = self.ast.getNode(obj_idx);
    const list = obj_node.data.list;
    const props = self.ast.extra_data.items[list.start .. list.start + list.len];
    for (props) |raw| {
        const prop_idx: NodeIndex = @fromBackingInt(@intCast(raw));
        if (prop_idx.isNone()) continue;
        const prop_node = self.ast.getNode(prop_idx);
        if (prop_node.tag == .spread_element) {
            result.has_spread = true;
            continue;
        }
        if (prop_node.tag != .object_property) continue;
        const name = stmt_info.plainObjectKeyName(self.ast, prop_node.data.binary.left) orelse continue;
        if (std.mem.eql(u8, name, "displayName")) result.has_display = true;
        if (std.mem.eql(u8, name, "componentId")) result.has_component_id = true;
    }
    return result;
}

/// template_literal 의 CSS whitespace 를 minify. no-interp / 보간 있는 케이스 모두 처리.
/// codegen emitTemplateLiteral convention — `list.len == 0` (transformer raw-span shorthand)
/// 이면 no-interp (text in node.span), 그 외엔 children 이 alternating template_element +
/// expression. (과거 `data.none == 0` 은 list.start alias → 보간 template@start==0 오판.)
/// 변경 없으면 identity (template_idx).
fn minifyCssTemplate(self: *Transformer, template_idx: NodeIndex) Error!NodeIndex {
    if (template_idx.isNone()) return template_idx;
    const node = self.ast.getNode(template_idx);
    if (node.tag != .template_literal) return template_idx;

    if (node.data.list.len == 0) {
        // no-interp: text 는 node.span 에 직접 — `\`text\`` 형태.
        return try minifyNoInterpTemplate(self, template_idx, node);
    }
    return try minifyInterpTemplate(self, template_idx, node);
}

/// no-interp template — `\`text\`` 한 덩어리. inner 추출 → collapse → re-wrap.
fn minifyNoInterpTemplate(self: *Transformer, template_idx: NodeIndex, node: ast_mod.Node) Error!NodeIndex {
    const raw = self.ast.getText(node.span);
    if (raw.len < 2 or raw[0] != '`' or raw[raw.len - 1] != '`') return template_idx;
    const inner = raw[1 .. raw.len - 1];
    if (!needsCssMinify(inner)) return template_idx;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(self.allocator);
    try buf.append(self.allocator, '`');
    try collapseCssWhitespace(self.allocator, &buf, inner, true);
    stripTrailingSpaces(&buf);
    try buf.append(self.allocator, '`');

    const new_span = try self.ast.addString(buf.items);
    return self.ast.addNode(.{
        .tag = .template_literal,
        .span = new_span,
        .data = .{ .list = .{ .start = 0, .len = 0 } },
    });
}

/// 보간 있는 template — children 이 `template_element[0], expr, template_element[1], ...,
/// template_element[N]`. 각 template_element 의 quasi text 를 minify (marker 보존).
///   - 첫 element: `\`text${`
///   - 중간 element: `}text${`
///   - 마지막 element: `}text\``
fn minifyInterpTemplate(self: *Transformer, template_idx: NodeIndex, node: ast_mod.Node) Error!NodeIndex {
    const list = node.data.list;
    const items = self.ast.extra_data.items[list.start .. list.start + list.len];

    const top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(top);

    var changed = false;
    for (items) |raw_idx| {
        const child_idx: NodeIndex = @fromBackingInt(@intCast(raw_idx));
        const child = self.ast.getNode(child_idx);
        if (child.tag != .template_element) {
            // expression — 그대로.
            try self.scratch.append(self.allocator, child_idx);
            continue;
        }
        const new_child = try minifyTemplateElement(self, child_idx, child);
        if (new_child != child_idx) changed = true;
        try self.scratch.append(self.allocator, new_child);
    }

    if (!changed) return template_idx;

    const new_list = try self.ast.addNodeList(self.scratch.items[top..]);
    return self.ast.addNode(.{
        .tag = .template_literal,
        .span = node.span,
        .data = .{ .list = new_list },
    });
}

/// template_element 의 marker (`\``/`${`/`}`) 를 보존하면서 inner CSS text 를 minify.
fn minifyTemplateElement(self: *Transformer, element_idx: NodeIndex, node: ast_mod.Node) Error!NodeIndex {
    const raw = self.ast.getText(node.span);
    if (raw.len < 2) return element_idx;

    // Leading marker: `\`` (head) or `}` (middle/tail). Trailing marker: `${` (head/middle) or `\`` (tail).
    const lead = raw[0];
    if (lead != '`' and lead != '}') return element_idx;
    const has_dollar_open = raw.len >= 2 and raw[raw.len - 2] == '$' and raw[raw.len - 1] == '{';
    const trail_len: usize = if (has_dollar_open) 2 else 1; // `${` = 2 bytes, `\`` = 1 byte
    if (!has_dollar_open and raw[raw.len - 1] != '`') return element_idx;

    const inner = raw[1 .. raw.len - trail_len];
    // 첫 quasi (leading=`) 만 leading-ws 스킵, 마지막 quasi (trailing=`) 만 trailing-ws 스킵.
    // 중간 / 인접 ${} 의 quasi 는 보간 경계에 ws 가 의미 있으므로 양 끝 trim 안 함 (collapse 만).
    const skip_leading = lead == '`';
    const skip_trailing = !has_dollar_open; // closing `\``
    if (!needsCssMinifyQuasi(inner, skip_leading, skip_trailing)) return element_idx;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(self.allocator);
    try buf.append(self.allocator, lead);
    try collapseCssWhitespace(self.allocator, &buf, inner, skip_leading);
    if (skip_trailing) stripTrailingSpaces(&buf);
    if (has_dollar_open) {
        try buf.append(self.allocator, '$');
        try buf.append(self.allocator, '{');
    } else {
        try buf.append(self.allocator, '`');
    }

    const new_span = try self.ast.addString(buf.items);
    return self.ast.addNode(.{
        .tag = .template_element,
        .span = new_span,
        .data = .{ .none = 0 },
    });
}

/// CSS whitespace collapse — `text` (markers 제외된 inner) 를 buf 에 append. ws run 을 single
/// space 로. `skip_leading=true` 면 첫 ws run skip.
fn collapseCssWhitespace(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), inner: []const u8, skip_leading: bool) Error!void {
    var prev_ws = skip_leading;
    for (inner) |c| {
        if (isCssWhitespace(c)) {
            if (!prev_ws) {
                try buf.append(allocator, ' ');
                prev_ws = true;
            }
        } else {
            try buf.append(allocator, c);
            prev_ws = false;
        }
    }
}

/// buf 끝의 ' ' 들을 pop. closing marker (`\``) 를 추가하기 직전 호출.
fn stripTrailingSpaces(buf: *std.ArrayList(u8)) void {
    while (buf.items.len > 1 and buf.items[buf.items.len - 1] == ' ') {
        _ = buf.pop();
    }
}

/// quasi 용 needsMinify 체크 — leading/trailing 검사를 옵션으로.
fn needsCssMinifyQuasi(inner: []const u8, check_leading: bool, check_trailing: bool) bool {
    if (inner.len == 0) return false;
    if (check_leading and isCssWhitespace(inner[0])) return true;
    if (check_trailing and isCssWhitespace(inner[inner.len - 1])) return true;
    var prev_ws = false;
    for (inner) |c| {
        const ws = isCssWhitespace(c);
        if (ws and prev_ws) return true;
        if (c == '\t' or c == '\n' or c == '\r') return true;
        prev_ws = ws;
    }
    return false;
}

/// no-interp 전용 needsMinify — 양 끝 trim + ws run collapse 검사.
fn needsCssMinify(inner: []const u8) bool {
    return needsCssMinifyQuasi(inner, true, true);
}

inline fn isCssWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// `wrapStyledTagInExpr` 의 재귀 base case — 직접 tagged_template 일 때만 호출.
fn wrapStyledTag(self: *Transformer, init_idx: NodeIndex, var_name: []const u8) Error!NodeIndex {
    if (var_name.len == 0) return init_idx;
    const init_node = self.ast.getNode(init_idx);

    // tagged_template extra = [tag, template, flags]
    const e = init_node.data.extra;
    if (!self.ast.hasExtra(e, 2)) return init_idx;
    const tag_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
    const template_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 1]));
    const flags = self.ast.extra_data.items[e + 2];

    const chain = analyzeTagChain(self, tag_idx);
    if (!chain.matches_binding) return init_idx;
    // 사용자 명시 `.withConfig(<obj>)` 가 있으면 MERGE — chain 어디에 있든 (outer 든
    // 중간이든) 그 call 의 args object 에 ZNTC 자동 displayName/componentId 를 prepend.
    // 이미 박힌 key 는 보존, spread (`{...config}`) 는 prepend 위치라 user 의 spread 가
    // 우리 값을 자연스럽게 override (= user-intended 시맨틱).
    if (!chain.user_with_config_call.isNone()) {
        return try mergeIntoUserWithConfig(self, init_idx, tag_idx, chain.user_with_config_call, template_idx, flags, var_name);
    }

    const new_tag = try buildWithConfigCall(self, tag_idx, var_name);
    const final_template = if (self.options.styled_components_minify)
        try minifyCssTemplate(self, template_idx)
    else
        template_idx;
    const new_extra = try self.ast.addExtras(&.{
        @backingInt(new_tag),
        @backingInt(final_template),
        applyPureFlag(self, flags),
    });
    return self.ast.addNode(.{
        .tag = .tagged_template_expression,
        .span = init_node.span,
        .data = .{ .extra = new_extra },
    });
}

/// 사용자 `.withConfig(<obj>)` 의 args object 에 ZNTC 자동 displayName/componentId 를
/// **prepend** (스프레드보다 앞) — 사용자가 이미 박은 key 는 그대로 보존되고, spread 가
/// 우리 값을 override 할 수 있어 user-intended 시맨틱 보장.
///
/// chain 어디에 있든 (outer 든 중간이든) 동일 처리. `target_call_idx` 가 .withConfig 이고
/// 첫 인자가 object_expression 이라는 보장을 caller 에서 받음 (`analyzeTagChain` + `withConfigCallArgsObj`).
fn mergeIntoUserWithConfig(
    self: *Transformer,
    init_idx: NodeIndex,
    tag_idx: NodeIndex,
    target_call_idx: NodeIndex,
    template_idx: NodeIndex,
    template_flags: u32,
    var_name: []const u8,
) Error!NodeIndex {
    // 1. target call 의 args object 검증
    const args_obj_idx = withConfigCallArgsObj(self, target_call_idx) orelse return init_idx;

    const state = &self.plugins.styled_components;

    const scan = scanObjectKeys(self, args_obj_idx);
    const want_component_id = self.options.styled_components_ssr and self.options.jsx_filename.len > 0;
    if (want_component_id and state.file_hash_hex == null) {
        state.file_hash_hex = wyhash.hashHex8(self.options.jsx_filename);
    }

    const need_display = !scan.has_display;
    const need_component_id = want_component_id and !scan.has_component_id;
    if (!need_display and !need_component_id) return init_idx;

    // 2. 새 args object 빌드 — ZNTC props 를 PREPEND (spread 보다 앞에 위치).
    //    → user 의 spread 또는 explicit static key 가 자동으로 우리 값을 override.
    const old_obj = self.ast.getNode(args_obj_idx);
    const old_list = old_obj.data.list;
    const old_props = self.ast.extra_data.items[old_list.start .. old_list.start + old_list.len];

    const props_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(props_top);

    if (need_display) {
        const display_name_key = try self.ast.addString("displayName");
        const display_value_span = try buildDisplayNameSpan(self, var_name);
        const display_property = try buildKeyStringProperty(self, display_name_key, display_value_span);
        try self.scratch.append(self.allocator, display_property);
    }
    if (need_component_id) {
        const component_id_key = try self.ast.addString("componentId");
        const component_index = state.component_counter;
        state.component_counter += 1;
        const component_id_value_span = try buildComponentIdSpan(self, state.file_hash_hex.?, component_index);
        const component_id_property = try buildKeyStringProperty(self, component_id_key, component_id_value_span);
        try self.scratch.append(self.allocator, component_id_property);
    }
    for (old_props) |raw| try self.scratch.append(self.allocator, @fromBackingInt(@intCast(raw)));

    const new_obj_list = try self.ast.addNodeList(self.scratch.items[props_top..]);
    const new_obj = try self.ast.addNode(.{
        .tag = .object_expression,
        .span = old_obj.span,
        .data = .{ .list = new_obj_list },
    });

    // 3. 새 call_expression: target_call 의 callee 그대로, args 의 첫번째만 교체.
    const target_call_node = self.ast.getNode(target_call_idx);
    const callee_idx_raw = self.ast.extra_data.items[target_call_node.data.extra];
    const args_start = self.ast.extra_data.items[target_call_node.data.extra + 1];
    const args_len = self.ast.extra_data.items[target_call_node.data.extra + 2];
    const call_flags = if (self.ast.hasExtra(target_call_node.data.extra, 3))
        self.ast.extra_data.items[target_call_node.data.extra + 3]
    else
        0;

    const args_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(args_top);
    try self.scratch.append(self.allocator, new_obj);
    var i: u32 = 1;
    while (i < args_len) : (i += 1) {
        try self.scratch.append(self.allocator, @fromBackingInt(@intCast(self.ast.extra_data.items[args_start + i])));
    }
    const new_args_list = try self.ast.addNodeList(self.scratch.items[args_top..]);

    const new_call = try self.addExtraNode(.call_expression, target_call_node.span, &.{
        callee_idx_raw,
        new_args_list.start,
        new_args_list.len,
        call_flags,
    });

    // 4. chain 의 target_call 을 new_call 로 swap (recursive rebuild).
    const new_tag = try rewriteChainAt(self, tag_idx, target_call_idx, new_call);

    // 5. 새 tagged_template 빌드 (minify 옵션 시 template 도 minify).
    const final_template = if (self.options.styled_components_minify)
        try minifyCssTemplate(self, template_idx)
    else
        template_idx;
    const new_tt_extra = try self.ast.addExtras(&.{
        @backingInt(new_tag),
        @backingInt(final_template),
        applyPureFlag(self, template_flags),
    });
    return self.ast.addNode(.{
        .tag = .tagged_template_expression,
        .span = self.ast.getNode(init_idx).span,
        .data = .{ .extra = new_tt_extra },
    });
}

/// `<tag>.withConfig({ displayName: "<var_name>"[, componentId: "sc-<hash>-<n>"] })` 빌드.
///
/// componentId 는 SSR hydration 결정론적 식별자 — file path 기반 wyhash 8-hex + 파일 내
/// 등장 순서 counter (SWC `sc-<hash>-<n>` 형식과 동일). `options.jsx_filename` 이 비어있는
/// transpile 경로에선 cross-file ID 충돌 위험이 있어 componentId 자체를 생략 (graceful
/// degradation — displayName 만으로 DevTools 표시는 유지). bundle / app 경로는 항상 filename
/// 이 있으므로 정상 emit.
fn buildWithConfigCall(self: *Transformer, tag_idx: NodeIndex, var_name: []const u8) Error!NodeIndex {
    const zero = Span{ .start = 0, .end = 0 };
    const state = &self.plugins.styled_components;
    const with_config_span = try self.ast.addString("withConfig");
    const display_name_key_span = try self.ast.addString("displayName");
    // componentId 는 두 조건 모두 만족 시 emit:
    //  1. ssr 옵션 활성 (default true) — 사용자가 명시적으로 끄지 않음
    //  2. jsx_filename 존재 — file 부분 hash 의 입력
    const emit_component_id = self.options.styled_components_ssr and self.options.jsx_filename.len > 0;
    if (emit_component_id and state.file_hash_hex == null) {
        state.file_hash_hex = wyhash.hashHex8(self.options.jsx_filename);
    }

    const display_value_span = try buildDisplayNameSpan(self, var_name);

    const with_config_ref = try es_helpers.makePropertyNameFromSpan(self, with_config_span);
    // extra = [object, property, flags]
    const member = try self.addExtraNode(.static_member_expression, zero, &.{
        @backingInt(tag_idx),
        @backingInt(with_config_ref),
        0,
    });

    const display_property = try buildKeyStringProperty(self, display_name_key_span, display_value_span);

    const obj_list = if (emit_component_id) blk: {
        const component_id_key = try self.ast.addString("componentId");
        const component_index = state.component_counter;
        state.component_counter += 1;
        const component_id_value_span = try buildComponentIdSpan(self, state.file_hash_hex.?, component_index);
        const component_id_property = try buildKeyStringProperty(self, component_id_key, component_id_value_span);
        break :blk try self.ast.addNodeList(&.{ display_property, component_id_property });
    } else try self.ast.addNodeList(&.{display_property});

    const obj = try self.ast.addNode(.{
        .tag = .object_expression,
        .span = zero,
        .data = .{ .list = obj_list },
    });

    // call_expression: extra = [callee, args_start, args_len, flags]
    const args = try self.ast.addNodeList(&.{obj});
    return self.addExtraNode(.call_expression, zero, &.{
        @backingInt(member),
        args.start,
        args.len,
        0,
    });
}

/// displayName 의 따옴표 포함 string literal span 을 빌드. fileName 옵션 활성 시
/// `<basename>__<var_name>` 형식, 비활성 시 `<var_name>` 만.
///
/// fileName 활성 + `index.tsx` 같은 의미 없는 basename 은 parent dir 명으로 fallback.
/// blockName 이 var_name 과 같으면 prefix 생략 (`Button.tsx` 의 `const Button` →
/// `"Button"`, 중복 회피). blockName 이 digit 으로 시작하면 `_` prefix 부여 (CSS class
/// 호환성 — 식별자 첫 글자 digit 금지).
fn buildDisplayNameSpan(self: *Transformer, var_name: []const u8) Error!Span {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(self.allocator);
    try buf.append(self.allocator, '"');
    try writeDisplayNameInto(self, &buf, var_name);
    try buf.append(self.allocator, '"');
    return self.ast.addString(buf.items);
}

fn writeDisplayNameInto(self: *Transformer, buf: *std.ArrayList(u8), var_name: []const u8) Error!void {
    const block = ensureDisplayNameBlock(self) orelse {
        try buf.appendSlice(self.allocator, var_name);
        return;
    };
    if (std.mem.eql(u8, block, var_name)) {
        try buf.appendSlice(self.allocator, var_name);
        return;
    }
    if (block.len > 0 and block[0] >= '0' and block[0] <= '9') {
        try buf.append(self.allocator, '_');
    }
    try buf.appendSlice(self.allocator, block);
    try buf.appendSlice(self.allocator, "__");
    try buf.appendSlice(self.allocator, var_name);
}

/// fileName 옵션 활성 시 displayName prefix (basename without ext, `index` 면 dirname
/// 으로 fallback) 의 lazy cache. 옵션 비활성/jsx_filename 빈 경우 null.
fn ensureDisplayNameBlock(self: *Transformer) ?[]const u8 {
    if (!self.options.styled_components_file_name) return null;
    if (self.options.jsx_filename.len == 0) return null;

    const state = &self.plugins.styled_components;
    if (state.display_name_block) |b| return b;

    const filename = self.options.jsx_filename;
    const basename_full = std.fs.path.basename(filename);
    const ext = std.fs.path.extension(basename_full);
    const basename_no_ext = basename_full[0 .. basename_full.len - ext.len];

    const block = if (isMeaninglessBasename(self, basename_no_ext)) blk: {
        const dir = std.fs.path.dirname(filename) orelse return null;
        break :blk std.fs.path.basename(dir);
    } else basename_no_ext;

    if (block.len == 0) return null;
    state.display_name_block = block;
    return block;
}

/// `meaninglessFileNames` 옵션의 basename 매칭 — list 에 포함되면 parent dir 로 fallback.
/// 기본 list 는 `["index"]` (babel parity), 사용자가 빈 array 로 override 하면 비활성.
fn isMeaninglessBasename(self: *Transformer, basename_no_ext: []const u8) bool {
    return string_list.contains(self.options.styled_components_meaningless_file_names, basename_no_ext);
}

/// componentId 의 따옴표 포함 string literal span 빌드. namespace 옵션 활성 시
/// `<namespace>__sc-<hash>-<counter>`, 비활성 시 `sc-<hash>-<counter>`.
/// namespace 길이가 임의로 길 수 있어 동적 할당 (`allocPrint`) — fixed buf 함정 회피.
fn buildComponentIdSpan(self: *Transformer, file_hash: [8]u8, counter: u32) Error!Span {
    const ns = self.options.styled_components_namespace;
    const quoted = if (ns.len > 0)
        try std.fmt.allocPrint(self.allocator, "\"{s}__sc-{s}-{d}\"", .{ ns, file_hash, counter })
    else
        try std.fmt.allocPrint(self.allocator, "\"sc-{s}-{d}\"", .{ file_hash, counter });
    defer self.allocator.free(quoted);
    return self.ast.addString(quoted);
}

/// pure 옵션 활성 시 tagged_template_expression flags 에 `is_pure` (`/* @__PURE__ */`)
/// OR. codegen 이 emit 시 styled component 생성 expression 앞에 annotation 부여.
/// minifier (Terser/esbuild/rolldown) 가 미사용 styled component 의 dead-code
/// elimination 적용 가능.
fn applyPureFlag(self: *Transformer, flags: u32) u32 {
    if (!self.options.styled_components_pure) return flags;
    return flags | ast_mod.TaggedTemplateFlags.is_pure;
}

/// `key: "value"` object_property 노드 빌드. key 는 identifier_reference, value 는
/// 따옴표 포함 문자열 리터럴 span 으로 미리 준비되어 있어야 함.
fn buildKeyStringProperty(self: *Transformer, key_span: Span, quoted_value_span: Span) Error!NodeIndex {
    const zero = Span{ .start = 0, .end = 0 };
    const key = try es_helpers.makePropertyNameFromSpan(self, key_span);
    const value = try self.ast.addNode(.{
        .tag = .string_literal,
        .span = quoted_value_span,
        .data = .{ .string_ref = quoted_value_span },
    });
    // object_property: binary = { left=key, right=value, flags }
    return self.ast.addNode(.{
        .tag = .object_property,
        .span = zero,
        .data = .{ .binary = .{ .left = key, .right = value, .flags = 0 } },
    });
}

// ─── cssProp transform (Round 4: 단계별 구현) ───
//
// 본 PR (Step 1) 은 hook entry + state counter + stub 만. 실제 transform 은 후속 PR:
//   Step 2: intrinsic tag (lowercase) + template_literal css value MVP
//   Step 3: tagged template (`css\`\``) css value
//   Step 4: custom component (`<Foo css>`) → `styled(Foo)\`\``
//   Step 5: object form
//   Step 6: styled import auto-inject + program-level hoisting

/// JSX tag 노드 (jsx_identifier 또는 jsx_member_expression) 를 일반 expression
/// (identifier_reference 또는 static_member_expression) 으로 변환. Custom component
/// `<Foo css>` / `<Foo.Bar css>` 의 styled() call 인자 빌드용.
fn jsxTagToExpr(self: *Transformer, idx: NodeIndex) Error!NodeIndex {
    const node = self.ast.getNode(idx);
    switch (node.tag) {
        .jsx_identifier => {
            // 사용자 컴포넌트 참조 — jsx_identifier 의 심볼을 물려받아 번들러 rename 을 따른다.
            const name_text = self.ast.getText(node.span);
            const span = try self.ast.addString(name_text);
            return self.makeIdentifierRefWithSymbol(span, idx);
        },
        .jsx_member_expression => {
            // binary { left=object, right=property } — 둘 다 jsx_identifier 또는 jsx_member_expression
            const obj_idx = node.data.binary.left;
            const prop_idx = node.data.binary.right;
            const obj_expr = try jsxTagToExpr(self, obj_idx);
            // property 는 identifier_reference (member 의 right 자리)
            const prop_node = self.ast.getNode(prop_idx);
            const prop_ref = try es_helpers.makePropertyName(self, self.ast.getText(prop_node.span));
            const zero = Span{ .start = 0, .end = 0 };
            return self.addExtraNode(.static_member_expression, zero, &.{
                @backingInt(obj_expr),
                @backingInt(prop_ref),
                0,
            });
        },
        else => return idx, // unrecognized — caller 가 isCustomComponentTag 로 사전 가드
    }
}

/// jsx tag 가 Custom component (PascalCase 시작 jsx_identifier 또는 jsx_member_expression).
fn isCustomComponentTag(self: *Transformer, idx: NodeIndex) bool {
    if (idx.isNone()) return false;
    const node = self.ast.getNode(idx);
    if (node.tag == .jsx_member_expression) return true;
    if (node.tag != .jsx_identifier) return false;
    const text = self.ast.getText(node.span);
    if (text.len == 0) return false;
    return text[0] >= 'A' and text[0] <= 'Z';
}

/// css value 노드에서 wrap 대상 template_literal 추출:
///   - 직접 template_literal (`css={\`...\`}`) → 그대로 반환
///   - styled-components `css\`...\`` (`css={css\`...\`}`) → 그 quasi 만 추출
///   - 그 외 (object_expression, identifier 등) → null (후속 PR 에서 지원)
fn extractCssTemplateIdx(self: *Transformer, css_value_idx: NodeIndex) ?NodeIndex {
    const node = self.ast.getNode(css_value_idx);
    if (node.tag == .template_literal) return css_value_idx;
    if (node.tag == .tagged_template_expression) {
        const e = node.data.extra;
        if (!self.ast.hasExtra(e, 1)) return null;
        const inner_tag_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
        const inner_template_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 1]));
        if (inner_tag_idx.isNone() or inner_template_idx.isNone()) return null;
        const inner_tag_node = self.ast.getNode(inner_tag_idx);
        if (inner_tag_node.tag != .identifier_reference) return null;
        const css_binding = self.plugins.styled_components.css_binding orelse return null;
        if (!matchesImportedBinding(
            self,
            inner_tag_idx,
            self.ast.getText(inner_tag_node.data.string_ref),
            css_binding,
            self.plugins.styled_components.css_binding_symbol_id,
        )) return null;
        const inner_template_node = self.ast.getNode(inner_template_idx);
        if (inner_template_node.tag != .template_literal) return null;
        return inner_template_idx;
    }
    return null;
}

/// auto-inject 시 사용할 styled default binding 의 base name. collision 발생 시
/// `_styled`, `_styled2`, ... 로 mangled (`resolveStyledInjectName`).
const DEFAULT_STYLED_BINDING = "styled";

/// object_expression 의 dynamic value 들을 prop 으로 forward — primitive literal 이
/// 아닌 value (member expression, call, identifier 등) 를 `_cssN={original}` jsx_attribute
/// 로 만들고, object 안의 value 는 `p._cssN` 으로 교체. babel-plugin-styled-components
/// 의 properties reducer 와 동등한 단순화 — shorthand (`{x}`) 와 primitive 값은 inline
/// 유지, spread/computed key 는 미지원 (후속 PR).
///
/// 변환 일어났으면 새 object idx + caller 의 `did_forward` 에 true. 미변환 시 입력 그대로.
fn forwardObjectInterpolations(
    self: *Transformer,
    obj_idx: NodeIndex,
    forwarded_attrs: *std.ArrayList(NodeIndex),
    callback_refs: *std.ArrayList(NodeIndex),
    did_forward: *bool,
) Error!NodeIndex {
    const obj = self.ast.getNode(obj_idx);
    if (obj.tag != .object_expression) return obj_idx;
    const list = obj.data.list;
    if (list.len == 0) return obj_idx;

    const items = self.ast.extra_data.items[list.start .. list.start + list.len];
    const top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(top);
    const zero = Span{ .start = 0, .end = 0 };
    var changed = false;

    for (items) |raw| {
        const prop_idx: NodeIndex = @fromBackingInt(@intCast(raw));
        const prop = self.ast.getNode(prop_idx);
        if (prop.tag != .object_property) {
            try self.scratch.append(self.allocator, prop_idx);
            continue;
        }
        const value_idx = prop.data.binary.right;
        if (value_idx.isNone()) {
            // shorthand — inline 유지 (사용자 의도)
            try self.scratch.append(self.allocator, prop_idx);
            continue;
        }
        const value_node = self.ast.getNode(value_idx);
        const is_primitive = switch (value_node.tag) {
            .string_literal, .numeric_literal, .bigint_literal, .boolean_literal, .null_literal => true,
            else => false,
        };
        if (is_primitive) {
            try self.scratch.append(self.allocator, prop_idx);
            continue;
        }

        // forward
        changed = true;
        var prop_buf: [32]u8 = undefined;
        const local_id = forwarded_attrs.items.len;
        const prop_name = std.fmt.bufPrint(&prop_buf, "_css{d}", .{local_id}) catch unreachable;
        const prop_name_span = try self.ast.addString(prop_name);

        const attr_name = try es_helpers.makeJsxAttributeName(self, prop_name_span);
        const attr = try self.ast.addNode(.{
            .tag = .jsx_attribute,
            .span = zero,
            .data = .{ .binary = .{ .left = attr_name, .right = value_idx, .flags = 0 } },
        });
        try forwarded_attrs.append(self.allocator, attr);

        // 새 value: `p._cssN`. p_ref + member 만들기.
        const p_ref = try es_helpers.makeSyntheticRef(self, "p");
        try callback_refs.append(self.allocator, p_ref);
        const member_prop_ref = try es_helpers.makePropertyName(self, prop_name);
        const member = try self.addExtraNode(.static_member_expression, zero, &.{
            @backingInt(p_ref),
            @backingInt(member_prop_ref),
            0,
        });
        const new_prop = try self.ast.addNode(.{
            .tag = .object_property,
            .span = zero,
            .data = .{ .binary = .{ .left = prop.data.binary.left, .right = member, .flags = prop.data.binary.flags } },
        });
        try self.scratch.append(self.allocator, new_prop);
    }

    if (!changed) return obj_idx;
    did_forward.* = true;

    const new_props = try self.ast.addNodeList(self.scratch.items[top..]);
    return self.ast.addNode(.{
        .tag = .object_expression,
        .span = obj.span,
        .data = .{ .list = new_props },
    });
}

/// template_literal 의 `${expr}` interpolation 을 prop 으로 forward — 각 expression 을
/// `p => p._cssN` arrow function 으로 교체하고, 원본 expression 을 `_cssN={expr}`
/// jsx_attribute 로 만들어 caller 의 forwarded_attrs 에 push. babel-plugin-styled-components
/// 의 expressions reduce 와 동등 (단, ZNTC 는 binding/function 검출 없이 모든 expression
/// 을 forward — closure capture 회피, 사용자가 props 기반 동적 스타일링 가능).
///
/// no-interp template (list.len == 0) 은 input 그대로 반환.
fn forwardTemplateInterpolations(
    self: *Transformer,
    template_idx: NodeIndex,
    forwarded_attrs: *std.ArrayList(NodeIndex),
) Error!NodeIndex {
    if (template_idx.isNone()) return template_idx;
    const template = self.ast.getNode(template_idx);
    if (template.tag != .template_literal) return template_idx;
    // (과거 `template.data.none == 0` no-interp 가드는 list.start alias 라 보간
    //  template@start==0 을 오판 → 아래 list.len==0 체크가 정본. 중복분기 제거.)
    const list = template.data.list;
    if (list.len == 0) return template_idx;

    const items = self.ast.extra_data.items[list.start .. list.start + list.len];
    const top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(top);
    const zero = Span{ .start = 0, .end = 0 };

    for (items) |raw| {
        const idx: NodeIndex = @fromBackingInt(@intCast(raw));
        const node = self.ast.getNode(idx);
        if (node.tag == .template_element) {
            try self.scratch.append(self.allocator, idx);
            continue;
        }

        // expression — forward
        var prop_buf: [32]u8 = undefined;
        const local_id = forwarded_attrs.items.len;
        const prop_name = std.fmt.bufPrint(&prop_buf, "_css{d}", .{local_id}) catch unreachable;
        const prop_name_span = try self.ast.addString(prop_name);

        // jsx_attribute: `_cssN={original_expr}` (binary { left=name, right=value }).
        const attr_name = try es_helpers.makeJsxAttributeName(self, prop_name_span);
        const attr = try self.ast.addNode(.{
            .tag = .jsx_attribute,
            .span = zero,
            .data = .{ .binary = .{ .left = attr_name, .right = idx, .flags = 0 } },
        });
        try forwarded_attrs.append(self.allocator, attr);

        // arrow function `p => p._cssN`. arrow extras = [params, body, flags].
        const p_span = try self.ast.addString("p");
        const p_param_binding = try es_helpers.makeSyntheticBinding(self, p_span);
        const params_list = try self.ast.addNodeList(&.{p_param_binding});
        const params = try self.ast.addNode(.{
            .tag = .formal_parameters,
            .span = zero,
            .data = .{ .list = params_list },
        });
        const p_ref = try es_helpers.makeSyntheticRefFromSpan(self, p_span);
        const prop_member_ref = try es_helpers.makePropertyName(self, prop_name);
        const member = try self.addExtraNode(.static_member_expression, zero, &.{
            @backingInt(p_ref),
            @backingInt(prop_member_ref),
            0,
        });
        const arrow = try self.addExtraNode(.arrow_function_expression, zero, &.{
            @backingInt(params),
            @backingInt(member),
            0,
        });
        try bindCssPropCallbackSymbols(self, arrow, p_param_binding, &.{p_ref});
        try self.scratch.append(self.allocator, arrow);
    }

    const new_list = try self.ast.addNodeList(self.scratch.items[top..]);
    return self.ast.addNode(.{
        .tag = .template_literal,
        .span = template.span,
        .data = .{ .list = new_list },
    });
}

/// CSS prop forwarding moves its generated callbacks into the module-level
/// styled declaration. Give each callback parameter and its reads one exact
/// identity at construction time so later semantic reanalysis is not needed
/// to distinguish generated `p` from a source binding with the same name.
fn bindCssPropCallbackSymbols(
    self: *Transformer,
    callback: NodeIndex,
    parameter: NodeIndex,
    references: []const NodeIndex,
) Error!void {
    if (!self.semantic_edit_enabled) return;

    const scope = try self.addGeneratedFunctionScope(self.programScope(), callback);
    const symbol = (try self.declareSyntheticInScope(
        parameter,
        self.ast.getNode(parameter).span,
        .parameter,
        scope,
    )) orelse return giveUp(self, "styled CSS prop callback parameter has no SymbolId", .{});
    for (references) |reference| {
        try self.addSyntheticRefInScope(reference, symbol, scope, .{ .read = true });
    }
}

/// program body 의 module-level binding 이름을 sink 에 수집 — semantic analyzer 가
/// 안 돌았을 때의 fallback. 처리 statement: import / var-let-const / function / class /
/// export-named / export-default. destructuring pattern 은 skip (false-positive 위험
/// 보다 false-negative 더 안전).
fn collectModuleLevelBindingsFallback(
    self: *Transformer,
    program_idx: NodeIndex,
    sink: *std.StringHashMapUnmanaged(void),
) Error!void {
    const program = self.ast.getNode(program_idx);
    if (program.tag != .program) return;
    const list = program.data.list;
    for (self.ast.extra_data.items[list.start .. list.start + list.len]) |raw| {
        try collectBindingsFromStatement(self, @fromBackingInt(@intCast(raw)), sink);
    }
}

fn collectBindingsFromStatement(
    self: *Transformer,
    stmt_idx: NodeIndex,
    sink: *std.StringHashMapUnmanaged(void),
) Error!void {
    if (stmt_idx.isNone()) return;
    const node = self.ast.getNode(stmt_idx);
    switch (node.tag) {
        .import_declaration => {
            const x = module_parser.readImportDeclExtras(self.ast, node.data.extra);
            if (x.is_type_only) return; // type-only import 는 runtime binding 등록 안 함
            var i: u32 = 0;
            while (i < x.specs_len) : (i += 1) {
                const spec_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[x.specs_start + i]));
                if (spec_idx.isNone()) continue;
                const spec = self.ast.getNode(spec_idx);
                switch (spec.tag) {
                    .import_default_specifier, .import_namespace_specifier => {
                        try sink.put(self.allocator, self.ast.getText(spec.data.string_ref), {});
                    },
                    .import_specifier => {
                        const local_idx = spec.data.binary.right;
                        if (!local_idx.isNone()) {
                            try sink.put(self.allocator, self.ast.getText(self.ast.getNode(local_idx).span), {});
                        }
                    },
                    else => {},
                }
            }
        },
        .variable_declaration => {
            const e = node.data.extra;
            const list_start = self.ast.extra_data.items[e + 1];
            const list_len = self.ast.extra_data.items[e + 2];
            for (self.ast.extra_data.items[list_start .. list_start + list_len]) |raw| {
                const decl_idx: NodeIndex = @fromBackingInt(@intCast(raw));
                if (decl_idx.isNone()) continue;
                const decl = self.ast.getNode(decl_idx);
                if (decl.tag != .variable_declarator) continue;
                const name_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[decl.data.extra]));
                if (name_idx.isNone()) continue;
                const name_node = self.ast.getNode(name_idx);
                if (name_node.tag == .binding_identifier) {
                    try sink.put(self.allocator, self.ast.getText(name_node.span), {});
                }
            }
        },
        .function_declaration, .class_declaration => {
            const name_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[node.data.extra]));
            if (!name_idx.isNone()) {
                try sink.put(self.allocator, self.ast.getText(self.ast.getNode(name_idx).span), {});
            }
        },
        .export_named_declaration => {
            // extras[0] 자리의 inner declaration 재귀 (`export const x = ...` 등)
            const e = node.data.extra;
            if (self.ast.hasExtra(e, 0)) {
                const inner: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
                if (!inner.isNone()) try collectBindingsFromStatement(self, inner, sink);
            }
        },
        .export_default_declaration => {
            // export_default_declaration 은 unary layout — `node.data.unary.operand` 가
            // inner. (extras 가정은 OOB / garbage 인덱스 회귀 — module.zig:653 와 동일
            // layout 사용해야 함.)
            const inner = node.data.unary.operand;
            if (!inner.isNone()) try collectBindingsFromStatement(self, inner, sink);
        },
        else => {},
    }
}

/// auto-inject styled binding 이름 결정 — root-scope binding collision 시 `_styled`,
/// `_styled2`, ... 후보 순회. 첫 cssProp transform 시 lazy 호출 후 결과 캐싱
/// (`css_prop_inject_name`).
///
/// 우선 `symbols` (semantic analyzer 결과) 활용 — root-scope symbol 만 순회. analyzer
/// 미실행 시 (e.g. transformer-only 단위 테스트 path) program body 를 직접 walk.
fn resolveStyledInjectName(self: *Transformer) Error![]const u8 {
    const state = &self.plugins.styled_components;
    if (state.css_prop_needs_import) return state.css_prop_inject_name;

    var bindings: std.StringHashMapUnmanaged(void) = .empty;
    defer bindings.deinit(self.allocator);
    if (self.symbols.len > 0) {
        for (self.symbols) |sym| {
            if (sym.scope_id.isNone()) continue;
            if (sym.scope_id.toIndex() != 0) continue;
            try bindings.put(self.allocator, sym.nameText(self.ast.source), {});
        }
    } else {
        const root_idx: NodeIndex = @fromBackingInt(@intCast(self.parser_node_count - 1));
        try collectModuleLevelBindingsFallback(self, root_idx, &bindings);
    }

    // With a semantic graph, resolve the preferred spelling against source
    // bindings and direct eval before registering the exact helper SymbolId.
    if (self.semantic_edit_enabled) {
        const base_name = if (bindings.contains(DEFAULT_STYLED_BINDING)) "_styled" else DEFAULT_STYLED_BINDING;
        const output_name = try es_helpers.resolveScopedSyntheticOutputName(self, base_name, self.programScope());
        state.css_prop_inject_name = output_name.name;
        state.css_prop_inject_name_resolved = true;
        state.css_prop_needs_import = true;
        return output_name.name;
    }

    if (!bindings.contains(DEFAULT_STYLED_BINDING)) {
        state.css_prop_inject_name = DEFAULT_STYLED_BINDING;
        state.css_prop_needs_import = true;
        return DEFAULT_STYLED_BINDING;
    }

    var name_buf: [32]u8 = undefined;
    var i: u32 = 1;
    while (true) : (i += 1) {
        const candidate = if (i == 1)
            std.fmt.bufPrint(&name_buf, "_styled", .{}) catch unreachable
        else
            std.fmt.bufPrint(&name_buf, "_styled{d}", .{i}) catch unreachable;
        if (!bindings.contains(candidate)) {
            const owned = try self.allocator.dupe(u8, candidate);
            state.css_prop_inject_name = owned;
            state.css_prop_inject_name_owned = true;
            state.css_prop_needs_import = true;
            return owned;
        }
    }
}

pub fn maybeExtractCssProp(self: *Transformer, jsx_node: ast_mod.Node) Error!?ast_mod.Node {
    if (!self.options.styled_components or !self.options.styled_components_css_prop) return null;
    if (jsx_node.tag != .jsx_element) return null;
    // 사용자 import 있으면 그 이름. 없으면 collision detection 후 unique 이름 + auto-inject flag.
    const default_binding: []const u8 = if (self.plugins.styled_components.default_binding) |b|
        b
    else
        try resolveStyledInjectName(self);

    const e = jsx_node.data.extra;
    const tag_name_idx = self.readNodeIdx(e, 0);
    const attrs_start = self.readU32(e, 1);
    const attrs_len = self.readU32(e, 2);
    const children_start = self.readU32(e, 3);
    const children_len = self.readU32(e, 4);

    if (tag_name_idx.isNone()) return null;
    const tag_name_node = self.ast.getNode(tag_name_idx);
    // 지원 tag 형태:
    //   1. intrinsic: jsx_identifier with lowercase 시작 → `styled.<tag>\`\``
    //   2. custom: jsx_identifier with uppercase 시작 또는 jsx_member_expression → `styled(<expr>)\`\``
    const is_intrinsic = (tag_name_node.tag == .jsx_identifier) and blk: {
        const t = self.ast.getText(tag_name_node.span);
        if (t.len == 0) break :blk false;
        break :blk t[0] >= 'a' and t[0] <= 'z';
    };
    const is_custom = isCustomComponentTag(self, tag_name_idx);
    if (!is_intrinsic and !is_custom) return null;

    var css_attr_pos: ?u32 = null;
    var css_value_idx: NodeIndex = .none;
    var i: u32 = 0;
    while (i < attrs_len) : (i += 1) {
        const attr_idx_raw = self.ast.extra_data.items[attrs_start + i];
        const attr_idx: NodeIndex = @fromBackingInt(@intCast(attr_idx_raw));
        if (attr_idx.isNone()) continue;
        const attr_node = self.ast.getNode(attr_idx);
        if (attr_node.tag != .jsx_attribute) continue;
        const name_idx = attr_node.data.binary.left;
        if (name_idx.isNone()) continue;
        const name_node = self.ast.getNode(name_idx);
        if (name_node.tag != .jsx_identifier) continue;
        if (!std.mem.eql(u8, self.ast.getText(name_node.span), "css")) continue;
        css_attr_pos = i;
        css_value_idx = attr_node.data.binary.right;
        break;
    }
    if (css_attr_pos == null) return null;
    if (css_value_idx.isNone()) return null;

    // css value 분기:
    //   - object_expression (`css={{...}}`) → `styled.div({...})` call
    //   - template_literal (`css={\`...\`}`) → `styled.div\`...\``
    //   - styled `css\`...\`` tagged template → quasi 추출 후 tagged template
    //   - 기타 (identifier 등) → 미지원 (후속 PR)
    const css_value_node_kind = self.ast.getNode(css_value_idx).tag;
    const use_object_form = css_value_node_kind == .object_expression;
    const css_template_idx: NodeIndex = if (use_object_form)
        .none
    else
        extractCssTemplateIdx(self, css_value_idx) orelse return null;

    const state = &self.plugins.styled_components;
    const counter = state.css_prop_counter;
    state.css_prop_counter += 1;

    var name_buf: [64]u8 = undefined;
    // `_styled_<u32>` 최대 길이 18 bytes — 64 byte buffer 에 항상 fit (overflow 불가).
    const generated_name = std.fmt.bufPrint(&name_buf, "_styled_{d}", .{counter}) catch unreachable;
    const generated_span = try self.ast.addString(generated_name);
    const zero = Span{ .start = 0, .end = 0 };

    // template_literal 의 `${expr}` 또는 object_expression 의 dynamic value 를 prop 으로
    // forward (babel parity). 각 expression 을 `p => p._cssN` (template) 또는 `p._cssN`
    // (object) 로 교체 + `_cssN={original}` jsx_attribute 추가. 결과 attrs (css 제거 +
    // forwarded props) 는 attrs rebuild 단계에서 합침.
    var forwarded_attrs: std.ArrayList(NodeIndex) = .empty;
    defer forwarded_attrs.deinit(self.allocator);
    var object_callback_refs: std.ArrayList(NodeIndex) = .empty;
    defer object_callback_refs.deinit(self.allocator);
    var object_did_forward = false;
    const final_template_idx: NodeIndex = if (use_object_form)
        .none
    else
        try forwardTemplateInterpolations(self, css_template_idx, &forwarded_attrs);
    const final_object_idx: NodeIndex = if (use_object_form)
        try forwardObjectInterpolations(self, css_value_idx, &forwarded_attrs, &object_callback_refs, &object_did_forward)
    else
        .none;

    // 사용자 styled import 가 있으면 그 모듈 최상위 바인딩을, 없으면 자동 주입할 합성 import 이름.
    const styled_ref = if (state.default_binding_node) |binding| blk: {
        const source = self.ast.getNode(binding);
        const ref = try self.makeIdentifierRefWithSymbol(source.data.string_ref, binding);
        if (self.semantic_edit_enabled)
            try self.trackUserReadFromBinding(ref, binding, self.programScope());
        break :blk ref;
    } else blk: {
        // Resolve once for the entire module. Re-resolving the already-selected
        // suffix for each JSX scope would keep adding digits (`_styled3`, `_styled32`, ...).
        const resolved = if (state.css_prop_inject_name_resolved)
            state.css_prop_inject_name
        else
            try es_helpers.resolveGeneratedName(self, default_binding);
        if (!std.mem.eql(u8, resolved, state.css_prop_inject_name)) {
            if (state.css_prop_inject_name_owned) self.allocator.free(state.css_prop_inject_name);
            state.css_prop_inject_name = try self.allocator.dupe(u8, resolved);
            state.css_prop_inject_name_owned = true;
        }
        state.css_prop_inject_name_resolved = true;
        const ref = try es_helpers.makeExactSyntheticRef(self, resolved);
        try self.markRuntimeHelperRef(ref);
        if (try self.trackRuntimeHelperImportRef(ref, resolved)) |symbol_id| {
            if (state.css_prop_inject_symbol_id) |existing| {
                if (existing != symbol_id)
                    return giveUp(self, "styled-components css-prop helper changed SymbolId within one module", .{});
            } else {
                state.css_prop_inject_symbol_id = symbol_id;
            }
        }
        break :blk ref;
    };
    // intrinsic: `styled.<tag>` (static_member), custom: `styled(<expr>)` (call_expression)
    const styled_tag = if (is_intrinsic) blk: {
        const tag_prop = try es_helpers.makePropertyName(self, self.ast.getText(tag_name_node.span));
        break :blk try self.addExtraNode(.static_member_expression, zero, &.{
            @backingInt(styled_ref),
            @backingInt(tag_prop),
            0,
        });
    } else blk: {
        const tag_expr = try jsxTagToExpr(self, tag_name_idx);
        const args_list = try self.ast.addNodeList(&.{tag_expr});
        // call_expression: extra = [callee, args_start, args_len, flags]
        break :blk try self.addExtraNode(.call_expression, zero, &.{
            @backingInt(styled_ref),
            args_list.start,
            args_list.len,
            0,
        });
    };

    // styled component init expression:
    //   - object form (forwarding 없음) → `styled.div({...})`
    //   - object form (forwarding 발생) → `styled.div(p => ({...}))` — arrow with parens
    //   - tagged template → `styled.div\`...\``
    const init_expr: NodeIndex = if (use_object_form) blk: {
        const obj_arg: NodeIndex = if (object_did_forward) arrow_blk: {
            // arrow: `p => ({ ... })`. concise body 가 object literal 이면 codegen 측에서
            // `() => ({...})` 로 paren wrap 출력 (object/block 모호성 해소).
            const p_param = try es_helpers.makeSyntheticBinding(self, try self.ast.addString("p"));
            const params_list = try self.ast.addNodeList(&.{p_param});
            const params = try self.ast.addNode(.{
                .tag = .formal_parameters,
                .span = zero,
                .data = .{ .list = params_list },
            });
            // arrow concise body 가 object_expression 일 때 codegen 이 `({...})` 로 wrap 안
            // 하면 `() => {block}` 으로 오인. parenthesized_expression 으로 명시 wrap.
            const paren = try self.ast.addNode(.{
                .tag = .parenthesized_expression,
                .span = zero,
                .data = .{ .unary = .{ .operand = final_object_idx, .flags = 0 } },
            });
            const callback = try self.addExtraNode(.arrow_function_expression, zero, &.{
                @backingInt(params),
                @backingInt(paren),
                0,
            });
            try bindCssPropCallbackSymbols(self, callback, p_param, object_callback_refs.items);
            break :arrow_blk callback;
        } else final_object_idx;
        const args_list = try self.ast.addNodeList(&.{obj_arg});
        break :blk try self.addExtraNode(.call_expression, zero, &.{
            @backingInt(styled_tag),
            args_list.start,
            args_list.len,
            0,
        });
    } else try self.addExtraNode(.tagged_template_expression, zero, &.{
        @backingInt(styled_tag),
        @backingInt(final_template_idx),
        0,
    });

    const binding_id = try es_helpers.makeSyntheticBinding(self, generated_span);
    const binding_symbol: ?SymbolId = if (self.semantic_edit_enabled)
        try self.declareSyntheticInScope(binding_id, jsx_node.span, SymbolKind.variable_const, self.programScope())
    else
        null;
    if (self.semantic_edit_enabled) {
        es_helpers.markStandaloneLateSyntheticTemp(self, binding_symbol, self.programScope());
    }
    const none_idx = @backingInt(NodeIndex.none);
    const declarator = try self.addExtraNode(.variable_declarator, zero, &.{
        @backingInt(binding_id),
        none_idx,
        @backingInt(init_expr),
    });

    const decl_list = try self.ast.addNodeList(&.{declarator});
    const var_decl = try self.addExtraNode(.variable_declaration, zero, &.{
        @backingInt(ast_mod.VariableDeclarationKind.@"const"),
        decl_list.start,
        decl_list.len,
    });

    // Only the program statement visitor drains these declarations. Nested
    // declarator/attribute lists must not consume module-level storage.
    try self.plugins.styled_components.css_prop_pending_decls.append(self.allocator, var_decl);

    const top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(top);
    var j: u32 = 0;
    while (j < attrs_len) : (j += 1) {
        if (j == css_attr_pos.?) continue;
        const idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[attrs_start + j]));
        try self.scratch.append(self.allocator, idx);
    }
    // template interpolation forwarding 으로 생성된 prop attr 들 추가 (`_css0={expr0}` 등).
    for (forwarded_attrs.items) |attr| try self.scratch.append(self.allocator, attr);
    const new_attrs_list = try self.ast.addNodeList(self.scratch.items[top..]);

    const new_tag = try es_helpers.makeSyntheticJsxTag(self, generated_span);
    try self.addSyntheticRefInScope(new_tag, binding_symbol, self.current_scope, .{ .read = true });

    const new_extra = try self.ast.addExtras(&.{
        @backingInt(new_tag),
        new_attrs_list.start,
        new_attrs_list.len,
        children_start,
        children_len,
    });

    return ast_mod.Node{
        .tag = .jsx_element,
        .span = jsx_node.span,
        .data = .{ .extra = new_extra },
    };
}
