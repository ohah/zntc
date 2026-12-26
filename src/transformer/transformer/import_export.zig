//! Import/export helpers for Transformer.

const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_mod = @import("../../parser/ast.zig");
const Ast = ast_mod.Ast;
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const module_parser = @import("../../parser/module.zig");
const es_helpers = @import("../es_helpers.zig");
const token_mod = @import("../../lexer/token.zig");
const Span = token_mod.Span;
const Scanner = @import("../../lexer/scanner.zig").Scanner;
const emotion_mod = @import("emotion.zig");
const styled_components_mod = @import("styled_components.zig");
const transformer_mod = @import("../transformer.zig");
const Transformer = transformer_mod.Transformer;
const Error = Transformer.Error;

const MissingExactAnonymousDefaultClassBinding = error{MissingExactAnonymousDefaultClassBinding};

pub fn resolveLoweredAnonymousDefaultClassBinding(
    self: *Transformer,
    source_class: NodeIndex,
) MissingExactAnonymousDefaultClassBinding!NodeIndex {
    if (self.lowered_anonymous_class_export_bindings.get(@backingInt(source_class))) |raw|
        return @fromBackingInt(@intCast(raw));
    if (self.semantic_edit_enabled) return error.MissingExactAnonymousDefaultClassBinding;
    return .none;
}

/// export default class/function → ES5 lowering 시 operand가 .none이 되는 케이스 처리.
/// lowerClassDeclaration이 pending_nodes에 function 등을 넣고 .none을 반환하므로,
/// 클래스/함수 이름(또는 익명의 합성 이름 _Class)의 identifier reference를 operand로 사용.
pub fn visitExportDefaultDeclaration(self: *Transformer, source_idx: NodeIndex, node: Node) Error!NodeIndex {
    const operand_idx = node.data.unary.operand;
    const saved_default_operand = self.default_export_operand;
    self.default_export_operand = operand_idx;
    const new_operand = try self.visitNode(operand_idx);
    self.default_export_operand = saved_default_operand;

    if (new_operand.isNone()) {
        const operand_node = self.ast.getNode(operand_idx);
        if (operand_node.tag == .class_declaration or operand_node.tag == .function_declaration) {
            const name_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[operand_node.data.extra]));
            // named class/function → 원본 이름 사용
            // anonymous class → lowerClassDeclaration이 "_Class"로 합성 (addString)
            const generated_export_binding: NodeIndex = if (operand_node.tag == .class_declaration and name_idx.isNone()) blk: {
                break :blk resolveLoweredAnonymousDefaultClassBinding(self, operand_idx) catch |err| switch (err) {
                    error.MissingExactAnonymousDefaultClassBinding => return giveUp(
                        self,
                        "anonymous default class export lost its exact generated binding",
                        .{},
                    ),
                };
            } else .none;
            const name_span = if (!name_idx.isNone())
                self.ast.getNode(name_idx).data.string_ref
            else if (!generated_export_binding.isNone())
                self.ast.getNode(generated_export_binding).data.string_ref
            else
                try self.ast.addString(try es_helpers.resolveSyntheticName(self, "_Class"));
            const name_ref = if (!generated_export_binding.isNone() and self.semantic_edit_enabled) blk: {
                const symbol_id = self.getSymbolIdAt(generated_export_binding) orelse
                    return giveUp(self, "anonymous default class export reference lost its exact binding SymbolId", .{});
                const ref = try es_helpers.makeExactSyntheticRefFromSpan(self, name_span);
                try self.addSyntheticRefInScope(ref, @fromBackingInt(@intCast(symbol_id)), self.current_scope, .{ .read = true });
                try self.trackExactOutputRead(ref, symbol_id);
                break :blk ref;
            } else blk: {
                const ref = try self.makeIdentifierRefWithSymbol(name_span, name_idx);
                // `export default Named` reads the declaration the lowering
                // hoisted before it (#4811).
                if (!name_idx.isNone() and self.semantic_edit_enabled)
                    try self.trackUserReadFromBinding(ref, name_idx, self.current_scope);
                break :blk ref;
            };
            return @import("../module_lexical_initialization.zig").exportDefault(self, source_idx, node, name_ref);
        }
    }

    return @import("../module_lexical_initialization.zig").exportDefault(self, source_idx, node, new_operand);
}

