//! TypeScript 파싱
//!
//! TS 타입 어노테이션, 선언(interface, type alias, enum, namespace),
//! decorator, 제네릭 파라미터를 파싱하는 함수들.
//! oxc의 ts/types.rs + ts/statement.rs에 대응.
//!
//! 참고:
//! - references/oxc/crates/oxc_parser/src/ts/types.rs
//! - references/oxc/crates/oxc_parser/src/ts/statement.rs

const std = @import("std");
const ast_mod = @import("ast.zig");
const Node = ast_mod.Node;
const Tag = Node.Tag;
const NodeIndex = ast_mod.NodeIndex;

/// TS 키워드 타입 이름 → AST Tag 매핑 (parsePrimaryType에서 사용)
const ts_type_keywords = std.StaticStringMap(Tag).initComptime(.{
    .{ "any", .ts_any_keyword },
    .{ "string", .ts_string_keyword },
    .{ "number", .ts_number_keyword },
    .{ "boolean", .ts_boolean_keyword },
    .{ "bigint", .ts_bigint_keyword },
    .{ "symbol", .ts_symbol_keyword },
    .{ "object", .ts_object_keyword },
    .{ "never", .ts_never_keyword },
    .{ "unknown", .ts_unknown_keyword },
    .{ "undefined", .ts_undefined_keyword },
});
const Parser = @import("parser.zig").Parser;
const ParseError2 = @import("parser.zig").ParseError2;
const type_members = @import("ts/type_members.zig");

pub const PropertySignatureFlags = type_members.PropertySignatureFlags;
pub const parseIndexSignature = type_members.parseIndexSignature;

// ================================================================
// TypeScript Declarations
// ================================================================

/// type Foo = Type;
pub fn parseTsTypeAliasDeclaration(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    try self.advance(); // skip 'type'

    const name = try self.parseSimpleIdentifier();

    // 제네릭 파라미터: type Foo<T> = ...
    var type_params = NodeIndex.none;
    if (self.isAtOpeningAngleBracket()) {
        type_params = try parseTsTypeParameterDeclaration(self);
    }

    try self.expect(.eq);
    const ty = try parseType(self);
    _ = try self.eat(.semicolon);

    const extra_start = try self.ast.addExtra(@backingInt(name));
    _ = try self.ast.addExtra(@backingInt(type_params));
    _ = try self.ast.addExtra(@backingInt(ty));

    return try self.ast.addNode(.{
        .tag = .ts_type_alias_declaration,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .extra = extra_start },
    });
}

/// interface Foo { ... }
/// interface Foo extends Bar, Baz { ... }
/// extra = [name, type_params, extends_start, extends_len, body]
pub fn parseTsInterfaceDeclaration(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    try self.advance(); // skip 'interface'

    const name = try self.parseSimpleIdentifier();

    // 제네릭 파라미터
    var type_params = NodeIndex.none;
    if (self.isAtOpeningAngleBracket()) {
        type_params = try parseTsTypeParameterDeclaration(self);
    }

    // extends (콤마 구분 리스트: interface Foo extends Bar, Baz)
    // NodeList(start, len)로 저장하여 다중 extends를 지원한다.
    // extends 없으면 extends_list.len = 0.
    const scratch_top = self.saveScratch();
    if (try self.eat(.kw_extends)) {
        const first = try parseType(self);
        try self.scratch.append(self.allocator, first);
        while (try self.eat(.comma)) {
            const next = try parseType(self);
            try self.scratch.append(self.allocator, next);
        }
    }
    const extends_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);

    // interface body
    const body = try type_members.parseObjectType(self);

    const extra_start = try self.ast.addExtras(&.{
        @backingInt(name),
        @backingInt(type_params),
        extends_list.start,
        extends_list.len,
        @backingInt(body),
    });

    return try self.ast.addNode(.{
        .tag = .ts_interface_declaration,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .extra = extra_start },
    });
}

/// const enum Foo { A, B, C }
/// const enum은 일반 enum과 동일하게 파싱하되, flags bit0으로 표시.
pub fn parseConstEnum(self: *Parser) ParseError2!NodeIndex {
    try self.advance(); // skip 'const'
    return parseTsEnumDeclarationWithFlags(self, 1);
}

/// enum Foo { A, B, C }
pub fn parseTsEnumDeclaration(self: *Parser) ParseError2!NodeIndex {
    return parseTsEnumDeclarationWithFlags(self, 0);
}

/// enum 파싱. flags bit0=const enum, bit1=ambient declare 문맥.
/// extra = [name, members_start, members_len, flags]
fn parseTsEnumDeclarationWithFlags(self: *Parser, flags: u32) ParseError2!NodeIndex {
    self.ast.has_ts_namespace_or_enum = true;
    const start = self.currentSpan().start;
    try self.advance(); // skip 'enum'

    const name = try self.parseSimpleIdentifier();
    try self.expect(.l_curly);

    const scratch_top = self.saveScratch();
    while (self.current() != .r_curly and self.current() != .eof) {
        const loop_guard_pos = self.scanner.token.span.start;
        const member = try parseTsEnumMember(self);
        try self.scratch.append(self.allocator, member);
        // TS enum 멤버는 ',' 또는 ';'로 구분 가능 (TypeScript 스펙)
        if (!try self.eat(.comma) and !try self.eat(.semicolon)) break;

        if (try self.ensureLoopProgress(loop_guard_pos)) break;
    }

    const end = self.currentSpan().end;
    try self.expect(.r_curly);

    const members = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);

    const extra_start = try self.ast.addExtras(&.{
        @backingInt(name),                                     members.start,               members.len,
        flags | (if (self.ctx.in_ambient) @as(u32, 2) else 0), @backingInt(NodeIndex.none),
    });

    return try self.ast.addNode(.{
        .tag = .ts_enum_declaration,
        .span = .{ .start = start, .end = end },
        .data = .{ .extra = extra_start },
    });
}

fn parseTsEnumMember(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    const name = try self.parsePropertyKey();

    var init_val = NodeIndex.none;
    if (try self.eat(.eq)) {
        // enum 초기값에서 await/yield는 다른 멤버를 참조하는 식별자로 취급한다.
        // 예: enum X { await = 1, y = await } → y의 초기값은 await 멤버 참조
        // in_async/in_generator를 끄고 in_enum_initializer를 켜서
        // module-level top-level await도 식별자로 파싱되도록 한다.
        const saved_ctx = self.ctx;
        const saved_in_enum = self.in_enum_initializer;
        self.ctx.in_async = false;
        self.ctx.in_generator = false;
        self.in_enum_initializer = true;
        init_val = try self.parseAssignmentExpression();
        self.ctx = saved_ctx;
        self.in_enum_initializer = saved_in_enum;
    }

    return try self.ast.addNode(.{
        .tag = .ts_enum_member,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .binary = .{ .left = name, .right = init_val, .flags = 0 } },
    });
}

/// namespace Foo { ... } / module "name" { ... }
pub fn parseTsModuleDeclaration(self: *Parser) ParseError2!NodeIndex {
    self.ast.has_ts_namespace_or_enum = true;
    const start = self.currentSpan().start;
    try self.advance(); // skip 'namespace' or 'module'
    return parseTsModuleBody(self, start);
}

/// namespace body (재귀: A.B.C 중첩 처리). keyword는 이미 소비된 상태.
/// `declare module "*.css" { ... }` 처럼 문자열 리터럴 모듈 이름도 지원.
fn parseTsModuleBody(self: *Parser, start: u32) ParseError2!NodeIndex {
    // declare module "name" { ... } — 문자열 리터럴 모듈 이름 (ambient module declaration)
    // declare module "name"; — body 없는 shorthand (세미콜론 또는 ASI)
    if (self.current() == .string_literal) {
        const str_node = try self.ast.addNode(.{
            .tag = .string_literal,
            .span = self.currentSpan(),
            // wide-leaf(.string_ref 도 쓰는 태그)의 .none 은 union 꼬리를 0 으로 박아야 codec
            // (직렬화 폭 8)이 결정적(#4438). noneLeaf 가 꼬리까지 0-채움.
            .data = Node.Data.noneLeaf(0),
        });
        try self.advance();
        // body 없는 shorthand: declare module 'X'; 또는 ASI
        if (self.current() == .semicolon or self.current() == .eof or
            (self.scanner.token.has_newline_before and self.current() != .l_curly))
        {
            _ = try self.eat(.semicolon);
            return try self.ast.addNode(.{
                .tag = .ts_module_declaration,
                .span = .{ .start = start, .end = self.currentSpan().start },
                .data = .{ .binary = .{ .left = str_node, .right = NodeIndex.none, .flags = 1 } },
            });
        }
        // 문자열 모듈 이름은 flags=1로 표시하여 ambient임을 알림
        const body = try parseNamespaceBodyInContext(self);
        return try self.ast.addNode(.{
            .tag = .ts_module_declaration,
            .span = .{ .start = start, .end = self.currentSpan().start },
            .data = .{ .binary = .{ .left = str_node, .right = body, .flags = 1 } },
        });
    }
    const name = try self.parseSimpleIdentifier();

    // `declare namespace` 안쪽에서도 ambient 표시를 AST에 보존한다.
    // parseTsDeclareStatement는 namespace 내부에서 노드를 유지하므로,
    // transformer와 reference walker가 source text 없이 이를 구분해야 한다.
    const ambient_flag: u16 = if (self.ctx.in_ambient) 1 else 0;

    // 중첩: namespace A.B.C { }
    if (try self.eat(.dot)) {
        const inner = try parseTsModuleBody(self, start);
        if (self.ast.getNode(inner).tag == .ts_type_alias_declaration) return eraseTypeNamespace(self, name);
        return try self.ast.addNode(.{
            .tag = .ts_module_declaration,
            .span = .{ .start = start, .end = self.currentSpan().start },
            .data = .{ .binary = .{ .left = name, .right = inner, .flags = ambient_flag } },
        });
    }

    // namespace body에서는 export/import 허용 (모듈과 동일한 컨텍스트)
    // in_namespace: await를 식별자로 사용 가능 (IIFE 변환 대상)
    // is_top_level: export/import 허용
    const body = try parseNamespaceBodyInContext(self);
    if (ambient_flag == 0 and hasOnlyTypes(self, body)) return eraseTypeNamespace(self, name);

    return try self.ast.addNode(.{
        .tag = .ts_module_declaration,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .binary = .{ .left = name, .right = body, .flags = ambient_flag } },
    });
}