/// Capture actual source binding rows before the import producer erases or
/// splits its declaration. The output decision below compares attached IDs,
/// never imported/local spelling.
pub fn captureImportErasureBindings(self: *Transformer, declaration: NodeIndex) Error![]@import("../../semantic/source_owned_retirement.zig").Witness {
    const Retirement = @import("../../semantic/source_owned_retirement.zig");
    if (!self.semantic_edit_enabled) return &.{};
    const node = self.ast.getNode(declaration);
    const x = module_parser.readImportDeclExtras(self.ast, node.data.extra);
    const rows = if (self.semantic_editor) |*editor| editor.references.items else self.references;
    const symbols = if (self.semantic_editor) |*editor| editor.symbols.items else self.symbols;
    const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
    var captured: std.ArrayList(Retirement.Witness) = .empty;
    errdefer captured.deinit(self.allocator);
    for (self.ast.extra_data.items[x.specs_start..][0..x.specs_len]) |raw| {
        const specifier: NodeIndex = @fromBackingInt(raw);
        const spec = self.ast.getNode(specifier);
        const local = switch (spec.tag) {
            .import_specifier => spec.data.binary.right,
            .import_default_specifier, .import_namespace_specifier => specifier,
            else => return giveUp(self, "import erasure has no source specifier role", .{}),
        };
        if (local.isNone() or @backingInt(local) >= self.symbol_ids.items.len)
            return giveUp(self, "import erasure has no physical source binding slot", .{});
        const inline_type = spec.tag == .import_specifier and (spec.data.binary.flags & module_parser.SPEC_FLAG_TYPE_ONLY) != 0;
        const sid = self.symbol_ids.items[@backingInt(local)] orelse {
            // A value declared earlier owns the name, so the type import has no symbol.
            if (x.is_type_only or inline_type) continue;
            return giveUp(self, "import erasure has no attached source binding", .{});
        };
        if (sid >= symbols.len) return giveUp(self, "import erasure binding is out of range", .{});
        const before = symbols[sid];
        if (before.kind != .import_binding or before.isSynthetic() or before.scope_id.isNone() or before.scope_id.toIndex() >= scopes.len)
            return giveUp(self, "import erasure binding has no source import authority", .{});
        var declaration_row: ?@import("../../semantic/symbol.zig").Reference = null;
        for (rows) |row| {
            if (!row.flags.declare or row.declaration_node_index != local) continue;
            if (declaration_row != null or @backingInt(row.symbol_id) != sid or row.scope_id != before.scope_id)
                return giveUp(self, "import erasure has ambiguous declaration authority", .{});
            declaration_row = row;
        }
        const row = declaration_row orelse return giveUp(self, "import erasure has no birth declaration row", .{});
        try captured.append(self.allocator, .{
            .symbol_id = @fromBackingInt(sid),
            .before = before,
            .declaration = row,
            .declaration_node = self.ast.getNode(local),
            .source_owner = specifier,
            .source_owner_node = spec,
            .source_scope = before.scope_id,
            .source_parent = scopes[before.scope_id.toIndex()].parent,
            .source_name = local,
            .source_name_symbol = @fromBackingInt(sid),
            .closure_scope = .none,
            .closure_parent = .none,
            .reason = .erased_import_binding,
            .erased_import = .{
                .declaration = declaration,
                .declaration_node = node,
                .specifier = specifier,
                .specifier_node = spec,
                .local = local,
                .local_node = self.ast.getNode(local),
                .declaration_type_only = x.is_type_only,
                .specifier_type_only = inline_type,
                .policy = if (x.is_type_only) .declaration_type_only else if (inline_type) .specifier_type_only else .unused,
            },
        });
    }
    return captured.toOwnedSlice(self.allocator);
}

fn collectImportBindingOutputSymbols(
    self: *Transformer,
    output_roots: []const NodeIndex,
    surviving_symbols: *std.AutoHashMapUnmanaged(u32, void),
) Error!void {
    for (output_roots) |root| {
        if (root.isNone()) continue;
        const reachable = try @import("../../parser/ast_walk.zig").collectReachableNodeIndicesFrom(self.allocator, self.ast, root);
        defer self.allocator.free(reachable);
        for (reachable) |raw| {
            const node = self.ast.nodes.items[raw];
            const local: NodeIndex = switch (node.tag) {
                .import_specifier => node.data.binary.right,
                .import_default_specifier, .import_namespace_specifier => @fromBackingInt(raw),
                else => continue,
            };
            if (local.isNone() or @backingInt(local) >= self.symbol_ids.items.len) continue;
            const symbol_id = self.symbol_ids.items[@backingInt(local)] orelse continue;
            try surviving_symbols.put(self.allocator, symbol_id, {});
        }
    }
}