/// 타입만 든 namespace 는 `interface` 처럼 실행되는 코드가 없고 값의 이름도 만들지 않는다.
/// 그래서 `namespace A { export interface I {} }` 뒤에 `class A {}` 가 와도 된다.
fn hasOnlyTypes(self: *const Parser, body: NodeIndex) bool {
    const block = self.ast.getNode(body);
    if (block.tag != .block_statement) return false;
    for (self.ast.extra_data.items[block.data.list.start..][0..block.data.list.len]) |raw|
        if (!isTypeDeclaration(self, @fromBackingInt(raw))) return false;
    return true;
}

fn isTypeDeclaration(self: *const Parser, statement: NodeIndex) bool {
    const node = self.ast.getNode(statement);
    return switch (node.tag) {
        .ts_interface_declaration, .ts_type_alias_declaration => true,
        .export_named_declaration => blk: {
            const declaration = @import("module.zig").readExportNamedExtras(&self.ast, node.data.extra).decl;
            break :blk !declaration.isNone() and isTypeDeclaration(self, declaration);
        },
        else => false,
    };
}

/// 이름은 타입 별칭으로 남긴다. 같은 이름의 값이 없으면 `export { N }`, `export = N`,
/// `export import T = N.T` 도 타입이다.
fn eraseTypeNamespace(self: *Parser, name: NodeIndex) ParseError2!NodeIndex {
    return self.ast.addNode(try self.ast.erasedTypeAlias(name, self.ast.getNode(name).span));
}

/// namespace body 블록 파싱 — parseBlockStatement와 동일하되 is_top_level을 유지
pub fn parseNamespaceBlock(self: *Parser) ParseError2!NodeIndex {
    const block_start = self.currentSpan().start;
    try self.expect(.l_curly);

    const scratch_top = self.saveScratch();
    while (self.current() != .r_curly and self.current() != .eof) {
        const loop_guard_pos = self.scanner.token.span.start;
        const stmt = try self.parseStatement();
        if (!stmt.isNone()) try self.scratch.append(self.allocator, stmt);
        if (try self.ensureLoopProgress(loop_guard_pos)) break;
    }

    const end = self.currentSpan().end;
    try self.expect(.r_curly);

    const node_list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);
    return try self.ast.addNode(.{
        .tag = .block_statement,
        .span = .{ .start = block_start, .end = end },
        .data = .{ .list = node_list },
    });
}

/// namespace/ambient module body를 파싱하면서 in_namespace + is_top_level 컨텍스트를 설정.
/// body 안에서 export/import 허용, await를 식별자로 사용 가능 (IIFE 변환 대상).
fn parseNamespaceBodyInContext(self: *Parser) ParseError2!NodeIndex {
    const saved_namespace = self.in_namespace;
    const saved_ctx = self.ctx;
    defer self.in_namespace = saved_namespace;
    defer self.ctx = saved_ctx;
    // What a namespace exports belongs to its object. It makes no export of the file and no module.
    const saved_module_syntax = self.scan_result.has_esm_syntax;
    const file_exports = self.scan_export_bindings.items.len;
    defer self.scan_result.has_esm_syntax = saved_module_syntax;
    defer self.scan_export_bindings.shrinkRetainingCapacity(file_exports);
    self.in_namespace = true;
    self.ctx.is_top_level = true;
    return parseNamespaceBlock(self);
}

/// declare var/let/const/function/class/...
pub fn parseTsDeclareStatement(self: *Parser) ParseError2!NodeIndex {
    try self.advance(); // skip 'declare'
    // declare global { ... } — 글로벌 augmentation (타입 전용, 완전 제거).
    // 본체는 ambient — 자식 const/function/class 가 implicit `declare` 처럼 동작
    // (initializer/body 강제 면제). `declare namespace X { ... }` 와 동일하게
    // `parseNamespaceBodyInContext` 를 경유해 in_namespace / is_top_level 도 같이
    // 세팅 — 일반 declare 경로와 컨텍스트 대칭성 유지.
    if (self.current() == .identifier and self.isContextual("global")) {
        try self.advance(); // skip 'global'
        const saved = self.ctx;
        self.ctx.in_ambient = true;
        defer self.ctx = saved;
        _ = try parseNamespaceBodyInContext(self);
        return NodeIndex.none;
    }
    // declare 뒤의 선언은 ambient context — 런타임 코드 없음
    const saved = self.ctx;
    self.ctx.in_ambient = true;
    const stmt = try self.parseStatement();
    self.ctx = saved;
    // namespace 안의 (export 없는) declare 도 런타임 선언이 아니다. 이름은 바깥/전역을 가리킨다.
    if (self.in_namespace) return if (keepAmbientConstEnum(self, stmt)) stmt else NodeIndex.none;
    // top-level declare 는 strip 되어 AST 에 사라지므로, declare 된 binding name 만
    // `ast.type_only_binding_names` 에 미리 등록한다. 이후 TS 자동 export 처리기가 이 set을
    // type-only 로 분류해 `export { X as Y };` 에서 declare 전용 이름을 자동 elide한다 (D13).
    try registerDeclareBindingNames(self, stmt);
    return NodeIndex.none;
}

/// namespace 안의 `export declare ...`. 런타임 코드는 없지만 이름은 namespace 의 멤버다.
///
/// - 변수: 같은 namespace 안의 참조도 `ns.name` 이 된다. 이름만 남긴 선언으로 바꾼다.
/// - 함수/클래스/enum/namespace: 다른 (병합된) namespace 블록에서만 `ns.name` 이 된다.
///   같은 블록 안의 참조는 바깥 이름 그대로다. 본문 없는 ambient namespace 노드가
///   정확히 이 의미라서 이름만 옮겨 담는다.
pub fn parseTsExportedAmbientMember(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    try self.advance(); // skip 'declare'
    const saved = self.ctx;
    self.ctx.in_ambient = true;
    const stmt = self.parseStatement();
    self.ctx = saved;
    const idx = try stmt;
    if (idx.isNone() or keepAmbientConstEnum(self, idx)) return idx;
    const node = self.ast.getNode(idx);
    switch (node.tag) {
        .variable_declaration => return keepDeclaredNames(self, node),
        .function_declaration, .class_declaration, .ts_enum_declaration => {
            const name: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[node.data.extra]));
            if (name.isNone()) return idx;
            return try self.ast.addNode(.{
                .tag = .ts_module_declaration,
                .span = .{ .start = start, .end = node.span.end },
                .data = .{ .binary = .{ .left = name, .right = NodeIndex.none, .flags = 1 } },
            });
        },
        else => return idx,
    }
}

/// `declare const enum` 은 `const enum` 과 똑같이 멤버 값을 참조 자리에 넣고 선언은 지운다.
/// 그래서 ambient 표시만 떼고 평범한 const enum 으로 남긴다.
fn keepAmbientConstEnum(self: *Parser, idx: NodeIndex) bool {
    if (idx.isNone()) return false;
    const node = self.ast.getNode(idx);
    if (node.tag != .ts_enum_declaration) return false;
    const flags = &self.ast.extra_data.items[node.data.extra + ast_mod.EnumExtra.flags];
    if (flags.* & 1 == 0) return false;
    flags.* &= ~@as(u32, 2);
    return true;
}

/// `declare const { a, b: [c] }: T, d = 1` → `const a, c, d`. 패턴과 초기값은 실행되지 않는다.
fn keepDeclaredNames(self: *Parser, declaration: ast_mod.Node) ParseError2!NodeIndex {
    const extras = self.ast.extra_data.items;
    const kind = extras[declaration.data.extra];
    const list_start = extras[declaration.data.extra + 1];
    const list_len = extras[declaration.data.extra + 2];
    const scratch_top = self.saveScratch();
    defer self.restoreScratch(scratch_top);
    var i: u32 = 0;
    while (i < list_len) : (i += 1) {
        const declarator_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[list_start + i]));
        if (declarator_idx.isNone()) continue;
        const declarator = self.ast.getNode(declarator_idx);
        if (declarator.tag != .variable_declarator) continue;
        const pattern: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[declarator.data.extra]));
        var names = try @import("ast_walk.zig").bindingIdentifiers(self.allocator, &self.ast, pattern, .{ .cover_grammar_assignment = false });
        defer names.deinit();
        while (try names.next()) |name| {
            const extra = try self.ast.addExtras(&.{ @backingInt(name), @backingInt(NodeIndex.none), @backingInt(NodeIndex.none) });
            try self.scratch.append(self.allocator, try self.ast.addNode(.{
                .tag = .variable_declarator,
                .span = self.ast.getNode(name).span,
                .data = .{ .extra = extra },
            }));
        }
    }
    const list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    return try self.ast.addNode(.{
        .tag = .variable_declaration,
        .span = declaration.span,
        .data = .{ .extra = try self.ast.addExtras(&.{ kind, list.start, list.len }) },
    });
}

/// declare 된 statement 의 top-level binding name 을 `ast.type_only_binding_names` 에 등록.
/// parseTsDeclareStatement 가 strip 직전 호출.
fn registerDeclareBindingNames(self: *Parser, stmt_idx: NodeIndex) ParseError2!void {
    if (stmt_idx.isNone()) return;
    if (@backingInt(stmt_idx) >= self.ast.nodes.items.len) return;
    const stmt = self.ast.getNode(stmt_idx);
    switch (stmt.tag) {
        // extras[0] = name node idx
        .function_declaration,
        .class_declaration,
        .ts_enum_declaration,
        .ts_interface_declaration,
        .ts_type_alias_declaration,
        => try putAstDeclareName(self, @fromBackingInt(@intCast(self.ast.extra_data.items[stmt.data.extra]))),

        // binary.left = name node idx — ts_module_declaration 은 binary layout
        // (`declare namespace NS {}`, `declare module "name" {}` 모두 동일).
        // 후자의 left 는 string_literal 이라 식별자가 아니므로 putAstDeclareName 의
        // `name_text.len == 0` 가드 외에 string_literal 태그 skip.
        .ts_module_declaration => {
            const name_idx = stmt.data.binary.left;
            if (!name_idx.isNone() and @backingInt(name_idx) < self.ast.nodes.items.len) {
                const name_node = self.ast.getNode(name_idx);
                if (name_node.tag != .string_literal) {
                    try putAstDeclareName(self, name_idx);
                }
            }
        },

        // binary.left = name
        .ts_import_equals_declaration => try putAstDeclareName(self, stmt.data.binary.left),

        // variable_declaration: extras = [kind_flags, list_start, list_len]
        .variable_declaration => {
            const list_start = self.ast.extra_data.items[stmt.data.extra + 1];
            const list_len = self.ast.extra_data.items[stmt.data.extra + 2];
            var i: u32 = 0;
            while (i < list_len) : (i += 1) {
                const decl_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[list_start + i]));
                if (decl_idx.isNone()) continue;
                if (@backingInt(decl_idx) >= self.ast.nodes.items.len) continue;
                const decl = self.ast.getNode(decl_idx);
                if (decl.tag != .variable_declarator) continue;
                // variable_declarator extras[0] = binding pattern
                try registerDeclareBindingPatternNames(self, @fromBackingInt(@intCast(self.ast.extra_data.items[decl.data.extra])));
            }
        },

        else => {},
    }
}