pub fn recordImportErasureBindings(
    self: *Transformer,
    captured: []const @import("../../semantic/source_owned_retirement.zig").Witness,
    output: NodeIndex,
    trailing_outputs: []const NodeIndex,
) Error!void {
    if (captured.len == 0) return;
    const output_roots = try self.allocator.alloc(NodeIndex, trailing_outputs.len + 1);
    defer self.allocator.free(output_roots);
    output_roots[0] = output;
    @memcpy(output_roots[1..], trailing_outputs);
    var surviving_symbols: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer surviving_symbols.deinit(self.allocator);
    try collectImportBindingOutputSymbols(self, output_roots, &surviving_symbols);
    for (captured) |witness| {
        if (surviving_symbols.contains(@backingInt(witness.symbol_id))) continue;
        if (self.pending_erased_import_bindings.contains(@backingInt(witness.symbol_id)))
            return giveUp(self, "import erasure source binding was recorded twice", .{});
        try self.pending_erased_import_bindings.put(self.allocator, @backingInt(witness.symbol_id), witness);
    }
}

pub fn visitImportDeclaration(self: *Transformer, node: Node) Error!NodeIndex {
    try styled_components_mod.detectStyledImport(self, node);
    try emotion_mod.detectEmotionImport(self, node);

    const x = module_parser.readImportDeclExtras(self.ast, node.data.extra);

    // `import type { ... }` / `import type X from ...` — declaration 자체가 type-only.
    // verbatim_module_syntax=true 도 emit 안 함 (TS 도 type-only declaration 은 strip —
    // TS spec: "always emit type-only imports as elided"). codegen 의 emit 가드와 중복
    // 이지만 여기서 일찍 .none 반환해 후속 specifier 재구성 비용 절감.
    if (x.is_type_only) return .none;

    // Unused import 제거: 모든 specifier의 reference_count가 0이면 import 전체를 제거.
    // side-effect import는 specifier가 없으면 제거 불가.
    // verbatimModuleSyntax=true면 elision 생략 — 값 import는 그대로 보존.
    if (!self.options.verbatim_module_syntax and
        hasImportElisionFacts(self) and x.specs_len > 0)
    {
        if (areAllSpecifiersUnused(self, x.specs_start, x.specs_len)) return .none;
    }

    // module_specifier_map: cherry-pick 분해. 매핑 entry 와 source 일치 + 모든 specifier
    // 가 named/no-alias/value 면 한 import 를 default + path 형태 N개로 split.
    if (self.options.module_specifier_map.len > 0 and x.attrs_len == 0 and x.phase == .none) {
        if (findModuleMapTemplate(self, x.source)) |template| {
            if (try rewriteImportToPathSplits(self, node, x, template)) |rewritten| {
                return rewritten;
            }
        }
    }

    const new_specs = try self.visitExtraList(.{ .start = x.specs_start, .len = x.specs_len });
    const new_source = try self.visitNode(x.source);
    // phase / attributes는 metadata — transform 대상 아님, 그대로 통과.
    // is_type_only 는 이미 위에서 elide 처리 — 여기 도달하면 항상 false.
    const packed_phase: u32 = @backingInt(x.phase);
    return self.addExtraNode(.import_declaration, node.span, &.{
        new_specs.start, new_specs.len, @backingInt(new_source),
        packed_phase,    x.attrs_start, x.attrs_len,
    });
}

/// visit switch 용 wrapper — `verbatim_module_syntax` 와 symbol table 준비 여부를
/// 먼저 가드한 뒤 `isImportSpecifierUnused` 에 위임. #1791 Phase D 의 elision 조건을
/// default/named/namespace 세 switch arm 이 동일하게 적용하도록 모아둔다.
pub fn shouldElideImportSpecifier(self: *Transformer, spec_idx: NodeIndex, spec_node: Node) bool {
    if (self.options.verbatim_module_syntax) return false;
    if (!hasImportElisionFacts(self)) return false;
    return isImportSpecifierUnused(self, spec_idx, spec_node);
}

/// export_all_declaration: `module_parser.ExportAllExtras` 참고.
/// attrs 는 string literal 쌍이라 visit 불필요 — 원본 리스트 그대로 전달.
pub fn visitExportAllDeclaration(self: *Transformer, node: Node) Error!NodeIndex {
    const x = module_parser.readExportAllExtras(self.ast, node.data.extra);
    const new_name = try self.visitNode(x.exported_name);
    const new_source = try self.visitNode(x.source);
    return self.addExtraNode(.export_all_declaration, node.span, &.{
        @backingInt(new_name),
        @backingInt(new_source),
        x.attrs_start,
        x.attrs_len,
    });
}