fn registerDeclareBindingPatternNames(self: *Parser, idx: NodeIndex) ParseError2!void {
    if (idx.isNone()) return;
    if (@backingInt(idx) >= self.ast.nodes.items.len) return;
    var it = try @import("ast_walk.zig").bindingIdentifiers(self.allocator, &self.ast, idx, .{ .cover_grammar_assignment = false });
    defer it.deinit();
    while (try it.next()) |leaf_idx| {
        try putAstDeclareName(self, leaf_idx);
    }
}

fn putAstDeclareName(self: *Parser, name_idx: NodeIndex) ParseError2!void {
    if (name_idx.isNone()) return;
    if (@backingInt(name_idx) >= self.ast.nodes.items.len) return;
    const name_node = self.ast.getNode(name_idx);
    const name_text = self.ast.getText(name_node.span);
    if (name_text.len == 0) return;
    try self.ast.type_only_binding_names.put(self.ast.allocator, name_text, {});
}

/// abstract class Foo { }
pub fn parseTsAbstractClass(self: *Parser) ParseError2!NodeIndex {
    try self.advance(); // skip 'abstract'
    return self.parseClassDeclaration();
}

/// @decorator 파싱 후 class/export 문을 파싱
pub fn parseDecoratedStatement(self: *Parser) ParseError2!NodeIndex {
    // 데코레이터 수집
    const scratch_top = self.saveScratch();
    while (self.current() == .at) {
        const dec = try parseDecorator(self);
        try self.scratch.append(self.allocator, dec);
    }
    const decorators = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);
    // 데코레이터 뒤에 올 수 있는 것: class, export, abstract, declare
    if (self.current() == .kw_class) {
        return self.parseClassWithDecorators(.class_declaration, decorators);
    } else if (self.current() == .kw_export) {
        return @import("module.zig").parseExportDeclarationWithDecorators(self, decorators);
    } else if (self.isContextual("abstract")) {
        try self.advance(); // skip 'abstract'
        return self.parseClassWithDecorators(.class_declaration, decorators);
    } else if (self.isContextual("declare")) {
        // @dec declare class Foo {} — declare는 스트리핑되므로 NodeIndex.none 반환
        return self.parseTsDeclareStatement();
    } else {
        try self.addErrorCode(self.currentSpan(), "Class or export expected after decorator", .class_or_export_after_decorator);
        return self.parseExpressionStatement();
    }
}

/// @expr — 단일 데코레이터 파싱
pub fn parseDecorator(self: *Parser) ParseError2!NodeIndex {
    self.ast.has_decorator = true;
    const start = self.currentSpan().start;
    try self.advance(); // skip @
    // decorator expression에서 computed member access ([) 금지
    // @dec ["method"]()에서 ["method"]은 다음 멤버의 computed key이지 dec의 member access가 아님
    const saved_in_decorator = self.ctx.in_decorator;
    defer self.ctx.in_decorator = saved_in_decorator;
    self.ctx.in_decorator = true;
    const expr = try self.parseCallExpression();

    // TS decorator with type arguments: @x<Type> property
    // parseCallExpression의 speculative parse는 `<Type>` 뒤에 `(`이 올 때만 성공하므로
    // decorator에서는 `<Type>` 뒤에 식별자가 올 수 있으므로 여기서 별도 처리
    if (self.isAtOpeningAngleBracket()) {
        const checkpoint = Parser.SpeculationCheckpoint.save(self);

        const type_args_ok = ta_blk: {
            _ = self.parseTypeArguments() catch {
                break :ta_blk false;
            };
            break :ta_blk true;
        };

        if (type_args_ok) {
            // 성공: scanner 는 type args 이후로 전진, AST 노드는 strip.
            checkpoint.rollbackKeepScanner(self);
        } else {
            // 실패: 전체 복원.
            checkpoint.rollback(self);
        }
    }

    return try self.ast.addNode(.{
        .tag = .decorator,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .unary = .{ .operand = expr, .flags = 0 } },
    });
}

// ================================================================
// TypeScript Type Parameters
// ================================================================

/// <T, U extends V = W>
pub fn parseTsTypeParameterDeclaration(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    try self.expectOpeningAngleBracket();

    const scratch_top = self.saveScratch();
    while (!self.isAtClosingAngleBracket() and self.current() != .eof) {
        const loop_guard_pos = self.scanner.token.span.start;
        const param = try parseTsTypeParameter(self);
        try self.scratch.append(self.allocator, param);
        if (!try self.eat(.comma)) break;

        if (try self.ensureLoopProgress(loop_guard_pos)) break;
    }
    try self.expectClosingAngleBracket();

    const params = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);

    return try self.ast.addNode(.{
        .tag = .ts_type_parameter_declaration,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .list = params },
    });
}

/// TS 4.7+ 타입 파라미터 modifier flags (variance + const).
/// `<const T>`, `<in T>`, `<out T>`, `<in out T>`, `<const in out T>` 등.
pub const TsTypeParamModifier = packed struct(u8) {
    const_: bool = false,
    in: bool = false,
    out: bool = false,
    _pad: u5 = 0,

    pub const NONE: TsTypeParamModifier = .{};

    pub fn toU32(self: TsTypeParamModifier) u32 {
        return @as(u8, @bitCast(self));
    }

    pub fn fromU32(v: u32) TsTypeParamModifier {
        return @bitCast(@as(u8, @truncate(v)));
    }
};

fn parseTsTypeParameter(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;

    // <in out>에서 out은 수정자가 아닌 이름 — 다음 토큰으로 구분 (oxc parse_ts_type_parameter).
    var modifiers: TsTypeParamModifier = .{};
    while (true) {
        if (self.current() == .kw_const or self.current() == .kw_in) {
            const peek = try self.peekNextKind();
            if (peek == .r_angle or peek == .comma or peek == .kw_extends or peek == .eq) break;
            if (self.current() == .kw_const) modifiers.const_ = true else modifiers.in = true;
            try self.advance();
        } else if (self.current() == .identifier) {
            const text = self.tokenText();
            const is_const = std.mem.eql(u8, text, "const");
            const is_in = std.mem.eql(u8, text, "in");
            const is_out = std.mem.eql(u8, text, "out");
            if (is_const or is_in or is_out) {
                const peek = try self.peekNextKind();
                if (peek == .r_angle or peek == .comma or peek == .kw_extends or peek == .eq) break;
                if (is_const) modifiers.const_ = true;
                if (is_in) modifiers.in = true;
                if (is_out) modifiers.out = true;
                try self.advance();
            } else break;
        } else break;
    }

    const name = try self.parseSimpleIdentifier();

    var constraint = NodeIndex.none;
    if (try self.eat(.kw_extends)) constraint = try parseType(self);

    var default_type = NodeIndex.none;
    if (try self.eat(.eq)) default_type = try parseType(self);

    const extra_start = try self.ast.addExtras(&.{
        @backingInt(name),
        @backingInt(constraint),
        @backingInt(default_type),
        modifiers.toU32(),
    });

    return try self.ast.addNode(.{
        .tag = .ts_type_parameter,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .extra = extra_start },
    });
}

// ================================================================
// TypeScript Type 파싱
// ================================================================

/// `: Type` 어노테이션이 있으면 파싱하고 노드 반환. 없으면 none.
pub fn tryParseTypeAnnotation(self: *Parser) ParseError2!NodeIndex {
    if (self.current() != .colon) return NodeIndex.none;
    // 타입 어노테이션이 아닌 colon인 경우 구분 필요:
    // object literal `{ key: value }`, ternary `? : `, switch `case:` 등
    // 여기서는 binding pattern/variable declarator 컨텍스트에서만 호출되므로 안전
    try self.advance(); // skip ':'
    return parseType(self);
}

/// 리턴 타입 어노테이션 (`: Type`). 함수 선언에서 사용.
/// 타입 프레디케이트도 여기서 감지: x is Type, asserts x is Type, asserts x, this is Type
/// oxc parse_type_or_type_predicate 대응
pub fn tryParseReturnType(self: *Parser) ParseError2!NodeIndex {
    if (self.current() != .colon) return NodeIndex.none;
    try self.advance();
    return parseTypeOrTypePredicate(self);
}