fn runtimeDeclarationName(self: *const Transformer, declaration: NodeIndex) NodeIndex {
    const node = self.ast.getNode(declaration);
    if (node.tag == .ts_module_declaration) return node.data.binary.left;
    return self.ast.readExtraNode(node.data.extra, ast_mod.EnumExtra.name);
}

/// export_named_declaration: `module_parser.ExportNamedExtras` 참고.
/// attrs 는 string literal 쌍이라 visit 불필요 — 원본 리스트 그대로 전달.
pub fn visitExportNamedDeclaration(self: *Transformer, node: Node) Error!NodeIndex {
    const x = module_parser.readExportNamedExtras(self.ast, node.data.extra);
    if (try @import("../module_lexical_initialization.zig").declarationNeedsPatternInitialization(self, x.decl))
        return @import("../module_lexical_initialization.zig").lowerExportedPattern(self, x.decl, node.span);
    const new_decl = try self.visitNode(x.decl);
    // A namespace merged with an enum writes to the enum's storage binding.
    if (self.semantic_edit_enabled and !new_decl.isNone() and
        (self.ast.getNode(new_decl).tag == .ts_enum_declaration or self.ast.getNode(new_decl).tag == .ts_module_declaration))
    {
        const enum_name = runtimeDeclarationName(self, new_decl);
        const scopes = if (self.semantic_editor) |*editor| editor.scopes.items else self.scopes;
        const module_level = !self.current_scope.isNone() and
            (scopes[self.current_scope.toIndex()].kind == .global or scopes[self.current_scope.toIndex()].kind == .module);
        if (module_level and self.ast.getNode(enum_name).tag == .assignment_target_identifier) {
            const id = self.getSymbolIdAt(enum_name) orelse return giveUp(self, "exported enum assignment lost its exact identity", .{});
            if (!self.enum_outer_exported_ids.contains(id)) {
                const storage = self.enum_outer_storage_bindings.get(id) orelse return giveUp(self, "exported enum has no actual declaration", .{});
                const local = try es_helpers.makeExactSyntheticRefFromSpan(self, self.ast.getNode(storage).data.string_ref);
                try self.addSyntheticRefInScope(local, @fromBackingInt(id), self.current_scope, .{ .read = true });
                const original_name = runtimeDeclarationName(self, x.decl);
                const exported = try es_helpers.makePropertyNameFromSpan(self, self.ast.getNode(original_name).data.string_ref);
                const specifier = try self.ast.addNode(.{ .tag = .export_specifier, .span = node.span, .data = .{ .binary = .{ .left = local, .right = exported, .flags = 0 } } });
                const list = try self.ast.addNodeList(&.{specifier});
                const declaration = try self.addExtraNode(.export_named_declaration, node.span, &.{ @backingInt(NodeIndex.none), list.start, list.len, @backingInt(NodeIndex.none), 0, 0 });
                try self.trailing_nodes.append(self.allocator, declaration);
                try self.enum_outer_exported_ids.put(self.allocator, id, {});
            }
            // The actual storage declaration is pending before this write;
            // the canonical export read follows initialization (also in CJS).
            return new_decl;
        }
    }
    const new_specs = try self.visitExtraList(.{ .start = x.specs_start, .len = x.specs_len });
    const new_source = try self.visitNode(x.source);
    // export interface/type alias 등 타입 선언만 있으면 빈 export {} 제거
    // export { type Foo } from './a' 같은 re-export는 source가 있으므로 유지
    if (new_decl.isNone() and new_specs.len == 0 and new_source.isNone()) {
        // `@dec export class Named`: Stage 3 decorator pass가 outer_var_decl을
        // pending_nodes로 hoist하고 `.none`을 반환한 경우 — 원본 class 이름으로
        // `export { Named };` specifier를 합성해 export 키워드가 drop되지 않게 한다.
        const orig_decl_idx = x.decl;
        if (!orig_decl_idx.isNone()) {
            const orig_decl = self.ast.getNode(orig_decl_idx);
            if (orig_decl.tag == .class_declaration) {
                const name_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[orig_decl.data.extra]));
                if (!name_idx.isNone()) {
                    const name_span = self.ast.getNode(name_idx).data.string_ref;
                    const local_ref = try self.makeIdentifierRefWithSymbol(name_span, name_idx);
                    if (self.semantic_edit_enabled)
                        try self.trackUserReadFromBinding(local_ref, name_idx, self.current_scope);
                    const exported_ref = try es_helpers.makePropertyNameFromSpan(self, name_span);
                    const specifier = try self.ast.addNode(.{
                        .tag = .export_specifier,
                        .span = node.span,
                        .data = .{ .binary = .{ .left = local_ref, .right = exported_ref, .flags = 0 } },
                    });
                    const specs = try self.ast.addNodeList(&.{specifier});
                    return self.addExtraNode(.export_named_declaration, node.span, &.{
                        @backingInt(NodeIndex.none), specs.start, specs.len, @backingInt(NodeIndex.none),
                        0, 0, // attrs empty
                    });
                }
            }
        }
        return NodeIndex.none;
    }
    return self.addExtraNode(.export_named_declaration, node.span, &.{
        @backingInt(new_decl), new_specs.start, new_specs.len, @backingInt(new_source),
        x.attrs_start,         x.attrs_len,
    });
}

/// import source string 이 module_specifier_map 의 entry 와 매칭되면 template 반환.
/// `'lodash'` 같은 구체 매칭만 — wildcard 미지원. unmatched 면 null.
fn findModuleMapTemplate(self: *Transformer, source_idx: NodeIndex) ?[]const u8 {
    const source_node = self.ast.getNode(source_idx);
    if (source_node.tag != .string_literal) return null;
    const raw = self.ast.getText(source_node.data.string_ref);
    const stripped = Ast.stripStringQuotes(raw);
    for (self.options.module_specifier_map) |entry| {
        if (std.mem.eql(u8, stripped, entry.module)) return entry.template;
    }
    return null;
}

/// Verify an existing source import identity before transferring its AST role.
/// Bare Transformer callers intentionally retain the semantic-less contract.
pub fn validateMappedImportBinding(self: *Transformer, local: NodeIndex) error{InvalidMappedImportBinding}!void {
    if (!self.semantic_edit_enabled) return;
    if (local.isNone() or @backingInt(local) >= self.ast.nodes.items.len or
        self.ast.getNode(local).tag != .identifier_reference) return error.InvalidMappedImportBinding;
    const sid = self.getSymbolIdAt(local) orelse return error.InvalidMappedImportBinding;
    if (sid >= self.symbols.len) return error.InvalidMappedImportBinding;
    const symbol = self.symbols[sid];
    if (symbol.kind != .import_binding or !symbol.decl_flags.is_import or
        symbol.scope_id.isNone() or symbol.scope_id.toIndex() >= self.scopes.len) return error.InvalidMappedImportBinding;
    const scope = self.scopes[symbol.scope_id.toIndex()];
    if ((scope.kind != .module and scope.kind != .global) or !scope.parent.isNone()) return error.InvalidMappedImportBinding;
}

/// 매핑 조건 충족 시 분해. 단일 named → 단일 default 노드 반환. 다중 → 첫 specifier 만
/// 반환하고 나머지는 trailing_nodes 로 같은 list 에 추가. 조건 미충족 (default/namespace/
/// alias/type-only) 이면 null 반환 — caller 가 unchanged path 진행.
fn rewriteImportToPathSplits(
    self: *Transformer,
    node: Node,
    x: module_parser.ImportDeclExtras,
    template: []const u8,
) Error!?NodeIndex {
    if (x.specs_len == 0) return null;

    // 모든 specifier 검증 — named, no alias, no type-only
    var i: u32 = 0;
    while (i < x.specs_len) : (i += 1) {
        const spec_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[x.specs_start + i]));
        const spec_node = self.ast.getNode(spec_idx);
        if (spec_node.tag != .import_specifier) return null;
        // type-only specifier — 분해 X (path 에 type 만 export 안 함)
        if ((spec_node.data.binary.flags & module_parser.SPEC_FLAG_TYPE_ONLY) != 0) return null;
        // alias 없는지: imported == local (NodeIndex 동일성)
        if (spec_node.data.binary.left != spec_node.data.binary.right) return null;
        validateMappedImportBinding(self, spec_node.data.binary.right) catch
            return giveUp(self, "mapped import lost its exact source binding", .{});
    }

    var first_result: ?NodeIndex = null;
    i = 0;
    while (i < x.specs_len) : (i += 1) {
        const spec_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[x.specs_start + i]));
        const spec_node = self.ast.getNode(spec_idx);
        const local_node = spec_node.data.binary.right;
        const name_node = self.ast.getNode(local_node);
        const name_span = name_node.data.string_ref;
        const raw_name = self.ast.getText(name_span);
        const name_text = try Scanner.decodeIdentifierEscapesAlloc(self.allocator, raw_name);
        defer if (name_text.ptr != raw_name.ptr) self.allocator.free(name_text);

        const new_decl = try buildDefaultImportFromTemplate(
            self,
            local_node,
            name_text,
            template,
            node.span,
        );

        if (first_result == null) {
            first_result = new_decl;
        } else {
            try self.trailing_nodes.append(self.allocator, new_decl);
        }
    }
    // Commit the binding-role transfers only after the whole split group and
    // its trailing-node storage were allocated successfully.
    i = 0;
    while (i < x.specs_len) : (i += 1) {
        const spec_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[x.specs_start + i]));
        const local_node = self.ast.getNode(spec_idx).data.binary.right;
        const binding = &self.ast.nodes.items[@backingInt(local_node)];
        const name = binding.data.string_ref;
        binding.tag = .import_default_specifier;
        binding.data = .{ .string_ref = name };
    }
    return first_result;
}