/// 타입 또는 타입 프레디케이트를 파싱
/// oxc parse_type_or_type_predicate (L1287-1306)
fn parseTypeOrTypePredicate(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;

    // x is Type 또는 this is Type 판별. `asserts is T` 는 `asserts` 라는 매개변수의 판별이므로 먼저 본다.
    // saveState/restoreState로 speculative 파싱 — 'is' 확인 후 commit 또는 rollback.
    // contextual keyword (target/async/let/get/set/of/from/...) 도 binding subject 로
    // 허용 — D14: `(target: any): target is Map<...>` 패턴 (immer common.ts).
    if (self.current().canBeBindingName() or self.current() == .kw_this) {
        const next = try self.peekNextKind();
        if (next == .identifier) {
            const saved = self.saveState();
            const err_count = self.errors.items.len;
            const param_node = try parsePredicateSubject(self);
            // 줄바꿈이 is 앞에 있으면 type predicate가 아님
            // (예: { foo(): Foo \n is: Bar } — is는 프로퍼티 이름)
            if (self.current() == .identifier and self.isContextual("is") and !self.scanner.token.has_newline_before) {
                try self.advance();
                const ty = try parseType(self);
                return try self.ast.addNode(.{
                    .tag = .ts_type_predicate,
                    .span = .{ .start = start, .end = self.currentSpan().start },
                    .data = .{ .binary = .{ .left = param_node, .right = ty, .flags = 0 } },
                });
            }
            // 'is'가 아니면 일반 타입 — 상태 복원 후 parseType에 위임
            self.restoreState(saved);
            self.rollbackErrors(err_count);
        }
    }

    // asserts 프레디케이트: asserts x, asserts x is Type, asserts this is Type
    // subject 는 contextual keyword (target/async/...) 도 받는다.
    if (self.current() == .identifier and self.isContextual("asserts")) {
        const next = try self.peekNextKind();
        if (next.canBeBindingName() or next == .kw_this) {
            try self.advance(); // skip 'asserts'
            const param_name = try parsePredicateSubject(self);
            // 선택적 is Type
            var type_ann = NodeIndex.none;
            if (self.current() == .identifier and self.isContextual("is")) {
                try self.advance(); // skip 'is'
                type_ann = try parseType(self);
            }
            return try self.ast.addNode(.{
                .tag = .ts_type_predicate,
                .span = .{ .start = start, .end = self.currentSpan().start },
                .data = .{ .binary = .{ .left = param_name, .right = type_ann, .flags = 1 } }, // flags=1: asserts
            });
        }
    }

    return parseType(self);
}

/// asserts/is 프레디케이트의 subject 파싱: this 또는 identifier (contextual keyword
/// 포함 — target/async/let/get/set/of/from/source/... 도 binding 자리에 허용).
fn parsePredicateSubject(self: *Parser) ParseError2!NodeIndex {
    if (self.current() == .kw_this) {
        const this_span = self.currentSpan();
        try self.advance();
        return try self.ast.addNode(.{
            .tag = .ts_this_type,
            .span = this_span,
            .data = .{ .none = 0 },
        });
    }
    const id_span = self.currentSpan();
    try self.advance();
    return try self.ast.addNode(.{
        .tag = .identifier_reference,
        .span = id_span,
        // #4218: identifier_reference 는 data.string_ref 가 이름 정본
        // (ast.identifierNameText) — .none 저장은 invariant 위반.
        .data = .{ .string_ref = id_span },
    });
}

/// 타입 문법의 최대 중첩 깊이 (#4146).
///
/// 타입 파서는 상호재귀 하강이다:
///   parseType → parseUnionType → … → parsePrimaryType
///            → { 괄호 / 조건부 / 함수 / 제네릭 인자 / 튜플 / 객체 / 매핑 … }
///            → (다시) parseType
/// 즉 중첩 1단계마다 이 체인 전체가 스택에 한 겹 더 쌓인다. `T[]`(postfix while 루프) 나
/// `A | B`(flat NodeList) 처럼 반복으로 접히는 형태와 달리, 위 형태들은 **grammar 상 바깥
/// 노드가 안쪽 타입 전체를 자식으로 갖는 진짜 트리**라 단일 함수 루프로 평탄화되지 않는다
/// (#4142 의 접두 `keyof` 체인은 한 함수의 self-recursion 이라 반복화가 가능했다).
/// 그래서 여기서는 재귀를 유지하되 **깊이 상한**으로 크래시(SIGSEGV)를 진단으로 바꾼다.
///
/// 값 근거 (256) — 양쪽에서 실측해 잡은 값이다:
/// - 안전 쪽(상한): 중첩 1단계가 쓰는 스택은 Debug 빌드 최악 경로(괄호/함수 타입 — 백트래킹
///   프레임 포함)에서 약 2.6KB 실측(8MB 스택에서 ~3,130 단계에 SIGSEGV). 256 × 2.6KB ≈ 0.67MB
///   라 1MB 급의 작은 스레드 스택에서도 여유가 있고, fast 는 프레임이 더 작아 더 여유롭다.
/// - 실코드 쪽(하한): node_modules + 저장소 소스 **94,403개 실파일**을 상한 32 로 낮춰 전량
///   파싱했을 때도 초과 0건 — 실제 TS 의 구문 중첩은 32 단계에도 못 미친다. 256 은 그 8배 이상.
///   (`Recursive<T>` 류 타입 레벨 재귀는 **타입 체커**의 인스턴스화 깊이라 구문 중첩과 무관하다.)
/// tsc 자신도 이 정도 깊이면 "Maximum call stack size exceeded" 로 죽으므로 관용도 손해가 없다.
///
/// 경계: parseType **프레임** 수를 센다(가장 안쪽 leaf 타입도 한 프레임). 즉 `(`×255 는 통과,
/// `(`×256 부터 거부 — parser_test 의 경계 테스트가 이 값을 고정한다.
///
/// Flow 타입 파서(flow.zig)도 **같은 상수·같은 카운터**를 공유한다 (#4518). 다만 Flow 는
/// 초크포인트가 2개(prefix/primary)라 중첩 1단계당 2 프레임이 올라간다 — 자세한 근거는
/// flow.zig 의 `parsePrefixType` 주석 참고.
pub const max_type_depth: u32 = 256;

/// TS 타입을 파싱한다. 조건부 > 유니온 > 인터섹션 > postfix > primary 우선순위.
/// oxc의 parse_ts_type와 동일한 구조.
///
/// 이 함수가 타입 문법의 **유일한 진입점**이다 — 위 5개 중첩 형태를 포함해 모든 재귀 사이클이
/// 여기로 되돌아온다. 그래서 깊이 카운팅도 여기 한 곳에서만 한다 (#4146).
pub fn parseType(self: *Parser) ParseError2!NodeIndex {
    if (self.type_depth >= max_type_depth) return typeDepthOverflow(self);
    self.type_depth += 1;
    defer self.type_depth -= 1;
    return parseTypeInner(self);
}

/// 중첩 한계 초과: 진단용 span 을 기록하고(첫 지점만) 문제의 타입 토큰을 통째로 건너뛴다.
/// 진단 자체는 parse() 종료 시 1건 기록된다 — speculation 이 되돌려지면 이 표시도 함께
/// 되돌려져야 하기 때문(restoreState).
pub fn typeDepthOverflow(self: *Parser) ParseError2!NodeIndex {
    const span = self.currentSpan();
    self.markDepthOverflow(span, .ts_type_too_deeply_nested);
    try skipDeeplyNestedType(self);
    return try self.ast.addNode(.{ .tag = .invalid, .span = span, .data = .{ .none = 0 } });
}

/// 한계를 넘은 타입의 토큰을 균형 맞춰 소비한다 (#4146).
///
/// **토큰을 안 먹고 invalid 노드만 돌려주면 크래시가 사라지지 않는다.** 남은 `((((…))))` /
/// `[[[[…]]]]` 는 statement 로 흘러가 이번엔 **식(expression) 파서**가 같은 깊이로 재귀하고,
/// 조건부 타입의 남은 `: never : never …` 는 **중첩 라벨 statement** 로 재파싱된다 — 둘 다
/// 같은 스택 오버플로우가 다른 경로로 재현된다. 그래서 여기서 통째로 소비한다.
///
/// 괄호/브래킷/중괄호/꺾쇠 균형을 세고, **균형 0 인 지점의** 닫는 토큰 · `,` · `;` · `=` · EOF
/// 에서 멈춘다. 그 토큰들은 바깥 레벨의 소유라 남겨 둬야 바깥이 추가 에러 없이 정상 unwind
/// 한다(예: `(((…)))` 는 바깥이 소비한 `(` 개수만큼 `)` 가 정확히 남는다).
///
/// ⚠️ 멈춤 조건은 **반드시 `depth == 0` 게이트와 함께**여야 한다. `;` 를 균형과 무관하게 멈춤
/// 으로 두면 `{ a: string; b: (((…))) }` 의 **객체 타입 멤버 구분자** `;` 에서 스킵이 중도
/// 이탈해 안쪽 깊은 토큰이 그대로 남는다 → 식 파서로 흘러가 결국 같은 SIGSEGV (실제로 이
/// 게이트가 빠져 크래시가 재현됐다. `,` 구분자 형태만 통과해 놓치기 쉽다).
///
/// 조건부의 `?`/`:` 는 멈춤 토큰이 **아니다** — 위의 라벨 statement 재파싱을 막으려면 꼬리의
/// `: never …` 까지 다 먹어야 한다.
pub fn skipDeeplyNestedType(self: *Parser) ParseError2!void {
    var depth: u32 = 0;
    while (self.current() != .eof) {
        switch (self.current()) {
            .l_paren, .l_bracket, .l_curly => {
                depth += 1;
                try self.advance();
            },
            .r_paren, .r_bracket, .r_curly => {
                if (depth == 0) return; // 바깥 레벨 소유 — 남긴다
                depth -= 1;
                try self.advance();
            },
            // `;` 는 statement 끝(균형 0)에서만 멈춤. 균형 안쪽에서는 객체 타입 멤버 구분자다.
            .semicolon, .comma, .eq => {
                if (depth == 0) return;
                try self.advance();
            },
            else => {
                // 꺾쇠는 `<<`/`>>`/`>=` 같은 복합 토큰으로 렉싱된다. expect*AngleBracket 이
                // 복합 토큰을 한 글자씩 분할 소비하므로 균형이 1개 단위로 정확해진다
                // (분할 없이 `>>` 를 통째로 남기면 바깥 레벨과 개수가 어긋난다).
                // 여는 쪽은 `<`/`<<` 만 센다 — `<=`/`<<=` 는 타입 문법에 나올 수 없는데
                // 열림으로 세면 짝 없는 균형이 부풀어 바깥의 닫는 토큰까지 먹어치운다.
                const kind = self.current();
                if (kind == .l_angle or kind == .shift_left) {
                    depth += 1;
                    try self.expectOpeningAngleBracket();
                } else if (self.isAtClosingAngleBracket()) {
                    if (depth == 0) return;
                    depth -= 1;
                    try self.expectClosingAngleBracket();
                } else {
                    try self.advance();
                }
            },
        }
    }
}

/// 함수 타입/컨스트럭터 타입은 유니온보다 먼저 감지 (oxc parse_function_or_constructor_type)
fn parseTypeInner(self: *Parser) ParseError2!NodeIndex {
    // 컨스트럭터 타입: new (x: T) => R, abstract new (x: T) => R
    if (self.current() == .kw_new) {
        const next = try self.peekNextKind();
        if (next == .l_paren or next == .l_angle) {
            return parseFunctionOrConstructorType(self, false);
        }
    }
    // abstract new (x: T) => R
    if (self.current() == .identifier and self.isContextual("abstract")) {
        const next = try self.peekNextKind();
        if (next == .kw_new) {
            return parseFunctionOrConstructorType(self, true);
        }
    }

    const left = try parseUnionType(self);

    // 조건부 타입: T extends U ? X : Y (oxc parse_ts_type L21-41)
    // disallow_conditional_types 컨텍스트에서는 중첩 방지
    // 조건부 타입: T extends U ? X : Y
    // disallow_conditional_types 컨텍스트에서는 중첩 방지
    // 줄바꿈 전 extends는 object type에서 프로퍼티 이름일 수 있음
    // (예: { y: T \n extends: number } — 한 줄이면 conditional, 줄바꿈이면 프로퍼티)
    if (!self.ctx.disallow_conditional_types and
        self.current() == .kw_extends and
        !self.scanner.token.has_newline_before)
    {
        const start = self.ast.getNode(left).span.start;
        try self.advance(); // skip 'extends'
        // extends 절 내부에서는 조건부 타입 비허용 (oxc: context_add DisallowConditionalTypes)
        const saved = self.ctx;
        self.ctx.disallow_conditional_types = true;
        const extends_type = try parseType(self);
        self.ctx = saved;
        try self.expect(.question);
        // true/false 타입에서는 조건부 타입 허용 (oxc: context_remove DisallowConditionalTypes)
        const true_type = try parseType(self);
        try self.expect(.colon);
        const false_type = try parseType(self);
        const extra = try self.ast.addExtras(&.{
            @backingInt(left),
            @backingInt(extends_type),
            @backingInt(true_type),
            @backingInt(false_type),
        });
        return try self.ast.addNode(.{
            .tag = .ts_conditional_type,
            .span = .{ .start = start, .end = self.currentSpan().start },
            .data = .{ .extra = extra },
        });
    }

    return left;
}

fn parseUnionType(self: *Parser) ParseError2!NodeIndex {
    // 선행 | 허용: | A | B (oxc L247)
    if (self.current() == .pipe) try self.advance();
    const first = try parseIntersectionType(self);
    if (self.current() != .pipe) return first;

    // `A | B | C` — flat NodeList 로 저장 (layout=.list).
    const scratch_top = self.saveScratch();
    defer self.restoreScratch(scratch_top);
    try self.scratch.append(self.allocator, first);
    const start = self.ast.getNode(first).span.start;
    while (self.current() == .pipe) {
        try self.advance();
        const next = try parseIntersectionType(self);
        try self.scratch.append(self.allocator, next);
    }
    const list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    return try self.ast.addListNode(
        .ts_union_type,
        .{ .start = start, .end = self.currentSpan().start },
        list,
    );
}

fn parseIntersectionType(self: *Parser) ParseError2!NodeIndex {
    // 선행 & 허용: & A & B
    if (self.current() == .amp) try self.advance();
    const first = try parseTypeOperatorOrHigher(self);
    if (self.current() != .amp) return first;

    // `A & B & C` — flat NodeList 로 저장 (layout=.list).
    const scratch_top = self.saveScratch();
    defer self.restoreScratch(scratch_top);
    try self.scratch.append(self.allocator, first);
    const start = self.ast.getNode(first).span.start;
    while (self.current() == .amp) {
        try self.advance(); // skip &
        const next = try parseTypeOperatorOrHigher(self);
        try self.scratch.append(self.allocator, next);
    }
    const list = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    return try self.ast.addListNode(
        .ts_intersection_type,
        .{ .start = start, .end = self.currentSpan().start },
        list,
    );
}

/// oxc parse_type_operator_or_higher: keyof/unique/readonly/infer → postfix
///
/// 접두 타입연산자(keyof/readonly/unique symbol)는 원래 operand 를 **재귀** 파싱해
/// `keyof keyof … T`(수만 중첩)에서 파서 스택 오버플로우였다(#4142, parseTypeOperatorOrHigher
/// self-recursion). 접두 연산자를 반복 수집해 operand 를 1회 파싱하고 안쪽→바깥쪽으로 wrapper
/// 노드를 만든다(재귀 제거 = postfix `T[]`/이항식과 동일한 비재귀 전략). `infer` 는 체인 대상이
/// 아니라(자체 노드로 종료) operand 파서(parseTypeOperatorOperand)가 처리.
fn parseTypeOperatorOrHigher(self: *Parser) ParseError2!NodeIndex {
    // 접두 연산자 체인의 span.start 를 source 순(바깥→안쪽)으로 수집. 연산자가 없으면(대부분의
    // 타입) append 가 안 일어나 무할당(.empty deinit=no-op) — 비-연산자 타입에 오버헤드 없음.
    var op_starts: std.ArrayListUnmanaged(u32) = .empty;
    defer op_starts.deinit(self.allocator);
    while (self.current() == .identifier) {
        const text = self.tokenText();
        if (std.mem.eql(u8, text, "keyof") or std.mem.eql(u8, text, "readonly")) {
            // keyof T / readonly T
        } else if (std.mem.eql(u8, text, "unique") and (try self.peekNextKind()) == .identifier) {
            // unique symbol → type operator (TS 에서 unique 는 symbol 과만 결합). 뒤가 식별자가
            // 아니면 연산자가 아니라 type reference 라 체인에서 제외(operand 로 흘려보냄).
        } else break;
        try op_starts.append(self.allocator, self.currentSpan().start);
        try self.advance();
    }

    // 체인 끝의 operand (infer 또는 postfix). 접두 연산자가 없으면 이게 곧 결과.
    const operand = try parseTypeOperatorOperand(self);
    if (op_starts.items.len == 0) return operand;

    // 안쪽(체인 끝 = op_starts 마지막)부터 바깥쪽(op_starts 처음)으로 wrap. 모든 wrapper 의
    // span.end 는 operand 파싱 직후 위치 — 재귀판도 그 사이 advance 가 없어 전부 같은 값이었다.
    const end = self.currentSpan().start;
    var node = operand;
    var i = op_starts.items.len;
    while (i > 0) {
        i -= 1;
        node = try self.ast.addNode(.{
            .tag = .ts_type_operator,
            .span = .{ .start = op_starts.items[i], .end = end },
            .data = .{ .unary = .{ .operand = node, .flags = 0 } },
        });
    }
    return node;
}

/// 접두 타입연산자(parseTypeOperatorOrHigher) 체인 끝의 operand: `infer T (extends C)?` 또는
/// disallow_conditional_types 해제 후 postfix 타입. (재귀판에서 parseTypeOperatorOrHigher 가
/// 접두 연산자가 아닐 때 하던 일을 그대로 분리 — #4142.)
fn parseTypeOperatorOperand(self: *Parser) ParseError2!NodeIndex {
    // infer T (extends C)?
    if (self.current() == .identifier and std.mem.eql(u8, self.tokenText(), "infer")) {
        const span = self.currentSpan();
        try self.advance(); // skip 'infer'
        // infer의 타입 파라미터 이름
        try self.advance(); // type param name
        // 선택적 constraint: infer T extends U (TS 4.7+)
        // oxc try_parse_constraint_of_infer_type 대응:
        // speculative 파싱으로 constraint 시도. extends 뒤에 타입을 파싱하되,
        // 외부가 disallow_conditional_types가 아닌데 ? 가 오면 rollback
        // (그 extends는 조건부 타입의 extends이므로 infer constraint가 아님)
        if (self.current() == .kw_extends) {
            const infer_saved = self.saveState();
            const infer_err_count = self.errors.items.len;
            try self.advance(); // skip 'extends'
            // constraint 타입: parseType with disallow_conditional_types=true
            const ctx_saved = self.ctx;
            self.ctx.disallow_conditional_types = true;
            _ = try parseType(self);
            self.ctx = ctx_saved;
            // 외부 컨텍스트가 disallow가 아닌데 ? 가 오면 → extends는 조건부 타입의 것
            if (!ctx_saved.disallow_conditional_types and self.current() == .question) {
                self.restoreState(infer_saved);
                self.rollbackErrors(infer_err_count);
            }
        }
        return try self.ast.addEmptyExtraNode(
            .ts_infer_type,
            .{ .start = span.start, .end = self.currentSpan().start },
        );
    }

    // disallow_conditional_types 해제하여 postfix 파싱 (oxc L274-277)
    const saved = self.ctx;
    self.ctx.disallow_conditional_types = false;
    const result = try parsePostfixType(self);
    self.ctx = saved;
    return result;
}

fn parsePostfixType(self: *Parser) ParseError2!NodeIndex {
    var base = try parsePrimaryType(self);

    while (true) {
        if (self.current() == .l_bracket) {
            // "any\n['z']" — 줄바꿈 뒤 `[`는 새 statement로 해석 (ASI).
            // esbuild: "{ ['x']: string \n ['y']: string } must not become a single type"
            if (self.scanner.token.has_newline_before) break;
            const start = self.ast.getNode(base).span.start;
            if (try self.peekNextKind() == .r_bracket) {
                // 배열 타입: T[]. element 를 extra[0] 으로 보존 — dataKind 는 그대로
                // .extra (child_offsets = &.{} 라 ast_walk 미접근).
                try self.advance(); // [
                try self.advance(); // ]
                const extra_idx = try self.ast.addExtras(&.{@backingInt(base)});
                base = try self.ast.addNode(.{
                    .tag = .ts_array_type,
                    .span = .{ .start = start, .end = self.currentSpan().start },
                    .data = .{ .extra = extra_idx },
                });
            } else {
                // 인덱스 접근 타입: T[K]
                try self.advance(); // [
                _ = try parseType(self);
                try self.expect(.r_bracket);
                base = try self.ast.addEmptyExtraNode(
                    .ts_indexed_access_type,
                    .{ .start = start, .end = self.currentSpan().start },
                );
            }
        } else if (self.current() == .bang and !self.scanner.token.has_newline_before) {
            // JSDoc-style postfix !: `number!`
            // TypeScript에서는 유효하지 않지만, esbuild와 동일하게
            // 파싱 후 무시한다 (soft error). 타입 스트리핑에서 제거됨.
            try self.advance();
        } else {
            break;
        }
    }

    return base;
}