/// `import <name> from '<template:name>'` 의 AST 노드 빌드.
fn buildDefaultImportFromTemplate(
    self: *Transformer,
    local_node: NodeIndex,
    name_text: []const u8,
    template: []const u8,
    decl_span: Span,
) Error!NodeIndex {
    // path string: template 의 `{name}` 을 name_text 로 치환 + quote
    const path_text = try renderTemplate(self, template, name_text);
    defer self.allocator.free(path_text);
    const quoted = try std.fmt.allocPrint(self.allocator, "'{s}'", .{path_text});
    defer self.allocator.free(quoted);
    const path_span = try self.ast.addString(quoted);

    // The original local binding already owns its exact SID, declaration
    // reference and Module Scope. Transfer its physical role instead of
    // creating an unbound default specifier and asking a later analyzer to
    // rediscover that identity from its spelling.
    const default_spec = local_node;
    const source_node = try self.ast.addNode(.{
        .tag = .string_literal,
        .span = path_span,
        .data = .{ .string_ref = path_span },
    });

    const specs_start = try self.ast.addExtras(&.{@backingInt(default_spec)});
    const declaration = try self.addExtraNode(.import_declaration, decl_span, &.{
        specs_start,              1,
        @backingInt(source_node), @backingInt(module_parser.ImportPhase.none),
        0,                        0,
    });
    return declaration;
}

/// `'lodash/{name}'` 의 `{name}` placeholder 치환. 첫 occurrence 만 — 일반적 사용처.
/// placeholder 없는 template (e.g. `'lodash'`) 은 _malformed config_ — 모든 specifier
/// 가 동일 path 로 합쳐져 사실상 invalid. caller 책임으로 정상 매핑 제공 가정.
fn renderTemplate(self: *Transformer, template: []const u8, name: []const u8) Error![]u8 {
    const placeholder = "{name}";
    if (std.mem.indexOf(u8, template, placeholder)) |idx| {
        return std.fmt.allocPrint(
            self.allocator,
            "{s}{s}{s}",
            .{ template[0..idx], name, template[idx + placeholder.len ..] },
        );
    }
    // placeholder 없으면 template 그대로 — 거의 의미 없는 매핑이지만 caller 책임.
    return self.allocator.dupe(u8, template);
}

/// import의 모든 specifier가 미사용인지 확인한다.
/// type-only specifier(이미 스트리핑됨)와 reference_count==0인 specifier만 있으면 true.
fn areAllSpecifiersUnused(self: *Transformer, specs_start: u32, specs_len: u32) bool {
    var i: u32 = 0;
    while (i < specs_len) : (i += 1) {
        const spec_idx_raw = self.ast.extra_data.items[specs_start + i];
        const spec_idx: NodeIndex = @fromBackingInt(@intCast(spec_idx_raw));
        if (spec_idx.isNone()) continue;
        const spec_node = self.ast.getNode(spec_idx);

        // type-only specifier → 이미 스트리핑됨, 무시
        if (spec_node.tag == .import_specifier and (spec_node.data.binary.flags & module_parser.SPEC_FLAG_TYPE_ONLY) != 0) continue;
        if (spec_node.tag == .export_specifier) continue; // 방어적: export specifier는 여기 없지만

        if (!isImportSpecifierUnused(self, spec_idx, spec_node)) return false;
    }
    return true;
}

fn hasImportElisionFacts(self: *const Transformer) bool {
    return (self.symbols.len > 0 and self.symbol_ids.items.len > 0) or self.binding_lite != null;
}