fn parsePrimaryType(self: *Parser) ParseError2!NodeIndex {
    const span = self.currentSpan();

    // TS 키워드 타입 (contextual keywords — 렉서에서 .identifier로 토큰화됨)
    // 단, 키워드 뒤에 '.'이 오면 qualified type name (예: any.z) → typeReference로 처리
    if (self.current() == .identifier) {
        const ts_keyword_tag = ts_type_keywords.get(self.tokenText());
        if (ts_keyword_tag) |tag| {
            try self.advance();
            // 키워드 뒤에 '.'이 오면 any.z 같은 qualified 타입 → typeReference로 파싱
            if (self.current() == .dot) {
                var name_end = span.end;
                while (try self.eat(.dot)) {
                    name_end = self.currentSpan().end;
                    try self.advance(); // 멤버 이름
                }
                var type_args = NodeIndex.none;
                if (self.isAtOpeningAngleBracket() and !self.scanner.token.has_newline_before) {
                    type_args = try parseTypeArguments(self);
                }
                const extra_start = try self.ast.addExtra(span.start);
                _ = try self.ast.addExtra(name_end);
                _ = try self.ast.addExtra(@backingInt(type_args));
                return try self.ast.addNode(.{
                    .tag = .ts_type_reference,
                    .span = .{ .start = span.start, .end = self.currentSpan().start },
                    .data = .{ .extra = extra_start },
                });
            }
            return try self.ast.addNode(.{
                .tag = tag,
                .span = span,
                .data = .{ .none = 0 },
            });
        }
    }

    switch (self.current()) {
        // void
        .kw_void => {
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .ts_void_keyword,
                .span = span,
                .data = .{ .none = 0 },
            });
        },
        // null
        .kw_null => {
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .ts_null_keyword,
                .span = span,
                .data = .{ .none = 0 },
            });
        },
        // this
        .kw_this => {
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .ts_this_type,
                .span = span,
                .data = .{ .none = 0 },
            });
        },
        // 리터럴 타입 (true, false, 숫자, 문자열)
        .kw_true, .kw_false => {
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .ts_literal_type,
                .span = span,
                // wide-leaf .none → 꼬리 0-채움(codec 결정성, #4438).
                .data = Node.Data.noneLeaf(0),
            });
        },
        // 모든 numeric literal kind (decimal/float/binary/octal/hex/exponential/bigint)
        // 를 type literal 위치에서 받는다. D15: `1e999`, `0b101`, `0o77` 등 누락 케이스
        // 일괄 커버 — type-fest `numeric.d.ts` 의 `PositiveInfinity = 1e999`.
        .decimal,
        .float,
        .binary,
        .octal,
        .hex,
        .positive_exponential,
        .negative_exponential,
        .string_literal,
        .decimal_bigint,
        .hex_bigint,
        .octal_bigint,
        .binary_bigint,
        => {
            try self.advance();
            return try self.ast.addNode(.{
                .tag = .ts_literal_type,
                .span = span,
                .data = .{ .string_ref = span },
            });
        },
        // 타입 참조: Foo, Foo.Bar, Foo<T>
        .identifier => return parseTypeReference(self),
        // 괄호 타입: (Type) 또는 함수 타입: (a: T) => R
        .l_paren => return parseParenOrFunctionType(self),
        // 객체 타입 리터럴 또는 매핑 타입
        // 매핑 타입: { [K in T]: V }, { readonly [K in T]?: V }
        // oxc: lookahead(is_start_of_mapped_type)
        .l_curly => {
            if (try isMappedType(self)) {
                return try parseMappedType(self);
            }
            return type_members.parseObjectType(self);
        },
        // 제네릭 함수 타입: <T>(x: T) => R
        .l_angle => {
            const type_params = try parseTsTypeParameterDeclaration(self);
            try self.expect(.l_paren);
            const params = try type_members.parseTypeMemberParamList(self);
            try self.expect(.arrow);
            const return_type = try parseTypeOrTypePredicate(self);
            const extra = try self.ast.addExtras(&.{
                @backingInt(type_params),
                params.start,
                params.len,
                @backingInt(return_type),
            });
            return try self.ast.addNode(.{
                .tag = .ts_function_type,
                .span = .{ .start = span.start, .end = self.currentSpan().start },
                .data = .{ .extra = extra },
            });
        },
        // 튜플 타입: [T, U]
        .l_bracket => return parseTupleType(self),
        // typeof T
        .kw_typeof => {
            try self.advance();
            // typeof import("module") → import type (oxc L434-436)
            if (self.current() == .kw_import) {
                return try parseImportType(self, span.start);
            }
            _ = try parseTypeReference(self);
            return try self.ast.addEmptyExtraNode(
                .ts_type_query,
                .{ .start = span.start, .end = self.currentSpan().start },
            );
        },
        // import("module").Type
        .kw_import => return try parseImportType(self, span.start),
        // 음수 리터럴 타입: -1, -2n, -1e10, -0b101 등 (oxc L406-418).
        // `isNumericLiteral()` 로 일반화 — D15: `-1e999` 등 exponential / binary / octal
        // 누락 케이스 일괄 커버.
        .minus => {
            try self.advance(); // skip -
            if (self.current().isNumericLiteral()) {
                try self.advance();
                return try self.ast.addNode(.{
                    .tag = .ts_literal_type,
                    .span = .{ .start = span.start, .end = self.currentSpan().start },
                    .data = .{ .string_ref = span },
                });
            }
            // 아닌 경우 타입 참조로 폴백
            return try self.ast.addNode(.{ .tag = .invalid, .span = span, .data = .{ .none = 0 } });
        },
        // 템플릿 리터럴 타입: `prefix${T}suffix`
        .template_head, .no_substitution_template => {
            return try parseTemplateLiteralType(self);
        },
        else => {
            // 다른 TS 키워드가 타입 위치에 온 경우 타입 참조로 처리
            if (self.current().isKeyword()) {
                return parseTypeReference(self);
            }
            try self.addErrorCode(span, "Type expected", .ts_type_expected);
            try self.advance();
            return try self.ast.addNode(.{ .tag = .invalid, .span = span, .data = .{ .none = 0 } });
        },
    }
}

fn parseTypeReference(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    const name_span = self.currentSpan();
    try self.advance(); // type name

    // Foo.Bar 형태
    var name_end = name_span.end;
    while (try self.eat(.dot)) {
        name_end = self.currentSpan().end;
        try self.advance(); // Bar
    }

    // 제네릭: Foo<T, U> — << (shift_left) 도 중첩 제네릭 시작
    // 줄바꿈 후 <는 제네릭이 아닌 다음 멤버의 시작일 수 있음
    // 예: { <A>(): c.d \n <E>(): g.h } — \n 뒤의 <는 새 콜 시그니처
    var type_args = NodeIndex.none;
    if (self.isAtOpeningAngleBracket() and !self.scanner.token.has_newline_before) {
        type_args = try parseTypeArguments(self);
    }

    const extra_start = try self.ast.addExtra(name_span.start);
    _ = try self.ast.addExtra(name_end);
    _ = try self.ast.addExtra(@backingInt(type_args));

    return try self.ast.addNode(.{
        .tag = .ts_type_reference,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .extra = extra_start },
    });
}

pub fn parseTypeArguments(self: *Parser) ParseError2!NodeIndex {
    return parseTypeArgumentsImpl(self, false);
}

/// 식 컨텍스트에서의 타입 인자 파싱 (speculative).
/// 최외곽 닫는 `>`가 정확히 `.r_angle`일 때만 성공한다.
/// `>=`, `>>` 등 복합 토큰이면 실패(에러)로 처리되어 backtrack된다.
/// esbuild의 isParseTypeArgumentsInExpression 플래그에 대응.
pub fn parseTypeArgumentsInExpression(self: *Parser) ParseError2!NodeIndex {
    return parseTypeArgumentsImpl(self, true);
}

fn parseTypeArgumentsImpl(self: *Parser, strict_close: bool) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    try self.expectOpeningAngleBracket();

    const scratch_top = self.saveScratch();
    while (!self.isAtClosingAngleBracket() and self.current() != .eof) {
        const loop_guard_pos = self.scanner.token.span.start;
        const ty = try parseType(self);
        try self.scratch.append(self.allocator, ty);
        if (!try self.eat(.comma)) break;

        if (try self.ensureLoopProgress(loop_guard_pos)) break;
    }

    // strict_close: 식 컨텍스트에서는 정확히 `>` 토큰만 허용.
    // `>=`나 `>>`는 비교/시프트 연산자이므로 타입 인자가 아니다.
    // 내부 중첩 타입 인자(예: Array<Array<number>>)는 내부 parseType에서
    // 일반 expectClosingAngleBracket으로 `>>`를 분할 처리하므로, 여기서
    // 최외곽만 strict로 검사하면 된다.
    if (strict_close) {
        try self.expect(.r_angle);
    } else {
        try self.expectClosingAngleBracket();
    }

    const types = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);

    return try self.ast.addNode(.{
        .tag = .ts_type_parameter_instantiation,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .list = types },
    });
}

/// 컨스트럭터 타입: new (x: T) => R, abstract new (x: T) => R
/// oxc parse_function_or_constructor_type 대응
fn parseFunctionOrConstructorType(self: *Parser, is_abstract: bool) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    if (is_abstract) try self.advance(); // skip 'abstract'
    try self.advance(); // skip 'new'

    // 제네릭 파라미터
    var type_params = NodeIndex.none;
    if (self.isAtOpeningAngleBracket()) {
        type_params = try parseTsTypeParameterDeclaration(self);
    }
    try self.expect(.l_paren);
    const params = try type_members.parseTypeMemberParamList(self);
    try self.expect(.arrow);
    const return_type = try parseTypeOrTypePredicate(self);

    const extra = try self.ast.addExtras(&.{
        @backingInt(type_params),
        params.start,
        params.len,
        @backingInt(return_type),
    });
    return try self.ast.addNode(.{
        .tag = .ts_constructor_type,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .extra = extra },
    });
}

/// 괄호 타입 또는 함수 타입 파싱
/// (Type) → 괄호 타입
/// () => R, (a: T) => R, (a: T, b: U) => R → 함수 타입
/// oxc: is_start_of_function_type_or_constructor_type + parse_function_or_constructor_type
fn parseParenOrFunctionType(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;

    // esbuild 방식: 먼저 함수 타입 파라미터로 파싱 시도 (backtracking).
    // `(params) => ReturnType` 패턴이면 함수 타입, 아니면 괄호 타입 `(Type)`.
    // 이 방식은 `(y: any): (() => {}) => {}` 같은 모호한 경우를 올바르게 처리한다.
    // - `(() => {})`: `(` 뒤에 `()` → 함수 파라미터가 아님 → 괄호 타입으로 폴백
    // - `(y) => {}`: `(` 뒤에 `y)` → `y`는 유효한 파라미터 → 함수 타입
    if (try tryParseFunctionTypeWithBacktracking(self, start)) |fn_type| {
        return fn_type;
    }

    // 함수 타입 아님 — 괄호 타입 (Type)으로 파싱
    try self.advance(); // skip (

    // 빈 괄호
    if (self.current() == .r_paren) {
        try self.advance();
        // 빈 괄호 + => → 함수 타입 () => R (tryParse에서 이미 처리되므로 여기 안 옴)
        if (self.current() == .arrow) {
            try self.advance();
            _ = try parseTypeOrTypePredicate(self);
            return try self.ast.addEmptyExtraNode(
                .ts_function_type,
                .{ .start = start, .end = self.currentSpan().start },
            );
        }
        return try self.ast.addNode(.{ .tag = .ts_void_keyword, .span = .{ .start = start, .end = self.currentSpan().start }, .data = .{ .none = 0 } });
    }

    const inner = try parseType(self);

    // 콤마가 오면 다중 파라미터 — 함수 타입 (이미 tryParse에서 처리되어야 하지만 폴백)
    if (self.current() == .comma) {
        const scratch_top = self.saveScratch();
        try self.scratch.append(self.allocator, inner);
        while (try self.eat(.comma)) {
            if (self.current() == .r_paren) break;
            if (self.current() == .dot3 or isFunctionTypeParam(self)) {
                const param = try type_members.parseTypeMemberParam(self);
                try self.scratch.append(self.allocator, param);
                if (self.current() != .comma) break;
                continue;
            }
            const param = try parseType(self);
            try self.scratch.append(self.allocator, param);
        }
        const params = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
        self.restoreScratch(scratch_top);
        try self.expect(.r_paren);
        if (self.current() == .arrow) {
            try self.advance();
            const return_type = try parseTypeOrTypePredicate(self);
            const extra = try self.ast.addExtras(&.{
                @backingInt(NodeIndex.none),
                params.start,
                params.len,
                @backingInt(return_type),
            });
            return try self.ast.addNode(.{
                .tag = .ts_function_type,
                .span = .{ .start = start, .end = self.currentSpan().start },
                .data = .{ .extra = extra },
            });
        }
        return try self.ast.addEmptyExtraNode(
            .ts_parenthesized_type,
            .{ .start = start, .end = self.currentSpan().start },
        );
    }

    if (self.current() == .r_paren) {
        try self.advance();
    } else {
        try self.expect(.r_paren);
    }

    // 괄호 타입: (Type)
    // 참고: (Type) => R 은 tryParseFunctionTypeWithBacktracking에서 처리됨.
    // 여기서는 => 를 소비하지 않는다.
    return try self.ast.addEmptyExtraNode(
        .ts_parenthesized_type,
        .{ .start = start, .end = self.currentSpan().start },
    );
}

/// 함수 타입 파라미터로 파싱을 시도한다 (backtracking).
/// `(` 뒤의 내용이 함수 파라미터로 유효하고, `)` 뒤에 `=>`가 오면 함수 타입.
/// 실패 시 null 반환, 상태 완전 복원.
fn tryParseFunctionTypeWithBacktracking(self: *Parser, start: u32) ParseError2!?NodeIndex {
    const saved = self.saveState();
    const nodes_before = self.ast.nodes.items.len;
    const extras_before = self.ast.extra_data.items.len;
    const errors_before = self.errors.items.len;

    try self.advance(); // skip (

    // 빈 괄호: () => R
    if (self.current() == .r_paren) {
        try self.advance();
        if (self.current() == .arrow) {
            try self.advance();
            _ = try parseTypeOrTypePredicate(self);
            return try self.ast.addEmptyExtraNode(
                .ts_function_type,
                .{ .start = start, .end = self.currentSpan().start },
            );
        }
        // () 뒤에 => 없음 — 복원
        self.ast.nodes.items.len = nodes_before;
        self.ast.extra_data.items.len = extras_before;
        self.rollbackErrors(errors_before);
        self.restoreState(saved);
        return null;
    }

    // rest parameter → 확정 함수 타입
    if (self.current() == .dot3) {
        const result = try parseFunctionTypeParams(self, start);
        return result;
    }

    // 함수 타입 파라미터 패턴 (identifier:, identifier?, this:, [...], {...})
    // identifier:/identifier? 와 this:/this? 는 모호성 없이 함수 타입 파라미터 확정.
    // [...] 과 {...} 는 괄호 타입 내부의 튜플/오브젝트 타입일 수도 있으므로
    // backtracking으로 시도해야 한다.
    // 예: ({y: z}) — 괄호로 감싼 오브젝트 타입 (함수 파라미터가 아님)
    //     ({y}: T) => R — destructuring 함수 파라미터
    if (self.current() == .l_bracket or self.current() == .l_curly) {
        // 모호한 경우: backtracking으로 함수 타입 시도.
        // parseFunctionTypeParams 내부의 expect(.arrow)가 에러를 추가하고 계속
        // 진행하므로, 에러 카운트로 성공/실패를 판단한다.
        const inner_saved = self.saveState();
        const inner_nodes = self.ast.nodes.items.len;
        const inner_extras = self.ast.extra_data.items.len;
        const inner_errors = self.errors.items.len;
        const result = try parseFunctionTypeParams(self, start);
        if (self.errors.items.len > inner_errors) {
            // 에러 발생 — 함수 타입이 아님, 복원하여 괄호 타입으로 폴백
            self.ast.nodes.items.len = inner_nodes;
            self.ast.extra_data.items.len = inner_extras;
            self.rollbackErrors(inner_errors);
            self.restoreState(inner_saved);
            // 외부 saved로도 복원
            self.ast.nodes.items.len = nodes_before;
            self.ast.extra_data.items.len = extras_before;
            self.rollbackErrors(errors_before);
            self.restoreState(saved);
            return null;
        }
        return result;
    } else if (isFunctionTypeParam(self)) {
        // identifier:/identifier? 또는 this:/this? — 모호성 없음, 함수 타입 확정
        const result = try parseFunctionTypeParams(self, start);
        return result;
    }

    // 단일 식별자 + ) + => 패턴: `(x) => R` — 파라미터 이름이 타입 참조처럼 보임
    // esbuild: trySkipTypeScriptArrowArgsWithBacktracking에서
    // skipTypeScriptFnArgs가 `x)` 를 파라미터로 파싱하고 => 를 기대
    if (self.current() == .identifier or self.current().isKeyword()) {
        try self.advance(); // skip identifier

        // identifier 뒤에 바로 ) 가 오면 단일 무타입 파라미터
        if (self.current() == .r_paren) {
            try self.advance(); // skip )
            if (self.current() == .arrow) {
                // 함수 타입 확정: (x) => R
                try self.advance(); // skip =>
                _ = try parseTypeOrTypePredicate(self);
                return try self.ast.addEmptyExtraNode(
                    .ts_function_type,
                    .{ .start = start, .end = self.currentSpan().start },
                );
            }
        }

        // identifier 뒤에 , 가 오면 다중 파라미터 함수 타입일 수 있음
        // 이 경우는 기존 로직으로 폴백
    }

    // 파라미터로 파싱 실패 — 복원
    self.ast.nodes.items.len = nodes_before;
    self.ast.extra_data.items.len = extras_before;
    self.rollbackErrors(errors_before);
    self.restoreState(saved);
    return null;
}

/// ( 이후 현재 토큰이 함수 타입 파라미터 시작인지 판별
/// identifier/this 다음에 : 또는 ? 가 오면 함수 타입 파라미터
fn isFunctionTypeParam(self: *Parser) bool {
    // identifier/this 다음에 : 또는 ? → 확정 함수 파라미터
    if (isFunctionTypeParamName(self.current())) {
        const next = self.peekNextKind() catch return false;
        return next == .colon or next == .question;
    }
    // destructuring 패턴: [...] 또는 {...} → 함수 파라미터
    if (self.current() == .l_bracket or self.current() == .l_curly) return true;
    return false;
}

fn isFunctionTypeParamName(kind: @import("../lexer/token.zig").Kind) bool {
    return kind.canBeBindingName() or
        kind == .escaped_keyword or
        kind == .escaped_strict_reserved or
        kind == .kw_this;
}

/// 함수 타입 파라미터 리스트를 파싱하여 함수 타입 노드 생성
/// ( 는 이미 소비된 상태, start는 ( 의 위치
fn parseFunctionTypeParams(self: *Parser, start: u32) ParseError2!NodeIndex {
    const params = try type_members.parseTypeMemberParamList(self);
    try self.expect(.arrow);
    const return_type = try parseTypeOrTypePredicate(self);

    const extra = try self.ast.addExtras(&.{
        @backingInt(NodeIndex.none), // no type params (제네릭은 parsePrimaryType에서 < 감지)
        params.start,
        params.len,
        @backingInt(return_type),
    });
    return try self.ast.addNode(.{
        .tag = .ts_function_type,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .extra = extra },
    });
}