/// 단일 import specifier 의 local binding 이 value 로 참조된 적이 있는지 조회.
/// #1791 Phase D 판정: symbol 의 Reference 들 중 **type_context / value_as_type 이
/// 모두 false 인 read** (= 순수 value 사용) 가 하나라도 있으면 false. 하나도 없으면
/// true (= elide 가능).
///
/// 기존 `reference_count` 기반 접근은 false positive — `export { X }` / JSX tag /
/// namespace member access 같은 경로가 analyzer 에서 카운트되지 않아 value-use 가
/// 있음에도 "미사용" 으로 오판했음 (PR #1793 revert 원인).
///
/// `self.references` 가 비어있으면 보수적으로 "사용 중" 간주. symbol_id 조회 실패도 동일.
/// Whether emitDecoratorMetadata reads `name` as a value: a parameter type of a
/// constructor in a decorated class (or with a decorated parameter), a
/// decorated method's parameter and return types, or a decorated property's
/// type — the positions `appendClassMetadata` / `appendMemberMetadata` read.
fn decoratorMetadataReads(self: *Transformer, name: []const u8) bool {
    if (self.decorator_metadata_type_names == null) {
        var names: std.StringHashMapUnmanaged(void) = .empty;
        collectDecoratorMetadataTypeNames(self, &names) catch {};
        self.decorator_metadata_type_names = names;
    }
    return self.decorator_metadata_type_names.?.contains(name);
}

fn collectDecoratorMetadataTypeNames(self: *Transformer, names: *std.StringHashMapUnmanaged(void)) !void {
    const metadata = @import("decorator_metadata.zig");
    const ast = self.ast;
    const count = @min(self.parser_node_count, ast.nodes.items.len);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const class = ast.nodes.items[i];
        if (class.tag != .class_declaration and class.tag != .class_expression) continue;
        const ce = class.data.extra;
        const class_decorated = ast.extra_data.items[ce + ast_mod.ClassExtra.deco_len] > 0;
        const body = ast.readExtraNode(ce, ast_mod.ClassExtra.body);
        if (body.isNone()) continue;
        const members = ast.getNode(body).data.list;
        for (ast.extra_data.items[members.start .. members.start + members.len]) |raw| {
            const member = ast.getNode(@fromBackingInt(@intCast(raw)));
            switch (member.tag) {
                .property_definition, .accessor_property => {
                    if (ast.extra_data.items[member.data.extra + ast_mod.PropertyExtra.deco_len] == 0) continue;
                    const key = ast.readExtraNode(member.data.extra, ast_mod.PropertyExtra.key);
                    if (key.isNone()) continue;
                    if (metadata.annotationRootAt(ast, ast.getNode(key).span.end)) |root| try names.put(self.allocator, root, {});
                },
                .method_definition => {
                    const me = member.data.extra;
                    const is_ctor = es_helpers.isConstructorKey(self, ast.readExtraNode(me, ast_mod.MethodExtra.key));
                    const params_idx = ast.readExtraNode(me, ast_mod.MethodExtra.params);
                    if (params_idx.isNone()) continue;
                    const params = ast.getNode(params_idx).data.list;
                    const param_items = ast.extra_data.items[params.start .. params.start + params.len];
                    var serialized = if (is_ctor) class_decorated else ast.extra_data.items[me + ast_mod.MethodExtra.deco_len] > 0;
                    if (is_ctor and !serialized) for (param_items) |p_raw| {
                        const p = ast.getNode(@fromBackingInt(@intCast(p_raw)));
                        if (p.tag == .formal_parameter and ast.extra_data.items[p.data.extra + 5] > 0) serialized = true;
                    };
                    if (!serialized) continue;
                    for (param_items) |p_raw| {
                        if (metadata.metadataTypeRoot(ast, @fromBackingInt(@intCast(p_raw)))) |root| try names.put(self.allocator, root, {});
                    }
                    if (!is_ctor) if (metadata.afterMethodParams(ast, member)) |pos| if (metadata.annotationRootAt(ast, pos)) |root|
                        try names.put(self.allocator, root, {});
                },
                else => {},
            }
        }
    }
}