/// 튜플 타입: [T, U], [name: T, ...rest: U[]], [T?, U?]
/// oxc parse_tuple_type + parse_tuple_element_name_or_tuple_element_type
fn parseTupleType(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    try self.advance(); // skip [

    const scratch_top = self.saveScratch();
    while (self.current() != .r_bracket and self.current() != .eof) {
        const loop_guard_pos = self.scanner.token.span.start;
        const elem = try parseTupleElement(self);
        try self.scratch.append(self.allocator, elem);
        if (!try self.eat(.comma)) break;

        if (try self.ensureLoopProgress(loop_guard_pos)) break;
    }

    const end = self.currentSpan().end;
    try self.expect(.r_bracket);

    const types = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);

    return try self.ast.addNode(.{
        .tag = .ts_tuple_type,
        .span = .{ .start = start, .end = end },
        .data = .{ .list = types },
    });
}

/// 튜플 요소: T, T?, ...T, name: T, name?: T, ...name: T
fn parseTupleElement(self: *Parser) ParseError2!NodeIndex {
    const elem_start = self.currentSpan().start;

    // rest 요소: ...T 또는 ...name: T
    if (self.current() == .dot3) {
        try self.advance(); // skip ...
        const inner = try parseTupleElementInner(self);
        return try self.ast.addNode(.{
            .tag = .ts_rest_type,
            .span = .{ .start = elem_start, .end = self.currentSpan().start },
            .data = .{ .unary = .{ .operand = inner, .flags = 0 } },
        });
    }

    return try parseTupleElementInner(self);
}

/// 라벨드 여부 판별 + 선택적(?) 처리
fn parseTupleElementInner(self: *Parser) ParseError2!NodeIndex {
    // 라벨드 튜플: name: T, name?: T, false: T, true: T, null: T 등
    // 키워드도 라벨 이름으로 허용 (TS 스펙)
    // lookahead: identifier/keyword 다음에 : 또는 ?: 가 오는지
    // name: T → 라벨드 튜플, name?: T → 선택적 라벨드 튜플
    // name? 다음에 : 가 아니면 → 일반 optional type (예: number?)
    if (self.current() == .identifier or self.current().isKeyword()) {
        const next = try self.peekNextKind();
        const is_labeled = next == .colon or (next == .question and blk: {
            // name? 다음이 : 인지 확인 (name?: T vs number?)
            const saved = self.saveState();
            const err_count = self.errors.items.len;
            self.advance() catch break :blk false; // skip name
            self.advance() catch break :blk false; // skip ?
            const after_question = self.current();
            self.restoreState(saved);
            self.rollbackErrors(err_count);
            break :blk after_question == .colon;
        });
        if (is_labeled) {
            const name_span = self.currentSpan();
            try self.advance(); // skip name
            _ = try self.eat(.question);
            try self.expect(.colon);
            _ = try parseType(self);
            return try self.ast.addEmptyExtraNode(
                .ts_named_tuple_member,
                .{ .start = name_span.start, .end = self.currentSpan().start },
            );
        }
    }

    // 일반 요소
    const ty = try parseType(self);

    // 선택적: T?
    if (self.current() == .question) {
        const ty_span = self.ast.getNode(ty).span;
        try self.advance(); // skip ?
        return try self.ast.addNode(.{
            .tag = .ts_optional_type,
            .span = .{ .start = ty_span.start, .end = self.currentSpan().start },
            .data = .{ .unary = .{ .operand = ty, .flags = 0 } },
        });
    }

    return ty;
}

/// 매핑 타입 여부 판별: { [K in T]: V } 또는 { readonly [K in T]?: V }
/// { 다음에 [, +, -, readonly 중 하나가 오고 ... in ... 패턴이면 매핑 타입.
/// 매핑 타입 여부 판별: { [K in T]: V } 또는 { readonly [K in T]?: V }
/// oxc is_start_of_mapped_type 대응 — checkpoint/rewind 패턴
fn isMappedType(self: *Parser) ParseError2!bool {
    if (self.current() != .l_curly) return false;
    const state = self.saveState();
    const err_count = self.errors.items.len;
    defer {
        self.restoreState(state);
        // lookahead 중 추가된 에러 되돌리기
        self.rollbackErrors(err_count);
    }

    try self.advance(); // skip {

    // { + 또는 { - → +readonly/-readonly 수정자 → 매핑 타입 확정
    if (self.current() == .plus or self.current() == .minus) return true;

    // { readonly → readonly 다음에 [ 이면 매핑 타입
    if (self.current() == .identifier and self.isContextual("readonly")) {
        try self.advance(); // skip 'readonly'
        // readonly 다음에 [ 이면 매핑 타입 (인덱스 시그니처는 readonly 뒤에 [ 사용 안 함)
        if (self.current() == .l_bracket) {
            try self.advance(); // skip [
            // [identifier in → 매핑 타입
            if (self.current() == .identifier) {
                try self.advance();
                return self.current() == .kw_in;
            }
            return false;
        }
        return false;
    }

    // { [ → [ 뒤에 identifier in 패턴이면 매핑 타입
    if (self.current() == .l_bracket) {
        try self.advance(); // skip [
        if (self.current() == .identifier) {
            try self.advance();
            return self.current() == .kw_in;
        }
        return false;
    }

    return false;
}

/// 매핑 타입: { [K in T]: V }, { readonly [K in T]+?: V }, { -readonly [K in T]-?: V }
fn parseMappedType(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    try self.advance(); // skip {

    // 선택적 readonly 수정자: readonly, +readonly, -readonly
    if (self.current() == .plus or self.current() == .minus) {
        try self.advance(); // skip +/-
        if (self.current() == .identifier and self.isContextual("readonly")) {
            try self.advance();
        }
    } else if (self.current() == .identifier and self.isContextual("readonly")) {
        try self.advance();
    }

    try self.expect(.l_bracket);
    // K in T
    const param_span = self.currentSpan();
    try self.advance(); // type parameter name
    // expect 'in'
    if (self.current() == .kw_in) {
        try self.advance();
    } else {
        try self.addErrorCode(self.currentSpan(), "Expected 'in' in mapped type", .ts_mapped_type_in);
    }
    _ = try parseType(self); // constraint
    // 선택적 as 절: [K in T as NewKey]
    var name_type = NodeIndex.none;
    if (self.current() == .identifier and self.isContextual("as")) {
        try self.advance(); // skip 'as'
        name_type = try parseType(self);
    }
    try self.expect(.r_bracket);

    // 선택적 ? 수정자: ?, +?, -?
    if (self.current() == .plus or self.current() == .minus) {
        try self.advance();
        _ = try self.eat(.question);
    } else {
        _ = try self.eat(.question);
    }

    // : ValueType
    var value_type = NodeIndex.none;
    if (try self.eat(.colon)) {
        value_type = try parseType(self);
    }

    _ = try self.eat(.semicolon);
    try self.expect(.r_curly);

    const type_param_node = try self.ast.addEmptyExtraNode(.ts_type_parameter, param_span);
    const extra = try self.ast.addExtras(&.{
        @backingInt(type_param_node),
        @backingInt(value_type),
        @backingInt(name_type),
    });

    return try self.ast.addNode(.{
        .tag = .ts_mapped_type,
        .span = .{ .start = start, .end = self.currentSpan().start },
        .data = .{ .extra = extra },
    });
}

/// import("module").Type — import type (oxc parse_ts_import_type)
/// import("module", { assert: { type: "json" } }).Type — import attributes (TS 5.3+)
fn parseImportType(self: *Parser, start: u32) ParseError2!NodeIndex {
    try self.advance(); // skip 'import'
    try self.expect(.l_paren);
    _ = try parseType(self); // module specifier
    // import attributes: import("module", { assert: { ... } })
    // 2번째 인자는 옵션 객체. 타입 스트리핑에서 제거되므로 파싱만 하고 버린다.
    if (try self.eat(.comma)) {
        _ = try parseType(self);
    }
    try self.expect(.r_paren);
    // 선택적 .member 접근
    var result = try self.ast.addEmptyExtraNode(
        .ts_import_type,
        .{ .start = start, .end = self.currentSpan().start },
    );
    // .Foo.Bar 체인
    while (self.current() == .dot) {
        try self.advance(); // skip .
        const member_span = self.currentSpan();
        try self.advance(); // member name
        result = try self.ast.addNode(.{
            .tag = .ts_qualified_name,
            .span = .{ .start = start, .end = member_span.end },
            .data = .{ .binary = .{ .left = result, .right = try self.ast.addNode(.{
                .tag = .identifier_reference,
                .span = member_span,
                .data = .{ .string_ref = member_span },
            }), .flags = 0 } },
        });
    }
    // 선택적 제네릭: import("module").Foo<T>
    if (self.isAtOpeningAngleBracket()) {
        _ = try self.parseTypeArguments();
    }
    return result;
}

/// 템플릿 리터럴 타입: `prefix${T}suffix`
fn parseTemplateLiteralType(self: *Parser) ParseError2!NodeIndex {
    const start = self.currentSpan().start;
    // no_substitution_template: 보간 없는 템플릿
    if (self.current() == .no_substitution_template) {
        try self.advance();
        return try self.ast.addNode(.{
            .tag = .ts_literal_type,
            .span = .{ .start = start, .end = self.currentSpan().start },
            // wide-leaf .none → 꼬리 0-채움(codec 결정성, #4438).
            .data = Node.Data.noneLeaf(0),
        });
    }
    // template_head + 타입 보간 + template_middle/tail
    // 기존 expression 템플릿 파서와 동일한 패턴 사용
    const scratch_top = self.saveScratch();
    try self.scratch.append(self.allocator, try self.ast.addNode(.{
        .tag = .template_element,
        .span = self.currentSpan(),
        .data = .{ .none = 0 },
    }));
    try self.advance(); // skip template_head

    while (true) {
        const ty = try parseType(self);
        try self.scratch.append(self.allocator, ty);

        if (self.current() == .template_middle) {
            try self.scratch.append(self.allocator, try self.ast.addNode(.{
                .tag = .template_element,
                .span = self.currentSpan(),
                .data = .{ .none = 0 },
            }));
            try self.advance();
        } else if (self.current() == .template_tail) {
            try self.scratch.append(self.allocator, try self.ast.addNode(.{
                .tag = .template_element,
                .span = self.currentSpan(),
                .data = .{ .none = 0 },
            }));
            try self.advance();
            break;
        } else {
            break;
        }
    }

    _ = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    self.restoreScratch(scratch_top);
    return try self.ast.addEmptyExtraNode(
        .ts_template_literal_type,
        .{ .start = start, .end = self.currentSpan().start },
    );
}