fn isImportSpecifierUnused(self: *Transformer, spec_idx: NodeIndex, spec_node: Node) bool {
    // #1791 Phase D 는 named 한정이었다 — default/namespace 의 implicit value use(JSX pragma,
    // CSS-in-JS) 가 `reference_count` 판정(#1793 revert)에 안 보였기 때문. 지금은 Reference 단위
    // value/type 판정에 JSX 태그·멤버 접근이 value 로 잡히고, classic JSX factory head 와 Emotion
    // 은 아래에서 따로 keep 한다. tsc·esbuild 처럼 타입으로만 쓴 default/namespace 도 지운다(#5595).
    // elision 은 TypeScript 소스만 — JS/Flow 의 import 는 쓰지 않아도 모듈을 평가한다(#5608).
    if (!self.ast.is_typescript) return false;
    const local_idx: NodeIndex = switch (spec_node.tag) {
        .import_specifier => spec_node.data.binary.right,
        .import_default_specifier, .import_namespace_specifier => .none,
        else => return false,
    };
    const sym_node_idx: u32 = if (!local_idx.isNone()) @backingInt(local_idx) else @backingInt(spec_idx);
    const local_node = if (!local_idx.isNone()) self.ast.getNode(local_idx) else spec_node;
    const local_name = self.ast.getText(local_node.span);

    // classic JSX lowering 은 source 에 없던 factory/fragment identifier 참조를 만든다 —
    // elision 이 보는 reference / binding_lite 스캔에는 안 잡히므로, head identifier 가
    // 일치하면 value-use 로 간주해 keep. automatic 모드의 jsx-runtime import 는
    // transformer 가 직접 주입하므로 (user import 아님) 이 경로와 무관 (#3063).
    if (self.ast.has_jsx and self.options.shouldLowerJsx() and self.options.jsx_runtime == .classic) {
        if (std.mem.eql(u8, local_name, self.options.jsxClassicFactoryHead()) or
            std.mem.eql(u8, local_name, self.options.jsxClassicFragmentHead()))
            return false;
    }

    // emitDecoratorMetadata serializes parameter types of decorated classes and
    // methods to value reads (`[Service]`); tsc keeps those imports (#5587).
    if (self.options.emit_decorator_metadata and decoratorMetadataReads(self, local_name))
        return false;

    // Emotion wraps object/array JSX css props after this import visitor has
    // decided whether the local is unused. Keep that exact import binding for
    // the later generated callsite.
    if (self.plugins.emotion.css_prop_import_required and
        self.plugins.emotion.css_binding_node == local_idx)
        return false;

    // The source css prop creates a later module-level read of this exact
    // styled default import; source reference counts cannot see that read yet.
    if (self.plugins.styled_components.css_prop_import_required and
        self.plugins.styled_components.default_binding_node == spec_idx)
        return false;

    if (self.binding_lite) |binding_lite| {
        if (binding_lite.namedImportValueUse(local_name)) |used_as_value| return !used_as_value;
        return false;
    }

    if (sym_node_idx >= self.symbol_ids.items.len) return false;
    const sym_id = self.symbol_ids.items[sym_node_idx] orelse return false;
    if (sym_id >= self.symbols.len) return false;

    // 대형 모듈(barrel/mega-entry): references 를 specifier 마다 선형 스캔하면
    // O(specifiers×references)=O(N²). references 가 많을 때만 **value-use symbol_id 집합**을
    // 1회 구축해 O(1) 멤버십 조회로 전환. references slice(ptr+len) 로 캐시 무효화 → references
    // 가 바뀌면 자동 재구축. 작은 모듈은 맵 구축 비용을 피해 기존 linear-scan 유지.
    const VUS_THRESHOLD = 64;
    if (self.references.len > VUS_THRESHOLD) build: {
        const need_build = if (self.value_used_symbols_built_for) |bf|
            (bf.ptr != self.references.ptr or bf.len != self.references.len)
        else
            true;
        if (need_build) {
            self.value_used_symbols.clearRetainingCapacity();
            self.value_used_symbols.ensureTotalCapacity(self.allocator, @intCast(self.references.len)) catch break :build;
            for (self.references) |r| {
                if (r.isValueUse()) self.value_used_symbols.putAssumeCapacity(@backingInt(r.symbol_id), {});
            }
            self.value_used_symbols_built_for = self.references;
        }
        // value-use 가 하나도 없으면 미사용(elide 가능) → 집합에 없으면 true.
        return !self.value_used_symbols.contains(sym_id);
    }

    // 작은 references: 선형 스캔(맵 구축 비용 회피). value-use 하나라도 있으면 keep.
    // 판정은 `Reference.isValueUse` 가 공통 수행 — linker 의 `isImportBindingTypeOnly` 와 동일.
    for (self.references) |r| {
        if (@backingInt(r.symbol_id) != sym_id) continue;
        if (r.isValueUse()) return false;
    }
    return true;
}
